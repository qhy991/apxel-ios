import Foundation
import Testing
@testable import ApxelKit

struct CatalogTests {
    @Test func pinnedCatalog() throws {
        #expect(Set(ModelManifest.all.map(\.id)).count == ModelManifest.all.count)
        for entry in ModelManifest.all {
            if entry.purpose == .chat { #expect(entry.chat != nil) }
            #expect(Set(entry.files.map(\.path)).count == entry.files.count)
            for file in entry.files {
                let repo = entry.repository(for: file.role)
                let backup = try #require(entry.repository(for: file.role, provider: .huggingFace))
                if entry == ModelManifest.botPsy {
                    #expect(repo == nil)
                    #expect(backup.name == "qvac/BotPsy-0.8B")
                } else {
                    let primary = try #require(repo)
                    #expect(primary.provider == .modelScope)
                    #expect(primary.name == backup.name && primary.revision != backup.revision)
                }
                for source in [repo, backup].compactMap({ $0 }) {
                    #expect(source.revision.count == 40 && source.revision.allSatisfy(\.isHexDigit))
                    let base = source.provider == .modelScope ? "https://modelscope.cn/models" : "https://huggingface.co"
                    #expect(source.page.absoluteString == "\(base)/\(source.name)")
                    #expect(source.url(for: file).absoluteString == "\(base)/\(source.name)/resolve/\(source.revision)/\(file.path)")
                }
                #expect(file.bytes > 0 && file.sha256.count == 64 && file.sha256.allSatisfy(\.isHexDigit))
            }
        }
    }

    @Test func acceptsOnlyMatchingByteRanges() throws {
        let url = try #require(ModelManifest.qwen3_06B.repository()?.page)
        func offset(_ status: Int, _ range: String?) throws -> Int64 {
            let headers = range.map { ["Content-Range": $0] }
            let response = try #require(HTTPURLResponse(url: url, statusCode: status,
                                                       httpVersion: nil, headerFields: headers))
            return try HostedDownload.writeOffset(for: response, requested: 12, expected: 32)
        }
        #expect(try offset(200, nil) == 0)
        for status in [200, 206] {
            #expect(try offset(status, "bytes 12-31/32") == 12)
            #expect(throws: URLError.self) { try offset(status, "bytes 11-31/32") }
            #expect(throws: URLError.self) { try offset(status, "bytes 12-30/32") }
        }
        #expect(throws: URLError.self) { try offset(206, nil) }
        #expect(throws: ImportError.httpStatus(403)) { try offset(403, nil) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["APXEL_LIVE_DOWNLOAD"] == "1"))
    func liveSwitchProvider() async throws {
        let store = ModelStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: store.root) }
        let model = ModelManifest.qwen3_06B
        let file = try #require(model.files.first { $0.path == "config.json" })
        let entry = ModelEntry(id: model.id, displayName: "fixture", purpose: .chat, files: [file])
        let url = try #require(entry.repository(provider: .huggingFace)?.url(for: file))
        let (data, _) = try await URLSession.shared.data(from: url)
        #expect(Int64(data.count) == file.bytes)
        try FileManager.default.createDirectory(at: store.staging(entry), withIntermediateDirectories: true)
        try data.prefix(123).write(to: store.stagedURL(entry, file))
        let outcome = try await Deployment.importModel(entry, from: .hosted(cellular: false), store: store) { _ in }
        #expect(outcome.state.isPlaced)
        #expect(try Data(contentsOf: store.fileURL(entry, file)) == data)
    }

    @Test func classificationInput() throws {
        for model in [ModelManifest.d3, ModelManifest.clef] {
            let input = try #require(Classification(entry: model, text: "Hello", labels: " Zeta \nAlpha"))
            #expect(input.labels == ["Zeta", "Alpha"])
            let json = try JSONSerialization.jsonObject(with: Data(input.json.utf8)) as? [String: Any]
            #expect(json?[model == ModelManifest.d3 ? "question" : "questions"] != nil)
            #expect(input.json.contains("\"A\":\"Zeta\""))
            #expect(Classification(entry: model, text: " ", labels: "x\ny") == nil)
            #expect(Classification(entry: model, text: "OK", labels: "x\nx") == nil)
        }
    }

    @Test func clefUnpacksVerifiedImageProcessor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModelStore(root: root.appendingPathComponent("models"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = root.appendingPathComponent("processor_config.json")
        let data = Data(#"{"image_processor":{"patch_size":16}}"#.utf8)
        try data.write(to: config)
        let file = ModelFile(role: .config, path: config.lastPathComponent, bytes: Int64(data.count),
                             sha256: try FileDigest.sha256(of: config))
        let entry = ModelEntry(id: ModelManifest.clef.id, displayName: "test", purpose: .classification, files: [file])
        let outcome = try await Deployment.importModel(entry, from: .folder(root), store: store) { _ in }
        #expect(outcome.state.isPlaced && store.isPlaced(entry))
        let image = try Data(contentsOf: store.home(entry).appendingPathComponent("preprocessor_config.json"))
        #expect(try JSONDecoder().decode([String: Int].self, from: image) == ["patch_size": 16])
    }

    @Test func resumeRechecksCompleteFiles() async throws {
        let store = ModelStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: store.root) }
        let file = ModelFile(role: .config, path: "config.json", bytes: 3,
                             sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let entry = ModelEntry(id: ModelManifest.qwen3_06B.id, displayName: "fixture", purpose: .chat, files: [file])
        for value in ["abc", "abc", "bad"] {
            try FileManager.default.createDirectory(at: store.staging(entry), withIntermediateDirectories: true)
            try Data(value.utf8).write(to: store.stagedURL(entry, file))
            #expect(store.partialBytes(entry) == 3)
            let outcome = try await Deployment.importModel(entry, from: .hosted(cellular: false), store: store) { _ in }
            #expect(outcome.state.isPlaced == (value == "abc"))
            #expect(store.partialBytes(entry) == 0)
            #expect(try Data(contentsOf: store.fileURL(entry, file)) == Data("abc".utf8))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["APXEL_LIVE_DOWNLOAD"] == "1"))
    func livePauseAndResume() async throws {
        let store = ModelStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: store.root) }
        // Exercise real CDN redirects and Range requests with the 11 MB tokenizer.
        let qwen = ModelManifest.qwen3_06B
        let file = try #require(qwen.file(.tokenizer))
        let entry = ModelEntry(id: qwen.id, displayName: "network fixture", purpose: .chat, files: [file])
        let first = Task {
            try await Deployment.importModel(entry, from: .hosted(cellular: false), store: store) { _ in }
        }
        for _ in 0..<600 {
            if (FileDigest.size(of: store.stagedURL(entry, file)) ?? 0) > 100_000 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        first.cancel()
        if case .failure(let error) = await first.result, (error as? URLError)?.code != .cancelled,
           !(error is CancellationError) { throw error }
        #expect(store.partialBytes(entry) > 100_000 && !store.isPlaced(entry))
        let result = try await Deployment.importModel(entry, from: .hosted(cellular: false), store: store) { _ in }
        #expect(result.state.isPlaced && store.isPlaced(entry))
    }
}

extension CatalogTests {
    @Test func omniDownloadsVerifiedProjectorAndTokenizer() throws {
        let model = try #require(ModelManifest.defaultEntry(for: .omni))
        #expect(model.chat == nil)
        #expect(model.totalBytes == 1_409_125_434)
        #expect(model.files.map(\.role) == [.weights, .projector, .tokenizer])
        for provider in DownloadProvider.allCases {
            let project = try #require(model.repository(for: .projector, provider: provider))
            let tokenizer = try #require(model.repository(for: .tokenizer, provider: provider))
            #expect(project.name == "LiquidAI/LFM3-Omni-2B-GGUF")
            #expect(tokenizer.name == "LiquidAI/LFM3-Omni-2B-MLX-4bit")
            #expect(project.revision == model.repository(provider: provider)?.revision)
            #expect(project.revision != tokenizer.revision)
        }
    }
}
