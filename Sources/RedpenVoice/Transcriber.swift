import AVFoundation
import Speech
import WhisperKit
import FluidAudio
import VoiceCore

/// Apple's on-device speech engine, or Whisper, downloaded once and run on this Mac. The model stays loaded while
/// the app runs, so the second dictation is as quick as the first. Words from the names list are passed to Apple's
/// engine as context so it can get them right itself; for Whisper the names list only corrects afterwards.
final class Transcriber {
    enum State: Equatable { case checking, downloading(Int), ready, unsupported, failed(String) }
    private(set) var state: State = .checking
    var onState: (State) -> Void = { _ in }
    private var locale = Locale(identifier: "en-CA")
    private var format: AVAudioFormat?
    private var whisper: WhisperKit?
    /// Parakeet v2 (NVIDIA, English), the Fast engine: a minute of talk in well under a second, a few more mistakes.
    private var parakeet: AsrManager?
    static let parakeetMarker = Config.dir.appendingPathComponent("parakeet-ready")
    static var parakeetOnDisk: Bool { FileManager.default.fileExists(atPath: parakeetMarker.path) }
    /// Parakeet Unified 0.6B (NVIDIA, English), the Instant engine (D-816): it writes while you talk, so the text is
    /// ready about 0.03 s after the audio ends. Oct 26 2026: 9.2% of words wrong on WildSpeech-Bench (Whisper 7.8%),
    /// 14.8% on Cedric's judged clips (Whisper 13.8%). One dictation uses it at a time (`liveGate`).
    private var live: StreamingUnifiedAsrManager?
    private var liveGate = Gate()
    /// Which preparation is current: a download still running for an engine you've since left can't change the state.
    @MainActor private var generation = 0
    @MainActor private var selectedEngine = ""
    static let liveMarker = Config.dir.appendingPathComponent("instant-ready")
    static var liveOnDisk: Bool { FileManager.default.fileExists(atPath: liveMarker.path) }

    /// Whisper large-v3 turbo, compressed by Argmax to 626 MB. 8.3% words wrong on WildSpeech-Bench (Apple 12.0%).
    static let whisperModel = "openai_whisper-large-v3-v20240930_626MB"
    static let modelsDir = Config.dir.appendingPathComponent("Models")
    private static var whisperFolder: URL {
        modelsDir.appendingPathComponent("models/argmaxinc/whisperkit-coreml/\(whisperModel)")
    }
    /// Whisper's options: English, no timestamps. Only audio longer than Whisper's 30-second window is split at
    /// pauses; splitting a short dictation dropped quiet ones entirely (3 of 1,100 WildSpeech clips came back empty).
    private static func whisperOptions(seconds: Double) -> DecodingOptions {
        DecodingOptions(language: "en", detectLanguage: false, skipSpecialTokens: true, withoutTimestamps: true,
                        chunkingStrategy: seconds > 29 ? .vad : nil)
    }

    private static func whisperInput(_ audio: [Float], recheckingFiller: Bool) -> [Float]? {
        guard !recheckingFiller, audio.count <= Chunker.rate else { return audio }
        // Only skip if setting aside a single isolated sample leaves near-digital silence.
        // A nonfinite sample is ambiguous and follows the usual decoding path.
        var foundSample = false
        for sample in audio where !sample.isFinite || abs(sample) >= 0.0001 {
            if foundSample || !sample.isFinite {
                return audio + [Float](repeating: 0, count: 20_000 - audio.count)
            }
            foundSample = true
        }
        return nil
    }

    /// `prompt`: words Whisper should expect (names from your list and the screen, the words just before), passed as
    /// Whisper's own "previous text" so it spells them the same way. Never typed out.
    /// Ending outcome numbers: 0 no stage, 2 stale stage, 4 staged PCM checked and awaited at stop.
    static func whisperText(_ whisper: WhisperKit, _ audio: [Float], prompt: String? = nil,
                            endingOutcome: Int? = nil, recheckingFiller: Bool = false,
                            onPadding: ((Int) -> Void)? = nil) async throws -> String {
        guard !audio.isEmpty else { return "" }
        // Ordinary short clips need trailing zeroes to pass WhisperKit's default one-second clip.
        // Keep the filler recheck's zero end clip on the original PCM.
        guard let decodeAudio = whisperInput(audio, recheckingFiller: recheckingFiller) else {
            try Task.checkCancellation()
            Log.note("engine: whisper skipped near-digital silence samples=\(audio.count)")
            return ""
        }
        let seconds = Double(audio.count) / 16000
        let peak = audio.map { abs($0) }.max() ?? 0
        var options = whisperOptions(seconds: seconds)
        // WhisperKit's default stops one second before the end. On a short recheck it would never decode.
        if recheckingFiller { options.windowClipTime = 0 }
        if let prompt, !prompt.isEmpty, let tokens = whisper.tokenizer?.encode(text: " " + prompt.trimmingCharacters(in: .whitespaces)) {
            options.promptTokens = tokens
        }
        // One job at a time: two dictations close together (a double tap right after talking) asked Whisper at once
        // and both crawled (41 s on a busy Mac, Oct 25). They now wait in line.
        let queued = Date()
        let inLine = try await gate.acquire()
        if let endingOutcome { Log.note("ending check: in line \(inLine)ms outcome=\(endingOutcome)") }
        do { try Task.checkCancellation() } catch { await gate.release(); throw error }
        onPadding?(decodeAudio.count - audio.count)
        let started = Date()
        let results: [TranscriptionResult]
        do {
            // The Mac's AI chip now and then refuses a job when another app is using it ("ANE op async execution
            // failed"); one more try a moment later almost always works.
            do { results = try await whisper.transcribe(audioArray: decodeAudio, decodeOptions: options) }
            catch {
                try Task.checkCancellation()
                Log.note("engine: whisper failed once, trying again")
                try await Task.sleep(for: .milliseconds(150))
                results = try await whisper.transcribe(audioArray: decodeAudio, decodeOptions: options)
            }
        } catch { await gate.release(); throw error }
        lastJob = Date().timeIntervalSince(started)
        await gate.release()
        // Where the time goes, so slowness can be told apart: waiting in line, the encoder (fixed cost per 30 s
        // window), the decoder, and fallbacks (Whisper decoding again at a higher temperature).
        if let t = results.first?.timings {
            let ms = Log.ms
            let padding = decodeAudio.count == audio.count ? "" : " padded_samples=\(audio.count)->\(decodeAudio.count)"
            Log.note("engine job: \(String(format: "%.1f", seconds))s audio, in line \(ms(started.timeIntervalSince(queued)))ms, whisper \(ms(lastJob))ms (encode \(ms(t.encoding))ms x\(Log.int(t.totalEncodingRuns)), decode \(ms(t.decodingLoop))ms, fallbacks \(Log.int(t.totalDecodingFallbacks)), first word \(ms(t.firstTokenTime - t.pipelineStart))ms)\(padding)")
        }
        let text = Silence.clean(joined(results), peak: peak)
        // Whisper skips a stretch it judges to be silence. A short, quiet sentence can be skipped whole (3 of 1,100
        // WildSpeech clips), so when nothing came back but the audio has real sound, ask again without that skip.
        try Task.checkCancellation()
        guard text.isEmpty, peak > Silence.quietPeak else { return text }
        var retry = options
        retry.noSpeechThreshold = nil
        retry.logProbThreshold = nil
        retry.firstTokenLogProbThreshold = nil
        Log.note("engine: whisper heard nothing in sound, asked again")
        let retryInLine = try await gate.acquire()
        if let endingOutcome { Log.note("ending check retry: in line \(retryInLine)ms outcome=\(endingOutcome)") }
        do {
            try Task.checkCancellation()
            let again = try await whisper.transcribe(audioArray: decodeAudio, decodeOptions: retry)
            await gate.release()
            return Silence.clean(joined(again), peak: peak)
        } catch { await gate.release(); throw error }
    }

    private func module(_ config: Config) -> any SpeechModule {
        if config.engine == "transcription" {
            return SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
        }
        return DictationTranscriber(locale: locale, contentHints: [.shortForm], transcriptionOptions: [.punctuation], reportingOptions: [], attributeOptions: [])
    }

    /// Finds the language model, downloads it the first time, and remembers the audio format it wants.
    @MainActor func prepare(_ config: Config) async {
        await startPreparation(config).value
    }

    /// Invalidate the old load synchronously with the Settings selection.
    @MainActor @discardableResult func startPreparation(_ config: Config) -> Task<Void, Never> {
        generation += 1
        let mine = generation
        selectedEngine = config.engine
        format = nil
        set(.checking)
        return Task { await load(config, mine: mine) }
    }

    @MainActor private func load(_ config: Config, mine: Int) async {
        guard generation == mine else { return }
        if config.engine == "whisper" {
            await prepareWhisper(mine: mine)
            guard generation == mine else { return }
            if config.draftMode == true || config.riskMarks == true || config.fasterFinish != false { await loadDraftEngine() }
            return
        }
        if config.engine == "parakeet" { await prepareParakeet(mine: mine); return }
        if config.engine == "live" { await prepareLive(mine: mine); return }
        let wanted = Locale(identifier: config.locale)
        let supported = await DictationTranscriber.supportedLocale(equivalentTo: wanted)
        guard generation == mine else { return }
        guard let supported else { set(.unsupported); Log.note("engine: locale \(config.locale) unsupported"); return }
        locale = supported
        let m = module(config)
        do {
            let status = await AssetInventory.status(forModules: [m])
            guard generation == mine else { return }
            Log.note("engine: asset status \(status)")
            if status == .unsupported { set(.unsupported); return }
            if status != .installed {
                _ = try await AssetInventory.reserve(locale: locale)
                if let req = try await AssetInventory.assetInstallationRequest(supporting: [m]) {
                    guard generation == mine else { return }
                    set(.downloading(0))
                    let watch = Task { [weak self] in
                        while !Task.isCancelled {
                            guard let self, self.generation == mine else { return }
                            self.set(.downloading(Int(req.progress.fractionCompleted * 100)))
                            try? await Task.sleep(for: .seconds(1))
                        }
                    }
                    defer { watch.cancel() }
                    try await req.downloadAndInstall()
                }
            }
            let preparedFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [m])
            guard generation == mine else { return }
            format = preparedFormat
            guard format != nil else { set(.failed("no audio format")); return }
            set(.ready)
            Log.note("engine: ready, \(locale.identifier), \(format!.sampleRate) Hz")
        } catch {
            guard generation == mine else { return }
            set(.failed(error.localizedDescription)); Log.note("engine: failed \(error.localizedDescription)")
        }
    }

    /// Downloads Parakeet the first time (about 600 MB), then loads it. Later launches load it from disk.
    @MainActor private func prepareParakeet(mine: Int) async {
        do {
            if parakeet == nil {
                if !Self.parakeetOnDisk { set(.downloading(0)) }
                let t = Date()
                let models = try await AsrModels.downloadAndLoad(version: .v2)
                let m = AsrManager(config: .default)
                try await m.loadModels(models)
                guard generation == mine else { return }
                parakeet = m
                FileManager.default.createFile(atPath: Self.parakeetMarker.path, contents: nil)
                Log.note("engine: parakeet loaded in \(Log.int(Date().timeIntervalSince(t)))s")
            }
            format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)
            set(.ready)
            Log.note("engine: ready, parakeet")
        } catch {
            guard generation == mine else { return }
            set(.failed(error.localizedDescription)); Log.note("engine: parakeet failed \(error.localizedDescription)")
        }
    }

    /// Downloads the Instant engine the first time (about 600 MB), then loads it. Later launches load it from disk.
    @MainActor private func prepareLive(mine: Int) async {
        guard generation == mine else { return }
        func current() -> Bool { generation == mine }
        do {
            if live == nil {
                if !Self.liveOnDisk { set(.downloading(0)) }
                let t = Date()
                let m = StreamingUnifiedAsrManager(config: UnifiedConfig(leftFrames: 70, chunkFrames: 7, rightFrames: 7))
                try await m.loadModels(to: nil, configuration: nil) { [weak self] p in
                    Task { @MainActor in
                        guard let self, self.generation == mine, case .downloading = self.state, !Self.liveOnDisk else { return }
                        self.set(.downloading(min(99, Int(p.fractionCompleted * 100))))
                    }
                }
                guard current() else { Log.note("engine: instant loaded after you switched away, not used"); return }
                live = m
                FileManager.default.createFile(atPath: Self.liveMarker.path, contents: nil)
                Log.note("engine: instant (parakeet unified) loaded in \(Log.int(Date().timeIntervalSince(t)))s")
            }
            guard current() else { return }
            format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)
            set(.ready)
            Log.note("engine: ready, instant")
        } catch {
            guard current() else { return }
            set(.failed(error.localizedDescription)); Log.note("engine: instant failed \(error.localizedDescription)")
        }
    }

    /// The Instant engine stopped answering: set it aside (it may still be busy, so it is never handed to another
    /// dictation) and load a fresh one from disk, a few seconds.
    @MainActor private func liveSession() -> Session {
        let gate = liveGate
        let s = Session(live: live, liveGate: gate)
        s.onStuck = { [weak self] in
            Task { @MainActor in
                guard let self, self.liveGate === gate else { return }
                self.live = nil
                self.liveGate = Gate()
                guard self.selectedEngine == "live" else { return }
                self.generation += 1
                let mine = self.generation
                self.format = nil
                self.set(.checking)
                await self.prepareLive(mine: mine)
            }
        }
        return s
    }

    /// A second hearing of the same audio, for pointing out words to check (D-817): Parakeet, about 0.15 s.
    func otherHearing(_ audio: [Float]) async -> String? {
        guard let parakeet else { return nil }
        return try? await Self.parakeetText(parakeet, audio)
    }

    /// Fast draft, Whisper checks: Parakeet loaded beside Whisper, without changing the engine in use.
    private func loadDraftEngine() async {
        guard parakeet == nil else { return }
        do {
            let t = Date()
            let models = try await AsrModels.downloadAndLoad(version: .v2)
            let m = AsrManager(config: .default)
            try await m.loadModels(models)
            parakeet = m
            FileManager.default.createFile(atPath: Self.parakeetMarker.path, contents: nil)
            Log.note("engine: draft engine (parakeet) loaded in \(Log.int(Date().timeIntervalSince(t)))s")
        } catch { Log.note("engine: draft engine failed \(error.localizedDescription), Whisper alone") }
    }

    /// `log: false` for live words, which run every second or two and would fill the 1 MB log in a few meetings.
    static func parakeetText(_ p: AsrManager, _ audio: [Float], log: Bool = true) async throws -> String {
        guard audio.count > 1600 else { return "" }
        let peak = audio.map { abs($0) }.max() ?? 0
        var state = TdtDecoderState.make(decoderLayers: await p.decoderLayerCount)
        let t = Date()
        let r = try await p.transcribe(audio, decoderState: &state)
        if log { Log.note("engine job: \(String(format: "%.1f", Double(audio.count) / 16000))s audio, parakeet \(Log.ms(Date().timeIntervalSince(t)))ms") }
        return Silence.clean(r.text, peak: peak)
    }

    /// Whether Whisper's files are already on this Mac.
    static var whisperOnDisk: Bool {
        FileManager.default.fileExists(atPath: whisperFolder.appendingPathComponent("AudioEncoder.mlmodelc").path)
    }

    /// Downloads Whisper the first time (626 MB), then loads it. Later launches load it from disk with no network.
    @MainActor private func prepareWhisper(mine: Int) async {
        do {
            if !Self.whisperOnDisk { set(.downloading(0)) }
            try await fetchWhisper { [weak self] progress in
                Task { @MainActor in
                    guard let self, self.generation == mine, case .downloading = self.state else { return }
                    self.set(.downloading(Int(progress * 100)))
                }
            }
            guard generation == mine else { return }
            format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)
            set(.ready)
            Log.note("engine: ready, whisper")
        } catch {
            guard generation == mine else { return }
            set(.failed(error.localizedDescription)); Log.note("engine: whisper failed \(error.localizedDescription)")
        }
    }

    /// Where each part of Whisper runs. `VOICE_COMPUTE` picks for a test: "ane" (WhisperKit's default, the Neural
    /// Engine for both), "gpudec" (decoder on the graphics chip), "gpu" (both on the graphics chip).
    static var computeOptions: ModelComputeOptions? {
        switch ProcessInfo.processInfo.environment["VOICE_COMPUTE"] {
        case "gpudec": return ModelComputeOptions(audioEncoderCompute: .cpuAndNeuralEngine, textDecoderCompute: .cpuAndGPU)
        case "gpu": return ModelComputeOptions(audioEncoderCompute: .cpuAndGPU, textDecoderCompute: .cpuAndGPU)
        default: return nil
        }
    }

    /// Downloads and loads Whisper without touching the engine in use, so the built-in one keeps taking dictation
    /// until Whisper is ready to switch to. Cancelling the task stops the download.
    func fetchWhisper(progress: @escaping (Double) -> Void) async throws {
        guard whisper == nil else { return }
        if !Self.whisperOnDisk {
            _ = try await WhisperKit.download(variant: Self.whisperModel, downloadBase: Self.modelsDir) { p in progress(p.fractionCompleted) }
        }
        try Task.checkCancellation()
        let t = Date()
        whisper = try await WhisperKit(WhisperKitConfig(model: Self.whisperModel, modelFolder: Self.whisperFolder.path,
                                                       computeOptions: Self.computeOptions,
                                                       verbose: false, logLevel: .error, prewarm: true, load: true, download: false))
        Log.note("engine: whisper loaded in \(Log.int(Date().timeIntervalSince(t)))s")
    }

    var audioFormat: AVAudioFormat? { format }

    @MainActor private func set(_ s: State) {
        guard s != state || s == .checking else { return }
        state = s; onState(s)
    }

    /// Streaming as a test: the same cuts a live dictation makes, run over a file as if it were being recorded.
    /// Returns the text, the pieces, and how long the last piece took, which is the wait after you let go.
    static func simulateStream(_ whisper: WhisperKit, _ audio: [Float], chunker: Chunker, hints: String = "", carry: Bool = false) async throws -> (text: String, pieces: [String], tail: Double) {
        var cut = 0, pieces: [String] = []
        var heard = 0
        let step = Int(0.4 * Double(Chunker.rate))
        while heard < audio.count {
            heard = min(audio.count, heard + step)
            let visible = Array(audio[0..<heard])
            if let c = chunker.cut(visible, from: cut) {
                let t = try await whisperText(whisper, Array(audio[cut..<c]), prompt: Self.prompt(hints, carry ? pieces.last : nil))
                if !t.isEmpty { pieces.append(t) }
                cut = c
            }
        }
        let t0 = Date()
        let tail = try await whisperText(whisper, Array(audio[cut...]), prompt: Self.prompt(hints, carry ? pieces.last : nil))
        let wait = Date().timeIntervalSince(t0)
        if !tail.isEmpty { pieces.append(tail) }
        return (pieces.joined(separator: " "), pieces, wait)
    }

    /// Lets exactly one of several racing answers through.
    final class Once: @unchecked Sendable {
        private let lock = NSLock(); private var done = false
        func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
    }

    /// Whisper's queue: one job at a time, first come first served.
    /// Cancelled waiters leave the line. Running inference owns the gate until the engine returns.
    /// No draft-tail speculative inference enters this queue, since accelerator cancellation is not bounded.
    actor Gate {
        private var busy = false
        private var waiting: [(id: UUID, turn: CheckedContinuation<Bool, Never>)] = []
        @discardableResult
        func acquire() async throws -> Int {
            try Task.checkCancellation()
            if !busy { busy = true; return 0 }
            let queued = ProcessInfo.processInfo.systemUptime
            let id = UUID()
            let got = await withTaskCancellationHandler {
                await withCheckedContinuation { c in
                    if Task.isCancelled { c.resume(returning: false) }
                    else { waiting.append((id, c)) }
                }
            } onCancel: { Task { await self.drop(id) } }
            if !got { throw CancellationError() }
            return Log.ms(ProcessInfo.processInfo.systemUptime - queued)
        }
        private func drop(_ id: UUID) {
            if let i = waiting.firstIndex(where: { $0.id == id }) { waiting.remove(at: i).turn.resume(returning: false) }
        }
        func release() {
            if waiting.isEmpty { busy = false } else { waiting.removeFirst().turn.resume(returning: true) }
        }
    }
    static let gate = Gate()
    /// How long the last Whisper job took. Over two seconds means the Mac is busy, and the head start is skipped so
    /// it doesn't add work that may be thrown away.
    nonisolated(unsafe) static var lastJob = 0.0

    /// Hints first, then the end of the last piece (so a sentence cut at a pause carries on in the same style).
    static func prompt(_ hints: String, _ previous: String?) -> String {
        let tail = previous.map { String($0.suffix(160)) } ?? ""
        return [hints, tail].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// One dictation: audio in while the key is held, text out after release.
    final class Session: @unchecked Sendable {
        var traceID = 0
        private var tracedFirstDraft = false
        private var cleanupSealed = false
        private var firstKeptSample = 0
        private let input: AsyncStream<AnalyzerInput>
        private let feed: AsyncStream<AnalyzerInput>.Continuation
        private var analyzer: SpeechAnalyzer?
        private var collect: Task<String, Error>?
        /// Whisper hears the whole dictation at once, so its audio is kept here until the key comes up.
        private let whisper: WhisperKit?
        private var samples: [Float] = []
        private let lock = NSLock()
        /// Whisper writes each finished stretch while you are still talking (cut at a pause), so only the last few
        /// seconds are left when you let go. `onPiece` hears each one as it is written.
        var onPiece: ((String) -> Void)?
        private var loop: Task<Void, Never>?
        private var cut = 0
        private var pieces: [String] = []
        private var stopped = false
        /// Words to expect (names), set when the dictation starts.
        var hints = ""
        /// True when the last part could not be written (the engine failed on it); what came before is kept.
        private(set) var endingLost = false
        /// Whisper's text for the ending (everything after the last check), for replacing the last drafts.
        private(set) var lastTail = ""
        /// Pass the last piece along as context for the next. Kept only if the test says it helps.
        var carry = false
        /// A head start: when you go quiet while still holding the key, what you said since the last piece is written
        /// straight away. If you let go without saying more, that text is the ending and nothing waits on Whisper.
        private var early: (end: Int, text: String)?
        private var napping: Task<Void, Error>?
        private var guessing: Task<String, Error>?
        private var draftTailKey: CheckedTail?
        private var draftTailAudio: [Float] = []
        private var draftTailQuiet: Float = 0.003
        private var draftTailStale = false

        /// Caller holds the sample lock. Staging never runs inference or seals media cleanup.
        private func clearDraftTailLocked() {
            if draftTailKey != nil { draftTailStale = true }
            draftTailKey = nil; draftTailAudio = []
        }

        private func tailMatchesLocked(_ key: CheckedTail, audio: [Float]) -> Bool {
            key.matches(generation: audioGeneration, start: cut, checkedUpTo: checkedUpTo,
                        pieces: pieces.count, available: audio.count,
                        newerSpeech: CheckedTail.newerSpeech(audio, after: key.end, quiet: draftTailQuiet),
                        revoked: cancelled)
                && audio[key.start..<key.end].elementsEqual(draftTailAudio)
        }

        /// Stage only the PCM during a pause. Starting Whisper here cannot meet the no-added-wait
        /// rule: new speech can make a running, non-cooperative encode useless to every foreground
        /// caller. Idle admission, longer pauses and equal priority cannot bound that delay.
        /// Defer inference until finish, where the one required final check is awaited directly.
        private func prepareDraftTail(audio: [Float]) {
            guard lock.withLock({ !stopped && !cancelled && draftTailKey == nil }) else { return }
            guard Transcriber.lastJob < 2, audio.count - cut > Chunker.rate / 2,
                  Chunker.endsQuiet(audio, from: cut) else { return }
            let key = CheckedTail(generation: lock.withLock { audioGeneration }, start: cut,
                                  end: audio.count, checkedUpTo: checkedUpTo, pieces: pieces.count)
            let quiet = Chunker.quietLevel(Chunker.levels(audio, from: cut))
            let tailAudio = Array(audio[key.start...])
            lock.withLock {
                guard !stopped, !cancelled, mediaReadyLocked(), draftTailKey == nil,
                      key.generation == audioGeneration,
                      samples.count >= key.end, samples[key.start..<key.end].elementsEqual(tailAudio),
                      !CheckedTail.newerSpeech(samples, after: audio.count, quiet: quiet) else { return }
                draftTailKey = key; draftTailAudio = tailAudio; draftTailQuiet = quiet
                draftTailStale = false
                Log.note("ending tail staged: mono_ms=\(Log.ms(ProcessInfo.processInfo.systemUptime)) start=\(key.start) end=\(key.end) checked=\(key.checkedUpTo) pieces=\(key.pieces)")
            }
        }

        // MARK: Fast draft, Whisper checks (D-764)
        /// A short stretch Parakeet wrote at a small pause, by its place in the audio.
        /// `atPause` is false when the cut was forced inside running speech, which may be inside a word.
        struct Draft { let start: Int; let end: Int; let text: String; var atPause = true }
        /// The draft engine (Parakeet). When set, drafts are written at every short pause and Whisper rereads whole
        /// runs of drafts (4 s or more, cut where a draft ended), so each check covers drafts exactly.
        var drafter: AsrManager?
        /// Separate from drafts, so the setting also works when words only appear at the end.
        var fastFinisher: AsrManager?
        var onDraft: ((Int, String) -> Void)?
        /// Whisper's text for drafts `range`, to replace what the draft typed.
        var onCheck: ((Range<Int>, String) -> Void)?
        private var drafts: [Draft] = []
        /// Drafts already covered by a Whisper check; the ending covers the rest.
        private(set) var checkedUpTo = 0
        private var draftLoop: Task<Void, Never>?
        private var draftNap: Task<Void, Error>?
        /// When the last audio arrived and how much there was, to place a sample in time (for the draft timing).
        private var lastPush = (at: Date(), count: 0)
        var draftCount: Int { lock.withLock { drafts.count } }

        // MARK: Leaving out the video's sound (Oct 26)
        /// Audio before this sample is blanked: what a video played into the mic before its pause took hold.
        private var silenceUntil = 0
        /// Wait briefly for media cleanup. D-1400: uncertainty releases original audio and never vetoes typing.
        private var mediaOpening = MediaOpening()
        private var echoPreparing = false
        func holdForMedia(at now: Date = Date()) { lock.withLock { mediaOpening.hold(at: now) } }
        /// Possible media must not be used to learn the user's voice, even when D-1400 allows raw delivery.
        var hadMedia: Bool { lock.withLock { echoTask != nil || echoAudio != nil || silenceUntil > 0 || uncertainMedia } }

        /// An unchecked video does not stop delivery (D-1400). This is advisory, not a typing permission.
        func mediaUnchecked(reason: String = "uncheckedVideo") {
            let active = lock.withLock { uncertainMedia = true; mediaOpening.useOriginal(); return !cancelled }
            StartTrace.note(.firstSampleKept, gesture: traceID, count: 0)
            if active { Log.note("media: unsure, typed anyway; reason=\(reason)") }
        }
        func mediaSettled() {
            lock.withLock {
                if !echoPreparing {
                    mediaOpening.settle(through: mediaOpening.through)
                    StartTrace.note(.firstSampleKept, gesture: traceID, count: firstKeptSample)
                }
            }
        }
        /// Called with lock held by both stream snapshots, so timeout and audio selection stay atomic.
        private func mediaReadyLocked() -> Bool {
            let timedOut = mediaOpening.timedOut
            let ready = mediaOpening.ready()
            if !timedOut, mediaOpening.timedOut {
                uncertainMedia = true
                if !cancelled { Log.note("media: unsure, typed anyway; reason=mediaDecisionTimeout") }
                StartTrace.note(.firstSampleKept, gesture: traceID, count: 0, value: 2)
            }
            return ready && (!echoPreparing || mediaOpening.keepsOriginal)
        }
        fileprivate var settledForLoops: Bool {
            lock.withLock { mediaReadyLocked() }
        }

        private func openingCut(_ proposed: Int, from: Int, available: Int) -> Int? {
            lock.withLock {
                let next = mediaOpening.cut(proposed, from: from, available: available)
                if next != nil { cleanupSealed = true }
                return next
            }
        }

        /// The sample heard at `d` (later than the newest sample means one not yet arrived).
        func sampleAt(_ d: Date) -> Int {
            lock.withLock { max(0, lastPush.count + Int(d.timeIntervalSince(lastPush.at) * Double(Chunker.rate))) }
        }

        /// Blanks everything before sample `i`, including audio that hasn't arrived yet.
        func silence(upTo i: Int) {
            lock.withLock {
                _ = mediaReadyLocked()
                guard mediaOpening.acceptsCleanup, !cleanupSealed, !cancelled else { return }
                silenceUntil = max(silenceUntil, i)
                firstKeptSample = silenceUntil
                for k in 0..<min(silenceUntil, samples.count) { samples[k] = 0 }
                audioGeneration += 1
                clearDraftTailLocked()
                // Commit the confirmed legacy-engine cut atomically with its timeout decision.
                mediaOpening.settle(through: mediaOpening.through)
                StartTrace.note(.firstSampleKept, gesture: traceID, count: silenceUntil, value: 1)
            }
        }

        /// Where speech began in this dictation's audio (the first loud 30 ms), for timing the first draft.
        var speechOnset: Int {
            let a = recorded
            let levels = Chunker.levels(a, from: 0)
            guard !levels.isEmpty else { return 0 }
            let q = Chunker.quietLevel(levels)
            return (levels.firstIndex { $0 > q } ?? 0) * 480
        }

        /// The moment sample `i` was heard, give or take a buffer.
        func timeOf(_ i: Int) -> Date {
            let p = lock.withLock { lastPush }
            return p.at.addingTimeInterval(-Double(p.count - i) / Double(Chunker.rate))
        }

        /// Starts the draft loop: every tenth of a second Parakeet may write what was said since the last draft.
        /// DraftChunker decides where (Nov 13 2026): counted from the first sound of speech, at a short pause,
        /// or at the quietest point once enough speech exists. A stretch with no speech is stepped over and
        /// never sent to the engine. About a fifth of a second a stretch on an M1 Max.
        func streamDrafts() {
            guard let drafter else { return }
            let chunker = DraftChunker()
            draftLoop = Task.detached(priority: .userInitiated) { [self] in
                var from = 0
                var wroteWords = false
                while true {
                    let nap = Task { try await Task.sleep(for: .milliseconds(100)) }
                    if !lock.withLock({ if stopped { return false }; draftNap = nap; return true }) { nap.cancel() }
                    _ = try? await nap.value
                    let (audio, done, ready) = lock.withLock { draftNap = nil; return (samples, stopped, mediaReadyLocked()) }
                    if done { break }
                    if !ready { continue }
                    guard let proposed = chunker.cut(audio, from: from, first: !wroteWords),
                          let c = openingCut(proposed.end, from: from, available: audio.count) else { continue }
                    // The media opening can move the first cut later (MediaOpening.cut). Judge the piece that
                    // will really be sent: a moved cut may now hold speech and is no longer known to be a pause.
                    let moved = c != proposed.end
                    let speech = moved ? DraftChunker.hasSpeech(audio, from: from, to: c) : proposed.speech
                    let text = speech ? await echoStripped((try? await Transcriber.parakeetText(drafter, Array(audio[from..<c]))) ?? "", from: from) : ""
                    // The draft and its callback go out together, so a Whisper check can never reach the app first.
                    lock.withLock {
                        if !tracedFirstDraft, !text.isEmpty {
                            tracedFirstDraft = true
                            StartTrace.note(.firstDraftReady, gesture: traceID)
                        }
                        drafts.append(Draft(start: from, end: c, text: text, atPause: proposed.atPause && !moved))
                        if !cancelled { onDraft?(drafts.count - 1, text) }
                    }
                    if !text.isEmpty { wroteWords = true }
                    from = c
                }
            }
        }

        /// Where Whisper cuts in draft mode: the first draft that ended in a real pause at least 4 s after the last
        /// check (never past 25 s). A draft cut inside running speech never ends a check, so the final text, which is
        /// these checks plus one hearing of everything after the last, is never joined inside a word.
        private func draftCheckCut(_ ds: [Draft], from: Int) -> (end: Int, upTo: Int)? {
            DraftChunker.checkCut(ds.map { ($0.end, $0.atPause) }, checkedUpTo: checkedUpTo, from: from)
        }

        /// Starts writing pieces as they finish. Whisper only.
        func stream(_ chunker: Chunker) {
            guard let whisper else { return }
            loop = Task.detached(priority: .userInitiated) { [self] in
                while true {
                    // A nap the ending can cut short: letting go never waits out the rest of it.
                    let nap = Task { try await Task.sleep(for: .milliseconds(400)) }
                    // Published only if not already stopped, in one step, so letting go can never miss it.
                    if !lock.withLock({ if stopped { return false }; napping = nap; return true }) { nap.cancel() }
                    _ = try? await nap.value
                    let (audio, done, ds, ready) = lock.withLock { napping = nil; return (samples, stopped, drafts, mediaReadyLocked()) }
                    if done { break }
                    if !ready { continue }
                    if drafter != nil {
                        // Staged PCM never owns the engine, so ordinary checks cannot queue behind it.
                        // Audio and drafts are read in one step, so a draft can't end past the audio in hand.
                        guard let d = draftCheckCut(ds, from: cut), d.end <= audio.count, d.end > cut else {
                            prepareDraftTail(audio: audio)
                            continue
                        }
                        lock.withLock { clearDraftTailLocked() }
                        do {
                            let text = await echoStripped(try await Transcriber.whisperText(whisper, Array(audio[cut..<d.end]), prompt: Transcriber.prompt(hints, nil)), from: cut)
                            let range = checkedUpTo..<d.upTo
                            cut = d.end; checkedUpTo = d.upTo
                            if !text.isEmpty { pieces.append(text) }
                            if !lock.withLock({ cancelled }) { onCheck?(range, text) }
                        } catch { Log.note("engine: a check failed, the ending covers it") }
                        continue
                    }
                    guard let proposed = chunker.cut(audio, from: cut),
                          let c = openingCut(proposed, from: cut, available: audio.count) else {
                        // Quiet for a moment with new words since the last piece: write them now, ahead of release.
                        // Once per quiet spell: again only after you have said more. Letting go cancels a guess still
                        // being written, so the ending never waits on work it may throw away.
                        let saidMore = early.map { Chunker.hasSpeech(audio, from: $0.end, reference: cut) } ?? true
                        if saidMore, Transcriber.lastJob < 2, audio.count - cut > Chunker.rate / 2, Chunker.endsQuiet(audio, from: cut) {
                            let from = cut, prompt = Transcriber.prompt(hints, carry ? pieces.last : nil)
                            let guess = Task { try await Transcriber.whisperText(whisper, Array(audio[from...]), prompt: prompt) }
                            if !lock.withLock({ if stopped { return false }; guessing = guess; return true }) { guess.cancel() }
                            let text = try? await guess.value
                            lock.withLock { guessing = nil }
                            if let text, !guess.isCancelled { early = (audio.count, text) }
                        }
                        continue
                    }
                    early = nil
                    // The cut moves only once the piece is written: a failed piece stays in the audio still to do,
                    // so the ending picks it up instead of losing it.
                    do {
                        let text = await echoStripped(try await Transcriber.whisperText(whisper, Array(audio[cut..<c]), prompt: Transcriber.prompt(hints, carry ? pieces.last : nil)), from: cut)
                        cut = c
                        if !text.isEmpty { pieces.append(text); if !lock.withLock({ cancelled }) { onPiece?(text) } }
                    } catch { Log.note("engine: a piece failed, it will be written with the ending") }
                }
            }
        }

        /// The pieces already written while you talked, in order.
        var written: [String] { pieces }
        /// Keep capturing a trailing syllable. Require fresh PCM before shortening the wait, so a delayed mic
        /// buffer or an engine without a sample history can't look like a quiet release.
        func waitForReleaseTail() async {
            let clock = ContinuousClock()
            let start = clock.now
            let (initialSamples, quiet) = {
                let reference = recorded
                return (reference.count, EndingTail.ReleaseQuiet(reference: reference))
            }()
            let cap = start + .milliseconds(500)
            for ms in stride(from: 50, through: 500, by: 50) {
                try? await clock.sleep(until: start + .milliseconds(ms))
                guard !Task.isCancelled, clock.now < cap else { return }
                if ms >= 100 {
                    let audio = recorded
                    if audio.count - initialSamples >= Chunker.rate / 10, quiet.isQuiet(audio) { return }
                }
            }
        }

        /// This dictation's audio (Whisper only), for learning how you talk.
        var recorded: [Float] { lock.withLock { samples } }

        private let parakeet: AsrManager?

        // MARK: The video's words (D-817)
        /// Preparing the opening audio locally. Supported engines hear a measured app copy removed, rather
        /// than blanking seconds or deleting transcript words that might belong to the user.
        private var echoTask: Task<String?, Never>?
        private var echoAudio: [Float]?
        private var uncertainMedia = false

        /// Hands over what the paused app played, as 16 kHz mono. The first draft waits for local audio cleanup.
        func mediaEcho(_ played: [Float], through: Int = 0, unreferencedPrefix: Int = 0) {
            let accepted = lock.withLock { () -> Bool in
                _ = mediaReadyLocked()
                guard mediaOpening.acceptsCleanup, !cleanupSealed, !cancelled else { return false }
                mediaOpening.include(through: through)
                if live == nil, whisper != nil || parakeet != nil { echoPreparing = true }
                return true
            }
            guard accepted else { return }
            if live != nil { lock.withLock { echoAudio = played }; return }
            let task: Task<String?, Never>?
            if whisper != nil || parakeet != nil {
                task = Task.detached { [self] in
                    // Include the room tail that the media boundary reserves, including buffers arriving after
                    // Chrome's quiet callback. A released recording has no more buffers, so this wait is bounded.
                    let until = Date().addingTimeInterval(0.2)
                    while Date() < until, lock.withLock({ samples.count < through && !cancelled }) {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                    let mic = recorded
                    let result = MediaAudio.removing(mic: mic, played: played, preRoll: unreferencedPrefix)
                    acceptMediaResult(result, replacing: mic.count, preRoll: unreferencedPrefix)
                    // Supported engines hear the cleaned audio. Never delete a matching user phrase from text.
                    return ""
                }
            }
            else { task = nil; mediaUnchecked(reason: "mediaCleanerUnavailable") }
            lock.withLock { echoTask = task }
        }

        /// Confidence chooses audio, never delivery. Reject late results after raw audio was released.
        @discardableResult
        fileprivate func acceptMediaResult(_ result: MediaAudio.Result, replacing count: Int, preRoll: Int = 0) -> Bool {
            let accepted = lock.withLock { () -> Bool in
                _ = mediaReadyLocked()
                defer { echoPreparing = false }
                guard mediaOpening.acceptsCleanup, !cleanupSealed, !cancelled else { return false }
                if result.certain && result.cleaned {
                    audioGeneration += 1
                    clearDraftTailLocked()
                    samples.replaceSubrange(0..<count, with: result.samples)
                    mediaOpening.settle(through: mediaOpening.through)
                    // The cleaner masks pre-roll plus measured ranges. Natural zero samples are still retained.
                    firstKeptSample = min(max(0, preRoll), count)
                    for cut in result.diagnostics.cuts.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                        if cut.lowerBound <= firstKeptSample { firstKeptSample = max(firstKeptSample, cut.upperBound) }
                    }
                    StartTrace.note(.firstSampleKept, gesture: traceID, count: firstKeptSample, value: 1)
                } else {
                    uncertainMedia = true
                    mediaOpening.useOriginal()
                    firstKeptSample = 0
                    StartTrace.note(.firstSampleKept, gesture: traceID, count: 0)
                }
                return true
            }
            if accepted {
                Log.note("media: mic/video match \(String(format: "%.3f", result.match)), \(result.certain && result.cleaned ? "audio ready" : "unsure, typed anyway"); \(result.diagnostics.logLine)")
            }
            return accepted
        }

        /// Waits for the opening preparation result. Whisper/Parakeet's task returns an empty video transcript,
        /// so no user text is deleted. Later chunks must not wait again or remove any matching phrases.
        fileprivate func echoStripped(_ text: String, from: Int = 0) async -> String {
            guard from == 0, !text.isEmpty, let task = lock.withLock({ mediaOpening.keepsOriginal ? nil : echoTask }) else { return text }
            _ = await task.value
            return text
        }

        fileprivate static func logStrip(_ text: String, video: String) -> String {
            let out = MediaEcho.strip(text, video: video)
            let gone = text.split(separator: " ").count - out.split(separator: " ").count
            Log.note("media: \(gone) of the video's words taken off the start (it said \(video.split(separator: " ").count))")
            return out
        }

        // MARK: Instant engine (D-816)
        /// Writes while you talk: new audio goes in about every 80 ms and its words go to the bar (`onPartial`), so
        /// at the end only the last fraction of a second is left. The text goes into the box once, at the end.
        /// The final text is always made from this dictation's saved audio: if the engine failed along the way, or
        /// the video's sound was left out after it had heard some, it writes the whole thing again (about 0.04 s per
        /// second of audio).
        private let live: StreamingUnifiedAsrManager?
        private let liveGate: Gate?
        private var partialHandler: ((String) -> Void)?
        var onPartial: ((String) -> Void)? {
            get { lock.withLock { partialHandler } }
            set { lock.withLock { partialHandler = newValue } }
        }
        /// Called when the engine stopped answering: the app sets it aside and loads a fresh one.
        var onStuck: (() -> Void)?
        private var liveRun: Task<String, Error>?
        private var fed = 0
        private var cancelled = false
        /// Counts changes to audio already heard (the video's sound left out late). The ending checks it after
        /// writing and writes again when it moved.
        private var audioGeneration = 0
        private var heardGeneration = 0
        private var liveBroken = false
        private var liveNap: Task<Void, Error>?

        init(whisper: WhisperKit? = nil, parakeet: AsrManager? = nil, live: StreamingUnifiedAsrManager? = nil, liveGate: Gate? = nil) {
            self.whisper = whisper
            self.parakeet = parakeet
            self.live = live
            self.liveGate = liveGate
            var c: AsyncStream<AnalyzerInput>.Continuation!
            input = AsyncStream<AnalyzerInput> { c = $0 }
            feed = c
        }

        /// Live meeting work yields from the first audio through the ending, including overlapping dictations.
        private let liveWordsLease = LiveWordsPriority.shared.begin()

        /// Starts the Instant engine for this dictation. It waits for a dictation still finishing (about 0.03 s), then
        /// catches up from this one's saved audio, so nothing is lost. Like Whisper's pieces, it waits while Voice
        /// decides whether a video was playing, so the video's words are never written.
        private func streamLive() {
            guard let live, let liveGate, liveRun == nil else { return }
            liveRun = Task.detached(priority: .userInitiated) { [self] in
                try await liveGate.acquire()
                defer { Task { try? await live.reset(); await liveGate.release() } }
                try await live.reset()
                lock.withLock { fed = 0; heardGeneration = audioGeneration }
                // While you talk: words for the bar. A failure here only stops the live words; the ending redoes it.
                var shown = ""
                while !lock.withLock({ stopped }) {
                    if settledForLoops, !lock.withLock({ liveBroken }) {
                        do {
                            if lock.withLock({ heardGeneration != audioGeneration }) {
                                try await live.reset(); shown = ""
                                lock.withLock { fed = 0; heardGeneration = audioGeneration }
                                Log.note("engine: instant started over after the video's sound was left out")
                            }
                            try await feedLive(live)
                            let partial = await live.getPartialTranscript()
                            if partial != shown, let show = onPartial { shown = partial; show(partial) }
                        } catch {
                            lock.withLock { liveBroken = true }
                            Log.note("engine: instant failed while you talked, the ending writes it again")
                        }
                    }
                    let nap = Task { try await Task.sleep(for: .milliseconds(80)) }
                    if !lock.withLock({ if stopped { return false }; liveNap = nap; return true }) { nap.cancel() }
                    _ = try? await nap.value
                }
                if lock.withLock({ cancelled }) { return "" }
                // The ending: wait for the bounded video decision, then finish. Written again from the saved
                // audio when anything above went wrong or the audio changed while it was being written.
                while !settledForLoops, !lock.withLock({ cancelled }) { try await Task.sleep(for: .milliseconds(20)) }
                var tries = 0
                while true {
                    tries += 1
                    let redo = lock.withLock { liveBroken || heardGeneration != audioGeneration }
                    let generation = lock.withLock { audioGeneration }
                    do {
                        if redo {
                            try await live.reset()
                            lock.withLock { fed = 0; liveBroken = false; heardGeneration = generation }
                            Log.note("engine: instant writing the whole dictation again")
                        }
                        try await feedLive(live)
                        let text = try await live.finish()
                        if lock.withLock({ audioGeneration == generation }) {
                            guard let played = lock.withLock({ echoAudio }), !played.isEmpty else { return text }
                            // What the paused app played, written with the same engine, then taken off the start.
                            try await live.reset()
                            try await feedArray(live, played)
                            return Self.logStrip(text, video: try await live.finish())
                        }
                        lock.withLock { liveBroken = true }
                    } catch {
                        lock.withLock { liveBroken = true }
                        if tries >= 2 { throw error }
                        Log.note("engine: instant ending failed, trying again from the saved audio")
                    }
                    if tries >= 3 { return try await live.finish() }
                }
            }
        }

        private func feedArray(_ live: StreamingUnifiedAsrManager, _ a: [Float]) async throws {
            guard !a.isEmpty, let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
                  let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(a.count)) else { return }
            b.frameLength = AVAudioFrameCount(a.count)
            a.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: a.count) }
            try await live.appendAudio(b)
            try await live.processBufferedAudio()
        }

        /// Hands the audio not yet given to the Instant engine over to it.
        private func feedLive(_ live: StreamingUnifiedAsrManager) async throws {
            let chunk: [Float] = lock.withLock {
                defer { fed = samples.count }
                cleanupSealed = true
                return fed < samples.count ? Array(samples[fed...]) : []
            }
            guard !chunk.isEmpty, let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
                  let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(chunk.count)) else { return }
            b.frameLength = AVAudioFrameCount(chunk.count)
            chunk.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: chunk.count) }
            try await live.appendAudio(b)
            try await live.processBufferedAudio()
        }

        /// Keep the audio for learning the user's voice (D-1034) even on the Mac's own engine, which otherwise passes
        /// it straight on. Up to 30 seconds, in memory only.
        var keepForVoice = false

        func push(_ buffer: AVAudioPCMBuffer) {
            guard whisper != nil || parakeet != nil || live != nil else {
                if keepForVoice, buffer.format.sampleRate == 16000, let ch = buffer.floatChannelData?[0] {
                    lock.withLock { if samples.count < 16_000 * 30 { samples.append(contentsOf: UnsafeBufferPointer(start: ch, count: Int(buffer.frameLength))) } }
                }
                feed.yield(AnalyzerInput(buffer: buffer)); return
            }
            guard let ch = buffer.floatChannelData?[0] else { return }
            lock.withLock {
                let start = samples.count
                samples.append(contentsOf: UnsafeBufferPointer(start: ch, count: Int(buffer.frameLength)))
                if silenceUntil > start { for k in start..<min(silenceUntil, samples.count) { samples[k] = 0 } }
                lastPush = (Date(), samples.count)
                if let key = draftTailKey,
                   CheckedTail.newerSpeech(samples, after: max(start, key.end), quiet: draftTailQuiet) {
                    audioGeneration += 1
                    clearDraftTailLocked()
                }
            }
        }

        func start(module: (any SpeechModule)?, vocabulary: [String]) {
            if live != nil { streamLive(); return }
            guard let module else { return }
            let options = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .processLifetime)
            if let d = module as? DictationTranscriber {
                collect = Task {
                    var parts: [String] = []
                    do { for try await r in d.results { parts.append(String(r.text.characters)) } }
                    catch { Log.note("engine results error: \(error)"); throw error }
                    Log.note("engine: \(parts.count) results")
                    return parts.joined(separator: " ")
                }
            } else if let t = module as? SpeechTranscriber {
                collect = Task {
                    var parts: [String] = []
                    do { for try await r in t.results { parts.append(String(r.text.characters)) } }
                    catch { Log.note("engine results error: \(error)"); throw error }
                    Log.note("engine: \(parts.count) results")
                    return parts.joined(separator: " ")
                }
            }
            let a = SpeechAnalyzer(modules: [module], options: options)
            analyzer = a
            let input = self.input
            Task {
                do {
                    if !vocabulary.isEmpty { let ctx = AnalysisContext(); ctx.contextualStrings[.general] = vocabulary; try await a.setContext(ctx) }
                    try await a.start(inputSequence: input)
                } catch { Log.note("engine start error: \(error)") }
            }
        }

        /// What the microphone heard in this dictation, for learning the user's voice (D-1034). Only read in memory.
        func heard() -> [Float] { lock.withLock { samples } }
        var isCancelled: Bool { lock.withLock { cancelled } }

        /// Ends the audio and waits for the last words. Never longer than ten seconds: a stuck engine is cancelled
        /// and whatever it had is returned, so the app never hangs on "Writing".
        func finish() async throws -> String {
            defer { liveWordsLease.end() }
            guard !lock.withLock({ cancelled }) else { throw CancellationError() }
            feed.finish()
            if let parakeet {
                while !settledForLoops { try? await Task.sleep(for: .milliseconds(20)) }
                return await echoStripped(try await Transcriber.parakeetText(parakeet, lock.withLock { samples }))
            }
            if live != nil {
                lock.withLock { stopped = true; liveNap?.cancel() }
                onPartial = nil
                guard let run = liveRun else { throw NSError(domain: "RedpenVoice", code: 5, userInfo: [NSLocalizedDescriptionKey: "Instant is not loaded"]) }
                let f0 = Date()
                let seconds = Double(lock.withLock { samples.count }) / Double(Chunker.rate)
                // Never stuck on "Writing": a deadline well past the slowest full rewrite (0.04 s a second, twice).
                let deadline = 4 + seconds * 0.15
                // First of the two answers wins; a stuck engine is never waited on.
                let first: Result<String, Error>? = await withCheckedContinuation { c in
                    let once = Once()
                    Task { let r: Result<String, Error>; do { r = .success(try await run.value) } catch { r = .failure(error) }; if once.claim() { c.resume(returning: r) } }
                    Task { try? await Task.sleep(for: .seconds(deadline)); if once.claim() { c.resume(returning: nil) } }
                }
                let text: String? = try first.map { try $0.get() }
                guard let text else {
                    Log.note("engine: instant stopped answering after \(Log.int(deadline))s, loading a fresh one")
                    endingLost = true
                    onStuck?()
                    return ""
                }
                let peak = lock.withLock { samples.map { abs($0) }.max() ?? 0 }
                Log.note("engine finish: instant \(Log.ms(Date().timeIntervalSince(f0)))ms")
                return Silence.clean(text, peak: peak)
            }
            if let whisper {
                // A quick release before Voice decided about a video: wait for its bounded decision, so the video's
                // words are still taken off.
                while !settledForLoops { try? await Task.sleep(for: .milliseconds(20)) }
                let (nap, guess, dnap) = lock.withLock {
                    stopped = true
                    if let key = draftTailKey, !tailMatchesLocked(key, audio: samples) { clearDraftTailLocked() }
                    return (napping, guessing, draftNap)
                }
                nap?.cancel(); guess?.cancel(); dnap?.cancel()
                let f0 = Date()
                await draftLoop?.value
                await loop?.value  // a piece being written finishes first, so the order holds
                let loopWait = Log.ms(Date().timeIntervalSince(f0))
                let t0 = Date()
                guard !lock.withLock({ cancelled }) else { throw CancellationError() }
                let (audio, finalAudio, outcome) = lock.withLock { () -> ([Float], [Float], Int) in
                    let audio = samples
                    // Only the foreground final check consumes this audio. A stage must leave
                    // confirmed media cleanup free to change it until this point.
                    cleanupSealed = true
                    if let key = draftTailKey, tailMatchesLocked(key, audio: audio) {
                        var tailAudio = draftTailAudio
                        tailAudio.append(contentsOf: audio[key.end...])
                        return (audio, tailAudio, 4) // staged and awaited at stop, no pre-stop inference
                    }
                    return (audio, Array(audio[min(cut, audio.count)...]), draftTailStale ? 2 : 0)
                }
                let speechSeconds = FastFinish.speechSeconds(audio)
                let useFast = FastFinish.usesFast(enabled: fastFinisher != nil, available: fastFinisher != nil,
                                                   uncheckedSamples: finalAudio.count,
                                                   speechSeconds: speechSeconds)
                var tailCheck = EndingTail(audio, from: min(cut, audio.count))
                defer { Log.note(tailCheck.logLine) }
                var tail: String?
                var fastCandidate: String?
                var finishEngine = 0 // 0 Whisper, 1 Parakeet, 2 already checked Whisper, 3 skipped
                // A checked Whisper tail costs nothing more and keeps the more accurate answer.
                if let e = early, e.end <= audio.count, !Chunker.hasSpeech(audio, from: e.end, reference: cut) {
                    tail = e.text
                    finishEngine = 2
                    tailCheck.keep()
                    Log.note("ending tail: reused=1 outcome=1 mono_ms=\(Log.ms(ProcessInfo.processInfo.systemUptime))")
                }
                if tail == nil, tailCheck.action == .skip {
                    tail = ""
                    finishEngine = 3
                }
                if tail == nil, useFast, let fastFinisher {
                    do {
                        // Same sealed, cleaned PCM and exact checked boundary as Whisper would consume.
                        // Keep every already checked piece. Only the uncommitted tail changes engine.
                        let fastText = finalAudio.isEmpty ? "" : try await Transcriber.parakeetText(fastFinisher, finalAudio)
                        if fastText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           tailCheck.hasSpeech {
                            Log.note("ending fast fallback: reason=2")
                        } else if tailCheck.keepFast(fastText) {
                            tail = fastText
                            finishEngine = 1
                        } else {
                            guard !lock.withLock({ cancelled }) else { throw CancellationError() }
                            fastCandidate = fastText
                        }
                    } catch {
                        // Failure cannot discard the remaining speech. Use the ordinary Whisper check once.
                        guard !lock.withLock({ cancelled }) else { throw CancellationError() }
                        Log.note("ending fast fallback: reason=1")
                    }
                }
                if tail == nil {
                    Log.note("ending tail: reused=0 outcome=\(outcome) mono_ms=\(Log.ms(ProcessInfo.processInfo.systemUptime))")
                    StartTrace.note(.tailReuse, gesture: traceID)
                    do {
                        let heard = try await Transcriber.whisperText(whisper, finalAudio,
                            prompt: Transcriber.prompt(hints, carry ? pieces.last : nil),
                            endingOutcome: outcome, recheckingFiller: fastCandidate != nil,
                            onPadding: { tailCheck.recordPadding($0) })
                        tail = heard
                        if let fastCandidate {
                            tailCheck.recordRecheck(heard.isEmpty ? .dropped : .confirmed)
                            if !heard.isEmpty {
                                tail = fastCandidate
                                finishEngine = 1
                            }
                        }
                    }
                    catch {
                        if let fastCandidate {
                            guard !(error is CancellationError), !Task.isCancelled,
                                  !lock.withLock({ cancelled }) else { throw CancellationError() }
                            tail = fastCandidate
                            tailCheck.recordRecheck(.error)
                            finishEngine = 1
                        } else {
                            Log.note("engine: the ending failed, \(pieces.count) pieces kept")
                            if pieces.isEmpty { throw error }
                            tail = ""
                            endingLost = true
                        }
                    }
                }
                Log.note("ending finish: engine=\(finishEngine) ms=\(Log.ms(Date().timeIntervalSince(t0))) audio_s=\(String(format: "%.3f", Double(finalAudio.count) / Double(Chunker.rate))) speech_s=\(String(format: "%.3f", speechSeconds))")
                // Escape can arrive while a non-cooperative engine is completing. It cannot publish.
                guard !lock.withLock({ cancelled }) else { throw CancellationError() }
                let ending = await echoStripped(tail ?? "", from: cut)
                if !ending.isEmpty { pieces.append(ending) }
                lastTail = ending
                onPiece = nil; onDraft = nil; onCheck = nil
                Log.note("engine finish: waited \(loopWait)ms for the stream, ending \(Log.ms(Date().timeIntervalSince(t0)))ms, \(pieces.count) pieces")
                return pieces.joined(separator: " ")
            }
            let a = analyzer
            let c = collect
            let text: String = try await withThrowingTaskGroup(of: String?.self) { g in
                g.addTask {
                    try await a?.finalizeAndFinishThroughEndOfInput()
                    return try await c?.value ?? ""
                }
                g.addTask { try await Task.sleep(for: .seconds(10)); return nil }
                let first = try await g.next() ?? nil
                g.cancelAll()
                if let first { return first }
                Log.note("engine: timed out, cancelling")
                await a?.cancelAndFinishNow()
                c?.cancel()
                return ""
            }
            return text.replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func cancel() {
            liveWordsLease.end()
            onPiece = nil; onDraft = nil; onCheck = nil; onPartial = nil
            lock.withLock {
                cancelled = true; liveNap?.cancel()
                clearDraftTailLocked(); guessing?.cancel(); napping?.cancel(); draftNap?.cancel()
            }
            draftLoop?.cancel()
            lock.withLock { stopped = true }
            loop?.cancel()
            feed.finish()
            collect?.cancel()
            Task { [analyzer] in await analyzer?.cancelAndFinishNow() }
        }
    }

    @MainActor func session(_ config: Config) -> (Session, (any SpeechModule)?) {
        if config.engine == "whisper" {
            let s = Session(whisper: whisper)
            if config.draftMode == true { s.drafter = parakeet }
            if config.fasterFinish != false { s.fastFinisher = parakeet }
            return (s, nil)
        }
        if config.engine == "parakeet" { return (Session(parakeet: parakeet), nil) }
        if config.engine == "live" {
            return (liveSession(), nil)
        }
        let s = Session()
        // Learning the user's voice needs the audio, which the Mac's own engine doesn't otherwise keep.
        s.keepForVoice = config.knowMyVoice == true && config.roomVoices == true && (Voiceprint.load()?.count ?? 0) < Voiceprint.enough
        return (s, module(config))
    }

    private static func joined(_ results: [TranscriptionResult]) -> String {
        results.map(\.text).joined(separator: " ").replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The live path, timed: a recording fed in at talking speed (with `pause` seconds of quiet at the end, as when
    /// you stop talking before letting go), then released. Returns how long finish() took, which is what you wait for.
    func sessionTest(_ url: URL, pause: Double, engine: String = "whisper") async throws -> (ms: Int, text: String) {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false) else { return (0, "") }
        let audio = try AudioProcessor.loadAudioAsFloatArray(fromPath: url.path) + [Float](repeating: 0.0003, count: Int(pause * 16000))
        let s: Session
        if engine == "live" { guard live != nil else { return (0, "") }; s = Session(live: live, liveGate: liveGate) }
        else { guard let whisper else { return (0, "") }; s = Session(whisper: whisper) }
        // VOICE_SILENCE_AT=1.3: act as if a video was paused and went quiet at that second (the live path's cut).
        let silenceAt = ProcessInfo.processInfo.environment["VOICE_SILENCE_AT"].flatMap(Double.init)
        if silenceAt != nil { s.holdForMedia() }
        // Whatever happens below (a cancelled test), the session lets go of the engine.
        var finished = false
        defer { if !finished { s.cancel() } }
        if engine == "live" { s.start(module: nil, vocabulary: []) } else { s.stream(Chunker()) }
        let step = 1600  // a tenth of a second
        var i = 0
        while i < audio.count {
            let n = min(step, audio.count - i)
            guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { break }
            buf.frameLength = AVAudioFrameCount(n)
            for k in 0..<n { buf.floatChannelData![0][k] = audio[i + k] }
            s.push(buf)
            i += n
            if let t = silenceAt, Double(i) / 16000 >= t, Double(i - n) / 16000 < t {
                // VOICE_TAP=video.wav: what the paused app played; its words come off the start instead of blanking.
                if let tap = ProcessInfo.processInfo.environment["VOICE_TAP"] {
                    s.mediaEcho(try AudioProcessor.loadAudioAsFloatArray(fromPath: tap))
                } else {
                    s.silence(upTo: s.sampleAt(Date().addingTimeInterval(0.15)))
                }
                s.mediaSettled()
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let t = Date()
        let text = try await s.finish()
        finished = true
        return (Log.ms(Date().timeIntervalSince(t)), text)
    }

    /// Passive dictation timing, using the normal session and release wait without touching another app's text.
    func liveWordsDictationProbe(_ audio: [Float], config: Config) async throws -> (engine: Int, done: Int, words: Int) {
        let (s, module) = await session(config)
        defer { s.cancel() }
        s.start(module: module, vocabulary: [])
        if config.engine == "whisper" {
            if config.draftMode == true { s.streamDrafts() }
            s.stream(Chunker())
        }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let input = audio + [Float](repeating: 0, count: 12_800)
        var i = 0
        while i < input.count {
            try Task.checkCancellation()
            let n = min(1_600, input.count - i)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
            buffer.frameLength = AVAudioFrameCount(n)
            input.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress! + i, count: n) }
            s.push(buffer); i += n
            try await Task.sleep(for: .milliseconds(100))
        }
        let released = Date()
        // Feed the quiet a live mic would still capture during the release wait.
        let releaseAudio = Task {
            for _ in 0..<10 {
                try await Task.sleep(for: .milliseconds(50))
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800)!
                buffer.frameLength = 800
                buffer.floatChannelData![0].update(repeating: 0, count: 800)
                s.push(buffer)
            }
        }
        await s.waitForReleaseTail()
        releaseAudio.cancel()
        _ = try? await releaseAudio.value
        let begin = Date()
        let text = try await s.finish()
        let engine = Log.ms(Date().timeIntervalSince(begin)), done = Log.ms(Date().timeIntervalSince(released))
        let words = text.split(whereSeparator: \.isWhitespace).count
        Log.note("live words dictation probe: engine \(engine)ms, key up to done \(done)ms, \(words) words")
        return (engine, done, words)
    }

    /// Speed test: one clip, five times warm, then again after `idle` seconds doing nothing. Timings go to the log.
    func speedTest(_ url: URL, idle: Double) async throws {
        guard let whisper else { return }
        let audio = try AudioProcessor.loadAudioAsFloatArray(fromPath: url.path)
        let prompt = ProcessInfo.processInfo.environment["VOICE_HINTS"]
        for i in 1...5 { let t = Date(); _ = try await Self.whisperText(whisper, audio, prompt: prompt); print("warm \(i): \(Log.ms(Date().timeIntervalSince(t))) ms") }
        try await Task.sleep(for: .seconds(idle))
        for i in 1...2 { let t = Date(); _ = try await Self.whisperText(whisper, audio, prompt: prompt); print("after \(Int(idle)) s idle \(i): \(Log.ms(Date().timeIntervalSince(t))) ms") }
    }

    /// Draft mode on a file, as it would run live: Parakeet drafts at short pauses, Whisper rereads runs of drafts
    /// (4 s or more, cut at a draft end), then the ending. Returns Whisper's final text, the drafts' text, and how many
    /// checks changed words.
    func draftTest(_ url: URL) async throws -> [String: Any] {
        guard let whisper, let parakeet else { throw NSError(domain: "RedpenVoice", code: 4, userInfo: [NSLocalizedDescriptionKey: "both engines needed"]) }
        let audio = try AudioProcessor.loadAudioAsFloatArray(fromPath: url.path)
        let dch = DraftChunker()
        var drafts: [(end: Int, text: String)] = [], pauses: [Bool] = [], dfrom = 0, wcut = 0, checked = 0
        var final: [String] = [], checks = 0, changed = 0, words = 0, draftSecs: [Double] = []
        var heard = 0
        while heard < audio.count {
            heard = min(audio.count, heard + 3200)
            let visible = Array(audio[0..<heard])
            if let c = dch.cut(visible, from: dfrom, first: !drafts.contains { !$0.text.isEmpty }) {
                let t0 = Date()
                drafts.append((c.end, c.speech ? try await Self.parakeetText(parakeet, Array(audio[dfrom..<c.end])) : ""))
                pauses.append(c.atPause)
                draftSecs.append(Date().timeIntervalSince(t0)); dfrom = c.end
            }
            if let i = DraftChunker.checkCut(zip(drafts, pauses).map { ($0.0.end, $0.1) }, checkedUpTo: checked, from: wcut).map({ $0.upTo - 1 }) {
                let w = try await Self.whisperText(whisper, Array(audio[wcut..<drafts[i].end]))
                let d = drafts[checked...i].map(\.text).joined(separator: " ")
                checks += 1; let n = Corrections.wordsChanged(d, w); if n > 0 { changed += 1; words += n }
                final.append(w); wcut = drafts[i].end; checked = i + 1
            }
        }
        let t0 = Date()
        let w = try await Self.whisperText(whisper, Array(audio[wcut...]))
        let tailSecs = Date().timeIntervalSince(t0)
        let d = drafts[checked...].map(\.text).joined(separator: " ")
        checks += 1; let n = Corrections.wordsChanged(d, w); if n > 0 { changed += 1; words += n }
        final.append(w)
        return ["file": url.lastPathComponent, "seconds": Double(audio.count) / 16000, "hyp": final.filter { !$0.isEmpty }.joined(separator: " "),
                "hyp_draft": drafts.map(\.text).joined(separator: " "), "checks": checks, "changed": changed, "words_changed": words,
                "draft_ms_median": draftSecs.isEmpty ? 0 : Log.ms(draftSecs.sorted()[draftSecs.count / 2]), "tail_secs": tailSecs]
    }

    /// One file, written whole (as before streaming) and streamed, with the time each takes. For the streaming test.
    func streamTest(_ url: URL, chunker: Chunker, hints: String = "", carry: Bool = false) async throws -> [String: Any] {
        guard let whisper else { throw NSError(domain: "RedpenVoice", code: 4, userInfo: [NSLocalizedDescriptionKey: "Whisper is not loaded"]) }
        let audio = try AudioProcessor.loadAudioAsFloatArray(fromPath: url.path)
        var t0 = Date()
        let skipWhole = ProcessInfo.processInfo.environment["VOICE_SKIP_WHOLE"] == "1"
        let whole = skipWhole ? "" : try await Self.whisperText(whisper, audio)
        let wholeSecs = Date().timeIntervalSince(t0)
        t0 = Date()
        let s = try await Self.simulateStream(whisper, audio, chunker: chunker, hints: hints, carry: carry)
        return ["file": url.lastPathComponent, "seconds": Double(audio.count) / 16000, "hyp_whole": whole, "whole_secs": wholeSecs,
                "hyp": s.text, "pieces": s.pieces.count, "tail_secs": s.tail, "stream_secs": Date().timeIntervalSince(t0)]
    }

    /// One piece of a meeting track (16 kHz mono, a couple of minutes at most) as timed lines, in seconds from the
    /// piece's start (D-951). Whisper gives its own phrases with times and splits at pauses into its 30-second window
    /// itself (WhisperKit's VAD chunking); Instant gives words with times, grouped into lines here; Apple's engine
    /// gives phrases with their time ranges.
    func meetingSegments(_ audio: [Float], config: Config) async throws -> [MeetingSegment] {
        guard !audio.isEmpty else { return [] }
        let rate = Double(Chunker.rate)
        func peak(_ start: Double, _ end: Double) -> Float {
            let a = max(0, min(audio.count, Int(start * rate))), b = max(a, min(audio.count, Int(end * rate) + 1))
            var p: Float = 0
            for i in a..<b { p = max(p, abs(audio[i])) }
            return p
        }
        if config.engine == "whisper" {
            guard let whisper else { throw NSError(domain: "RedpenVoice", code: 4, userInfo: [NSLocalizedDescriptionKey: "Whisper is not loaded"]) }
            let options = DecodingOptions(language: "en", detectLanguage: false, skipSpecialTokens: true, withoutTimestamps: false,
                                          chunkingStrategy: .vad)
            func run(_ a: [Float], _ o: DecodingOptions, from: Double) async throws -> [MeetingSegment] {
                try await Self.gate.acquire()
                let results: [TranscriptionResult]
                do {
                    do { results = try await whisper.transcribe(audioArray: a, decodeOptions: o) }
                    catch {
                        Log.note("meeting: whisper failed once, trying again")
                        try await Task.sleep(for: .milliseconds(150))
                        results = try await whisper.transcribe(audioArray: a, decodeOptions: o)
                    }
                } catch { await Self.gate.release(); throw error }
                await Self.gate.release()
                return results.flatMap(\.segments).compactMap { s in
                    let start = Double(s.start) + from, end = Double(max(s.end, s.start)) + from
                    let text = Silence.clean(s.text.trimmingCharacters(in: .whitespaces), peak: peak(start, end))
                    return text.isEmpty ? nil : MeetingSegment(start: start, end: end, text: text)
                }
            }
            var segs = try await run(audio, options, from: 0)
            // Whisper now and then judges a whole 30-second window to be silence and skips it (three on the Fathom
            // test meeting). A long stretch with no line that still sounds like talk is asked again without that skip,
            // as a quiet dictation is.
            var retry = options
            retry.noSpeechThreshold = nil; retry.logProbThreshold = nil; retry.firstTokenLogProbThreshold = nil
            var asked = 0, found = 0
            for g in Meeting.gaps(segs, length: Double(audio.count) / rate, minimum: 6) {
                let a = max(0, Int(g.lowerBound * rate)), b = min(audio.count, Int(g.upperBound * rate))
                guard b - a > Int(rate), Meeting.talkSeconds(audio[a..<b]) >= 1.5 else { continue }
                let more = try await run(Array(audio[a..<b]), retry, from: Double(a) / rate)
                asked += 1; found += more.count
                segs += more
            }
            if asked > 0 { Log.note("meeting: asked whisper again on \(asked) quiet stretches, \(found) lines back") }
            return segs.sorted { $0.start < $1.start }
        }
        if config.engine == "live" {
            guard let live else { throw NSError(domain: "RedpenVoice", code: 4, userInfo: [NSLocalizedDescriptionKey: "Instant is not loaded"]) }
            let gate = liveGate
            try await gate.acquire()
            var words: [TimedWord] = []
            do {
                try await live.reset()
                let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
                for i in stride(from: 0, to: audio.count, by: 16_000 * 10) {
                    let n = min(16_000 * 10, audio.count - i)
                    let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(n))!
                    b.frameLength = AVAudioFrameCount(n)
                    audio.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress! + i, count: n) }
                    try await live.appendAudio(b)
                    try await live.processBufferedAudio()
                    words += await live.consumeWordTimings().map { TimedWord($0.word, start: $0.startTime, end: $0.endTime) }
                }
                _ = try await live.finish()
                words += await live.consumeWordTimings().map { TimedWord($0.word, start: $0.startTime, end: $0.endTime) }
                try? await live.reset()
            } catch { try? await live.reset(); await gate.release(); throw error }
            await gate.release()
            return Meeting.group(words).compactMap { s in
                let text = Silence.clean(s.text, peak: peak(s.start, s.end))
                return text.isEmpty ? nil : MeetingSegment(start: s.start, end: s.end, text: text)
            }
        }
        // Apple's engine, from a short file of the piece: long-form, so the dictation module without its short-form hint.
        let m: any SpeechModule = config.engine == "transcription"
            ? SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
            : DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation], reportingOptions: [], attributeOptions: [])
        let scratch: URL
        do { scratch = try MeetingFiles.scratch(in: FileManager.default.temporaryDirectory) }
        catch { Log.note("meeting: private Apple audio folder failed, \(MeetingNotes.code(error))"); throw error }
        defer { try? FileManager.default.removeItem(at: scratch) }
        let tmp = scratch.appendingPathComponent("audio.caf")
        let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        do {
            let out = try AVAudioFile(forWriting: tmp, settings: f.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(audio.count))!
            b.frameLength = AVAudioFrameCount(audio.count)
            audio.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: audio.count) }
            try out.write(from: b)
        }
        do { try MeetingFiles.setMode(0o600, at: tmp) }
        catch { Log.note("meeting: private Apple audio failed, \(MeetingNotes.code(error))"); throw error }
        var segs: [MeetingSegment] = []
        let collect: Task<[MeetingSegment], Error>
        func seg(_ range: CMTimeRange, _ text: String) -> MeetingSegment {
            MeetingSegment(start: range.start.seconds, end: range.end.seconds, text: text.trimmingCharacters(in: .whitespaces))
        }
        if let d = m as? DictationTranscriber { collect = Task { var o: [MeetingSegment] = []; for try await r in d.results { o.append(seg(r.range, String(r.text.characters))) }; return o } }
        else if let t = m as? SpeechTranscriber { collect = Task { var o: [MeetingSegment] = []; for try await r in t.results { o.append(seg(r.range, String(r.text.characters))) }; return o } }
        else { return [] }
        let a = SpeechAnalyzer(modules: [m], options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .whileInUse))
        _ = try await a.analyzeSequence(from: try AVAudioFile(forReading: tmp))
        try await a.finalizeAndFinishThroughEndOfInput()
        segs = try await collect.value
        return segs.filter { !$0.text.isEmpty }
    }

    enum FileTranscriptionError: LocalizedError {
        case instantTimedOut
        var errorDescription: String? { "Instant timed out. Try again when the engine is ready." }
    }

    /// Runs the engine over an audio file and returns the text. For checking the engine without a microphone.
    func transcribeFile(_ url: URL, config: Config) async throws -> String {
        if config.engine == "parakeet", let parakeet {
            return try await Self.parakeetText(parakeet, try AudioProcessor.loadAudioAsFloatArray(fromPath: url.path))
        }
        if config.engine == "live" {
            let s = try await MainActor.run {
                guard live != nil else { throw NSError(domain: "RedpenVoice", code: 4, userInfo: [NSLocalizedDescriptionKey: "Instant is not loaded"]) }
                return liveSession()
            }
            // Fed in 160 ms pieces as a microphone would, through a session, so the check runs the live path.
            let audio = try AudioProcessor.loadAudioAsFloatArray(fromPath: url.path)
            s.start(module: nil, vocabulary: [])
            let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
            for i in stride(from: 0, to: audio.count, by: 2560) {
                let n = min(2560, audio.count - i)
                let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(n))!
                b.frameLength = AVAudioFrameCount(n)
                audio.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress! + i, count: n) }
                s.push(b)
            }
            let text = try await s.finish()
            guard !s.endingLost else { throw FileTranscriptionError.instantTimedOut }
            return text
        }
        if config.engine == "whisper" {
            guard let whisper else { throw NSError(domain: "RedpenVoice", code: 4, userInfo: [NSLocalizedDescriptionKey: "Whisper is not loaded"]) }
            return try await Self.whisperText(whisper, try AudioProcessor.loadAudioAsFloatArray(fromPath: url.path))
        }
        let m = module(config)
        let file = try AVAudioFile(forReading: url)
        let options = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .whileInUse)
        var parts: [String] = []
        let collect: Task<Void, Error>
        if let d = m as? DictationTranscriber { collect = Task { for try await r in d.results { parts.append(String(r.text.characters)) } } }
        else if let t = m as? SpeechTranscriber { collect = Task { for try await r in t.results { parts.append(String(r.text.characters)) } } }
        else { return "" }
        let a = SpeechAnalyzer(modules: [m], options: options)
        try await a.analyzeSequence(from: file)
        try await a.finalizeAndFinishThroughEndOfInput()
        try await collect.value
        return parts.joined(separator: " ")
    }
}
