import ApxelKit
import Foundation

/// The app's own words for things the package describes as data.
///
/// Every string the screens show is an English key. The String Catalog
/// `Localizable.xcstrings` holds the translation for each key, so the system
/// picks the language: Chinese when the device is set to Chinese, English
/// otherwise. A key the catalog lacks shows in English, which is why the key
/// itself is always the English text.
///
/// SwiftUI looks up the string literals of `Text`, `Label`, `Button` and
/// `TextField` on its own, and `LocalizedStringResource` carries a localized
/// title into a view. The functions here are for the strings that are built
/// before they reach a view.

/// A string of the app's own words, in the device's language. Use it for
/// every literal that reaches a view as a `String`: a view that takes a
/// `String` shows it as it is, whatever the language.
func word(_ key: String.LocalizationValue) -> String {
    String(localized: key)
}

/// What the engine does in an arm, in the header's words. The Chinese text
/// translates those words; it does not replace them with a description of
/// its own.
func describe(_ arm: DecodeArm) -> String {
    let text: String.LocalizationValue = switch arm {
    case .forward: "forward, then a host readback and argmax"
    case .sync: "the shared driver with synchronous decode"
    case .device: "the shared driver with overlapping decode"
    }
    return String(localized: text)
}

/// What a byte count was read from, in the app's language.
func describe(_ source: ByteSource) -> String {
    let text: String.LocalizationValue = switch source {
    case .fileSystem: "file size (stat)"
    case .loaderMappingLine: "engine loader mapping line"
    case .physFootprint: "task_vm_info.phys_footprint"
    case .taskVMExternal: "task_vm_info.external"
    case .pageInCount: "task_events_info.pageins (a count; its unit is not verified)"
    case .notMeasured(.noMappingLine): "not measured: the loader printed no mapping line"
    case .notMeasured(.noKernelAnswer): "not measured: task_info did not answer"
    }
    return String(localized: text)
}

/// A ledger row's name, in the app's language.
func describe(_ row: LedgerRow) -> String {
    let text: String.LocalizationValue = switch row.name {
    case "file": "file"
    case "mapped": "mapped"
    case "copied": "copied"
    case "footprint": "footprint"
    default: "external"
    }
    return String(localized: text)
}

/// The device's thermal state, in the app's language. The key is the name
/// `ProcessInfo.thermalState` gives the state.
func describe(_ thermal: DeviceConditions.Thermal) -> String {
    let text: String.LocalizationValue = switch thermal {
    case .nominal: "nominal"
    case .fair: "fair"
    case .serious: "serious"
    case .critical: "critical"
    case .unknown: "unknown"
    }
    return String(localized: text)
}

/// What the digest check found, in the app's language.
func describe(_ report: DigestReport) -> String {
    let file = report.path
    let actual = Format.bytes(report.actualBytes)
    let expected = Format.bytes(report.expectedBytes)
    switch report.verdict {
    case .matches:
        return String(localized: "\(file) matches the manifest: \(actual) bytes, sha256 \(report.actualSha256).")
    case .differs where report.expectedBytes != report.actualBytes:
        let difference = report.actualBytes - report.expectedBytes
        let signed = difference > 0 ? "+" + Format.bytes(difference) : Format.bytes(difference)
        let reason = report.wasHashed
            ? String(localized: "Its sha256 is \(report.actualSha256); the manifest expects \(report.expectedSha256).")
            : String(localized: "It was not hashed.")
        return String(localized: "\(file) is refused: its size is \(actual) bytes and the manifest expects \(expected) (\(signed)).")
            + " " + reason
    case .differs:
        return String(localized: "\(file) is refused: it has the expected size, \(actual) bytes, but its sha256 is \(report.actualSha256) and the manifest expects \(report.expectedSha256).")
    }
}

/// Why something failed, in the app's language. The engine's and the system's
/// own words are shown as they were said.
func describe(_ failure: Failure) -> String {
    switch failure {
    case .engine(let text), .system(let text): return text
    case .noEngine: return String(localized: "This build links no engine.")
    case .notOpen: return String(localized: "The model is not open.")
    case .address: return String(localized: "An address must start with http:// or https:// and name a host.")
    case .missingFile(let name): return String(localized: "No picked file is named \(name).")
    case .noFolderInPickedFiles(let path):
        return String(localized: "\(path) sits in a folder, and a picked file carries none. Import this model from a folder.")
    case .httpStatus(let code): return String(localized: "The server answered HTTP \(code).")
    case .notAChatModel(let name): return String(localized: "\(name) does not run chat. It is a speech model.")
    }
}
