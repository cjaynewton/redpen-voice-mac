import Darwin
import Foundation

/// Every dictation, kept on this Mac only, so nothing you said is ever lost to a paste that failed.
/// One JSON line per entry. On the default setting, the newest 2,000 stay in history.jsonl.
public struct Entry: Codable, Equatable {
    public var date: Date
    public var raw: String
    public var cleaned: String?
    public var seconds: Double
    public var app: String
    // The installed reader requires a Bool under "inserted" on every line, even on rollback.
    private var recordedInserted: Bool
    private var uncertain: Bool?
    public var inserted: Bool? {
        get { uncertain == true ? nil : recordedInserted }
        set { recordedInserted = newValue ?? false; uncertain = newValue == nil ? true : nil }
    }
    private enum CodingKeys: String, CodingKey {
        case date, raw, cleaned, seconds, app, recordedInserted = "inserted", uncertain
    }
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let value = try fields.decodeIfPresent(Bool.self, forKey: .recordedInserted)
        let uncertain = try fields.decodeIfPresent(Bool.self, forKey: .uncertain)
        self.init(date: try fields.decode(Date.self, forKey: .date),
                  raw: try fields.decode(String.self, forKey: .raw),
                  cleaned: try fields.decodeIfPresent(String.self, forKey: .cleaned),
                  seconds: try fields.decode(Double.self, forKey: .seconds),
                  app: try fields.decode(String.self, forKey: .app),
                  inserted: uncertain == true ? nil : value)
    }
    public init(date: Date = Date(), raw: String, cleaned: String? = nil, seconds: Double, app: String, inserted: Bool?) {
        self.date = date; self.raw = raw; self.cleaned = cleaned; self.seconds = seconds; self.app = app
        recordedInserted = inserted ?? false
        uncertain = inserted == nil ? true : nil
    }
    /// What went into the app: the cleaned text when there is one, else the raw.
    public var text: String { cleaned ?? raw }
    public var words: Int { raw.split(whereSeparator: { $0.isWhitespace }).count }
}

public struct History {
    public let url: URL
    public static let cap = 2_000
    private let onArchiveFailure: (Int) -> Void
    private var archiveURL: URL {
        url.deletingLastPathComponent().appendingPathComponent("history-archive.jsonl")
    }

    public init(url: URL, onArchiveFailure: @escaping (Int) -> Void = { _ in }) {
        self.url = url
        self.onArchiveFailure = onArchiveFailure
    }

    public func append(_ e: Entry) {
        guard let data = try? JSONEncoder().encode(e) else { return }
        let line = data + Data("\n".utf8)
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line); try? h.close() }
        else {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: line, attributes: [.posixPermissions: 0o600])
        }
    }

    private struct Line {
        let data: Data
        let entry: Entry?
    }

    private func readLines() -> [Line]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        return data.split(separator: 0x0A).map { bytes in
            let line = Data(bytes)
            return Line(data: line, entry: try? decoder.decode(Entry.self, from: line))
        }
    }

    public func all() -> [Entry] { readLines()?.compactMap(\.entry) ?? [] }

    public func last() -> Entry? { all().last }
    /// The newest dictation that has words. A press that caught nothing is kept in the history but never pasted:
    /// Paste last used to land on those and paste nothing.
    public func lastSpoken() -> Entry? { all().last { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }

    /// Archives overflow before replacing the main file. A retry may repeat archive lines, but keeps every dictation.
    public func trim(to cap: Int = History.cap) {
        guard cap >= 0, let lines = readLines() else { return }
        let entries = lines.indices.filter { lines[$0].entry != nil }
        let overflow = entries.count - cap
        guard overflow > 0 else { return }
        let archived = entries.prefix(overflow)
        do {
            try appendToArchive(Self.jsonl(archived.map { lines[$0].data }))
        } catch {
            onArchiveFailure(overflow)
            return
        }
        // Copy the original JSON for valid entries, including fields from other versions. Keep unreadable rows in place.
        let lastArchived = entries[overflow - 1]
        let kept = lines.indices.filter { $0 > lastArchived || lines[$0].entry == nil }
        rewrite(Self.jsonl(kept.map { lines[$0].data }))
    }

    private func appendToArchive(_ data: Data) throws {
        let archive = archiveURL
        let fd = open(archive.path, O_RDWR | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, fchmod(fd, 0o600) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }

        let end = try handle.seekToEnd()
        if end > 0 {
            // A crash or short write can leave the previous line unfinished. Start the retry on its own line.
            try handle.seek(toOffset: end - 1)
            if try handle.read(upToCount: 1) != Data([0x0A]) {
                try handle.write(contentsOf: Data([0x0A]))
            }
        }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()

        // Make the directory entry durable, too, before replacing the main file.
        let directoryFD = open(archive.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directoryFD >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(directoryFD) }
        guard fsync(directoryFD) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private static func jsonl(_ lines: [Data]) -> Data {
        var data = Data()
        for line in lines {
            data.append(line)
            data.append(0x0A)
        }
        return data
    }

    /// Writes the file anew with these entries, readable only by you (the same as when it was first made).
    public func rewrite(_ items: [Entry]) {
        let encoder = JSONEncoder()
        rewrite(Self.jsonl(items.compactMap { try? encoder.encode($0) }))
    }

    private func rewrite(_ data: Data) {
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Removes one dictation (D-825, the history window).
    public func remove(_ e: Entry) {
        var items = all()
        guard let i = items.firstIndex(of: e) else { return }
        items.remove(at: i)
        rewrite(items)
    }

    private static let week: TimeInterval = 7 * 24 * 3600

    /// How long dictations are shown (D-825): "all" (the newest 2,000), "week" (the last seven days) or "none".
    public static func kept(_ items: [Entry], keep: String, now: Date = Date()) -> [Entry] {
        switch keep {
        case "none": return []
        case "week": return items.filter { now.timeIntervalSince($0.date) <= week }
        default: return Array(items.suffix(cap))
        }
    }

    /// At launch, the main file also keeps its usual cap in week mode. The archive only follows the date cutoff.
    public func apply(keep: String, now: Date = Date(), atLaunch: Bool = false) {
        switch keep {
        case "none":
            if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int, size > 0 {
                rewrite(Data())
            }
            unlink(archiveURL.path)
        case "week":
            keepWeek(now: now, limit: atLaunch ? Self.cap : nil)
            History(url: archiveURL).keepWeek(now: now)
        default:
            trim()
        }
    }

    private func keepWeek(now: Date, limit: Int? = nil) {
        guard let lines = readLines() else { return }
        let recent = lines.filter { line in
            guard let entry = line.entry else { return false }
            return now.timeIntervalSince(entry.date) <= Self.week
        }
        let kept = recent.suffix(limit ?? recent.count)
        if kept.count != lines.count { rewrite(Self.jsonl(kept.map(\.data))) }
    }
}
