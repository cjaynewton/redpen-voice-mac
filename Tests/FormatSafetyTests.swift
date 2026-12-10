import XCTest
import VoiceCore

final class FormatSafetyTests: XCTestCase {
    func testTidyMayRemoveFillersButCannotAddOrReorderWords() {
        let raw = "Um, open the folder and check the label."
        XCTAssertNil(Meaning.formatChanged(raw, "Open the folder and check the label."))
        XCTAssertNotNil(Meaning.formatChanged(raw, "Open the green folder and check the label."))
        XCTAssertNotNil(Meaning.formatChanged(raw, "Check the label and open the folder."))
        XCTAssertNotNil(Meaning.formatChanged(raw, "Open the folder and check the label label."))
    }

    func testNumbersStayInOrderAndRetainTheirValue() {
        XCTAssertNil(Meaning.formatChanged("Bring five bolts and two washers.", "Bring 5 bolts and 2 washers."))
        XCTAssertNil(Meaning.formatChanged("Order 1,250 bolts.", "Order 1250 bolts."))
        XCTAssertNotNil(Meaning.formatChanged("Bring 5 bolts and 2 washers.", "Bring 2 bolts and 5 washers."))
        XCTAssertNotNil(Meaning.formatChanged("Bring 5 bolts and 2 washers.", "Bring bolts and 2 washers."))
        XCTAssertNotNil(Meaning.formatChanged("The reading is -5.", "The reading is 5."))
        XCTAssertNotNil(Meaning.formatChanged("The reading is 5.20.", "The reading is 520."))
        XCTAssertNotNil(Meaning.formatChanged("Set it for 5:20.", "Set it for 5 20."))
        XCTAssertNil(Meaning.formatChanged("Meet at 6 p.m.", "Meet at 6pm."))
        XCTAssertNotNil(Meaning.formatChanged("Meet at 6 p.m.", "Meet at 6."))
        XCTAssertNotNil(Meaning.formatChanged("Meet at 6pm.", "Meet at 6am."))
        XCTAssertNotNil(Meaning.formatChanged("Use the fourth bolt.", "Use the bolt."))
    }

    func testNegationsAreMatchedInPlaceAndRepeatedNoCanCollapse() {
        XCTAssertNil(Meaning.formatChanged("No, no, leave the latch shut.", "No, leave the latch shut."))
        XCTAssertNil(Meaning.formatChanged("No, no, leave the latch shut.", "No, no, leave the latch shut."))
        XCTAssertNotNil(Meaning.formatChanged("No. No entry.", "No entry."))
        XCTAssertNotNil(Meaning.formatChanged("No, close it, not today.", "Not close it, no today."))
        XCTAssertNotNil(Meaning.formatChanged("No, close it, no entry.", "No, close it, entry."))
        XCTAssertNotNil(Meaning.formatChanged("Do not close it.", "Do close it."))
        XCTAssertNotNil(Meaning.formatChanged("Don't close it.", "Do close it."))
    }

    func testExactCorrectionsOnly() {
        XCTAssertNil(Meaning.formatChanged("Meet at 5, actually 6pm.", "Meet at 6pm."))
        XCTAssertNil(Meaning.formatChanged("Meet Monday, no wait, Tuesday.", "Meet Tuesday."))
        XCTAssertNotNil(Meaning.formatChanged("Meet at 5, actually 6pm.", "Meet at 5."))
        XCTAssertNotNil(Meaning.formatChanged("Collect 5 bolts and actually collect 6 washers.", "Collect bolts and collect 6 washers."))
        XCTAssertNotNil(Meaning.formatChanged("Meet at 5, actually 6pm. Bring 10 bolts.", "Meet at 6pm. Bring bolts."))
        XCTAssertNotNil(Meaning.formatChanged("Meet Monday, no wait, Tuesday.", "Meet Monday."))
    }

    func testOnlySpokenCountingLicensesNumberedPrefixes() {
        let raw = "Number one, open the folder. Number two, check the label."
        let list = "1. Open the folder.\n2. Check the label."
        XCTAssertNil(Meaning.formatChanged(raw, list))
        XCTAssertNotNil(Meaning.formatChanged(raw, "1. Open the folder.\n3. Check the label."))
        XCTAssertNotNil(Meaning.formatChanged(raw, "2. Open the folder.\n1. Check the label."))
        XCTAssertNotNil(Meaning.formatChanged(raw, "1. Check the label.\n2. Open the folder."))
        XCTAssertNotNil(Meaning.formatChanged(raw, "Open the folder. Check the label."))
        XCTAssertNotNil(Meaning.formatChanged("Number one, open the folder.", "1. Open the folder."))
        XCTAssertNotNil(Meaning.formatChanged("Open one folder. Check two labels.", "1. Open folder.\n2. Check labels."))
        XCTAssertNotNil(Meaning.formatChanged("Open the folder. Check the label.", list))
        XCTAssertNotNil(Meaning.formatChanged("Open the folder. Check the label.", "- Open the folder.\n- Check the label."))
        XCTAssertNotNil(Meaning.formatChanged("One apple. Two pears.", "1) Apple.\n2) Pears."))
    }

    func testParagraphBreaksPreserveEveryOtherByte() {
        let prose = "Open the folder. Check the label."
        XCTAssertTrue(Meaning.acceptsParagraphBreaks(prose, prose))
        XCTAssertTrue(Meaning.acceptsParagraphBreaks(prose, "Open the folder.\n\nCheck the label."))
        XCTAssertFalse(Meaning.acceptsParagraphBreaks(prose, "Open the folder!\n\nCheck the label."))
        XCTAssertFalse(Meaning.acceptsParagraphBreaks(prose, "Open the folder.\n\nCheck the labels."))
        XCTAssertFalse(Meaning.acceptsParagraphBreaks(prose, "Open the\n\nfolder. Check the label."))
        XCTAssertFalse(Meaning.acceptsParagraphBreaks(prose, "Open  the folder.\n\nCheck the label."))
        XCTAssertFalse(Meaning.acceptsParagraphBreaks(prose, "Open the folder.\nCheck the label."))
        XCTAssertFalse(Meaning.acceptsParagraphBreaks(prose, "Open the folder.\n\nCheck the label.\n"))
        XCTAssertFalse(Meaning.acceptsParagraphBreaks("1. Open. Check.\n2. Close.", "1. Open.\n\nCheck.\n2. Close."))
    }
}
