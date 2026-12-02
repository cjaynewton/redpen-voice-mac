#!/usr/bin/env python3
"""Check the real Recorder and the AppDelegate's mic wiring without launching Voice.

The default run is synthetic. --live additionally requires permission and the two
named test inputs on the Mac. It opens them by UID and never changes the default.
"""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]


def between(text, start, stop):
    begin = text.index(start)
    return text[begin:text.index(stop, begin)]


def extract_enter_tap(source):
    # Compile the real event decision, with no code that can install a tap or post an event.
    fields = between(source, "    private let lock", "    /// A held press went out")
    receive = between(source, "    private func receive(", "    /// Posts the held key")
    return f"""
import AppKit

final class TestEnterTap {{
{fields}
    func arm() {{ rules.arm(now: Self.now, for: EnterSend.armLength) }}
    func waitingID() -> Int? {{ lock.withLock {{ rules.waitingID }} }}
    private static var now: Double {{ ProcessInfo.processInfo.systemUptime }}
    func waitLonger(_ id: Int) {{ preconditionFailure("Unexpected long Enter in mic harness") }}
    func release(_ id: Int, why: String) {{ preconditionFailure("Event posting is disabled in this harness") }}
    private func drop(_ id: Int, why: String, take: (inout EnterSend) -> Bool) {{
        _ = lock.withLock {{ take(&rules) }}
    }}
{receive.replace("private func receive(", "func receive(")}
}}
"""

def extract_app(source):
    recorder = between(source, "    private lazy var recorder:", "    }()") + "    }()"
    recorder = recorder.replace("private lazy var", "lazy var").replace("Recorder()", "makeRecorder()")
    mic = between(source, "    private func attachPressMic", "    private func prepareStart")
    tail = between(source, "    private func finishMicTail", "    private func end(at")
    stop = between(source, "    private func end(at", "        // A long talk")
    activate_stop = between(source, "        if let released = capture.releasedUptime", "\n    }")
    enter_wiring = between(source, "        enterTap.onHold =", "\n").strip()
    enter_wiring = enter_wiring.replace("MainActor.assumeIsolated { self?", "do { self?")
    enter = between(source, "    private func enterHeld(", "    /// The dictation's ending is done")
    meter = between(source, "    private func watchSetupMic", "    /// What the first window needs")
    test_file = between(source, "    @objc private func toggleTestRecording", "    @objc private func editNames")
    test_file = test_file.replace("@objc ", "").replace(
        'FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/redpen-voice-test-',
        'testDirectory.appendingPathComponent("redpen-voice-test-',
    )
    assert "Desktop/redpen-voice-test-" not in test_file and "testDirectory.appendingPathComponent" in test_file
    return f"""
import AVFoundation

final class AppPath {{
    let makeRecorder: () -> Recorder
    let now: () -> TimeInterval
    let testDirectory: URL
    let engine = TestEngine()
    let hud = TestHUD()
    let keys = TestKeys()
    let enterTap = TestEnterTap()
    let config = TestConfig()
    let delivery = 1
    let lastEndingGen = 1
    let lastEndingLong = (long: false, seconds: 0.0)
    var enterWait: (id: Int, gen: Int, field: Bool)?
    let deliveries = TestDeliveries()
    var session: Bool?
    var pendingStart: PendingStart?
    var testFile: AVAudioFile?
    var testStop: DispatchWorkItem?
    var meeting: Bool?
    var writing = 0
    var quitting = false
    var micOwner = 0
    var press = 0
    var pressedUptime: TimeInterval = 0
    var startedAt = Date()
    var escapePresses: Bool?
    var interruptedDrafting: Bool?
    var browserPause: TestBrowserPause?
    var moves = 0
    var measuredRelease: TimeInterval?

    init(now: @escaping () -> TimeInterval = {{ ProcessInfo.processInfo.systemUptime }},
         _ makeRecorder: @escaping () -> Recorder) {{
        self.makeRecorder = makeRecorder
        self.now = now
        testDirectory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["REDPEN_VOICE_DIR"]!)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try! FileManager.default.createDirectory(at: testDirectory, withIntermediateDirectories: true)
        {enter_wiring}
    }}

{recorder}

    func down(format: AVAudioFormat, at timestamp: TimeInterval? = nil, targetReady: Bool = true) -> PendingStart {{
        press += 1
        pressedUptime = timestamp ?? now()
        startedAt = Date()
        let capture = PendingStart(format: format)
        pendingStart = capture
        hud.show("", level: true)
        precondition(attachPressMic(capture))
        if targetReady {{ activate(capture) }}
        return capture
    }}

    func finish(owner: Int, seconds: TimeInterval) -> Recorder.Recording? {{
        if owner == micOwner {{ session = nil; pendingStart = nil }}
        return finishMicTail(owner: owner, seconds: seconds)
    }}

    func activate(_ capture: PendingStart) {{
        pendingStart = nil
        session = true
{activate_stop}
    }}

    private func activateIfReady(_ capture: PendingStart) {{}}
    private func failStart(_ message: String) {{ fatalError(message) }}
    private func remicIfDefaultMoved(reason: String) {{ moves += 1 }}
    private func refreshMenu() {{}}

{mic}
{tail}
{stop}
        _ = (s, seconds)
        measuredRelease = micSeconds
        let audio = finishMicTail(owner: micOwner, seconds: micSeconds)
        showEmptyDictation(seconds: micSeconds, audio: audio)
    }}
{meter}
{test_file}
{enter}
}}
""".replace("    private func ", "    func ")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true", help="Open the named physical devices by UID.")
    parser.add_argument("--only", help="Run one synthetic check.")
    parser.add_argument("--source-root", type=Path, default=ROOT, help="Use an alternate source tree for a red check.")
    args = parser.parse_args()
    source = args.source_root.resolve() / "Sources/RedpenVoice"
    with tempfile.TemporaryDirectory(prefix="redpen-dead-mic-") as directory:
        scratch = Path(directory)
        app = scratch / "AppPath.swift"
        app.write_text(extract_app((source / "main.swift").read_text()))
        enter = scratch / "TestEnterTap.swift"
        enter.write_text(extract_enter_tap((source / "EnterSendTap.swift").read_text()))
        binary = scratch / "dead-mic"
        env = dict(os.environ, REDPEN_VOICE_DIR=str(scratch), REDPEN_VOICE_TEST_LOG=str(scratch / "voice.log"))
        subprocess.run([
            "xcrun", "swiftc", "-swift-version", "5", "-o", str(binary),
            str(source / "Recorder.swift"), str(source / "Mics.swift"), str(source / "Log.swift"), str(app), str(enter),
            *[str(ROOT / "Sources/VoiceCore" / file) for file in
              ("EnterSend.swift", "VoiceEvents.swift", "LongTalk.swift", "TalkKeyState.swift", "DictationDelivery.swift",
               "Fit.swift", "BoxText.swift", "FinishInBox.swift")],
            str(ROOT / "tools/dead-mic-harness.swift"),
        ], check=True, env=env)
        return subprocess.run([str(binary), "live" if args.live else args.only or "green"], env=env).returncode


if __name__ == "__main__":
    raise SystemExit(main())
