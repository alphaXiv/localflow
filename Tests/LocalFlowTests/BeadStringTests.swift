import AppKit
import XCTest
@testable import LocalFlow

@MainActor
final class BeadStringTests: XCTestCase {
    /// Three words a second, with a pause after every sentence of twelve.
    private func string(of count: Int, doubts: [Int] = []) -> BeadString {
        let string = BeadString(frame: NSRect(x: 0, y: 0, width: 720, height: BeadString.height))
        string.beats = (0..<count).map { word in
            let at = Double(word) / 3 + Double(word / 12) / 2, doubt = Doubt(at: 0, shown: "noon", readings: [], asked: ["nine", "noon"])
            return .init(id: Origin(take: 0, word: word), letters: 4, at: at, end: at + 0.3, closes: word % 12 == 11,
                         choice: doubts.contains(word) ? Choice(doubt, at: NSRange(location: 0, length: 4), guess: 1, in: 0) : nil)
        }
        return string
    }

    /// The words of each bead, and how wide it is to a pointer that never stops.
    private func beads(_ string: BeadString, at time: TimeInterval = 0) -> [(words: Range<Int>, width: Int)] {
        var beads: [(words: Range<Int>, width: Int)] = []
        for x in 26..<694 {
            string.point(at: CGFloat(x), at: time)
            guard let words = string.pointed?.beats else { continue }
            if beads.last?.words == words { beads[beads.count - 1].width += 1 } else { beads.append((words, 1)) }
        }
        return beads
    }

    func testALongDictationGathersIntoPhrasesThatAHandCanHit() throws {
        for count in [1, 6, 74, 75, 300, 1_200] {
            let doubts = count > 200 ? [40, 41, 170] : [], beads = beads(string(of: count, doubts: doubts))
            XCTAssertEqual(beads.map(\.words.count).reduce(0, +), count, "every word is on the string once")
            XCTAssertEqual(beads.map(\.words.lowerBound), beads.map(\.words.lowerBound).sorted())
            XCTAssertLessThanOrEqual(beads.count, 74)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(beads.map(\.width).min()), 8, "nine points, wherever they begin")
            if count <= 74 { XCTAssertEqual(beads.count, count) }
            for doubt in doubts { XCTAssertTrue(beads.contains { $0.words == doubt..<doubt + 1 }, "a doubt keeps its own bead") }
        }
    }

    func testStoppingOnAPhraseOpensItUnderThePointer() throws {
        let string = string(of: 300)
        for x in [30, 360, 690] as [CGFloat] {
            string.point(at: x, at: 1)
            let phrase = try XCTUnwrap(string.pointed?.beats)
            XCTAssertGreaterThan(phrase.count, 1)
            string.step(to: 1.1)
            XCTAssertEqual(string.pointed?.beats, phrase, "the pointer only passes by")
            string.step(to: 1.2)
            let word = try XCTUnwrap(string.pointed)
            XCTAssertEqual(word.beats.count, 1)
            XCTAssertTrue(phrase.contains(word.beats.lowerBound))
            XCTAssertEqual(word.phrase, phrase)
            XCTAssertTrue(word.isDue)
            let inside = beads(string, at: 1.2).filter { phrase.contains($0.words.lowerBound) }
            XCTAssertEqual(inside.map(\.words.count), Array(repeating: 1, count: phrase.count))
            string.letGo()
            XCTAssertNil(string.pointed)
        }
        XCTAssertLessThanOrEqual(beads(string).count, 74, "folded again")
    }

    func testAClickPlaysFromTheFirstWordOfItsBead() throws {
        let string = string(of: 6), window = NSWindow(contentRect: string.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = string
        var played: [Int] = []
        string.onPlay = { played.append($0) }
        for x in [30, 60] as [CGFloat] {
            string.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: NSPoint(x: x, y: 16), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            XCTAssertEqual(played.last, string.pointed?.beats.lowerBound)
        }
        XCTAssertEqual(Set(played).count, 2)
    }
}
