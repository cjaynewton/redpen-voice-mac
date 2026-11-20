import XCTest
@testable import VoiceCore

final class ImplicitListContextTests: XCTestCase {
    func testReportedCountsAndAttachedContrastStayInProse() {
        for input in [
            "We have two items. Can you take one but you pay?",
            "There are two items. Can you take one but you pay?",
            "I have two reasons: it’s cheap but we don’t need it.",
            "I have two reasons: it’s cheap, but we don’t need it.",
            "Two items vs. last week. Fewer returns.",
            "Three things about No. 5. Fix it. Ship it.",
            "I packed 1,002 items. Chalk. Rope.",
            "We have 2.2 items. Chalk. Rope.",
            "1,002 items. Pack the chalk. Pack the rope.",
            "2.2 items. Pack the chalk. Pack the rope.",
            "After the game, two points. Great game. See you Monday.",
            "After the game, two points. Call the depot. Check the gate.",
            "I have two things for you. Thanks for Monday. See you soon.",
            "There are two steps. Watch out. They are slippery.",
            "We have two items. They’re dusty. They’re heavy.",
            "I have two reasons. One, it’s cheap. Two, it’s fast.",
            "We have two items. Alice, can you check the receipt?",
        ] {
            check(input, input)
        }
    }

    func testClearEnumerationsAndIndependentRequestsStillFormat() {
        check("Three things to pack: dry and warm clothes, boots, and a roll of tape.",
              "Three things to pack:\n\n1. dry and warm clothes\n2. boots\n3. a roll of tape.")
        check("Two reasons: it is cheap; we already have the tools.",
              "Two reasons:\n\n1. it is cheap\n2. we already have the tools.")
        check("I have two reasons. It’s cheap. It's fast.",
              "I have two reasons.\n\n1. It’s cheap.\n2. It's fast.")
        check("I have two things for the crew. Call the depot. Check the latch.",
              "I have two things for the crew.\n\n1. Call the depot.\n2. Check the latch.")
        check("There are two questions. Will it fit? Can we get it by Friday?",
              "There are two questions.\n\n1. Will it fit?\n2. Can we get it by Friday?")
        check("Two steps. Check the label and then close the box.",
              "Two steps.\n\n1. Check the label\n2. close the box.")
    }

    func testSequenceInASingleRequestAndScoreUpdatesStayInProse() {
        for input in [
            "We have two items. Can you take one and then can you pay?",
            "There are two things. Can you take one and then can you pay?",
            "We have two items. Do not take one and then do not pay.",
            "We have two items: do not take one, and then do not pay.",
            "We have two items. Check the total, and then pay the bill.",
            "We have two points. We need one more. We need a win.",
            "They have two points. They need three. They need a win.",
        ] {
            check(input, input)
        }
        check("Two questions. Can you take one and then can you pay?",
              "Two questions.\n\n1. Can you take one\n2. can you pay?")
        check("I have two points. Check the latch. Call the depot.",
              "I have two points.\n\n1. Check the latch.\n2. Call the depot.")
    }

    func testSequentialGroupsEachNeedARequest() {
        check("Two things. The gate is locked. Can you call the depot? And then the shed is open. I need you to check the latch.",
              "Two things.\n\n1. The gate is locked. Can you call the depot?\n2. the shed is open. I need you to check the latch.")
        let report = "Two things. The gate is locked. Can you call the depot? And then the shed is open. It was always like that."
        check(report, report)
    }

    func testContrastRequiresClarificationAndSeparateConfirmation() {
        let intro = "I need to understand what you meant? Just two things."
        let question = "Is the date fixed, but we can still move the time?"
        for closing in ["Yes or no?", "Yes, or no.", "Yes or no"] {
            check("\(intro) \(question) \(closing)",
                  "\(intro)\n\n1. Is the date fixed\n2. but we can still move the time?\n\n\(closing)")
        }
        check("\(intro) \(question)", "\(intro) \(question)")
        check("We have two things. \(question) Yes or no?",
              "We have two things. \(question) Yes or no?")
        check("Two questions. Can you take one but you pay? Please confirm.",
              "Two questions. Can you take one but you pay? Please confirm.")
        check("Two questions. Do I close the gate but I should leave the side entrance open? Please confirm.",
              "Two questions.\n\n1. Do I close the gate\n2. but I should leave the side entrance open?\n\nPlease confirm.")
    }

    func testCountedRestartLicensesParallelStatements() {
        check("I have four, no, wait. Actually three things. They’re common. They're easy. You can get them.",
              "I have three things.\n\n1. They’re common.\n2. They're easy.\n3. You can get them.")
        check("Five, scratch that, three things. There's room. There’s light. You can sit by the window.",
              "three things.\n\n1. There's room.\n2. There’s light.\n3. You can sit by the window.")
        check("I have four, no wait. Actually three things I want you to see. They're small and they’re light. You can carry them.",
              "I have three things I want you to see.\n\n1. They're small\n2. they’re light.\n3. You can carry them.")
        for input in [
            "I have three things. They’re common. They're easy. You can get them.",
            "I have four, no, wait. Actually three things. It's late. The shop is closed. You can go home.",
            "The count was four, no, wait. Actually three things. They're common. They're easy. You can get them.",
        ] {
            check(input, input)
        }
    }

    private func check(_ input: String, _ expected: String, file: StaticString = #filePath, line: UInt = #line) {
        let shaped = TextShape.apply(input)
        XCTAssertEqual(shaped, expected, input, file: file, line: line)
        XCTAssertEqual(TextShape.apply(shaped), shaped, input, file: file, line: line)
        XCTAssertNil(Meaning.formatChanged(input, shaped), input, file: file, line: line)
    }
}
