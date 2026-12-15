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
    private var cache: URL { contents.appending(path: "cache") }

    private func fixture(version: String = revision, hashes: String = manifest) throws {
        addTeardownBlock { [contents] in try FileManager.default.removeItem(at: contents) }
        let resources = contents.appending(path: "Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let plist = try PropertyListEncoder().encode([
            "LocalFlowModelRepo": "test/local-flow", "LocalFlowModelRevision": version
        ])
        try plist.write(to: contents.appending(path: "Info.plist"))
        try Data(hashes.utf8).write(to: resources.appending(path: "models.sha256"))
    }

    func testBundledModelsNeedNoMetadata() async throws {
        let bundled = contents.appending(path: "Resources/Models")
        try FileManager.default.createDirectory(at: bundled, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: contents) }
        let root = try await Models.prepare(contents: contents) { XCTAssertEqual($0, 1) }
        XCTAssertEqual(root.path, bundled.path)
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

        var progress: [Double] = []
        let root = try await Models.install(contents: contents, cache: cache) { request in
            XCTAssertTrue(request.value(forHTTPHeaderField: "Range")?.hasPrefix("bytes=2-") == true)
            return try response(request, "c", range: "bytes 2-2/3")
        } progress: { progress.append($0) }
        XCTAssertEqual(progress.first, 0)
        XCTAssertEqual(progress.last, 1)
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
        _ = try await Models.install(contents: contents, cache: cache) { try response($0, "abc") } progress: { _ in }
        XCTAssertEqual(try Data(contentsOf: file), Data("abc".utf8))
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
