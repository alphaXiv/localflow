import Foundation
import CoreMedia
import XCTest
@testable import LocalFlow

final class SavedDictationTests: XCTestCase {
    func testEditsAreSplitIntoTheStretchesThatChanged() {
        let cases: [(String, String, [Change])] = [
            ("open the clod console now", "Open the cloud console now.", [
                Change(at: 0, from: "open", to: "Open"), Change(at: 9, from: "clod", to: "cloud"), Change(at: 22, from: "now", to: "now."),
            ]),
            // Hyphens, spacing and line breaks are the writer's to choose.
            ("please follow up today thanks", "please follow-up today\n\nthanks", [
                Change(at: 7, from: "follow up", to: "follow-up"), Change(at: 22, from: " ", to: "\n\n"),
            ]),
            ("I really think so", "I think so 👍", [Change(at: 2, from: "really ", to: ""), Change(at: 17, from: "", to: " 👍")]),
            ("👍 send the bill", "👍 pay it", [Change(at: 2, from: "send the bill", to: "pay it")]),
        ]
        for (wrote, after, expected) in cases {
            let changes = Change.between(wrote, after)
            XCTAssertEqual(changes, expected)

            var text = Array(wrote.unicodeScalars)
            for change in changes.reversed() {
                text.replaceSubrange(change.at..<(change.at + change.from.unicodeScalars.count), with: change.to.unicodeScalars)
            }
            XCTAssertEqual(text, Array(after.unicodeScalars))
        }
    }

    func testOnlyTheRecordingMakesAFix() {
        let kind = { (from: String, to: String, heard: Change.Heard?) in Change(at: 0, from: from, to: to, heard: heard).kind }
        let better = Change.Heard(wrote: -0.8, changed: -0.3), worse = Change.Heard(wrote: -0.3, changed: -0.8)
        XCTAssertEqual(kind("follow up", "Follow-up", nil), .spelling)
        XCTAssertEqual(kind("cash", "cache", better), .fix)
        XCTAssertEqual(kind("cash", "cache", worse), .unsure)
        XCTAssertEqual(kind("cash", "cache", nil), .unsure)
        XCTAssertEqual(kind("great", "terrible idea", worse), .reworded)
        XCTAssertEqual(kind("great", "terrible idea", nil), .reworded)
    }

    func testAnotherReadingStartsWithASmallLetterWhereThePhraseDoes() {
        let cases = [("So that it matches.", "I like it, so that it matches.", ["though", "I", "Sothis"]),
                     ("So that it matches.", "I like it. So that it matches.", ["Though", "I", "Sothis"]),
                     ("iPhones too.", "I like it. iPhones too.", ["Though", "I", "Sothis"]),
                     ("Clara too.", "I like it, Clara too.", ["Though", "I", "Sothis"])]
        for (second, wrote, readings) in cases {
            let phrases = ["I like it.", second].map { Recognizer.Phrase(samples: 1, text: $0, candidates: []) }
            let row = SavedDictation(box: UUID(), at: .now, app: nil, audio: .init(), phrases: phrases, wrote: wrote)
            let context = DictationWords.Context(beforeCaret: row.sentence(before: 1))
            XCTAssertEqual(["Though", "I", "sothis"].map { DictationWords(["Sothis"]).format($0, after: context) }, readings, wrote)
        }
    }

    func testPhrasesAreFoundAfterTheListOfWordsChangedThem() async {
        let phrases = ["I moved quill", "pad to the bright box.", "Then lunch,", "at the peer."].enumerated().map {
            Recognizer.Phrase(samples: $0 + 1, text: $1, candidates: [])
        }
        let wrote = DictationWords(["QuillPad", "BrightBox"]).format(phrases.map(\.text).joined(separator: " "))
        XCTAssertEqual(wrote, "I moved QuillPad to the BrightBox. Then lunch, at the peer.")
        var row = SavedDictation(box: UUID(), at: .now, app: nil, audio: .init(), phrases: phrases, wrote: wrote)
        XCTAssertEqual(row.spans.map { String(wrote[$0.words]) }, ["I moved Quill", "Pad to the BrightBox.", "Then lunch,", "at the peer."])
        XCTAssertEqual(row.spans.map(\.samples), [0..<1, 1..<3, 3..<6, 6..<10])

        row.changes = Change.between(wrote, "I moved QuillPad to the BrightBox. Then lunch, at the pier.")
        await row.weigh((0..<10).map(Float.init)) { samples, texts in
            XCTAssertEqual(samples, [6, 7, 8, 9])
            XCTAssertEqual(texts, ["at the peer.", "at the pier."])
            return [-1, -0.5]
        }
        XCTAssertEqual(row.changes.map(\.kind), [.fix])
    }

    func testDoubtsPointAtTheWordsAsShown() {
        let phrases = ["“Open bright box,” I said.", "Send it to C++ people, now"].map {
            Recognizer.Phrase(samples: 1, text: $0, candidates: [])
        }
        let wrote = DictationWords(["BrightBox"]).format(phrases.map(\.text).joined(separator: " "), lowercase: true)
        XCTAssertEqual(wrote, "“open BrightBox,” i said. send it to c++ people, now")
        let row = SavedDictation(box: UUID(), at: .now, app: nil, audio: .init(), phrases: phrases, wrote: wrote)

        func ask(_ places: [(from: Int, to: Int, words: String)], on phrase: Int) -> [(doubt: Doubt, place: NSRange, guess: Int)] {
            row.questions(in: .init(heard: [:], doubts: places.map {
                .init(start: $0.from, end: $0.to, readings: [.init(text: $0.words, who: ["whisper"], gap: nil)])
            }), on: phrase)
        }
        let asked = ask([(1, 5, "hope"), (13, 16, "fox")], on: 0) + ask([(8, 14, "to see"), (21, 21, "right"), (23, 26, "not now")], on: 1)
        XCTAssertEqual(asked.map(\.doubt.shown), ["open", "Box", "to c++", "", "now"])
        XCTAssertEqual(asked.map(\.doubt.at), [1, 12, 34, 47, 49])
        XCTAssertEqual(asked.map(\.doubt.asked), [["hope", "open"], ["Box", "fox"], ["c++", "see"], ["right", ""], ["not", ""]],
                       "only what differs, in the order of the alphabet")
        XCTAssertEqual(asked.map(\.guess), [1, 0, 0, 1, 1])
        XCTAssertEqual(asked.map { (wrote as NSString).substring(with: $0.place) }, ["open", "Box", "c++", "", ""])
        XCTAssertEqual(asked.last?.place.location, (wrote as NSString).range(of: "now").location)
    }

    func testADoubtPastTheEndOfTheTextStopsThere() {
        let row = SavedDictation(box: UUID(), at: .now, app: nil, audio: .init(), phrases: [.init(samples: 1, text: "bring a coat today", candidates: [])],
                                 wrote: "bring a coat")
        let asked = row.questions(in: .init(heard: [:], doubts: [.init(start: 13, end: 18, readings: [.init(text: "to stay", who: ["whisper"], gap: nil)])]), on: 0)
        XCTAssertEqual(asked.map(\.place), [NSRange(location: 12, length: 0)])
    }

    func testTheQuestionIsAboutWhisperOrTheClosestCandidate() {
        let row = SavedDictation(box: UUID(), at: .now, app: nil, audio: .init(), phrases: [.init(samples: 1, text: "bring a coat", candidates: [])],
                                 wrote: "bring a coat")
        func asked(_ readings: [Recognizer.Reading]) -> [String]? {
            row.questions(in: .init(heard: [:], doubts: [.init(start: 8, end: 12, readings: readings)]), on: 0).first?.doubt.asked
        }
        let far = Recognizer.Reading(text: "goat", who: ["qwen"], gap: 0.08)
        let near = Recognizer.Reading(text: "boat", who: ["qwen"], gap: 0.02)
        XCTAssertEqual(asked([far, near]), ["boat", "coat"])
        XCTAssertEqual(asked([far, near, .init(text: "code", who: ["whisper"], gap: nil)]), ["coat", "code"])
    }

    func testSavingClosesAFolderThatWasOpenToOthers() throws {
        let files = FileManager.default
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString), rows = folder.appending(path: "dictations.jsonl")
        defer { try? files.removeItem(at: folder) }
        try files.createDirectory(at: folder.appending(path: "audio"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try Data().write(to: rows)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: rows.path)

        let row = SavedDictation(box: UUID(), at: .now, app: nil, audio: .init(), phrases: [], wrote: "Hello.")
        try row.save([0], to: folder)
        let permissions = try [folder, folder.appending(path: "audio"), rows, folder.appending(path: row.recordings[0].audio)].map {
            try files.attributesOfItem(atPath: $0.path)[.posixPermissions] as? Int
        }
        XCTAssertEqual(permissions, [0o700, 0o700, 0o600, 0o600])
    }

    func testARowSaysHowLongAfterTheKeyTheSoundCame() throws {
        func saved(_ samples: [Float], pressed: CMTime) throws -> [String: Any] {
            let audio = Microphone.Audio(samples: samples, start: CMTime(value: 1_025, timescale: 100), pressed: pressed)
            let row = SavedDictation(box: UUID(), at: .now, app: nil, audio: audio, phrases: [], wrote: "Hello.")
            return try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any])
        }
        let asleep = [Float](repeating: 0, count: 1_600), pressed = CMTime(value: 10, timescale: 1)
        XCTAssertEqual(try XCTUnwrap(saved(asleep + [0.5], pressed: pressed)["soundAfter"] as? Double), 0.35, accuracy: 0.001)
        XCTAssertNil(try saved(asleep, pressed: pressed)["soundAfter"])
        XCTAssertNil(try saved(asleep + [0.5], pressed: .invalid)["soundAfter"], "Started from the menu")
    }

    func testEachChangeIsWeighedAgainstItsOwnPhrase() async {
        let phrases = ["Hello there.", "", "Meet me at the peer."].enumerated().map {
            Recognizer.Phrase(samples: 2, text: $1, candidates: [])
        }
        var row = SavedDictation(box: UUID(), at: .now, app: nil, audio: .init(), phrases: phrases, wrote: "hello there. meet me at the peer.")
        row.changes = Change.between(row.wrote, "Hello there. meet me at the pier.")
        await row.weigh([1, 1, 2, 2, 3, 3]) { samples, texts in
            XCTAssertEqual(samples, [3, 3])
            XCTAssertEqual(texts, ["meet me at the peer.", "meet me at the pier."])
            return [-1, -0.5]
        }
        XCTAssertEqual(row.changes.map(\.kind), [.spelling, .fix])
    }
}
