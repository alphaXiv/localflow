import Foundation
import XCTest
@testable import LocalFlow

private let revision = String(repeating: "a", count: 40)
private let manifest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  qwen/model.safetensors\n"

private func response(_ request: URLRequest, _ bytes: String, range: String? = nil) throws -> (URL, URLResponse) {
    let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try Data(bytes.utf8).write(to: file)
    let http = try XCTUnwrap(HTTPURLResponse(
        url: XCTUnwrap(request.url), statusCode: range == nil ? 200 : 206, httpVersion: nil,
        headerFields: range.map { ["Content-Range": $0] }
    ))
    return (file, http)
}

@MainActor
final class ModelsTests: XCTestCase {
    private let contents = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private var cache: URL { contents.appending(path: "Library/Application Support/LocalFlow/Models") }

    private func fixture(version: String = revision, hashes: String = manifest) throws {
        addTeardownBlock { [contents] in try? FileManager.default.removeItem(at: contents) }
        let resources = contents.appending(path: "Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let plist = try PropertyListEncoder().encode([
            "LocalFlowModelRepo": "test/local-flow", "LocalFlowModelRevision": version
        ])
        try plist.write(to: contents.appending(path: "Info.plist"))
        try Data(hashes.utf8).write(to: resources.appending(path: "models.sha256"))
    }

    func testBuildsWithTheSameWeightsShareAFolderAndOthersGetTheirOwn() async throws {
        try fixture()
        XCTAssertFalse(try Models.isAccepted(revision, contents: contents, cache: cache))
        let first = try await Models.install(contents: contents, cache: cache) { try response($0, "abc") } progress: { _ in }

        let newer = String(repeating: "b", count: 40)
        try fixture(version: newer)
        XCTAssertTrue(try Models.isAccepted(newer, contents: contents, cache: cache))
        let second = try await Models.install(contents: contents, cache: cache) { _ in
            throw URLError(.notConnectedToInternet)
        } progress: { _ in }
        XCTAssertEqual(first, second)

        try fixture(version: newer, hashes: manifest.replacingOccurrences(of: "model.", with: "other."))
        XCTAssertFalse(try Models.isAccepted(newer, contents: contents, cache: cache))
        let other = try await Models.install(contents: contents, cache: cache) { try response($0, "abc") } progress: { _ in }
        XCTAssertNotEqual(first, other)
        XCTAssertEqual(try Data(contentsOf: first.appending(path: "qwen/model.safetensors")), Data("abc".utf8))
    }

    func testTheBuildScriptFillsTheFolderTheAppLooksForAndNeverReplacesIt() async throws {
        try fixture(hashes: manifest + manifest.replacingOccurrences(of: "qwen", with: "whisper"))
        for folder in ["bin", "Resources/qwen", "Resources/whisper"] {
            try FileManager.default.createDirectory(at: contents.appending(path: folder), withIntermediateDirectories: true)
        }
        try Data("abc".utf8).write(to: contents.appending(path: "Resources/qwen/model.safetensors"))
        // The script ends where it would compile.
        let compiler = contents.path + "/bin/swift", compiles: Int32 = 42
        try Data("#!/bin/sh\nexit \(compiles)\n".utf8).write(to: URL(filePath: compiler))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: compiler)

        func build() throws -> Int32 {
            let script = Process()
            script.executableURL = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Scripts/build.sh")
            script.environment = ["HOME": contents.path, "PATH": "\(contents.path)/bin:/usr/bin:/bin",
                                  "LOCALFLOW_MODELS": contents.path + "/Resources"]
            script.standardOutput = FileHandle.nullDevice
            script.standardError = FileHandle.nullDevice
            try script.run()
            script.waitUntilExit()
            return script.terminationStatus
        }

        let weights = contents.appending(path: "Resources/whisper/model.safetensors")
        try Data("bad".utf8).write(to: weights)
        XCTAssertEqual(try build(), 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path), [])
        try Data("abc".utf8).write(to: weights)
        XCTAssertEqual(try build(), compiles)
        XCTAssertEqual(try build(), compiles)

        let root = try await Models.install(contents: contents, cache: cache) { _ in
            throw URLError(.notConnectedToInternet)
        } progress: { _ in }
        let installed = root.appending(path: "whisper/model.safetensors")
        XCTAssertEqual(try Data(contentsOf: installed), Data("abc".utf8))

        try Data("bad".utf8).write(to: installed)
        XCTAssertEqual(try build(), 1)
        XCTAssertEqual(try Data(contentsOf: installed), Data("bad".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path), [root.lastPathComponent])
    }

    func testResumeAfterInterruptionThenReopenOffline() async throws {
        try fixture()
        do {
            _ = try await Models.install(contents: contents, cache: cache) { request in
                XCTAssertEqual(request.url?.absoluteString, "https://huggingface.co/test/local-flow/resolve/\(revision)/qwen/model.safetensors")
                if request.value(forHTTPHeaderField: "Range")?.hasPrefix("bytes=0-") == true {
                    return try response(request, "ab", range: "bytes 0-1/3")
                }
                throw URLError(.networkConnectionLost)
            } progress: { _ in }
            XCTFail("Expected an interrupted download")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .networkConnectionLost)
        }
        // The folder an earlier version left behind looks the same, so it is finished too and never downloaded again.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path), [revision])
        XCTAssertTrue(try Models.isAccepted(revision, contents: contents, cache: cache))

        var progress: [Int] = []
        let root = try await Models.install(contents: contents, cache: cache) { request in
            XCTAssertTrue(request.value(forHTTPHeaderField: "Range")?.hasPrefix("bytes=2-") == true)
            return try response(request, "c", range: "bytes 2-2/3")
        } progress: { progress.append($0) }
        XCTAssertEqual(progress, [0, 2, 3], "It goes on from the bytes that were here")
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "qwen/model.safetensors")), Data("abc".utf8))

        let offline = try await Models.install(contents: contents, cache: cache) { _ in
            throw URLError(.notConnectedToInternet)
        } progress: { _ in }
        XCTAssertEqual(root, offline)
    }

    func testRejectWrongHashAndRepairCorruptCache() async throws {
        try fixture()
        let file = cache.appending(path: "\(revision)/qwen/model.safetensors")
        do {
            _ = try await Models.install(contents: contents, cache: cache) { try response($0, "bad") } progress: { _ in }
            XCTFail("Expected a checksum failure")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cannotDecodeContentData)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try Data("bad".utf8).write(to: file)
        let root = try await Models.install(contents: contents, cache: cache) { try response($0, "abc") } progress: { _ in }
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "qwen/model.safetensors")), Data("abc".utf8))
    }

    func testRetryDownloadsOnlyDamagedFiles() async throws {
        try fixture(hashes: manifest + manifest.replacingOccurrences(of: "qwen", with: "whisper"))
        let root = try await Models.install(contents: contents, cache: cache) { try response($0, "abc") } progress: { _ in }
        let damaged = root.appending(path: "whisper/model.safetensors")
        try Data("bad".utf8).write(to: damaged)

        var progress: [Int] = []
        let repaired = try await Models.install(contents: contents, cache: cache, checking: true) { request in
            XCTAssertTrue(request.url?.path.hasSuffix("whisper/model.safetensors") == true)
            return try response(request, "abc", range: "bytes 0-2/3")
        } progress: { progress.append($0) }
        XCTAssertEqual(progress, [0, 3, 3, 6])
        XCTAssertEqual(repaired, root)
        XCTAssertEqual(try Data(contentsOf: damaged), Data("abc".utf8))
    }

    func testTruncatedRangeIsNotAppended() async throws {
        try fixture()
        do {
            _ = try await Models.install(contents: contents, cache: cache) { request in
                try response(request, "a", range: "bytes 0-1/3")
            } progress: { _ in }
            XCTFail("Expected a truncated response")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .networkConnectionLost)
        }

        _ = try await Models.install(contents: contents, cache: cache) { request in
            XCTAssertTrue(request.value(forHTTPHeaderField: "Range")?.hasPrefix("bytes=0-") == true)
            return try response(request, "abc")
        } progress: { _ in }
    }

    func testRefuseMovingRevision() async throws {
        try fixture(version: "main")
        try await assertInvalidConfiguration()
    }

    func testRefuseTraversalBeforeAnyDownload() async throws {
        try fixture(hashes: manifest + manifest.replacingOccurrences(of: "qwen/", with: "../"))
        try await assertInvalidConfiguration()
    }

    private func assertInvalidConfiguration() async throws {
        do {
            _ = try await Models.install(contents: contents, cache: cache) { _ in
                XCTFail("Unexpected download")
                throw URLError(.badURL)
            } progress: { _ in }
            XCTFail("Expected invalid configuration")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadCorruptFile)
        }
    }
}
