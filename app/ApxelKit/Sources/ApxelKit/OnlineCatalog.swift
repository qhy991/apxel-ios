import Foundation

public enum DownloadProvider: String, CaseIterable, Sendable {
    case modelScope = "ModelScope"
    case huggingFace = "Hugging Face"

    fileprivate var base: URL {
        switch self {
        case .modelScope: URL(string: "https://modelscope.cn/models/")!
        case .huggingFace: URL(string: "https://huggingface.co/")!
        }
    }
}

/// Files are fetched from immutable revisions and still verified against the manifest.
public struct ModelRepository: Sendable {
    public let provider: DownloadProvider
    public let name: String
    public let revision: String
    public var page: URL { provider.base.appendingPathComponent(name) }

    fileprivate init(_ name: String, provider: DownloadProvider, modelScope: String, huggingFace: String) {
        self.provider = provider
        self.name = name
        revision = provider == .modelScope ? modelScope : huggingFace
    }

    public func url(for file: ModelFile) -> URL {
        page.appendingPathComponent("resolve").appendingPathComponent(revision)
            .appendingPathComponent(file.path)
    }
}

public extension ModelEntry {
    var totalBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

    func repository(for role: ModelFile.Role = .weights,
                    provider: DownloadProvider = .modelScope) -> ModelRepository? {
        switch id {
        case ModelManifest.lfm3Omni.id:
            if role == .tokenizer {
                return ModelRepository("LiquidAI/LFM3-Omni-2B-MLX-4bit", provider: provider,
                    modelScope: "948aeb40051b22eba8d76e5975a047e95100fd96",
                    huggingFace: "8f44df46721a4bb3e082193ba8d3e78ec4f026dd")
            }
            return ModelRepository("LiquidAI/LFM3-Omni-2B-GGUF", provider: provider,
                modelScope: "c70b40d1504cf2bcc02f1b17baa196d04471b1e3",
                huggingFace: "d508b88f08a5b4286f2d2805a6a8d69a0ff44c72")
        case ModelManifest.botPsy.id:
            guard provider == .huggingFace else { return nil }
            return ModelRepository("qvac/BotPsy-0.8B", provider: provider,
                modelScope: "", huggingFace: "24561e9681643eaf807fc28b0875210cb17f89c1")
        case ModelManifest.qwen3_06B.id:
            return ModelRepository("Qwen/Qwen3-0.6B", provider: provider,
                modelScope: "09b42cad3d112e832108974449ccb5e8e0f5b5d1",
                huggingFace: "c1899de289a04d12100db370d81485cdf75e47ca")
        case ModelManifest.lfm3Q4.id:
            return ModelRepository("LiquidAI/LFM3-1.7B-MLX-4bit", provider: provider,
                modelScope: "804ec7a6ddc80f87aed1df19f1cf0aff07fc9812",
                huggingFace: "91f34088d6946482cbcae11b85d4657093618c34")
        case ModelManifest.lfm3.id:
            return ModelRepository("LiquidAI/LFM3-1.7B", provider: provider,
                modelScope: "cfb7a78ed6b7a29df2a32f34e3dfb4fe310b5f30",
                huggingFace: "f382538cba9c99c6706a608e91c567c7b530b751")
        case ModelManifest.miniCPM5_2B.id:
            return ModelRepository("openbmb/MiniCPM5-2B", provider: provider,
                modelScope: "4e7a94716d4526da493d68962f475390e852954b",
                huggingFace: "42433e90dad95123ab87729fd7011e7110629556")
        case ModelManifest.qwen3TTS.id:
            return ModelRepository("Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice", provider: provider,
                modelScope: "54dfa57e196341bfa4994c97ad1f0f874964eeab",
                huggingFace: "0c0e3051f131929182e2c023b9537f8b1c68adfe")
        case ModelManifest.whisperLargeV3Turbo.id:
            return ModelRepository("mlx-community/whisper-large-v3-turbo-4bit", provider: provider,
                modelScope: "ffe75744aff6afee5b2f0b6699de07feaf7b7207",
                huggingFace: "0f058d38170d183f9fdee07908f5b515d91793a8")
        case ModelManifest.miniCPM5_15B.id:
            if role != .weights {
                return ModelRepository("openbmb/MiniCPM5-15B-A2.5B", provider: provider,
                    modelScope: "e468db5654354e7e79b03da1c84c33de5b61b4ce",
                    huggingFace: "060a32668a2363f99451509bac436c103e7c5268")
            }
            return ModelRepository("openbmb/MiniCPM5-15B-A2.5B-Q3_gud-LCO-GGUF", provider: provider,
                modelScope: "2aa1fc4ed1ac175b51121822cdf14b6b56a4ac0f",
                huggingFace: "14ca103cf45a13b7d4bc0be0bf1958e907a40821")
        case ModelManifest.d3.id:
            return ModelRepository("vllm-sr/d3-lite", provider: provider,
                modelScope: "ad87ad866bd12f192998077ff694e4f661390884",
                huggingFace: "6c01fba14e74f63b70e1ef442b0b6d1b934339d5")
        case ModelManifest.clef.id:
            return ModelRepository("mlx-community/clef-flash-4bit", provider: provider,
                modelScope: "e57b5a4a4a5d2138c7b9aab3fbf8b27abe117aca",
                huggingFace: "b5adbe2c3a95200d4bf04a0727c8ec457157d5e1")
        default: return nil
        }
    }
}

public extension ModelManifest {
    static let lfm3Omni = ModelEntry(
        id: "lfm3-omni-2b-q4-k-m", displayName: "LFM3-Omni-2B", purpose: .omni,
        files: [
            ModelFile(role: .weights, path: "LFM3-Omni-2B-Q4_K_M.gguf", bytes: 1_099_630_080,
                      sha256: "9f8d30e9d4fd7a9349d586e077988229b3ca0a0e4ad730897563d1eccc9893e2"),
            ModelFile(role: .projector, path: "mmproj-LFM3-Omni-2B-Q4_K_M.gguf", bytes: 291_586_720,
                      sha256: "0a746c0794782a16d4456b230c2a0b5888a2d94a6677211edbed7d7a4177a39a"),
            ModelFile(role: .tokenizer, path: "tokenizer.json", bytes: 17_908_634,
                      sha256: "41927bd314d17d7d7fadb44e10cd0919f7b71528d7741596d8cbd15c6945ec44"),
        ])


    static let botPsy = ModelEntry(
        id: "botpsy-0.8b", displayName: "BotPsy-0.8B · Q4", purpose: .chat,
        files: [
            ModelFile(role: .weights, path: "model.safetensors", bytes: 1_706_030_528,
                      sha256: "9a52e9fb1552e8592542e3de8104af9040b56c60644f5a9c2c270621a3b0ab48"),
            ModelFile(role: .tokenizer, path: "tokenizer.json", bytes: 19_989_325,
                      sha256: "06b9509352d2af50381ab2247e083b80d32d5c0aba91c272ca9ff729b6a0e523"),
            ModelFile(role: .chatTemplate, path: "chat_template.jinja", bytes: 7_791,
                      sha256: "6d877b321d680a20c0778b676dda2eb686f641ec47ad1ebaa9e53044dc8a1399"),
            ModelFile(role: .config, path: "config.json", bytes: 2_701,
                      sha256: "1dd43fe49e93b4778f67be093bf1d03b3a6cadf487ff5585ab7ffb2b34631543"),
            ModelFile(role: .config, path: "tokenizer_config.json", bytes: 1_088,
                      sha256: "7b3bf3dbd1c328005a05f31e7f00b4256aaad4768bfd87335d78ad99348ee5bb"),
            ModelFile(role: .config, path: "generation_config.json", bytes: 208,
                      sha256: "c68411d8f1d3edc74220e0edd218c14b4358cc611fb1f9e722bd17fe4e7fef5b"),
        ])

    static let qwen3_06B = ModelEntry(
        id: "qwen3-0.6b", displayName: "Qwen3-0.6B", purpose: .chat,
        files: [
            ModelFile(role: .weights, path: "model.safetensors", bytes: 1_503_300_328,
                      sha256: "f47f71177f32bcd101b7573ec9171e6a57f4f4d31148d38e382306f42996874b"),
            ModelFile(role: .tokenizer, path: "tokenizer.json", bytes: 11_422_654,
                      sha256: "aeb13307a71acd8fe81861d94ad54ab689df773318809eed3cbe794b4492dae4"),
            ModelFile(role: .config, path: "vocab.json", bytes: 2_776_833,
                      sha256: "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"),
            ModelFile(role: .config, path: "merges.txt", bytes: 1_671_853,
                      sha256: "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"),
            ModelFile(role: .chatTemplate, path: "tokenizer_config.json", bytes: 9_732,
                      sha256: "d5d09f07b48c3086c508b30d1c9114bd1189145b74e982a265350c923acd8101"),
            ModelFile(role: .config, path: "config.json", bytes: 726,
                      sha256: "660db3b73d788119c04535e48cf9be5f55bc3100841a718637ae695b442f27dd"),
            ModelFile(role: .config, path: "generation_config.json", bytes: 239,
                      sha256: "2325da0f15bb848e018c5ae071b7943332e9f871d6b60e2ed22ca97d4cb993d2"),
        ])

    static let lfm3Q4 = ModelEntry(
        id: "lfm3-1.7b-mlx-4bit", displayName: "LFM3-1.7B · 4-bit", purpose: .chat,
        files: [
            ModelFile(role: .weights, path: "model.safetensors", bytes: 973_083_386,
                      sha256: "1be5bf672013cd91aa62148f77c5eea8d2784a95845d5fe826e08c7b84823815"),
            ModelFile(role: .tokenizer, path: "tokenizer.json", bytes: 17_908_634,
                      sha256: "41927bd314d17d7d7fadb44e10cd0919f7b71528d7741596d8cbd15c6945ec44"),
            ModelFile(role: .chatTemplate, path: "chat_template.jinja", bytes: 12_143,
                      sha256: "306497f109439afcfa248f4ef5800601de24942e2981d632ae63fc5c070ceb12"),
            ModelFile(role: .config, path: "config.json", bytes: 2_423,
                      sha256: "7df2ea819f9a31b770192a0a9dc1b7953a7dd8c41b816cc3905bbec99ef332bd"),
            ModelFile(role: .config, path: "tokenizer_config.json", bytes: 1_859,
                      sha256: "b77214b9f12be74b9e5e1dab35d7dace077a31be969314bf38866fd6c8163853"),
            ModelFile(role: .config, path: "generation_config.json", bytes: 328,
                      sha256: "0095ba7158e938b1e2d3082d412f00d8be85e42cbbd7608b63866f7a081cf270"),
            ModelFile(role: .config, path: "special_tokens_map.json", bytes: 92,
                      sha256: "7946f864cbfb62a1b041bda937244210a1a87f4a6cab3a48b791131b2cd57f88"),
        ])

    static let lfm3 = ModelEntry(
        id: "lfm3-1.7b", displayName: "LFM3-1.7B", purpose: .chat,
        files: [
            ModelFile(role: .weights, path: "model.safetensors", bytes: 3_457_635_448,
                      sha256: "135922caef64e81e52af88ede8b7c3ddaa9d6da220a9737fb3065275dbfb4330"),
            ModelFile(role: .tokenizer, path: "tokenizer.json", bytes: 17_908_635,
                      sha256: "7e226e34bface23ccf6e495d157bf77186c1c30a7659880e1a8994db528c3701"),
            ModelFile(role: .chatTemplate, path: "chat_template.jinja", bytes: 12_129,
                      sha256: "f45005c50cd2a97329722bf3a2dee9f16c04cdf825a589b280fb7e99e6827818"),
            ModelFile(role: .config, path: "tokenizer_config.json", bytes: 1_545,
                      sha256: "bf028f813efc6137bc07ed045cafe71820df9a5e26a38e39954706ed1e30a457"),
            ModelFile(role: .config, path: "config.json", bytes: 1_454,
                      sha256: "8c6ae8b8f6d88c87cfb98cf4b5e34e943d0ee07e24215c4121b3159a46e1399d"),
            ModelFile(role: .config, path: "generation_config.json", bytes: 328,
                      sha256: "0095ba7158e938b1e2d3082d412f00d8be85e42cbbd7608b63866f7a081cf270"),
            ModelFile(role: .config, path: "special_tokens_map.json", bytes: 92,
                      sha256: "7946f864cbfb62a1b041bda937244210a1a87f4a6cab3a48b791131b2cd57f88"),
        ])

    static let miniCPM5_2B = ModelEntry(
        id: "minicpm5-2b", displayName: "MiniCPM5-2B", purpose: .chat,
        files: [
            ModelFile(role: .weights, path: "model-00000-of-00001.safetensors", bytes: 5_033_557_096,
                      sha256: "14fb8e7f0a18d53d1f239773758bf581cee7e456a4523a54622c3a245b64402c"),
            ModelFile(role: .tokenizer, path: "tokenizer.json", bytes: 9_894_271,
                      sha256: "3e065a558a034185fe299917b398685c1facd0169a9eea1e629eb30c171fed81"),
            ModelFile(role: .config, path: "tokenizer_config.json", bytes: 94_391,
                      sha256: "e9b1064649e771d7a8e15637c68b2d2749724877ba3648bd74a4ece31c26303b"),
            ModelFile(role: .config, path: "model.safetensors.index.json", bytes: 31_378,
                      sha256: "6d839cd76e8395de548a0e6cc310386f66d1ecbb2c75d198a8dfd3d70892b756"),
            ModelFile(role: .chatTemplate, path: "chat_template.jinja", bytes: 5_435,
                      sha256: "bc1f78ef8a86b6bdf64a056cf89dd0ac506db4f198ab363d85168e2500ab44dd"),
            ModelFile(role: .config, path: "config.json", bytes: 704,
                      sha256: "59613157e5357d62bcb121e04cb90f2170b43d789b142380c12c3d4277d95180"),
            ModelFile(role: .config, path: "special_tokens_map.json", bytes: 551,
                      sha256: "82d96d7a9e6ced037f12394b7ea6a5b02e6ca87e0d11edaa8d60d9be857ce7db"),
            ModelFile(role: .config, path: "generation_config.json", bytes: 213,
                      sha256: "9ac4f32e5f32358697a9f438a3ea89ef80e6ba786c72c49e932f9f21c122fdb1"),
        ])

    static let d3 = ModelEntry(
        id: "d3-lite", displayName: "d3-lite", purpose: .classification,
        files: [
            ModelFile(role: .config, path: "MODEL_MANIFEST.json", bytes: 11_428,
                      sha256: "31f0ff94ff26619c0a063ccac803edcfe34c56c92e5c9c50b703b62893f125dd"),
            ModelFile(role: .config, path: "preprocessor_config.json", bytes: 390,
                      sha256: "27225450ac9c6529872ee1924fcb0962ff5634834f817040f444118116f4e516"),
            ModelFile(role: .config, path: "video_preprocessor_config.json", bytes: 385,
                      sha256: "7768af27c1fafa9cc9011c1dc20067e03f8915e03b63504550e11d5066986d13"),
            ModelFile(role: .chatTemplate, path: "chat_template.jinja", bytes: 7_755,
                      sha256: "273d8e0e683b885071fb17e08d71e5f2a5ddfb5309756181681de4f5a1822d80"),
            ModelFile(role: .config, path: "config.json", bytes: 2_884,
                      sha256: "a9071195384e1fc2c68f9fe0fae007a22182ab77eb14fe8228a1a24b37d3cee9"),
            ModelFile(role: .config, path: "decision_config.json", bytes: 5_504,
                      sha256: "30b6095b945d5a93697868afdf9be9123ea892085fbaff3078112c48da20dc6b"),
            ModelFile(role: .config, path: "merges.txt", bytes: 3_353_259,
                      sha256: "a9d356d7bdf1ef4949e3e748e95b8e10ad9d4e2e838eddc38a0a7b6b94d1db8d"),
            ModelFile(role: .weights, path: "model-00001-of-00001.safetensors", bytes: 1_706_027_688,
                      sha256: "ca6222dbf2b72899ae45580ed84d26d1f0e69a8de212edda295072000e34a4c2"),
            ModelFile(role: .config, path: "model.safetensors.index.json", bytes: 41_066,
                      sha256: "d2ff81f32fc8ad51c20e3b76abf1689da6246280dad39be981567c7b4367f668"),
            ModelFile(role: .weights, path: "readout.safetensors", bytes: 1_044_560,
                      sha256: "fe11cfac5c79b6a83e35b707581b1260214279bb22b003c215c62719186ef629"),
            ModelFile(role: .tokenizer, path: "tokenizer.json", bytes: 12_807_982,
                      sha256: "5f9e4d4901a92b997e463c1f46055088b6cca5ca61a6522d1b9f64c4bb81cb42"),
            ModelFile(role: .config, path: "tokenizer_config.json", bytes: 16_709,
                      sha256: "49e2b6e395f959f077f1e992b338919c0d4a9732fc6e613995e06557f843500c"),
            ModelFile(role: .config, path: "vocab.json", bytes: 6_722_759,
                      sha256: "ce99b4cb2983d118806ce0a8b777a35b093e2000a503ebde25853284c9dfa003"),
        ])

    static let clef = ModelEntry(
        id: "clef-flash-4bit", displayName: "Clef Flash · 4-bit", purpose: .classification,
        files: [
            ModelFile(role: .config, path: "processor_config.json", bytes: 1_191,
                      sha256: "d89ef49ce9cd37fbf510158e13c1ef063d9286411c1ec9049932dbe0487143b1"),
            ModelFile(role: .chatTemplate, path: "chat_template.jinja", bytes: 7_756,
                      sha256: "a4aee8afcf2e0711942cf848899be66016f8d14a889ff9ede07bca099c28f715"),
            ModelFile(role: .config, path: "config.json", bytes: 3_722,
                      sha256: "c323f36eb35fb9349b2bde60b3e16ee3d86316e20a5166c91f4a0585286f0ec1"),
            ModelFile(role: .config, path: "generation_config.json", bytes: 116,
                      sha256: "45707f8467bf4e54e112c6095a1b2d1f2d63651cf86816344cfff21f02dda0d4"),
            ModelFile(role: .weights, path: "joint_head.safetensors", bytes: 243_538_016,
                      sha256: "19cdcec8c81dc9212be320fff47462ab342fbc1278be4368fb3da71241cf5ba0"),
            ModelFile(role: .config, path: "joint_head_config.json", bytes: 119,
                      sha256: "77efe959a38b5b17b241543e129e695f3c77465ece55a25985279bd8176279a0"),
            ModelFile(role: .weights, path: "model-00001-of-00002.safetensors", bytes: 5_349_769_710,
                      sha256: "39894f085d844004c8e5c2394e45b5ab66bce4637ecdf23d92bf7c85cb66238f"),
            ModelFile(role: .weights, path: "model-00002-of-00002.safetensors", bytes: 600_449_850,
                      sha256: "40258d3d4f7225a0acbb45f4d34693465b98c8e2c0a4b0a512e536750379fcf3"),
            ModelFile(role: .config, path: "model.safetensors.index.json", bytes: 123_592,
                      sha256: "4518e4d98baed265cb25c5adb45839d5b69e0b9700f4bd573533392097bbb874"),
            ModelFile(role: .tokenizer, path: "tokenizer.json", bytes: 19_989_339,
                      sha256: "a5cd9732badce41de57e6efce8302930ded1c1188c5f81feb2bd6c24c4a1941f"),
            ModelFile(role: .config, path: "tokenizer_config.json", bytes: 1_190,
                      sha256: "7d884d6eaf8142a3343a933ca5ab6ccc2fa93d52591cdbbe2ea33559bb2b503a"),
        ])
}
