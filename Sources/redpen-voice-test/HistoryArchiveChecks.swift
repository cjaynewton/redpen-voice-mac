import Foundation
import VoiceCore

func historyArchiveChecks(_ result: (String, Bool, String) -> Void) throws {
    func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        result("history.archive." + name, ok, detail)
    }

    let files = FileManager.default
    let dir = files.temporaryDirectory.appendingPathComponent("rv-archive-test-\(UUID().uuidString)")
    try files.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: dir) }
    let main = dir.appendingPathComponent("history.jsonl")
    let archive = dir.appendingPathComponent("history-archive.jsonl")
    let h = History(url: main)
    let archived = History(url: archive)
    let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    let entries = (0..<(History.cap + 5)).map { index in
        Entry(date: now.addingTimeInterval(Double(index - History.cap - 5)), raw: "synthetic \(index)\u{2028}line",
              seconds: 1, app: "test", inserted: index.isMultiple(of: 2) ? true : nil)
    }
    h.rewrite(entries)

    h.apply(keep: "all", now: now, atLaunch: true)
    check("orderedAndComplete", archived.all() + h.all() == entries && h.all().count == History.cap)
    check("overflowOnly", archived.all() == Array(entries.prefix(5)))
    check("private", (try? files.attributesOfItem(atPath: archive.path)[.posixPermissions] as? Int) == 0o600)

    let marker = Date(timeIntervalSince1970: 1_500_000_000)
    try files.setAttributes([.modificationDate: marker], ofItemAtPath: main.path)
    if files.fileExists(atPath: archive.path) {
        try files.setAttributes([.modificationDate: marker], ofItemAtPath: archive.path)
    }
    h.apply(keep: "all", now: now, atLaunch: true)
    let mainModified = try files.attributesOfItem(atPath: main.path)[.modificationDate] as? Date
    let archiveModified = try? files.attributesOfItem(atPath: archive.path)[.modificationDate] as? Date
    check("atCapWritesNothing", mainModified == marker && archiveModified == marker)

    let extra = Entry(date: now, raw: "new synthetic entry", seconds: 1, app: "test", inserted: false)
    h.append(extra)
    History(url: main).apply(keep: "all", now: now, atLaunch: true)
    check("nextLaunchAppends",
          archived.all() == Array(entries.prefix(6)) && archived.all() + h.all() == entries + [extra])
    check("mainReadersStaySeparate", h.last() == extra && h.lastSpoken() == extra)

    // Simulate an interrupted earlier append, after the six completed lines.
    let archivePrefix = (try? Data(contentsOf: archive)) ?? Data()
    try (archivePrefix + Data("{\"raw\":\"partial".utf8)).write(to: archive)
    h.append(extra)
    h.apply(keep: "all", now: now, atLaunch: true)
    check("retryAfterPartialLine", archived.all() == Array(entries.prefix(7))
          && archived.all() + h.all() == entries + [extra, extra])

    try files.removeItem(at: archive)
    try files.createDirectory(at: archive, withIntermediateDirectories: false)
    h.rewrite(entries)
    let before = try Data(contentsOf: main)
    var failures: [Int] = []
    History(url: main, onArchiveFailure: { failures.append($0) }).apply(keep: "all", now: now, atLaunch: true)
    check("writeFailurePreservesMain", (try Data(contentsOf: main)) == before)
    check("writeFailureReportsCountOnce", failures == [5])
    try files.removeItem(at: archive)

    let old = Entry(date: now.addingTimeInterval(-8 * 86_400), raw: "old fixture", seconds: 1, app: "test", inserted: true)
    let atCutoff = Entry(date: now.addingTimeInterval(-7 * 86_400), raw: "cutoff fixture", seconds: 1, app: "test", inserted: true)
    archived.rewrite([old, atCutoff])
    h.rewrite([old, extra])
    h.apply(keep: "week", now: now)
    check("weekExpiresBoth", h.all() == [extra] && archived.all() == [atCutoff])
    check("weekKeepsArchivePrivate",
          (try? files.attributesOfItem(atPath: archive.path)[.posixPermissions] as? Int) == 0o600)

    h.rewrite([old] + entries)
    h.apply(keep: "week", now: now, atLaunch: true)
    check("weekLaunchCapsMainWithoutArchiving",
          h.all() == Array(entries.suffix(History.cap)) && archived.all() == [atCutoff])

    try Data("unreadable history line".utf8).write(to: main)
    h.apply(keep: "none", now: now)
    check("noneClearsBoth", (try Data(contentsOf: main)).isEmpty && !files.fileExists(atPath: archive.path))
}
