import CryptoKit
import Foundation

enum Models {
    static let cache = URL.applicationSupportDirectory.appending(path: "LocalFlow/Models")
    static let session = URLSession(configuration: .ephemeral, delegate: HTTPSOnly(), delegateQueue: nil)

    /// Every build with the same list of checksums uses this folder. It appears once all its files have passed.
    private static func folder(contents: URL, cache: URL) throws -> URL {
        cache.appending(path: try checksum(contents.appending(path: "Resources/models.sha256")))
    }

    /// Only an accepted download or `Scripts/build.sh` creates these folders.
    static func isAccepted(_ revision: String, contents: URL, cache: URL = cache) throws -> Bool {
        let folders = [try folder(contents: contents, cache: cache), cache.appending(path: revision)]
        return folders.contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// With `checking`, files that were ready are checked again, and only damaged ones are downloaded.
    static func install(
        contents: URL, cache: URL = cache, checking: Bool = false,
        download: @Sendable (URLRequest) async throws -> (URL, URLResponse) = { try await session.download(for: $0) },
        progress: @MainActor @Sendable (Double) -> Void
    ) async throws -> URL {
        let manager = FileManager.default
        let folder = try folder(contents: contents, cache: cache)
        let isReady = manager.fileExists(atPath: folder.path)
        if isReady, !checking { return folder }

        let info = try Data(contentsOf: contents.appending(path: "Info.plist"))
        let manifest = try String(contentsOf: contents.appending(path: "Resources/models.sha256"), encoding: .utf8)
        guard let keys = try PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any],
              let repo = keys["LocalFlowModelRepo"] as? String,
              repo.wholeMatch(of: /[A-Za-z0-9_-]+\/[A-Za-z0-9_-][A-Za-z0-9._-]*/) != nil,
              let revision = keys["LocalFlowModelRevision"] as? String,
              revision.wholeMatch(of: /[a-fA-F0-9]{40}/) != nil,
              let source = URL(string: "https://huggingface.co/\(repo)/resolve/\(revision)/")
        else { throw CocoaError(.fileReadCorruptFile) }

        let root = cache.appending(path: revision)
        let entry = /([0-9a-f]{64})  ((?:[A-Za-z0-9_-][A-Za-z0-9._-]*\/)*[A-Za-z0-9_-][A-Za-z0-9._-]*)/
        var paths = Set<String>()
        let files = try manifest.split(whereSeparator: \.isNewline).map { line in
            guard let match = line.wholeMatch(of: entry),
                  paths.insert(match.2.lowercased()).inserted
            else { throw CocoaError(.fileReadCorruptFile) }
            return (String(match.1), String(match.2))
        }
        guard !files.isEmpty else { throw CocoaError(.fileReadCorruptFile) }

        if isReady {
            try? manager.removeItem(at: root)
            try manager.moveItem(at: folder, to: root)
        }
        for (index, (digest, path)) in files.enumerated() {
            try Task.checkCancellation()
            await progress(Double(index) / Double(files.count))

            let file = root.appending(path: path)
            if manager.fileExists(atPath: file.path) {
                if try checksum(file) == digest { continue }
                try manager.removeItem(at: file)
            }

            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let partial = file.appendingPathExtension("partial")
            try await fetch(source.appending(path: path), into: partial, download: download) { fraction in
                await progress((Double(index) + fraction) / Double(files.count))
            }
            guard try checksum(partial) == digest else {
                try manager.removeItem(at: partial)
                throw URLError(.cannotDecodeContentData)
            }
            try manager.moveItem(at: partial, to: file)
        }

        try manager.moveItem(at: root, to: folder)
        await progress(1)
        return folder
    }

    private static func checksum(_ file: URL) throws -> String {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var hash = SHA256()
        while let block = try input.read(upToCount: 4 * 1024 * 1024) {
            try Task.checkCancellation()
            hash.update(data: block)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func fetch(
        _ url: URL, into partial: URL,
        download: @Sendable (URLRequest) async throws -> (URL, URLResponse),
        progress: (Double) async -> Void
    ) async throws {
        let manager = FileManager.default
        if !manager.fileExists(atPath: partial.path) {
            try Data().write(to: partial)
        }
        let output = try FileHandle(forWritingTo: partial)
        defer { try? output.close() }
        var offset = try output.seekToEnd()

        // Commit complete ranges to disk so a retry survives quitting the app.
        while true {
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue("bytes=\(offset)-\(offset + 32 * 1024 * 1024 - 1)", forHTTPHeaderField: "Range")
            let (chunk, response) = try await download(request)
            defer { try? manager.removeItem(at: chunk) }
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if http.statusCode == 200 {
                try manager.removeItem(at: partial)
                try manager.moveItem(at: chunk, to: partial)
                return
            }
            if http.statusCode == 416, offset > 0 {
                if http.value(forHTTPHeaderField: "Content-Range") == "bytes */\(offset)" { return }
                try output.truncate(atOffset: 0)
                offset = 0
                continue
            }
            guard http.statusCode == 206,
                  let header = http.value(forHTTPHeaderField: "Content-Range"),
                  let range = header.wholeMatch(of: /bytes (\d+)-(\d+)\/(\d+)/),
                  UInt64(range.1) == offset, let end = UInt64(range.2), let total = UInt64(range.3),
                  end >= offset, end < total
            else { throw URLError(.badServerResponse) }

            let data = try Data(contentsOf: chunk, options: .alwaysMapped)
            guard data.count == end - offset + 1 else { throw URLError(.networkConnectionLost) }
            try output.write(contentsOf: data)
            offset = end + 1
            if offset == total { return }
            await progress(Double(offset) / Double(total))
        }
    }

    final class HTTPSOnly: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            request.url?.scheme == "https" ? request : nil
        }
    }
}
