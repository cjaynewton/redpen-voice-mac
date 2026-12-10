import XCTest
@testable import VoiceCore

final class CorrectionContextTests: XCTestCase {
    func testNegationAndAlternativesSurviveCommaBoundaries() {
        assertPreserved([
            "We can't do Monday, Wednesday, or Friday, actually Saturday.",
            "We can’t do Monday, Wednesday, or Friday, actually Saturday.",
            "Don't ship 4, 5, actually 6.",
            "Do not ship 4, 5, actually 6.",
            "No, ship 5, actually 6.",
            "Meet Monday or Tuesday, sorry, Wednesday.",
            "Meet Monday, sorry, Tuesday, or Wednesday.",
        ])
        assertShape("Don't ship 4. Ship 5, actually 6.", "Don't ship 4. Ship 6.")
    }

    func testDefinitionsAndContrastStayInProse() {
        assertPreserved([
            "Whenever I say ten I mean eleven.",
            "If I say ten I mean eleven.",
            "By Monday I mean Tuesday.",
            "I thought it was Monday, actually Tuesday.",
            "We expected ten, actually nine.",
            "The count stood at ten, actually nine on Monday passed.",
            "Meet at 5 p.m., no, wait, 6 p.m. on Friday works better.",
            "Meet at 5 p.m., no, wait, 6 p.m. On Friday works better.",
            "Meet at 5 p.m., no, wait, 6 p.m. I think works better.",
            "Could we meet at 3 actually 4pm on Wednesday instead of the old date works better?",
            "On se voit lundi, en fait mardi.",
            "Quedamos el lunes, mejor el martes.",
        ])
    }

    func testCompleteTimeAndDayCanCloseWithPoliteness() {
        assertShape("Meet at 5 p.m., no, wait, 6 p.m. on Friday.", "Meet at 6 p.m. on Friday.")
        assertShape("Meet at 5 p.m., no, wait, 6 p.m. on Friday, please.", "Meet at 6 p.m. on Friday, please.")
        assertShape("Meet at 5, sorry, 6 pm on Friday thanks.", "Meet at 6 pm on Friday thanks.")
        assertShape("Please meet at 15:30, or rather 16:30 on Friday, thank you.",
                    "Please meet at 16:30 on Friday, thank you.")
        assertShape("Let’s meet on Monday, I mean Tuesday.", "Let’s meet on Tuesday.")
        assertShape("Can we meet at 5 p.m., no, wait, 6 p.m. on Friday, please?",
                    "Can we meet at 6 p.m. on Friday, please?")
        assertShape("Can you meet at five, sorry, six on Tuesday, thanks?",
                    "Can you meet at six on Tuesday, thanks?")
        assertShape("Could we meet at 3 actually 4pm on Wednesday instead?",
                    "Could we meet at 4pm on Wednesday instead?")
        assertShape("Could we meet Monday, actually Tuesday instead?", "Could we meet Tuesday instead?")
        assertShape("The appointment is at 15:30, sorry, 16:30 on Friday.",
                    "The appointment is at 16:30 on Friday.")
    }

    func testAmbiguousRangesAndRatiosArePreserved() {
        assertPreserved([
            "Use 4–5, actually 6.",
            "Use 4 to 5, actually 6.",
            "Use 4 or 5, actually 6.",
            "Use 2 out of 5, actually 6.",
            "Use 2:3, actually 3:4.",
            "Use 4:15, actually 5:20.",
            "Use 4 / 5, actually 6.",
            "Use 1.250, actually 1.500, or 1.800.",
        ])
    }

    func testOnlyListRestartsCanDiscardTheAbandonedCount() {
        let refused = [
            "I have five dollars, no wait, two things: chalk and tape.",
            "Five pounds, no wait, two things: chalk and tape.",
            "I have five kilometres, no wait, two things: chalk and tape.",
            "I have five meters, no wait, two things: chalk and tape.",
            "I have five euros, no wait, two things: chalk and tape.",
            "I have five percent, no wait, two things: chalk and tape.",
            "I have 2.5, no wait, two things: chalk and tape.",
            "I don't have five, no wait, two things: chalk and tape.",
            "I have five maybe, no wait, two things: chalk and tape.",
            "I have five, no wait, three things: chalk and tape.",
        ]
        for raw in refused {
            XCTAssertEqual(TextShape.validationPair(raw: raw, candidate: raw)?.source, raw)
            let beforeItems = String(raw.prefix(through: raw.firstIndex(of: ":")!))
            XCTAssertTrue(TextShape.apply(raw).hasPrefix(beforeItems), raw)
        }
        for raw in [
            "I have five um, no wait, two things: chalk and tape.",
            "I have five, erm, no, wait, two things: chalk and tape.",
            "I have five, hmm, uh, scratch that, two things: chalk and tape.",
        ] {
            let expected = "I have two things:\n\n1. chalk\n2. tape."
            assertShape(raw, expected)
            assertShape(Fillers.strip(raw), expected)
        }
        let greeting = "Hi Maya, here are five, um, no wait, two things: chalk and tape."
        let announced = "Hi Maya,\n\nhere are two things:\n\n1. chalk\n2. tape."
        assertShape(greeting, announced)
        assertShape(Fillers.strip(greeting), announced)
    }

    private func assertPreserved(_ inputs: [String], file: StaticString = #filePath, line: UInt = #line) {
        for input in inputs { assertShape(input, input, file: file, line: line) }
    }

    private func assertShape(_ input: String, _ expected: String, file: StaticString = #filePath, line: UInt = #line) {
        let shaped = TextShape.apply(input)
        XCTAssertEqual(shaped, expected, input, file: file, line: line)
        XCTAssertEqual(TextShape.apply(shaped), shaped, input, file: file, line: line)
        if input != expected {
            XCTAssertNil(Meaning.formatChanged(input, expected), input, file: file, line: line)
        }
    }
}
