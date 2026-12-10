import XCTest
@testable import VoiceCore

final class TextShapeTests: XCTestCase {
    func testCorrectionsKeepOnlyTheReplacementValue() {
        check("Meet at 3 actually 4pm on Tuesday.", "Meet at 4pm on Tuesday.")
        check("Meet at 5, actually 6pm.", "Meet at 6pm.")
        check("Meet at 4:15 p.m., no, wait, 5:30 p.m.", "Meet at 5:30 p.m.")
        check("Send on Friday, sorry, Saturday.", "Send on Saturday.")
        check("Ship seven, I mean eight, or rather nine.", "Ship nine.")
        check("Use -4, scratch that, actually -2.", "Use -2.")
        check("Use 7 no wait. Actually 9.", "Use 9.")
        check("Use 1,250, actually 1,500.", "Use 1,500.")
    }

    func testUnanchoredCorrectionsKeepTheOriginalWords() {
        check("Use 5 by Tuesday, actually confirm first.")
        check("Do not use 5 or rather do not use 6.")
        check("We counted sixty five, actually about six.")
        check("We counted sixty five, actually six.")
        check("The fee was $5, actually $6.")
        check("It says Monday, actually 5.")
        check("No, no, please keep that.")
        check("I can't do Friday, sorry, Monday works better.")
        check("I can't do Friday, sorry, Monday.")
        check("It's not Monday, actually Tuesday.")
        check("Don't use five, no, wait, six.")
        check("Out of ten, actually nine passed.")
        check("The count was ten, actually nine passed.")
        check("The count was ten, scratch that, nine passed.")
        check("When I say ten I mean ten.")
        check("When I say ten I mean eleven.")
        check("Meet at 5 pm, actually 6.")
        check("Meet at 5 p.m., no, wait, 6.")
        check("Meet at 5 pm, actually 6 pm.", "Meet at 6 pm.")
        check("Meet at 5 p.m., no, wait, 6 p.m. Bring the deck.",
              "Meet at 6 p.m. Bring the deck.")
        check("Meet at 5 p.m., no, wait, 6 p.m. works better.")
    }

    func testPrefixAndSuffixMarkers() {
        check("Plan: number one, buy ink. Number two, seal the box.",
              "Plan:\n\n1. buy ink.\n2. seal the box.")
        check("Number one collect wax. Number two melt it.",
              "1. collect wax.\n2. melt it.")
        check("First, gather the tools. Second, test them.",
              "1. gather the tools.\n2. test them.")
        check("Quick update. Verify the latch, number one. Number two, oil the hinges.",
              "Quick update.\n\n1. Verify the latch\n2. oil the hinges.")
        check("Quick update. Verify the latch, number one. Oil the hinges, number two.",
              "Quick update.\n\n1. Verify the latch\n2. Oil the hinges")
        check("Plan: Number one, pack the tools. Number two, load the van. And the third step is that we lock the garage.",
              "Plan:\n\n1. pack the tools.\n2. load the van.\n3. we lock the garage.")
        check("A few answers. To the first one, check the latch. Tomorrow to the second question, and the third question, can we wait?",
              "A few answers.\n\n1. check the latch.\n2. Tomorrow\n3. can we wait?")
        check("First, check the latch. Second, keep the note. The third Friday is that date.",
              "1. check the latch.\n2. keep the note. The third Friday is that date.")
    }

    func testSuffixMarkerExtentTracksRequestAndContext() {
        check("Quick update. Can you check the latch? Number one. Number two. One more detail. I need the spare key. That one by the hook. I do have a backup. It is in the truck.",
              "Quick update.\n\n1. Can you check the latch?\n2. One more detail. I need the spare key. That one by the hook.\n\nI do have a backup. It is in the truck.")
        check("Quick update. And check the exterior latch. So we can lock up, number one. Number two, oil the hinges.",
              "Quick update.\n\n1. And check the exterior latch. So we can lock up\n2. oil the hinges.")
        check("Quick update. Call the depot. Ask about the gate, number one. Number two, set a reminder.",
              "Quick update. Call the depot.\n\n1. Ask about the gate\n2. set a reminder.")
    }

    func testAnswerStaysWithItsSpokenItem() {
        for answer in ["Yes.", "No."] {
            check("Replies. " + answer + " To the first one, keep the receipt. Second, return the parcel.",
                  "Replies.\n\n1. " + answer + " keep the receipt.\n2. return the parcel.")
        }
        check("Number one, can it wait? Number two, choose the date. Yes or no?",
              "1. can it wait?\n2. choose the date.\n\nYes or no?")
        XCTAssertNil(Meaning.formatChanged("- A single thought.", "A single thought."))
        XCTAssertNotNil(Meaning.formatChanged("A single thought.", "- A single thought."))
    }

    func testDeclaredCountsAndExplicitClauseBoundaries() {
        check("Three things to pack: chalk, rope, and tape.",
              "Three things to pack:\n\n1. chalk\n2. rope\n3. tape.")
        check("Two things. Check the latch. Empty the bin.",
              "Two things.\n\n1. Check the latch.\n2. Empty the bin.")
        check("Two books no wait. Actually three things to pack: chalk; rope; tape.",
              "three things to pack:\n\n1. chalk\n2. rope\n3. tape.")
        check("Three things to pack. Chalk. Rope and tape.",
              "Three things to pack.\n\n1. Chalk.\n2. Rope\n3. tape.")
        check("Two things. Check the latch. See if it moves. And then empty the bin. Wash it.",
              "Two things.\n\n1. Check the latch. See if it moves.\n2. empty the bin. Wash it.")
        check("Two questions. Do I close the gate but I should leave the side entrance open? Please confirm.",
              "Two questions.\n\n1. Do I close the gate\n2. but I should leave the side entrance open?\n\nPlease confirm.")
        check("Three things: chalk and tape.")
        check("We have three things in the truck.")
    }

    func testProseDoesNotBecomeAList() {
        check("Is that today? Will it fit? Can you help?")
        check("- Is that today? Will it fit? Can you help?", "Is that today? Will it fit? Can you help?")
        check("-2 is the temperature.")
        check("The first print is ready, and the second print is still drying.")
        check("We checked station number one. We checked station number two.")
        check("Number one hundred is ready. Number two hundred is drying.")
        check("Number 1.5 is ready. Number 2.5 is drying.")
        check("Number one, open the gate.")
        check("Number one, open the gate. Number three, oil the latch.")
        check("First, close the gate. Third, oil the latch.")
        check("The first year, revenue was flat. The second year, it doubled.")
        check("Number one, call the client. Then book room number two for Friday.")
        check("Number one, book room number two for Friday. Number two, call the client.",
              "1. book room number two for Friday.\n2. call the client.")
    }

    func testOrdinalSubjectsAndAmbiguousSentenceBoundariesStayInProse() {
        check("The results are in. First, second, and third all went to Canada.")
        check("Good news! First, second, and third quarter numbers are up.")
        check("Two things before 9 a.m. Monday. Print the deck and leave it on the table.")
        for title in ["Dr.", "Mr.", "St.", "Prof.", "J."] {
            check("Two things for " + title + " Smith. Call him.")
        }
        check("We fixed the two things you mentioned. Did you test it and then did you ship it?")
        check("I read two questions online. Should I call him and then should I email him?")
        check("We have two items left. Can you take one but you pay?")
        check("Our team ranked, number one in sales. Their team, number two in sales.")
        check("He finished, number one, and she finished, number two.")
        check("We have two points. Great game. See you Monday.")
        check("We sold two things. Did you see it but I missed it? Thanks.")
        check("Number one seed Kansas won. Number two seed Duke lost.")
        check("The first question, I think, was fair. The second question, less so.")
    }

    func testDeclarationPunctuationAndScores() {
        check("I have two items at 2.5 kg. Bring them.")
        check("Two steps at 9 a.m. Print the deck.")
        check("Two things about the 5:30 call. It is recorded.")
        check("We shipped two items. The shop closed. We drove home.")
        let restarted = "Two, no wait. Actually three things: chalk; rope; tape."
        check(restarted, "three things:\n\n1. chalk\n2. rope\n3. tape.")
        check("The demo scored two points. The crowd was quiet. We left early.")
        check("Two things about the 5:30 call: take notes and send them.",
              "Two things about the 5:30 call:\n\n1. take notes\n2. send them.")
        check("Two steps at 9 a.m. tomorrow. Print the deck. Leave it on the table.",
              "Two steps at 9 a.m. tomorrow.\n\n1. Print the deck.\n2. Leave it on the table.")
        check("I have two points. Check the latch. Call the depot.",
              "I have two points.\n\n1. Check the latch.\n2. Call the depot.")
    }

    func testGreetingAndSpacing() {
        check("Hi Maya Chen, the package arrived.", "Hi Maya Chen,\n\nthe package arrived.")
        check("Dear Aïcha,\r\n\r\n\r\nTake a look.", "Dear Aïcha,\n\nTake a look.")
        check("Hi there, did the package arrive?")
        check("Summary:\n1. A short item.\n\n2. Another item.\nNext paragraph.",
              "Summary:\n\n1. A short item.\n2. Another item.\n\nNext paragraph.")
        let longItem = "1. " + String(repeating: "a", count: 88)
        check("Summary:\n\(longItem)\n2. Short.", "Summary:\n\n\(longItem)\n\n2. Short.")
        let limitItem = "1. " + String(repeating: "a", count: 87)
        check("\(limitItem)\n\n2. Short.", "\(limitItem)\n2. Short.")
    }

    func testValidationRebuildsStructureOnlyFromRaw() {
        let raw = "First, keep 7 jars. Second, close the box."
        let shaped = TextShape.apply(raw)
        XCTAssertEqual(TextShape.validationPair(raw: raw, candidate: shaped)?.source, shaped)
        XCTAssertEqual(TextShape.validationPair(raw: raw, candidate: "Keep 7 jars.")?.source, raw)
        XCTAssertNil(TextShape.validationPair(raw: raw, candidate: "1. Keep 7 jars."))
        XCTAssertNil(TextShape.validationPair(raw: "Will it fit? Could you help?",
                                              candidate: "1. Will it fit?\n2. Could you help?"))
        XCTAssertEqual(TextShape.validationPair(raw: "Bring 6, sorry 8.", candidate: "Bring 8.")?.source,
                       "Bring 8.")
    }

    private func check(_ input: String, _ expected: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        let result = TextShape.apply(input)
        XCTAssertEqual(result, expected ?? input, file: file, line: line)
        XCTAssertEqual(TextShape.apply(result), result, file: file, line: line)
    }
}
