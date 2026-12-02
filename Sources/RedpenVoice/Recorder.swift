import AVFoundation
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

    // A warm mic normally delivers every few milliseconds. Give a just-started device time to settle.
    private static let bufferGrace = 0.75
    private let makeCapture: (AVAudioFormat, String) throws -> Capture
    private let uptime: () -> TimeInterval
    private let queue = DispatchQueue(label: "redpen.voice.mic")
    private let lock = NSLock()
    private var capture: Capture?
    private var target: AVAudioFormat?
    private var startedAt: TimeInterval?
    private var lastBufferAt: TimeInterval?
    private var observers: [NSObjectProtocol] = []
    /// Called on the main queue before changing the warm mic without a press.
    var canRetryWarmMic: (() -> Bool)?
    /// The format buffers are handed over in (the engine's), once the mic has started.
    var format: AVAudioFormat? { lock.withLock { target } }
    /// AVFoundation can report running even when the device is delivering no buffers.
    var isRunning: Bool { lock.withLock { capture?.session }?.isRunning ?? false }
    var isCapturing: Bool { lock.withLock { live != nil } }
    private var ring: [AVAudioPCMBuffer] = []
    private var ringFrames: AVAudioFrameCount = 0
    private var preRollFrames: AVAudioFrameCount = 0
    private var live: ((AVAudioPCMBuffer) -> Void)?
    private var firstLive: ((Int) -> Void)?
    /// The level while nobody is talking, for the first window's microphone check. Called on the mic queue.
    private var watcher: ((Float) -> Void)?
    func watchLevel(_ f: ((Float) -> Void)?) { lock.lock(); watcher = f; lock.unlock() }
    private var level: ((Float) -> Void)?
    private(set) var inputName = ""
    private(set) var currentUID = ""
    private(set) var pushedFrames: AVAudioFrameCount = 0
    private(set) var peak: Float = 0
    /// Which microphone to read; empty means the system default.
    var deviceUID = ""
    init(makeCapture: @escaping (AVAudioFormat, String) throws -> Capture = Recorder.makeDeviceCapture,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.makeCapture = makeCapture
        self.uptime = uptime
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    /// Starts capture on the chosen mic and keeps it running. Safe to call again; it restarts.
    func start(format: AVAudioFormat, preRoll seconds: Double = 0.6, allowWarmRetry: Bool = true) throws {
        stopEngine()
        let next = try makeCapture(format, deviceUID)
        next.output.setSampleBufferDelegate(self, queue: queue)
        lock.withLock {
            capture = next
            target = format
            preRollFrames = AVAudioFrameCount(seconds * format.sampleRate)
        }
        if canRetryWarmMic != nil {
            observe(next.session, format: format, preRoll: seconds, allowWarmRetry: allowWarmRetry)
        }
        next.session.startRunning()
        // startRunning() can block. Start the grace period once it returns, unless input already arrived.
        lock.withLock { startedAt = uptime() }
        inputName = next.name
        currentUID = next.uid
        Log.note("mic: warm on \(inputName), \(next.channels) ch -> \(Int(format.sampleRate)) Hz \(format.commonFormat == .pcmFormatFloat32 ? "float" : "int16"), running \(next.session.isRunning)")
        if canRetryWarmMic != nil, allowWarmRetry {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.bufferGrace) { [weak self, weak session = next.session] in
                guard let self, let session, self.lock.withLock({ self.capture?.session === session && self.lastBufferAt == nil }) else { return }
                self.retryWarmMic(format: format, preRoll: seconds, reason: "no first buffer")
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

    private func observe(_ session: AVCaptureSession, format: AVAudioFormat, preRoll seconds: Double, allowWarmRetry: Bool) {
        let notifications = NotificationCenter.default
        // Observe before startRunning. AVFoundation can report failure before that call returns.
        for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification] {
            let observer = notifications.addObserver(forName: name, object: session, queue: nil) { [weak self, weak session] note in
                let reason: String
                if let code = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.code {
                    reason = "capture error code \(code)"
                } else {
                    // macOS provides the interruption notification without a public reason key.
                    reason = name == AVCaptureSession.wasInterruptedNotification ? "capture interrupted" : "capture error"
                }
                DispatchQueue.main.async { [weak self, weak session] in
                    guard let self, let session, self.lock.withLock({ self.capture?.session === session }) else { return }
                    self.retryWarmMic(format: format, preRoll: seconds, reason: reason, allowRetry: allowWarmRetry)
                }
            }
            observers.append(observer)
        }
    }

    private func retryWarmMic(format: AVAudioFormat, preRoll seconds: Double, reason: String, allowRetry: Bool = true) {
        // The live callback stays attached through the release tail, even after the app clears its dictation session.
        let retry = allowRetry && !isCapturing && canRetryWarmMic?() == true
        Log.note("mic: \(reason)\(retry ? ", trying once" : "")")
        guard retry else { return }
        do { try start(format: format, preRoll: seconds, allowWarmRetry: false) }
        catch { Log.note("mic: warm retry failed code \((error as NSError).code)") }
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
        let input = lock.withLock { () -> (AVAudioFormat, Int)? in
            guard let capture, capture.output === output, let target else { return nil }
            return (target, capture.channels)
        }
        guard let (format, channels) = input,
              let (buf, channel) = Recorder.pcm(sb, format: format, channels: channels) else { return }
        receive(buf, channel: channel, from: output)
    }

    func receive(_ buf: AVAudioPCMBuffer, channel: Int = 0, from output: AVCaptureOutput) {
        let callbacks = lock.withLock { () -> (((Float) -> Void)?, ((Float) -> Void)?)? in
            guard capture?.output === output, buf.frameLength > 0 else { return nil }
            if lastBufferAt == nil {
                Log.note("mic: first buffer \(buf.frameLength) frames, reading channel \(channel + 1) of \(capture?.channels ?? 1)")
            }
            lastBufferAt = uptime()
            if let live {
                pushedFrames += buf.frameLength
                peak = max(peak, Recorder.peak(buf))
                let first = firstLive; firstLive = nil
                // Serialize with begin's pre-roll replay. The first live buffer must never pass the first tap's audio.
                first?(Int(buf.frameLength)); live(buf)
            } else {
                ring.append(buf); ringFrames += buf.frameLength
                while ringFrames > preRollFrames, let first = ring.first { ring.removeFirst(); ringFrames -= first.frameLength }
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
    func begin(onBuffer: @escaping (AVAudioPCMBuffer) -> Void, onLevel: @escaping (Float) -> Void,
               onFirstLiveBuffer: ((Int) -> Void)? = nil) -> AVAudioFrameCount {
        lock.lock()
        let pre = ring; ring.removeAll(); ringFrames = 0
        live = onBuffer
        firstLive = onFirstLiveBuffer
        let preFrames = pre.reduce(0) { $0 + $1.frameLength }
        pushedFrames = preFrames; peak = pre.reduce(0) { max($0, Recorder.peak($1)) }
        level = onLevel
        for b in pre { onBuffer(b) }
        lock.unlock()
        return preFrames
    }

    /// The key came up: stop handing audio over. Capture keeps running for next time.
    @discardableResult
    func end() -> (frames: AVAudioFrameCount, peak: Float) {
        lock.withLock {
            live = nil; firstLive = nil; level = nil
            return (pushedFrames, peak)
        }
    }

    func stopEngine() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        let old = lock.withLock {
            let old = capture
            capture = nil
            startedAt = nil; lastBufferAt = nil
            ring.removeAll(); ringFrames = 0; live = nil; firstLive = nil; level = nil
            return old
        }
        old?.session.stopRunning()
    }

    /// Copies the louder of the first two captured channels into a PCM buffer of the engine's format.
    private static func pcm(_ sb: CMSampleBuffer, format: AVAudioFormat, channels: Int) -> (AVAudioPCMBuffer, Int)? {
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
