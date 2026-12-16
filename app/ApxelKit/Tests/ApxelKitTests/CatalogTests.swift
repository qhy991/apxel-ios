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
                let repo = try #require(entry.repository(for: file.role))
                #expect(repo.revision.count == 40)
                #expect(repo.url(for: file).absoluteString == "https://huggingface.co/\(repo.name)/resolve/\(repo.revision)/\(file.path)")
                #expect(file.bytes > 0 && file.sha256.count == 64 && file.sha256.allSatisfy(\.isHexDigit))
            }
        }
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
