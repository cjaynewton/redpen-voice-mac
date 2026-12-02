import AVFoundation
import Darwin

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(description: message) }
}

final class FakeSession: AVCaptureSession, @unchecked Sendable {
    private var active = false
    var didStart: (() -> Void)?
    override var isRunning: Bool { active }
    override func startRunning() { active = true; didStart?() }
    override func stopRunning() { active = false }
}

final class TestAudio {
    private let lock = NSLock()
    private var marks: [Float] = []
    private var frames = 0
    private var appended: TimeInterval?
    var count: Int { lock.withLock { frames } }
    var markers: [Float] { lock.withLock { marks } }
    var firstAppend: TimeInterval? { lock.withLock { appended } }
    func append(_ buffer: AVAudioPCMBuffer, frames: Int) {
        lock.withLock {
            self.frames += frames
            if appended == nil { appended = ProcessInfo.processInfo.systemUptime }
            if let channel = buffer.floatChannelData?[0] { marks.append(channel[0]) }
        }
    }
}

final class PendingStart {
    let id = 1
    let format: AVAudioFormat
    let audio = TestAudio()
    var preRoll = 0
    var confirmed = true
    var releasedUptime: TimeInterval?
    init(format: AVAudioFormat) { self.format = format }
}

enum StartTrace {
    enum Event { case firstMicBuffer, captureAttached, stopHandler }
    private static let lock = NSLock()
    private static var milestones: [Event] = []
    static func note(_ event: Event, gesture: Int, capture: Int = 0, count: Int = 0) {
        lock.withLock { milestones.append(event) }
    }
    static var events: [Event] { lock.withLock { milestones } }
    static func reset() { lock.withLock { milestones.removeAll() } }
}

struct TestKeys { let gestureID = 1, captureID = 1 }
struct TestDeliveries { func confirm() {} }
struct TestBrowserPause { func stop() {} }
struct TestEngine { var audioFormat: AVAudioFormat? = format }

final class TestHUD {
    private(set) var flashes: [String] = []
    private(set) var displayed = false
    private(set) var displayFlushed = false
    func show(_ message: String, level: Bool) { displayed = true; displayFlushed = false }
    func flushInitialDisplay() { displayFlushed = true }
    func level(_ value: Float) {}
    func flash(_ message: String, ok: Bool = false, for duration: Double = 1.2) { flashes.append(message) }
    func hide() {}
}

let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
let noAudio = "Mic didn't hear you. Try again."
let quietAudio = "No sound from Fake"

final class Fixture {
    private(set) var captures: [Recorder.Capture] = []
    var now = 10.0
    var finishStart: ((Int) -> Void)?
    lazy var app = AppPath { [unowned self] in
        Recorder(makeCapture: { [unowned self] _, uid in
            let session = FakeSession()
            let index = captures.count
            session.didStart = { [weak self] in self?.finishStart?(index) }
            let capture = Recorder.Capture(session: session, output: AVCaptureAudioDataOutput(),
                                           name: "Fake", uid: uid, channels: 1)
            captures.append(capture)
            return capture
        }, uptime: { [unowned self] in now })
    }
    var recorder: Recorder { app.recorder }
    var count: Int { captures.count }

    func start() throws { try recorder.start(format: format) }
    func sample(_ level: Float = 0, from index: Int? = nil) {
        guard !captures.isEmpty else { return }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 179)!
        buffer.frameLength = 179
        for sample in 0..<179 { buffer.floatChannelData![0][sample] = level }
        recorder.receive(buffer, from: captures[index ?? (count - 1)].output)
    }
    func error(from index: Int, name: Notification.Name = AVCaptureSession.runtimeErrorNotification) {
        let error = NSError(domain: AVFoundationErrorDomain, code: -11800,
                            userInfo: [NSLocalizedDescriptionKey: "private failure details"])
        NotificationCenter.default.post(name: name, object: captures[index].session,
                                        userInfo: name == AVCaptureSession.runtimeErrorNotification
                                            ? [AVCaptureSessionErrorKey: error] : nil)
    }
}

func turns(_ seconds: Double = 0.05) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

func press() throws {
    let f = Fixture()
    try f.start()
    f.sample(0.125)
    f.now += 1.4
    let talk = f.app.down(format: format)
    try check(f.count == 1 && talk.preRoll == 179, "press discarded the stalled session's pre-roll")
    turns(Recorder.bufferGrace + 0.08)
    try check(f.count == 2, "running-without-live-buffers did not reopen after the wait")
    try check(!f.captures[0].session.isRunning, "old session remained running")
    f.sample(0.25, from: 0)
    f.sample(0.5)
    try check(talk.audio.markers == [0.125, 0.5], "first replacement or old callback was handled out of order")
    print("one post-press reopen; pre-roll and replacement kept; stale callback dropped")
}

func delayedPress() throws {
    // Match the review's boundary and marker order, then cover delays from the press itself.
    for pressGap in [0.749, 0.751] {
        let f = Fixture()
        try f.start()
        f.sample(0.125)
        f.now += pressGap
        let talk = f.app.down(format: format)
        f.now += 0.012
        f.sample(0.25, from: 0)
        f.sample(0.5)
        try check(f.count == 1 && talk.audio.markers == [0.125, 0.25, 0.5], "press near the old 750 ms boundary lost an opening marker")
    }
    for delay in [0.5, 0.82, 1.2] {
        let f = Fixture()
        try f.start()
        f.sample(0.125)
        f.now += 0.765
        let talk = f.app.down(format: format)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { f.sample(0.25, from: 0) }
        turns(1.45)
        try check(f.count == 1 && talk.preRoll == 179 && talk.audio.markers == [0.125, 0.25],
                  "healthy callback delayed by \(Log.ms(delay)) ms lost frames or reopened")
        print("\(Log.ms(delay)) ms delayed live callback; original pre-roll and opening kept")
    }
}

func firstReplacementAudio(cold: Bool) throws {
    let f = Fixture()
    if !cold { try f.start(); f.sample(0.125) }
    StartTrace.reset()
    f.finishStart = { index in
        for buffer in 0..<80 {
            f.sample(buffer == 0 ? 0.25 : 0.5, from: index)
            Thread.sleep(forTimeInterval: 179.0 / 16_000)
            f.now += 179.0 / 16_000
        }
    }
    let talk = f.app.down(format: format)
    if !cold { turns(Recorder.bufferGrace + 0.08) }
    try check(f.count == (cold ? 1 : 2), "expected one opened session for the starting/handoff path")
    try check(talk.audio.count == 14_320 + (cold ? 0 : 179), "opening frames emitted during startRunning were lost")
    try check(talk.audio.markers.count == 80 + (cold ? 0 : 1) &&
              talk.audio.markers[cold ? 0 : 1] == 0.25, "opening marker went missing")
    try check(StartTrace.events == [.captureAttached, .firstMicBuffer], "first-live trace did not fire during startRunning")
    if cold { try check(f.app.hud.displayFlushed, "cold start preceded the bar flush") }
    print("all 14,320 \(cold ? "cold-start" : "replacement") frames and first-live trace delivered inside startRunning")
}

func silentZero() throws {
    let f = Fixture()
    try f.start()
    f.now += 0.8
    f.sample()
    let talk = f.app.down(format: format)
    f.sample()
    let audio = f.app.finish(owner: 1, seconds: 2)
    f.app.showEmptyDictation(seconds: 2, audio: audio)
    try check(f.count == 1 && f.recorder.isRunning, "zero samples triggered a restart")
    try check(talk.audio.count == 358 && audio?.liveFrames == 179 && audio?.peak == 0, "healthy quiet stream lost frames")
    try check(f.app.hud.flashes == [quietAudio], "healthy quiet stream lost its No sound message")
    print("358 zero-valued frames; one session and No sound from Fake")
}

func grace() throws {
    let f = Fixture()
    try f.start()
    f.now += 0.749
    let talk = f.app.down(format: format)
    turns(0.8)
    f.sample(0.25)
    turns(0.62)
    try check(f.count == 1 && talk.audio.markers == [0.25], "just-started session reopened within grace")
    print("press during startup kept the delayed first buffer")
}

func overlap() throws {
    for dead in [false, true] {
        let f = Fixture()
        try f.start()
        if !dead { f.sample() }
        _ = f.app.down(format: format)
        turns(0.15)
        let second = f.app.down(format: format)
        try check(f.count == 1, "overlap opened before the second press wait")
        let older = f.app.finish(owner: 1, seconds: 2)
        try check(older == nil && f.recorder.isRunning, "older release detached the second press")
        if !dead { f.sample(0.25) }
        turns(1.18)
        try check(f.count == 1, "older watchdog reopened the second press")
        turns(0.25)
        try check(f.count == (dead ? 2 : 1), "second press reopened the wrong session")
        let before = second.audio.count
        f.sample(0.5)
        try check(second.audio.count - before == 179, "second press stopped getting frames after first release")
    }
    print("overlap: old tail and timer ignored; healthy reused, dead reopened by the second press")
}

func runtime() throws {
    let f = Fixture()
    f.finishStart = { index in
        guard index == 0 else { return }
        f.error(from: 0)
        f.error(from: 0)
    }
    try f.start()
    turns()
    try check(f.count == 2, "runtime error during start did not reopen exactly once")
    f.error(from: 0)
    f.error(from: 1)
    turns()
    try check(f.count == 2, "old or unproductive replacement error started another automatic attempt")
    let talk = f.app.down(format: format)
    turns(Recorder.bufferGrace + 0.08)
    try check(f.count == 3, "new press could not recover after the automatic budget was spent")
    f.sample(0.5)
    try check(talk.audio.markers == [0.5], "next press lost the replacement frames")
    print("two original errors plus a replacement error caused one automatic retry; next press reopened")
}

func runtimeRearmed() throws {
    let f = Fixture()
    try f.start()
    f.error(from: 0)
    turns()
    try check(f.count == 2, "initial automatic retry missing")
    f.sample()
    _ = f.app.down(format: format)
    f.sample(0.25)
    _ = f.app.finish(owner: 1, seconds: 2)
    for _ in 0..<100 { f.now += 0.01; f.sample() }
    f.error(from: 1)
    turns()
    try check(f.count == 3, "distinct idle error after healthy audio did not earn another retry")
    f.now += 0.1
    let talk = f.app.down(format: format)
    f.sample(0.5)
    try check(talk.preRoll == 0 && talk.audio.markers == [0.5], "press after new error got stale pre-roll or missed replacement")
    print("distinct idle error after healthy dictation reopened once; next press received replacement audio")
}

func interrupt() throws {
    let f = Fixture()
    try f.start()
    f.error(from: 0, name: AVCaptureSession.wasInterruptedNotification)
    turns()
    try check(f.count == 2, "macOS interruption did not trigger recovery")
    print("macOS interruption retried once")
}

func guarded(_ mode: String) throws {
    let f = Fixture()
    try f.start()
    switch mode {
    case "meeting-guard": f.app.meeting = true
    case "dictation-guard": f.app.session = true
    case "pending-guard": f.app.pendingStart = PendingStart(format: format)
    case "release-tail": _ = f.app.down(format: format); f.app.session = nil
    default: preconditionFailure(mode)
    }
    f.error(from: 0)
    turns()
    try check(f.count == 1 && f.recorder.isRunning, "runtime error restarted the mic during \(mode)")
    print("runtime error left \(mode) running")
}

func watchdog() throws {
    let f = Fixture()
    try f.start()
    turns(0.82)
    try check(f.count == 1, "watchdog retried before first-buffer grace")
    turns(0.65)
    try check(f.count == 2, "missing first buffer did not trigger automatic retry")
    turns(1.4)
    try check(f.count == 2, "missing first buffer started a retry loop")
    let healthy = Fixture()
    try healthy.start()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { healthy.sample() }
    turns(1.42)
    try check(healthy.count == 1, "watchdog lost a usable first buffer delayed 800 ms")
    let talk = healthy.app.down(format: format)
    try check(talk.preRoll == 179, "watchdog discarded pre-roll from the late first buffer")
    print("watchdog retried once after grace and kept the 800 ms first buffer in control")
}

func emptyRelease(short: Bool, preRoll: Bool = false) throws {
    let f = Fixture()
    try f.start()
    if preRoll { for _ in 0..<100 { f.sample() } }
    let talk = f.app.down(format: format)
    let seconds = short ? 0.99 : 1.0
    let audio = f.app.finish(owner: 1, seconds: seconds)
    f.app.showEmptyDictation(seconds: seconds, audio: audio)
    try check(audio?.liveFrames == 0 && audio?.frames == (preRoll ? 9_487 : 0), "fixture did not isolate pre-roll from live frames")
    try check(f.app.hud.flashes == (short ? [] : [noAudio]), short ? "0.99 s tap warned" : "one-second empty press did not warn")
    let opens = short ? 1 : 2
    try check(f.count == opens && f.recorder.isRunning && f.captures[0].session.isRunning == short,
              short ? "0.99 s tap restarted" : "empty release failed to retire the old stream and warm a replacement")
    if !short {
        turns(1.4)
        try check(f.count == 2, "empty release recovery looped")
        _ = f.app.down(format: format)
        let exhausted = f.app.finish(owner: 2, seconds: 1)
        try check(exhausted?.liveFrames == 0 && !f.recorder.isRunning && f.count == 2,
                  "unproductive replacement did not stop when its budget was spent")
        _ = f.app.down(format: format)
        f.sample(0.5)
        try check(f.count == 3 && f.recorder.isRunning, "next press did not open the stopped mic")
    }
    print("\(seconds) s, pre-roll \(talk.preRoll), zero live frames; \(short ? "no restart or notice" : "warned and warmed once, then stopped if still empty")")
}

func releaseDuringMeeting() throws {
    let f = Fixture()
    try f.start()
    _ = f.app.down(format: format)
    f.app.meeting = true
    let audio = f.app.finish(owner: 1, seconds: 2)
    try check(audio?.liveFrames == 0 && f.recorder.isRunning && f.count == 1, "empty release disturbed the meeting mic")
    print("empty-release safety net left the meeting mic on")
}

func delayedActivation() throws {
    let f = Fixture()
    try f.start()
    let talk = f.app.down(format: format, at: 10, targetReady: false)
    f.app.end(at: 10.454)
    try check(talk.releasedUptime == 10.454 && f.app.measuredRelease == nil, "release was not saved while looking for target")
    f.app.startedAt = Date().addingTimeInterval(-1.258)
    f.app.activate(talk)
    try check(abs((f.app.measuredRelease ?? 0) - 0.454) < 0.001 && f.count == 1 && f.app.hud.flashes.isEmpty,
              "454 ms physical hold was treated as a long empty dictation after target discovery")
    print("454 ms physical hold with 1,258 ms activation produced no warning or restart")
}

func releasedPressDoesNotReopen() throws {
    let f = Fixture()
    try f.start()
    let talk = f.app.down(format: format, at: 10, targetReady: false)
    f.app.end(at: 10.454)
    turns(Recorder.bufferGrace + 0.08)
    try check(f.count == 1, "watchdog reopened after the physical release while the target was pending")
    f.app.activate(talk)
    print("released press did not reopen while target discovery kept it pending")
}

func stoppedMic() throws -> Fixture {
    let f = Fixture()
    try f.start()
    _ = f.app.down(format: format)
    _ = f.app.finish(owner: 1, seconds: 1)
    _ = f.app.down(format: format)
    _ = f.app.finish(owner: 2, seconds: 1)
    try check(!f.recorder.isRunning && !f.recorder.inputName.isEmpty, "could not reproduce stopped mic with retained device name")
    return f
}

func setupMeter() throws {
    for stopped in [true, false] {
        let f = try stopped ? stoppedMic() : Fixture()
        if !stopped { try f.start(); f.sample(); f.now += 1.4 }
        let before = f.count
        var levels = 0
        f.app.watchSetupMic { _ in levels += 1 }
        f.sample(0.25)
        try check(f.count == before + 1 && f.recorder.isRunning && levels == 1, "setup meter did not reopen stopped or silent mic")
    }
    print("setup meter reopened both stopped and silent inputs and received levels")
}

func testRecording(addFrames: Bool) throws {
    for stopped in [true, false] {
        let f = try stopped ? stoppedMic() : Fixture()
        if !stopped { try f.start(); f.sample(); f.now += 1.4 }
        let before = f.count
        f.app.toggleTestRecording()
        guard let url = f.app.testFile?.url else { throw CheckFailure(description: "test recording did not open") }
        if addFrames { f.sample(0.5) }
        let written = f.app.testFile?.framePosition
        f.app.endTestRecording()
        turns() // Release the writer held by its last main-queue meter update.
        let saved = try AVAudioFile(forReading: url).length
        try check(f.count == before + 1 && saved == (addFrames ? 179 : 0),
                  "test opens \(f.count - before), wrote \(written ?? -1), saved \(saved) frames")
        let displayed = f.app.hud.flashes.last ?? ""
        try check(addFrames ? displayed.hasPrefix("Saved") : displayed == "Test recording got no audio. Check the microphone and try again.",
                  "test recording showed incorrect status for \(saved) frames")
    }
    print("test recording reopened stopped and silent inputs, then reported \(addFrames ? "179 saved frames" : "no audio for 0 frames")")
}

final class CallbackCount {
    private let lock = NSLock()
    private var callbacks = 0
    var value: Int { lock.withLock { callbacks } }
    func add() -> Int { lock.withLock { callbacks += 1; return callbacks } }
}

final class LiveInput {
    private(set) var captures: [Recorder.Capture] = []
    lazy var app = AppPath { [unowned self] in
        Recorder(makeCapture: { [unowned self] format, uid in
            let capture = try Recorder.makeDeviceCapture(format: format, deviceUID: uid)
            captures.append(capture)
            return capture
        })
    }
    init(uid: String) { app.recorder.deviceUID = uid }
    var recorder: Recorder { app.recorder }
}

func waitForCallbacks(_ reached: @autoclosure () -> Bool) throws {
    let deadline = ProcessInfo.processInfo.systemUptime + 4
    while !reached() {
        try check(ProcessInfo.processInfo.systemUptime < deadline, "named input did not stream")
        turns(0.004)
    }
}

func realDelay(_ device: Mics.Device, stall: Double, pressAfter: Double) throws {
    let input = LiveInput(uid: device.uid)
    defer { input.recorder.stopEngine() }
    let callbacks = CallbackCount()
    input.recorder.watchLevel { _ in
        if callbacks.add() == 30 { Thread.sleep(forTimeInterval: stall) }
    }
    try input.recorder.start(format: format)
    try waitForCallbacks(callbacks.value >= 30)
    turns(pressAfter)
    let started = ProcessInfo.processInfo.systemUptime
    let talk = input.app.down(format: format)
    let attached = Log.ms(ProcessInfo.processInfo.systemUptime - started)
    turns(Recorder.bufferGrace + 0.15)
    let audio = input.recorder.end()
    try check(input.captures.count == 1 && input.captures[0].uid == device.uid && talk.preRoll > 0 && audio.liveFrames > 0,
              "healthy delayed named input was reopened or lost audio")
    print("\(device.name): \(Log.ms(stall)) ms queue stall, press \(Log.ms(pressAfter)) ms into it, opens=1, attach_ms=\(attached), pre_roll=\(talk.preRoll), live_frames=\(audio.liveFrames)")
}

func realDead(_ device: Mics.Device) throws {
    let input = LiveInput(uid: device.uid)
    defer { input.recorder.stopEngine() }
    let callbacks = CallbackCount()
    input.recorder.watchLevel { _ in _ = callbacks.add() }
    try input.recorder.start(format: format)
    try waitForCallbacks(callbacks.value >= 30)
    input.captures[0].output.setSampleBufferDelegate(nil, queue: nil)
    turns(0.06)
    let count = callbacks.value
    turns(0.1)
    try check(callbacks.value == count && input.recorder.isRunning, "suppression did not recreate a running stream without buffers")
    StartTrace.reset()
    let talk = input.app.down(format: format)
    turns(0.9)
    try check(input.captures.count == 1 && talk.preRoll > 0, "dead-stream press skipped observation or discarded pre-roll")
    turns(1.0)
    let audio = input.recorder.end()
    try check(input.captures.map(\.uid) == [device.uid, device.uid] &&
              !input.captures[0].session.isRunning && input.recorder.isRunning && audio.liveFrames > 0 &&
              StartTrace.events == [.captureAttached, .firstMicBuffer], "replacement failed to deliver the press's first live audio")
    print("\(device.name): confirmed running with zero callbacks; one replacement, pre_roll=\(talk.preRoll), live_frames=\(audio.liveFrames), first-live trace=1")
}

func live() throws {
    let permission = AVCaptureDevice.authorizationStatus(for: .audio)
    try check(permission == .authorized, "harness lacks existing microphone permission")
    let devices = Mics.all()
    let originalDefault = Mics.defaultInput()?.uid
    guard let scarlett = devices.first(where: { $0.name.contains("Scarlett") }),
          let builtIn = devices.first(where: { $0.uid == "BuiltInMicrophoneDevice" }) else {
        throw CheckFailure(description: "Scarlett or built-in device missing")
    }
    for device in [scarlett, builtIn] {
        print("testing \(device.name) by UID \(device.uid)")
        for stall in [0.5, 0.82, 1.2] { try realDelay(device, stall: stall, pressAfter: 0.01) }
        try realDelay(device, stall: 0.82, pressAfter: 0.765)
        try realDead(device)
    }
    try check(Mics.defaultInput()?.uid == originalDefault, "default input changed during harness")
    print("default input UID matched before and after")
}

@main
enum Checks {
    static func main() {
        setbuf(stdout, nil)
        let mode = CommandLine.arguments[1]
        let all: [(String, () throws -> Void)] = [
            ("press", press), ("silent-zero", silentZero), ("startup-grace", grace),
            ("two-presses", overlap), ("runtime", runtime), ("runtime-bound", runtime),
            ("release-tail", { try guarded("release-tail") }),
            ("meeting-guard", { try guarded("meeting-guard") }),
            ("dictation-guard", { try guarded("dictation-guard") }),
            ("pending-guard", { try guarded("pending-guard") }),
            ("startup-watchdog", watchdog), ("interruption", interrupt),
            ("release-stop", { try emptyRelease(short: false) }),
            ("release-warning", { try emptyRelease(short: false) }),
            ("release-meeting", releaseDuringMeeting),
            ("tap-stop", { try emptyRelease(short: true) }),
            ("tap-warning", { try emptyRelease(short: true) }),
            ("delayed-press", delayedPress),
            ("replacement-first-audio", { try firstReplacementAudio(cold: false) }),
            ("cold-first-audio", { try firstReplacementAudio(cold: true) }),
            ("runtime-rearmed", runtimeRearmed),
            ("pre-roll-release", { try emptyRelease(short: false, preRoll: true) }),
            ("pre-roll-warning", { try emptyRelease(short: false, preRoll: true) }),
            ("release-timestamp", delayedActivation),
            ("released-press-timer", releasedPressDoesNotReopen),
            ("setup-meter", setupMeter),
            ("test-recording", { try testRecording(addFrames: true) }),
            ("test-empty-notice", { try testRecording(addFrames: false) }),
        ]
        do {
            if mode == "live" { try live(); return }
            let selected = all.filter { mode == "green" || mode == $0.0 }
            try check(!selected.isEmpty, "unknown test mode")
            for (name, test) in selected {
                do { try test(); print("PASS \(name)") }
                catch { throw CheckFailure(description: "\(name): \(error)") }
            }
            print("\(selected.count)/\(selected.count) dead-mic checks passed")
        } catch {
            print("FAIL \(error)")
            exit(1)
        }
    }
}
