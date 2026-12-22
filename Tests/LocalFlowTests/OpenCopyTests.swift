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

    private func isAlone(_ copy: OpenCopy, among others: [OpenCopy], patience: Duration = .seconds(5)) async -> Bool {
        await copy.makeRoom(among: others, patience: patience) { self.steps.append("says \($0)") }
    }

    func testAHigherBuildTakesOverOnceTheOthersAreGone() async {
        let isAlone = await isAlone(copy("new", build: "100", opened: 9), among: [
            copy("old", build: "30", inApplications: true), copy("older", build: "9")
        ])
        XCTAssertTrue(isAlone)
        XCTAssertEqual(steps.sorted(), ["old asked", "old gone", "older asked", "older gone"])
    }

    func testALowerBuildLeavesTheOthersAlone() async {
        let isAlone = await isAlone(copy("old", build: "9", inApplications: true, opened: 9), among: [
            copy("new", build: "30"), copy("older", build: "8")
        ])
        XCTAssertFalse(isAlone)
        XCTAssertEqual(steps, ["says alreadyOpen"])
    }

    func testOfEqualBuildsTheOneInApplicationsStays() async {
        let installed = copy("installed", inApplications: true, opened: 9), image = copy("disk image", opened: 1)
        let isImageAlone = await isAlone(image, among: [installed])
        XCTAssertFalse(isImageAlone)
        let isInstalledAlone = await isAlone(installed, among: [image])
        XCTAssertTrue(isInstalledAlone)
        XCTAssertEqual(steps, ["says alreadyOpen", "disk image asked", "disk image gone"])
    }

    func testOtherwiseTheFirstOneStaysEvenIfBothOpenAtOnce() async {
        for (first, second) in [(copy("first", opened: 1, pid: 8), copy("second", opened: 2, pid: 7)),
                                (copy("first", pid: 7), copy("second", pid: 8))] {
            steps = []
            let other = Task { await isAlone(second, among: [first]) }
            let isFirstAlone = await isAlone(first, among: [second]), isSecondAlone = await other.value
            XCTAssertTrue(isFirstAlone)
            XCTAssertFalse(isSecondAlone)
            XCTAssertEqual(steps, ["second asked", "second gone", "says alreadyOpen"])
        }
    }

    func testOneThatStaysOpenIsAskedOnceAndThenLeftAlone() async {
        let isAlone = await isAlone(copy("new", build: "31"), among: [copy("old", refuses: true)], patience: .milliseconds(200))
        XCTAssertFalse(isAlone)
        XCTAssertEqual(steps, ["old asked", "says stillOpen"])
    }

    func testOneThatWasAlreadyQuittingDoesNotTurnTheNextAway() async {
        let last = copy("last", opened: 1)
        last.quit()
        let isAlone = await isAlone(copy("next", opened: 2), among: [last])
        XCTAssertTrue(isAlone)
        XCTAssertEqual(steps, ["last asked", "last gone"])
    }

    func testOneThatQuitsWhileTheAlertIsOpenMakesRoomAfterAll() async {
        var hasQuit = false
        let other = OpenCopy(build: "31", isInApplications: true, opened: .now, pid: 1, quit: {}, hasQuit: { hasQuit })
        let isAlone = await copy("new", build: "30").makeRoom(among: [other]) { _ in hasQuit = true }
        XCTAssertTrue(isAlone)
    }
}
