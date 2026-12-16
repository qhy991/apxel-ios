import CryptoKit
import Foundation
import Testing

@testable import ApxelKit

@Suite("Model manifest and digest check")
struct DeploymentTests {
    @Test("The manifest holds the values computed from the files on disk on 2026-12-13")
    func manifestValues() throws {
        let entry = ModelManifest.miniCPM5_15B
        let chat = try #require(entry.chat)
        #expect(chat.weights.path == "MiniCPM5-15B-A2_5B-Q3_gud-LCO.gguf")
        #expect(chat.weights.bytes == 6_819_610_624)
        #expect(chat.weights.sha256 == "eaf2ebe86871055a18785b2dc2ab57879db6da36bf6d01bf0a5742aef5870e17")
        #expect(chat.tokenizer.bytes == 9_894_271)
        #expect(chat.tokenizer.sha256 == "3e065a558a034185fe299917b398685c1facd0169a9eea1e629eb30c171fed81")
        #expect(chat.chatTemplate.path == "chat_template.jinja")
        #expect(chat.chatTemplate.bytes == 5_862)
        #expect(chat.chatTemplate.sha256 == "f921403fdf57b3c8ee5bfef4c8ede0260a80c89e1e4f51b2bf13f5fbdf707a55")
        #expect(entry.files.map(\.role) == [.weights, .tokenizer, .chatTemplate])
        #expect(entry.purpose == .chat)
    }

    @Test("The speech model's manifest is the eight files measured on 2026-12-15")
    func speechManifestValues() {
        let entry = ModelManifest.qwen3TTS
        #expect(entry.purpose == .speech)
        // A speech model has no chat files, so nothing can open it as a chat.
        #expect(entry.chat == nil)
        #expect(entry.files.map(\.path) == [
            "config.json", "generation_config.json", "model.safetensors", "tokenizer_config.json",
            "merges.txt", "vocab.json", "speech_tokenizer/config.json",
            "speech_tokenizer/model.safetensors",
        ])
        #expect(entry.files.map(\.bytes) == [4_908, 245, 3_833_402_552, 7_344, 1_671_839,
                                            2_776_833, 2_336, 682_293_092])
        #expect(entry.files.first?.sha256 == "17a07f527a1c25ea30b4e023a184482a23d3e279d697b1dc81b1bde498d29cf9")
        #expect(entry.files.last?.sha256 == "836b7b357f5ea43e889936a3709af68dfe3751881acefe4ecf0dbd30ba571258")
        // Two files sit in a folder; nothing else does.
        #expect(entry.files.filter { $0.path.contains("/") }.count == 2)
        #expect(ModelManifest.all.count == 11)
        #expect(ModelManifest.defaultEntry(for: .speech)?.id == entry.id)
        #expect(ModelManifest.defaultEntry(for: .chat)?.id == ModelManifest.miniCPM5_15B.id)
    }

    @Test("SHA-256 of a file matches the published vectors")
    func sha256Vectors() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("apxelkit-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let empty = directory.appendingPathComponent("empty")
        try Data().write(to: empty)
        #expect(try FileDigest.sha256(of: empty)
            == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")

        let abc = directory.appendingPathComponent("abc")
        try Data("abc".utf8).write(to: abc)
        #expect(try FileDigest.sha256(of: abc)
            == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

        // Longer than one 4 MiB chunk, so the chunk loop is exercised.
        let long = directory.appendingPathComponent("long")
        try Data(repeating: 0x61, count: FileDigest.chunkBytes + 123_456).write(to: long)
        var expected = SHA256()
        expected.update(data: Data(repeating: 0x61, count: FileDigest.chunkBytes + 123_456))
        #expect(try FileDigest.sha256(of: long) == expected.finalize().hexString)
    }

    @Test("A receipt the earlier build wrote stays readable")
    func earlierReceiptStillDecodes() throws {
        // Before a file could sit in a folder, the app wrote this field as
        // `fileName`. A phone that holds that receipt must keep its model placed.
        let json = """
        {"modelId":"minicpm5-15b-a2.5b-q3-gud-lco","verifiedAt":"2026-12-14T00:00:00Z",
         "files":[{"fileName":"tokenizer.json","bytes":9894271,"sha256":"3e06","seconds":0.5}]}
        """
        let receipt = try JSONDecoder().decode(PlacementReceipt.self, from: Data(json.utf8))
        #expect(receipt.modelId == "minicpm5-15b-a2.5b-q3-gud-lco")
        #expect(receipt.files.first?.path == "tokenizer.json")
        #expect(receipt.files.first?.bytes == 9_894_271)

        // A receipt written now names the field `path`, and reads back the same.
        let current = PlacementReceipt(modelId: "m", verifiedAt: "2026-12-15T00:00:00Z",
                                       files: [FileVerification(path: "speech_tokenizer/model.safetensors",
                                                                bytes: 682_293_092, sha256: "83", seconds: 1.5)])
        let round = try JSONDecoder().decode(PlacementReceipt.self,
                                             from: JSONEncoder().encode(current))
        #expect(round.files.first?.path == "speech_tokenizer/model.safetensors")
    }

    @Test("A file of the wrong size is refused by its size and is not hashed")
    func wrongSizeIsNotHashed() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("apxelkit-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("MiniCPM5-15B-A2_5B-Q3_gud-LCO.gguf")
        try Data(repeating: 0, count: 470_000_000).write(to: file)

        let weights = try #require(ModelManifest.miniCPM5_15B.file(.weights))
        let report = try FileDigest.report(for: file, path: weights.path, expectedBytes: 6_819_610_624,
                                           expectedSha256: weights.sha256)
        #expect(report.verdict == .differs)
        #expect(report.actualBytes == 470_000_000)
        #expect(report.actualSha256 == DigestReport.notComputed)
        #expect(!report.wasHashed)
        #expect(report.explanation.contains("470000000"))
        #expect(report.explanation.contains("6819610624"))
        #expect(report.explanation.contains("-6349610624"))
    }

    @Test("A file of the right size and digest is accepted")
    func rightFileIsAccepted() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("apxelkit-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("tokenizer.json")
        try Data("abc".utf8).write(to: file)
        let report = try FileDigest.report(
            for: file, path: "tokenizer.json", expectedBytes: 3,
            expectedSha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(report.verdict == .matches)
    }

    @Test("One wrong file refuses the whole deployment")
    func oneWrongFileRefusesAll() throws {
        let good = DigestReport(path: "tokenizer.json", expectedBytes: 9_894_271, actualBytes: 9_894_271,
                                expectedSha256: "3e06", actualSha256: "3e06")
        let fossil = DigestReport(path: "MiniCPM5-15B-A2_5B-Q3_gud-LCO.gguf",
                                  expectedBytes: 6_819_610_624, actualBytes: 470_000_000,
                                  expectedSha256: "eaf2", actualSha256: DigestReport.notComputed)
        let entry = ModelManifest.miniCPM5_15B
        let weights = try #require(entry.file(.weights))
        let tokenizer = try #require(entry.file(.tokenizer))
        let checks = [FileCheck(file: weights, report: fossil), FileCheck(file: tokenizer, report: good)]
        let state = Deployment.state(checks: checks)
        #expect(state.isRefused)
        #expect(!state.isPlaced)
        #expect(Deployment.reasons(checks: checks).count == 1)
        let allGood = entry.files.map { FileCheck(file: $0, report: good) }
        #expect(Deployment.state(checks: allGood) == .verifying(allGood))
    }
}

@Suite("Launch arguments for an import")
struct ImportArgumentTests {
    @Test("Without --import nothing is asked for, whatever else was passed")
    func absent() {
        #expect(ImportArguments(["--tab", "Chat"]) == .absent)
        #expect(ImportArguments(["--measure", "--run", "x", "--import"])
            == .invalid("--import needs the name of a folder in Documents"))
    }

    @Test("The folder is named, not a path")
    func names() {
        for bad in ["", "../escape", "With Upper", "a/b", "a b", String(repeating: "a", count: 65)] {
            #expect(ImportArguments(["--import", bad])
                == .invalid("--import takes 1 to 64 lowercase letters, digits and dashes, and no path"))
        }
        #expect(ImportArguments(["--import", "incoming"]) == .folder("incoming"))
    }
}

@Suite("Placement ledger")
struct PlacementLedgerTests {
    @Test("The loader's counters become sourced bytes")
    func fromOpen() throws {
        let ledger = PlacementLedger.fromOpen(
            fileBytes: 6_819_610_624, mappedBytes: 6_710_886_400, copiedBytes: 0,
            footprintBytes: 1_116_948_480, externalBytes: 536_870_912, pageIns: 15,
            mappingLine: "6.25 GiB of K-quant weights mapped from the GGUF, 0.00 GiB copied")
        #expect(ledger.mapped.bytes == 6_710_886_400)
        #expect(ledger.mapped.source == .loaderMappingLine)
        #expect(ledger.loaderSaysNothingCopied)
        #expect(ledger.footprint.source == .physFootprint)
        #expect(ledger.pageIns?.source == .pageInCount)
        let ratio = try #require(ledger.footprintOfMapped)
        #expect(abs(ratio - 1_116_948_480.0 / 6_710_886_400.0) < 1e-12)
    }

    @Test("Without a mapping line nothing is reported as copied")
    func noMappingLine() {
        let ledger = PlacementLedger.fromOpen(
            fileBytes: 6_819_610_624, mappedBytes: -1, copiedBytes: -1,
            footprintBytes: 0, externalBytes: 0, pageIns: nil, mappingLine: nil)
        #expect(!ledger.loaderSaysNothingCopied)
        #expect(ledger.footprintOfMapped == nil)
        #expect(ledger.copied.bytes == -1)
        if case .notMeasured = ledger.copied.source {} else {
            Issue.record("copied must be recorded as not measured")
        }
    }
}
