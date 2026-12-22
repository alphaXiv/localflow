import XCTest
@testable import LocalFlow

final class DictationWordsTests: XCTestCase {
    func testNamesKeepSuffixesAndWordBoundaries() {
        let words = DictationWords(["BrightBox", "Quill", "S"])
        let text = "bright box, Bright-Box's, bright.boxes, and BRIGHTBOX’S, with brightboxwood, bright_box, and prebrightbox."
        XCTAssertEqual(words.format(text),
                       "BrightBox, BrightBox's, BrightBoxes, and BrightBox’S, with brightboxwood, bright_box, and prebrightbox.")
        XCTAssertEqual(words.format("QUILLs, quill’s, quills’"), "Quills, Quill’s, Quills’")
        XCTAssertEqual(words.format("quilles"), "quilles")
    }

    func testLongestNameWinsAcrossCaseAndSeparators() {
        let words = DictationWords(["F3", "F3 Atlas", "F3 Atlas Pro", "ÉlanBox", "Quartz Track", "Track Studio Pro"])
        XCTAssertEqual(words.format("f3   atlas-pro, F.3.Atlas and e\u{301}lan‑box"),
                       "F3 Atlas Pro, F3 Atlas and ÉlanBox")
        XCTAssertEqual(words.format("Try quartz track studio pro now"), "Try quartz Track Studio Pro now")
        XCTAssertEqual(words.format("Try quartz track studio", final: false), "Try")
    }

    func testNamesDoNotCrossSentenceOrParagraphBreaks() {
        let words = DictationWords(["F3 Atlas"])
        let text = "F3. atlas? F3! atlas. F3… atlas. F3\natlas. F3..atlas."
        XCTAssertEqual(words.format(text), text)
        XCTAssertEqual(words.format("f3.atlas."), "F3 Atlas.")
    }

    func testLiveDraftHoldsAnUnfinishedOrAmbiguousName() {
        let words = DictationWords(["Bright", "BrightBox"])
        for partial in ["Try Br", "Try Bright", "Try Bright ", "Try Bright Bo", "Try Bright Box",
                        "Try Bright Box'", "Try Bright Box's", "Try Bright Boxe", "Try Bright Boxes"] {
            XCTAssertEqual(words.format(partial, final: false), "Try", partial)
        }
        XCTAssertEqual(words.format("Try Bright Box today", final: false), "Try BrightBox today")
        XCTAssertEqual(words.format("Try Bright Box"), "Try BrightBox")
        XCTAssertEqual(words.format("Try brightness", final: false), "Try brightness")
    }

    func testContinuedSentenceJoinsAtTheCapturedCaret() {
        let words = DictationWords(["Quill", "BrightBox"])
        let afterWord = DictationWords.Context(beforeCaret: "I put it on")
        XCTAssertEqual(words.format("The Shelf.", after: afterWord), " the Shelf.")
        XCTAssertEqual(words.format("Quill and bright box", after: afterWord), " Quill and BrightBox")
        XCTAssertEqual(words.format("I’ll be ready", after: afterWord), " I’ll be ready")
        XCTAssertEqual(words.format("API calls and iPhone", after: afterWord), " API calls and iPhone")
        XCTAssertEqual(words.format(", then", after: afterWord), ", then")
        XCTAssertEqual(words.format(" The shelf", after: afterWord), " the shelf")
        XCTAssertEqual(words.format("\nThe shelf", after: afterWord), "\nThe shelf")

        XCTAssertEqual(words.format("The Shelf.", after: .init(beforeCaret: "I put it on  ")), "the Shelf.")
        XCTAssertEqual(words.format("Next.", after: .init(beforeCaret: "Done.”")), " Next.")
        XCTAssertEqual(words.format("Next.", after: .init(beforeCaret: "Done. ")), "Next.")
        XCTAssertEqual(words.format("Next.", after: .init(beforeCaret: "One line\n  ")), "Next.")
    }

    func testANewSpellingReplacesTheOldOne() {
        XCTAssertEqual(DictationWords.adding("BrightBox", to: "Quill\nbright box\nÉlan\n"), "BrightBox\nÉlan\nQuill")
    }

    func testEmptyListPreservesTextAndChosenNamesOverrideLowercaseMode() {
        let text = "Talk to Quill."
        XCTAssertEqual(DictationWords([]).format(text, final: false), text)
        XCTAssertEqual(DictationWords(["Quill"]).format(text, lowercase: true), "talk to Quill.")
        XCTAssertEqual(DictationWords(["Quill"]).format("a quill"), "a Quill")
    }
}
