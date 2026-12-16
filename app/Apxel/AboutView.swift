import ApxelKit
import SwiftUI

/// Screen 0. The logo, one line, the app's version, and what the engine
/// library says about itself. No number on this page is measured.
struct AboutView: View {
    let model: ApxelModel

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info?["CFBundleVersion"] as? String ?? "unknown"
        return "\(short) (\(build))"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    Panel {
                        VStack(spacing: 14) {
                            Image("ApxelMark")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 88, height: 88)
                                .clipShape(RoundedRectangle(cornerRadius: 21, style: .continuous))
                                .accessibilityHidden(true)
                            Text(verbatim: "Apxel")
                                .font(.system(.largeTitle, design: .rounded, weight: .bold))
                            Text("Ask with text, photos and sound. Inference runs on your iPhone.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    Panel("App") {
                        Link("Source code on GitHub", destination: URL(string: "https://github.com/qhy991/apxel-ios")!)
                        SourcedRow(name: word("version"), value: version, source: "CFBundleShortVersionString (CFBundleVersion)")
                    }
                    Panel("Engine") {
                        if let info = model.engine.buildInfo() {
                            ForEach(Self.fields(info)) { field in
                                SourcedRow(name: field.key, value: field.value, source: "apx_build_info()")
                            }
                        } else {
                            Text("This build links no engine.").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("About")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    /// One `key=value` line of the library's build info.
    struct Field: Identifiable {
        let key: String
        let value: String
        var id: String { key }
    }

    /// The library's lines, in the order it prints them. A line without `=`
    /// is not a field and is left out.
    static func fields(_ info: String) -> [Field] {
        info.split(separator: "\n").compactMap { line in
            guard let equals = line.firstIndex(of: "=") else { return nil }
            return Field(key: String(line.prefix(upTo: equals)), value: String(line.suffix(from: line.index(after: equals))))
        }
    }
}
