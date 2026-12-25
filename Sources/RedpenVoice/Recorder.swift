import AVFoundation
import AppKit
import CoreMedia

/// The microphone, kept warm. Capture runs through AVCaptureSession, which takes a named device (the audio engine
/// ignored the choice and kept reading the system default) and hands back audio already in the engine's format.
/// The last moment of audio sits in a ring, so the syllable said as the key went down is kept. The cost is the
/// orange mic dot staying lit while the app runs.
final class Recorder: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    struct Capture {
        let session: AVCaptureSession
        let output: AVCaptureAudioDataOutput
        let name: String
        let uid: String
        let channels: Int
    }

    struct Recording {
        let frames: AVAudioFrameCount
        let liveFrames: AVAudioFrameCount
        let peak: Float
        let inputName: String
    }

    // Leave room for a delayed 1.2 s callback without interrupting a working device.
    static let bufferGrace = 1.3
    // A failed start can take several seconds. Measure the cooldown from completion.
    private static let automaticRetryCooldown: TimeInterval = 10
    private let makeCapture: (AVAudioFormat, String) throws -> Capture
    private let uptime: () -> TimeInterval
    private let workspaceNotifications: () -> NotificationCenter
    private let queue = DispatchQueue(label: "redpen.voice.mic")
    // Session creation, observer changes and hardware start/stop run in order on this queue.
    private let lifecycle = DispatchQueue(label: "redpen.voice.mic.lifecycle", qos: .userInitiated)
    private let lock = NSLock()
    private var capture: Capture?
    private var target: AVAudioFormat?
    private var warmFormat: AVAudioFormat?
    private var warmPreRoll = 0.6
    private var warmWorkInFlight = false
    private var deferredWarmFormat: AVAudioFormat?
    private var startedAt: TimeInterval?
    private var lastBufferAt: TimeInterval?
    private var lastCaptureAt: TimeInterval?
    private var captureCutoff: TimeInterval?
    private var interruptedAt: TimeInterval?
    private struct WarmSignal {
        let id = UUID()
        let at: TimeInterval
        let reason: String
        let force: Bool
    }
    private var warmSignal: WarmSignal?
    private var retryWithoutAudio = false
    private var nextAutomaticRetryAt: TimeInterval = 0
    private var observers: [NSObjectProtocol] = []
    private var deviceObservers: [NSObjectProtocol] = []
    private var wakeObserver: (NotificationCenter, NSObjectProtocol)?
    /// Called on the main queue before changing the warm mic without a press.
    var canRetryWarmMic: (() -> Bool)?
    /// The format buffers are handed over in (the engine's), once the mic has started.
    var format: AVAudioFormat? { lock.withLock { target } }
    /// AVFoundation can report running even when the device is delivering no buffers.
    var isRunning: Bool { lock.withLock { warmWorkInFlight ? nil : capture?.session }?.isRunning ?? false }
    var isCapturing: Bool { lock.withLock { live != nil } }
    private var ring: [(buffer: AVAudioPCMBuffer, capturedAt: TimeInterval)] = []
    private var ringFrames: AVAudioFrameCount = 0
    private var preRollFrames: AVAudioFrameCount = 0
    private var live: ((AVAudioPCMBuffer) -> Void)?
    private var firstLive: ((Int) -> Void)?
    /// The level while nobody is talking, for the first window's microphone check. Called on the mic queue.
    private var watcher: ((Float) -> Void)?
    func watchLevel(_ f: ((Float) -> Void)?) { lock.lock(); watcher = f; lock.unlock() }
    private var level: ((Float) -> Void)?
    private var captureName = ""
    private var captureUID = ""
    var inputName: String { lock.withLock { captureName } }
    var currentUID: String { lock.withLock { captureUID } }
    private(set) var pushedFrames: AVAudioFrameCount = 0
    private var liveFrames: AVAudioFrameCount = 0
    private var recordingStartedAt: TimeInterval = 0
    private var didRecoverPress = false
    private var recordingID = 0
    private(set) var peak: Float = 0
    /// Which microphone to read; empty means the system default.
    private var selectedUID = ""
    var deviceUID: String {
        get { lock.withLock { selectedUID } }
        set { lock.withLock { selectedUID = newValue } }
    }
    init(makeCapture: @escaping (AVAudioFormat, String) throws -> Capture = Recorder.makeDeviceCapture,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         workspaceNotifications: @escaping () -> NotificationCenter = { NSWorkspace.shared.notificationCenter }) {
        self.makeCapture = makeCapture
        self.uptime = uptime
        self.workspaceNotifications = workspaceNotifications
    }

    deinit {
        for observer in observers + deviceObservers { NotificationCenter.default.removeObserver(observer) }
        if let (center, token) = wakeObserver { center.removeObserver(token) }
    }

    /// Starts capture on the chosen mic and keeps it running. Safe to call again; it restarts.
    func start(format: AVAudioFormat, preRoll seconds: Double = 0.6) throws {
        let observeRecovery = canRetryWarmMic != nil
        try lifecycle.sync {
            let old = lock.withLock {
                warmFormat = format; warmPreRoll = seconds
                deferredWarmFormat = nil
                return detachLocked(keepingRecording: false)
            }
            stop(old)
            try open(format: format, preRoll: seconds, retryWithoutAudio: true, observeRecovery: observeRecovery)
        }
    }

    /// A default-input move while idle. Hardware work may finish after the next press begins.
    func restartWarm(format: AVAudioFormat) {
        guard canRetryWarmMic?() == true else { return }
        lock.withLock {
            guard live == nil else { return }
            if warmWorkInFlight {
                deferredWarmFormat = format
                return
            }
            warmFormat = format
            enqueueWarmWorkLocked(format: format, preRoll: warmPreRoll, retryWithoutAudio: true)
        }
    }

    /// Setup and test recording can use a mic that was stopped or has gone quiet on the warm path.
    @discardableResult
    func ensureWarm(format: AVAudioFormat) throws -> Bool {
        // Setup and test buttons need a settled stream. Reuse an idle reopen that's already in progress.
        if lock.withLock({ warmWorkInFlight }) { lifecycle.sync {} }
        if !isCapturing, !isRunning || silentMilliseconds() != nil { try start(format: format) }
        return isRunning
    }

    /// A cold press already owns the live callback when the device starts producing.
    func startForPress(format: AVAudioFormat) throws {
        // A press attaches to an in-flight warm replacement. Its normal watchdog still checks for live frames.
        let (opening, session) = lock.withLock { (warmWorkInFlight, capture?.session) }
        if opening || session?.isRunning == true { return }
        let observeRecovery = canRetryWarmMic != nil
        try lifecycle.sync {
            let old = lock.withLock {
                warmFormat = format
                return detachLocked(keepingRecording: true)
            }
            stop(old)
            try open(format: format, preRoll: warmPreRoll, retryWithoutAudio: true, observeRecovery: observeRecovery)
        }
    }

    /// The no-live-audio check and retiring the old output must be atomic with admitting its buffers.
    func recoverPressIfEmpty(format: AVAudioFormat, stillPressed: (() -> Bool)? = nil) throws {
        let observeRecovery = canRetryWarmMic != nil
        let retired = lock.withLock { () -> (Capture?, Int)? in
            guard live != nil, liveFrames == 0, !didRecoverPress else { return nil }
            if warmWorkInFlight {
                guard let stillPressed else { return nil }
                let id = recordingID
                lifecycle.async { [weak self] in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.lock.withLock({ self.recordingID == id }), stillPressed() else { return }
                        do { try self.recoverPressIfEmpty(format: format, stillPressed: stillPressed) }
                        catch { Log.note("mic: press reopen failed code \((error as NSError).code)") }
                    }
                }
                return nil
            }
            didRecoverPress = true
            let now = uptime()
            let idle = Log.ms(now - (lastBufferAt ?? startedAt ?? now))
            return (detachLocked(keepingRecording: true), idle)
        }
        guard let (old, idle) = retired else { return }
        Log.note("mic: no live frames after \(Log.ms(Self.bufferGrace))ms, stream gap \(idle)ms, reopening")
        try lifecycle.sync {
            stop(old)
            try open(format: format, preRoll: warmPreRoll, retryWithoutAudio: false, observeRecovery: observeRecovery)
        }
    }

    func recoverAfterEmptyRelease() {
        let source = lock.withLock { () -> (AVCaptureSession, AVAudioFormat, Bool)? in
            guard let capture, let target else { return nil }
            return (capture.session, target, !didRecoverPress)
        }
        guard let (session, format, allowRetry) = source else { return }
        retryWarmMic(session, format: format, reason: "no live frames during dictation", allowRetry: allowRetry)
    }

    private func open(format: AVAudioFormat, preRoll seconds: Double, retryWithoutAudio: Bool, observeRecovery: Bool) throws {
        if observeRecovery { observeDeviceChanges() }
        let next = try makeCapture(format, deviceUID)
        next.output.setSampleBufferDelegate(self, queue: queue)
        lock.withLock {
            capture = next
            target = format
            self.retryWithoutAudio = retryWithoutAudio
            preRollFrames = AVAudioFrameCount(seconds * format.sampleRate)
            captureName = next.name
            captureUID = next.uid
        }
        if observeRecovery { observe(next.session, format: format) }
        next.session.startRunning()
        // startRunning() can block. Start the grace period once it returns, unless input already arrived.
        lock.withLock { startedAt = uptime() }
        Log.note("mic: warm on \(next.name), \(next.channels) ch -> \(Int(format.sampleRate)) Hz \(format.commonFormat == .pcmFormatFloat32 ? "float" : "int16"), running \(next.session.isRunning)")
        if observeRecovery, retryWithoutAudio {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.bufferGrace) { [weak self, weak session = next.session] in
                guard let self, let session else { return }
                self.retryWarmMic(session, format: format, reason: "no first buffer", onlyBeforeFirstBuffer: true)
            }
        }
    }

    /// Elapsed time without usable audio from this session. Even an all-zero PCM buffer counts.
    func silentMilliseconds() -> Int? {
        lock.withLock {
            guard let last = lastBufferAt ?? startedAt else { return nil }
            let seconds = uptime() - last
            return seconds >= Self.bufferGrace ? Log.ms(seconds) : nil
        }
    }

    private func observe(_ session: AVCaptureSession, format: AVAudioFormat) {
        let notifications = NotificationCenter.default
        // Observe before startRunning. AVFoundation can report failure before that call returns.
        for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification,
                     AVCaptureSession.interruptionEndedNotification] {
            let observer = notifications.addObserver(forName: name, object: session, queue: nil) { [weak self, weak session] note in
                let code = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.code
                let at = self?.uptime() ?? 0
                if name == AVCaptureSession.wasInterruptedNotification {
                    guard let self, let session else { return }
                    self.lock.withLock {
                        guard self.capture?.session === session else { return }
                        self.interruptedAt = at
                        self.warmSignal = nil
                        self.invalidatePreRollLocked(at: at)
                    }
                    return
                }
                // Process notifications raised inside startRunning after that start has settled.
                self?.lifecycle.async { [weak self, weak session] in
                    DispatchQueue.main.async { [weak self, weak session] in
                        guard let self, let session else { return }
                        switch name {
                        case AVCaptureSession.interruptionEndedNotification:
                            self.checkWarmAfterChange(at: at, reason: "interruption ended", session: session)
                        default:
                            let reason = code.map { "capture error code \($0)" } ?? "capture error"
                            self.retryWarmMic(session, format: format, reason: reason)
                        }
                    }
                }
            }
            observers.append(observer)
        }
    }

    private func observeDeviceChanges() {
        guard wakeObserver == nil else { return }
        let workspace = workspaceNotifications()
        let token = workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            let at = self.uptime()
            self.lock.withLock { self.invalidatePreRollLocked(at: at) }
            DispatchQueue.main.async { [weak self] in self?.checkWarmAfterChange(at: at, reason: "Mac woke") }
        }
        wakeObserver = (workspace, token)
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                guard let self, let device = note.object as? AVCaptureDevice else { return }
                let uid = device.uniqueID
                let at = self.uptime()
                DispatchQueue.main.async { [weak self] in
                    self?.inputConnectionChanged(uid: uid, connected: name == AVCaptureDevice.wasConnectedNotification, at: at)
                }
            }
            deviceObservers.append(token)
        }
    }

    func inputConnectionChanged(uid: String, connected: Bool, at: TimeInterval) {
        let forceMove = lock.withLock { () -> Bool? in
            guard !uid.isEmpty else { return nil }
            if connected && uid == selectedUID { return captureUID != uid }
            return uid == captureUID ? false : nil
        }
        guard let forceMove else { return }
        checkWarmAfterChange(at: at, reason: connected ? "input reconnected" : "input disconnected", force: forceMove)
    }

    private func checkWarmAfterChange(at: TimeInterval, reason: String, session: AVCaptureSession? = nil, force: Bool = false) {
        let signal = WarmSignal(at: at, reason: reason, force: force)
        let delay = lock.withLock { () -> TimeInterval? in
            guard warmFormat != nil, session == nil || capture?.session === session,
                  interruptedAt.map({ $0 <= at }) ?? true else { return nil }
            interruptedAt = nil
            if !force { invalidatePreRollLocked(at: at) }
            warmSignal = signal
            return max(Self.bufferGrace, nextAutomaticRetryAt - uptime())
        }
        guard let delay else { return }
        scheduleWarmSignal(signal.id, after: delay)
    }

    private func scheduleWarmSignal(_ id: UUID, after seconds: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.followWarmSignal(id) }
    }

    private func invalidatePreRollLocked(at: TimeInterval) {
        captureCutoff = max(captureCutoff ?? at, at)
        // Keep packets captured after the change, even if it reached the main queue late.
        ring.removeAll { $0.capturedAt < at || !$0.capturedAt.isFinite }
        ringFrames = ring.reduce(0) { $0 + $1.buffer.frameLength }
    }

    private func followWarmSignal(_ id: UUID) {
        guard canRetryWarmMic?() == true else { return }
        let remaining = lock.withLock { () -> TimeInterval? in
            guard let signal = warmSignal, signal.id == id, let warmFormat, live == nil,
                  !warmWorkInFlight, interruptedAt == nil else { return nil }
            let now = uptime()
            let delay = max(signal.at + Self.bufferGrace, nextAutomaticRetryAt) - now
            if delay > 0 { return delay }
            warmSignal = nil
            if !signal.force, let lastCaptureAt, lastCaptureAt >= signal.at, now - lastCaptureAt < Self.bufferGrace,
               let lastBufferAt, now - lastBufferAt < Self.bufferGrace { return nil }
            enqueueWarmWorkLocked(format: warmFormat, preRoll: warmPreRoll, reason: signal.reason, cooldown: true)
            return nil
        }
        if let remaining { scheduleWarmSignal(id, after: remaining) }
    }

    private func retryWarmMic(_ session: AVCaptureSession, format: AVAudioFormat,
                              reason: String, onlyBeforeFirstBuffer: Bool = false, allowRetry: Bool = true) {
        guard canRetryWarmMic?() == true else { return }
        lock.withLock {
            // The sink stays live through the release tail, even after the app clears its dictation session.
            guard live == nil, !warmWorkInFlight, interruptedAt == nil, capture?.session === session,
                  !onlyBeforeFirstBuffer || lastBufferAt == nil else { return }
            // Audio can rearm a replacement, but neither a single buffer nor a slow open clears the cooldown.
            let retry = allowRetry && (retryWithoutAudio || lastBufferAt != nil) && uptime() >= nextAutomaticRetryAt
            enqueueWarmWorkLocked(format: retry ? format : nil, preRoll: warmPreRoll, reason: reason, cooldown: retry)
        }
    }

    /// Retire the old callback before yielding to the hardware queue. A press may attach while it works.
    private func enqueueWarmWorkLocked(format: AVAudioFormat?, preRoll: Double, reason: String? = nil,
                                       retryWithoutAudio: Bool = false, cooldown: Bool = false) {
        let old = detachLocked(keepingRecording: false)
        warmWorkInFlight = true
        lifecycle.async { [self] in
            if let reason { Log.note("mic: \(reason)\(cooldown ? ", trying once" : "")") }
            stop(old)
            if let format {
                do { try open(format: format, preRoll: preRoll, retryWithoutAudio: retryWithoutAudio, observeRecovery: true) }
                catch { Log.note("mic: warm start failed code \((error as NSError).code)") }
            }
            let followUp = lock.withLock {
                warmWorkInFlight = false
                if cooldown { nextAutomaticRetryAt = uptime() + Self.automaticRetryCooldown }
                let next = deferredWarmFormat
                deferredWarmFormat = nil
                return (next, warmSignal?.id)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let format = followUp.0, self.lock.withLock({ self.warmFormat != nil && self.selectedUID.isEmpty }),
                   let now = Mics.defaultInput()?.uid, now != self.currentUID {
                    self.restartWarm(format: format)
                }
                if let signal = followUp.1 { self.followWarmSignal(signal) }
            }
        }
    }

    static func makeDeviceCapture(format: AVAudioFormat, deviceUID: String) throws -> Capture {
        // An empty choice follows the Mac's own input setting, read fresh from CoreAudio every time.
        let want = deviceUID.isEmpty ? (Mics.defaultInput()?.uid ?? "") : deviceUID
        let device = (want.isEmpty ? nil : AVCaptureDevice(uniqueID: want)) ?? AVCaptureDevice.default(for: .audio)
        guard let device else { throw NSError(domain: "RedpenVoice", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone"]) }
        let s = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        guard s.canAddInput(input) else { throw NSError(domain: "RedpenVoice", code: 3, userInfo: [NSLocalizedDescriptionKey: "Cannot read \(device.localizedName)"]) }
        s.addInput(input)
        let out = AVCaptureAudioDataOutput()
        let isFloat = format.commonFormat == .pcmFormatFloat32
        // Every channel the device has, kept separate. Only the first two are read (the louder one): on a Focusrite
        // interface channels 3 and 4 are a loopback of the Mac's own sound, which put the video into the transcript.
        var deviceChannels = 1
        if let asbd = device.activeFormat.formatDescription.audioStreamBasicDescription { deviceChannels = max(1, Int(asbd.mChannelsPerFrame)) }
        out.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: format.sampleRate, AVNumberOfChannelsKey: deviceChannels,
                             AVLinearPCMBitDepthKey: isFloat ? 32 : 16, AVLinearPCMIsFloatKey: isFloat, AVLinearPCMIsBigEndianKey: false,
                             AVLinearPCMIsNonInterleaved: true]
        guard s.canAddOutput(out) else { throw NSError(domain: "RedpenVoice", code: 4, userInfo: [NSLocalizedDescriptionKey: "Cannot capture audio"]) }
        s.addOutput(out)
        return Capture(session: s, output: out, name: device.localizedName, uid: device.uniqueID, channels: deviceChannels)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        let input = lock.withLock { () -> (AVAudioFormat, Capture)? in
            guard let capture, capture.output === output, let target else { return nil }
            return (target, capture)
        }
        guard let (format, capture) = input,
              let (buf, channel) = Recorder.pcm(sb, format: format, channels: capture.channels) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        // AVCaptureOutput timestamps use the session clock. Key events use host uptime.
        let hostTime = capture.session.synchronizationClock.map {
            CMSyncConvertTime(pts, from: $0, to: CMClockGetHostTimeClock())
        } ?? pts
        receive(buf, channel: channel, from: output, capturedAt: hostTime.seconds)
    }

    func receive(_ buf: AVAudioPCMBuffer, channel: Int = 0, from output: AVCaptureOutput, capturedAt: TimeInterval) {
        let callbacks = lock.withLock { () -> (((Float) -> Void)?, ((Float) -> Void)?)? in
            guard capture?.output === output, buf.frameLength > 0 else { return nil }
            if let captureCutoff, live == nil || recordingStartedAt >= captureCutoff,
               !capturedAt.isFinite || capturedAt < captureCutoff { return nil }
            if lastBufferAt == nil {
                Log.note("mic: first buffer \(buf.frameLength) frames, reading channel \(channel + 1) of \(capture?.channels ?? 1)")
            }
            lastBufferAt = uptime()
            if capturedAt.isFinite { lastCaptureAt = max(lastCaptureAt ?? capturedAt, capturedAt) }
            if let live {
                pushedFrames += buf.frameLength
                peak = max(peak, Recorder.peak(buf))
                if capturedAt.isFinite {
                    let preceding = ((recordingStartedAt - capturedAt) * buf.format.sampleRate).rounded(.up)
                    let newFrames = buf.frameLength - AVAudioFrameCount(min(Double(buf.frameLength), max(0, preceding)))
                    liveFrames += newFrames
                    if newFrames > 0 {
                        let first = firstLive; firstLive = nil
                        first?(Int(newFrames))
                    }
                }
                // Keep queued opening audio in delivery order even when its samples predate the press.
                live(buf)
            } else {
                ring.append((buf, capturedAt)); ringFrames += buf.frameLength
                while ringFrames > preRollFrames, let first = ring.first {
                    ring.removeFirst(); ringFrames -= first.buffer.frameLength
                }
            }
            return (level, watcher)
        }
        if let (onLevel, watching) = callbacks, onLevel != nil || watching != nil {
            let loudness = Recorder.loudness(buf)
            onLevel?(loudness)
            watching?(loudness)
        }
    }

    /// The key went down: hand over the pre-roll, then everything live. Returns the pre-roll's length in frames.
    @discardableResult
    func begin(at timestamp: TimeInterval? = nil, onBuffer: @escaping (AVAudioPCMBuffer) -> Void, onLevel: @escaping (Float) -> Void,
               onFirstLiveBuffer: ((Int) -> Void)? = nil) -> AVAudioFrameCount {
        let (opening, session) = lock.withLock { (warmWorkInFlight, capture?.session) }
        let stopped = !opening && session?.isRunning != true
        lock.lock()
        if stopped && !warmWorkInFlight && capture?.session === session { ring.removeAll(); ringFrames = 0 }
        let preFrames = ringFrames
        let pre = ring; ring.removeAll(); ringFrames = 0
        live = onBuffer
        firstLive = onFirstLiveBuffer
        recordingStartedAt = timestamp ?? uptime()
        recordingID += 1
        didRecoverPress = false
        pushedFrames = preFrames; liveFrames = 0; peak = pre.reduce(0) { max($0, Recorder.peak($1.buffer)) }
        level = onLevel
        for entry in pre { onBuffer(entry.buffer) }
        lock.unlock()
        return preFrames
    }

    /// The key came up: stop handing audio over. Capture keeps running for next time.
    @discardableResult
    func end() -> Recording {
        let (recording, signal) = lock.withLock {
            live = nil; firstLive = nil; level = nil
            recordingID += 1
            return (Recording(frames: pushedFrames, liveFrames: liveFrames, peak: peak, inputName: captureName), warmSignal?.id)
        }
        if let signal { DispatchQueue.main.async { [weak self] in self?.followWarmSignal(signal) } }
        return recording
    }

    func stopEngine() {
        lifecycle.sync {
            let old = lock.withLock {
                warmFormat = nil
                deferredWarmFormat = nil
                return detachLocked(keepingRecording: false)
            }
            stop(old)
        }
    }

    private func detachLocked(keepingRecording: Bool) -> Capture? {
        let old = capture
        capture = nil
        startedAt = nil; lastBufferAt = nil
        lastCaptureAt = nil; captureCutoff = nil; warmSignal = nil
        interruptedAt = nil
        ring.removeAll(); ringFrames = 0
        if !keepingRecording { live = nil; firstLive = nil; level = nil }
        return old
    }

    private func stop(_ old: Capture?) {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        if let old {
            old.output.setSampleBufferDelegate(nil, queue: nil)
            old.session.stopRunning()
        }
    }

    /// Copies the louder of the first two captured channels into a PCM buffer of the engine's format.
    static func pcm(_ sb: CMSampleBuffer, format: AVAudioFormat, channels: Int) -> (AVAudioPCMBuffer, Int)? {
        let frames = CMSampleBufferGetNumSamples(sb)
        guard frames > 0, let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
        let n = max(1, channels)
        let size = MemoryLayout<AudioBufferList>.size + (n - 1) * MemoryLayout<AudioBuffer>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let ablPtr = raw.assumingMemoryBound(to: AudioBufferList.self)
        var block: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: nil, bufferListOut: ablPtr, bufferListSize: size,
                                                                              blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: &block)
        guard status == noErr else { return nil }
        let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
        let bytesPerFrame = format.commonFormat == .pcmFormatInt16 ? 2 : 4
        // Energy of the first two channels; the louder wins.
        func energy(_ b: AudioBuffer) -> Float {
            guard let d = b.mData else { return 0 }
            let count = Int(b.mDataByteSize) / bytesPerFrame
            if bytesPerFrame == 2 { let p = d.assumingMemoryBound(to: Int16.self); var e: Float = 0; for i in 0..<count { let v = Float(p[i]); e += v * v }; return e }
            let p = d.assumingMemoryBound(to: Float.self); var e: Float = 0; for i in 0..<count { e += p[i] * p[i] }; return e
        }
        var pick = 0
        if abl.count > 1, energy(abl[1]) > energy(abl[0]) { pick = 1 }
        guard pick < abl.count, let src = abl[pick].mData else { return nil }
        let bytes = Int(abl[pick].mDataByteSize)
        if format.commonFormat == .pcmFormatInt16, let dst = out.int16ChannelData?[0] { memcpy(dst, src, min(bytes, frames * 2)) }
        else if format.commonFormat == .pcmFormatFloat32, let dst = out.floatChannelData?[0] { memcpy(dst, src, min(bytes, frames * 4)) }
        else { return nil }
        out.frameLength = AVAudioFrameCount(frames)
        return (out, pick)
    }

    private static func samples(_ buf: AVAudioPCMBuffer) -> [Float] {
        let n = Int(buf.frameLength)
        if let d = buf.floatChannelData?[0] { return (0..<n).map { d[$0] } }
        if let d = buf.int16ChannelData?[0] { return (0..<n).map { Float(d[$0]) / 32768 } }
        return []
    }

    static func peak(_ buf: AVAudioPCMBuffer) -> Float { samples(buf).reduce(0) { max($0, abs($1)) } }

    /// Loudness 0 to 1 for the level bar.
    private static func loudness(_ buf: AVAudioPCMBuffer) -> Float {
        let s = samples(buf)
        guard !s.isEmpty else { return 0 }
        let rms = sqrt(s.reduce(0) { $0 + $1 * $1 } / Float(s.count))
        let db = 20 * log10(max(rms, 1e-6))
        return min(1, max(0, (db + 50) / 50))
    }
}
