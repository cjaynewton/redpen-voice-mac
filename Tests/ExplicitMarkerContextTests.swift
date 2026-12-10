import XCTest
@testable import VoiceCore

final class ExplicitMarkerContextTests: XCTestCase {
    func testRankLabelsStayWithTheirSubjects() {
        check("Our team, number one. Their team, number two.")
        check("Bob finished: number one. Sue finished: number two.")
        check("Lions, number 1; Owls, number 2.")
        check("Results: Jordan ranked first, number one. Next came Sasha, number two.")
        check("Ari placed: number one, ahead by a point. Dana placed: number two, by a tie-break.")
        check("Where did Maya finish? Number one. Where did Lee finish? Number two.")
        check("Final results. And we asked where Maya and I finished. So we could award the prize, number one. Number two, the runner-up.")
        check("Freight, number one. Passenger, number two. That is the order they arrived.")
        check("Call volume was higher, number one. Order count was lower, number two.")
        check("Carmen placed: number one, ahead by a point. Lee placed: number two, behind by a point. Ari placed: number three, after a tie-break.")
    }

    func testUnpunctuatedNumberPrefixNeedsEvidenceOfAnItem() {
        check("Number one pick was Smith. Number two pick was Jones.")
        check("Number one stop is Toronto. Number two stop is Montreal.")
        check("Number one test was cheap. Number two test was costly.")
        check("Number one order was late. Number two order was early.")
        check("Number one pick the parcel. Number two stop the truck.", "1. pick the parcel.\n2. stop the truck.")
        check("Number one use case is search. Number two use case is scheduling.")
        check("Number one call in the queue was delayed. Number two call in the queue was answered.")
        check("Number one order total was wrong. Number two order total was right.")
        check("Number one use chalk. Number two collect tape.", "1. use chalk.\n2. collect tape.")
        check("Number one can you send it? Number two check the address.",
              "1. can you send it?\n2. check the address.")
    }

    func testOrdinalPhrasesKeepDemonstrativesAndAppositives() {
        check("The first thing is that girl stole my bike. The second thing is that man took the wheel.")
        check("The first question is that student's. The second question is that teacher's.")
        check("The first one, a robin, flew away. The second one, a jay, stayed put.")
        check("The first reason is that we were late. The second reason is that we missed the bus.")
        check("Two things: The first thing is that neighbor's letter. The second thing is that envelope.")
        check("Number one, call the depot. The second thing is that driver's paperwork.")
    }

    func testIntroducedOrdinalsAndStandaloneSuffixItemsStillShape() {
        check("Here are two steps. The first step is that we close the hatch. The second step is that we lock it.",
              "Here are two steps.\n\n1. we close the hatch.\n2. we lock it.")
        check("Number one, check the latch. Number two, close the gate. The third step is that we lock it.",
              "1. check the latch.\n2. close the gate.\n3. we lock it.")
        check("Please check the latch, number one. Close the gate, number two.",
              "1. Please check the latch\n2. Close the gate")
        check("Will it fit? Number one. Can we carry it? Number two.",
              "1. Will it fit?\n2. Can we carry it?")
        check("Two things to pack: Chalk, number one. Tape, number two.",
              "Two things to pack:\n\n1. Chalk\n2. Tape")
        check("Can you send the receipt? Number one. Number two, please confirm the address.",
              "1. Can you send the receipt?\n2. please confirm the address.")
        check("Quick update. Check the latch, number one. Oil the hinges, number two.",
              "Quick update.\n\n1. Check the latch\n2. Oil the hinges")
        check("Before we start. And if there is time, I want to check the latch. So we can lock up, number one. Number two, call the depot.",
              "Before we start.\n\n1. And if there is time, I want to check the latch. So we can lock up\n2. call the depot.")
        check("Quick update. And I wanted to figure out which route we planned to take. So we have time for the transfer, number one. Number two, check the schedule.",
              "Quick update.\n\n1. And I wanted to figure out which route we planned to take. So we have time for the transfer\n\n2. check the schedule.")
        check("Quick update. And I wondered which routes near the bridge, we'd be able to use. So we have time, number one. Number two, check the schedule.",
              "Quick update.\n\n1. And I wondered which routes near the bridge, we'd be able to use. So we have time\n2. check the schedule.")
    }

    func testRepeatedPrefixMarkersCanFollowAnIntroductionWithPunctuation() {
        check("For our meeting: Number one, the room is free. Number two, Lee can join. Number three, we have the files.",
              "For our meeting:\n\n1. the room is free.\n2. Lee can join.\n3. we have the files.")
        check("For our meeting, number one, the room is free. Number two, Lee can join. The third thing is that we can finish early.",
              "For our meeting,\n\n1. the room is free.\n2. Lee can join.\n3. we can finish early.")
        check("For our meeting, number one, the room is free. Number two, Lee can join. The third thing is that room on the main floor.")
    }

    func testGreetingsKeepDottedTitlesAndInitialsWithTheName() {
        for name in ["Dr. Patel", "Mr. Chen", "Mrs. Soto", "Ms. Fox", "Mx. Lee", "St. James",
                     "Prof. Aïcha Diop", "Rev. Dr. Ana M. Ortiz", "J.R. Silva", "Maya St. James"] {
            check("Hi \(name), can you call me?", "Hi \(name),\n\ncan you call me?")
        }
        check("Hello, Dr. Patel. Can you call me?", "Hello, Dr. Patel.\n\nCan you call me?")
        check("Hi Dr. Patel can you call me?")
        check("Dear Dr.")
    }

    func testValidationDoesNotLicenseNumberingRankStatements() {
        let raw = "Lions, number one. Owls, number two."
        XCTAssertNil(TextShape.validationPair(raw: raw, candidate: "1. Lions\n2. Owls"))
    }

    private func check(_ input: String, _ expected: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        let result = TextShape.apply(input)
        XCTAssertEqual(result, expected ?? input, file: file, line: line)
        XCTAssertEqual(TextShape.apply(result), result, file: file, line: line)
    }
}
