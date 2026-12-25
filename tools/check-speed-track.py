#!/usr/bin/env python3
"""Check that the speed policies are connected to the actual ending entry point."""
from pathlib import Path
import sys

root = Path(__file__).resolve().parents[1]
app = (root / 'Sources/RedpenVoice/main.swift').read_text()
engine = (root / 'Sources/RedpenVoice/Transcriber.swift').read_text()
ending = app[app.index('private func end(at'):app.index('// MARK: Menu')]
notice = app[app.index('private func settleEarlyEnterNotice('):app.index('private func discard()')]


def ordered(source, *markers):
    previous = -1
    for marker in markers:
        index = source.find(marker, previous + 1)
        if index < 0:
            return False
        previous = index
    return True


checks = {
    'S1': {
        'ending resolves an early Enter after delivery settles': ordered(
            ending, 'self.settleNotLanded(', 'self.settleEarlyEnterNotice(', 'self.finishEnter('),
        'notice checks owner and Enter revision': ordered(
            notice, 'delivery == gen', 'enterRevision != revision', 'keepForPaste(DictationEnding.changedNote)'),
        'notice preserves an existing paste notice': ordered(
            notice, 'guard !pasteNotice,', 'else { return }', 'keepForPaste(DictationEnding.changedNote)'),
    },
    'S2': {
        'fast selection uses the sealed unchecked length': ordered(
            engine, 'let (audio, finalAudio, outcome)', 'FastFinish.usesFast(', 'uncheckedSamples: finalAudio.count'),
        'Whisper still consumes the same tail on fallback': ordered(
            engine, 'Transcriber.parakeetText(fastFinisher, finalAudio)', 'ending fast fallback:',
            'Transcriber.whisperText(whisper, finalAudio'),
    },
    'S3': {
        'release probes PCM before detaching the microphone': ordered(
            ending, 'await s.waitForReleaseTail()', 'self.finishMicTail('),
        'tail wait emits only its duration': 'ending tail wait: ms=' in ending,
    },
    'S4': {
        'recovery and input release precede accounting': ordered(
            ending, 'self.lastSaid = entry', 'self.finishEnter(', 'self.writing -= 1', 'self.endingBookkeeping.enqueue('),
        'quit includes pending accounting': '|| endingBookkeeping.pending' in app,
        'accounting duration is timed': 'ending bookkeeping: ms=' in app,
    },
}

failed = 0
for item in sys.argv[1:] or checks:
    results = checks[item]
    for description, passed in results.items():
        print(f'{item} {"PASS" if passed else "FAIL"} {description}')
    passed = sum(results.values())
    print(f'{item} {passed} passed, {len(results) - passed} failed')
    failed += len(results) - passed
sys.exit(bool(failed))
