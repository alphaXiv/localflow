import XCTest
@testable import LocalFlow

@MainActor
final class OpenCopyTests: XCTestCase {
    private var steps: [String] = []

    /// Takes a moment to quit once it is asked, unless it `refuses`.
    private func copy(_ name: String, build: String = "30", inApplications: Bool = false, opened: Double = 0, pid: pid_t = 1,
                      refuses: Bool = false) -> OpenCopy {
        var hasQuit = false
        return OpenCopy(build: build, isInApplications: inApplications, opened: Date(timeIntervalSince1970: opened), pid: pid, quit: {
            self.steps.append("\(name) asked")
            guard !refuses else { return }
            Task {
                try? await Task.sleep(for: .milliseconds(120))
                self.steps.append("\(name) gone")
                hasQuit = true
            }
        }, hasQuit: { hasQuit })
    }

    func testAHigherBuildTakesOverOnceTheOthersAreGone() async {
        let refusal = await copy("new", build: "100", opened: 9).makeRoom(among: [
            copy("old", build: "30", inApplications: true), copy("older", build: "9")
        ])
        XCTAssertNil(refusal)
        XCTAssertEqual(steps.sorted(), ["old asked", "old gone", "older asked", "older gone"])
    }

    func testALowerBuildLeavesTheOthersAlone() async {
        let refusal = await copy("old", build: "9", inApplications: true, opened: 9).makeRoom(among: [
            copy("new", build: "30"), copy("older", build: "8")
        ])
        XCTAssertEqual(refusal, .alreadyOpen)
        XCTAssertEqual(steps, [])
    }

    func testOfEqualBuildsTheOneInApplicationsStays() async {
        let installed = copy("installed", inApplications: true, opened: 9), image = copy("disk image", opened: 1)
        let imageRefusal = await image.makeRoom(among: [installed])
        XCTAssertEqual(imageRefusal, .alreadyOpen)
        let installedRefusal = await installed.makeRoom(among: [image])
        XCTAssertNil(installedRefusal)
        XCTAssertEqual(steps, ["disk image asked", "disk image gone"])
    }

    func testOtherwiseTheFirstOneStaysEvenIfBothOpenAtOnce() async {
        for (first, second) in [(copy("first", opened: 1, pid: 8), copy("second", opened: 2, pid: 7)),
                                (copy("first", pid: 7), copy("second", pid: 8))] {
            steps = []
            async let one = first.makeRoom(among: [second])
            async let two = second.makeRoom(among: [first])
            let refusals = await (one, two)
            XCTAssertNil(refusals.0)
            XCTAssertEqual(refusals.1, .alreadyOpen)
            XCTAssertEqual(steps, ["second asked", "second gone"])
        }
    }

    func testOneThatStaysOpenIsAskedOnceAndThenLeftAlone() async {
        let refusal = await copy("new", build: "31").makeRoom(among: [copy("old", refuses: true)], patience: .milliseconds(200))
        XCTAssertEqual(refusal, .stillOpen)
        XCTAssertEqual(steps, ["old asked"])
    }

    func testOneThatWasAlreadyQuittingDoesNotTurnTheNextAway() async {
        let last = copy("last", opened: 1)
        last.quit()
        let refusal = await copy("next", opened: 2).makeRoom(among: [last])
        XCTAssertNil(refusal)
        XCTAssertEqual(steps, ["last asked", "last gone"])
    }
}
