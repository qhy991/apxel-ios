/// A name a launch argument gives to a file or folder the app reads or writes
/// under its Documents: lowercase letters, digits and dashes, so it can never
/// be a path.
public enum LaunchName {
    public static let longest = 64

    public static func isValid(_ name: String) -> Bool {
        !name.isEmpty && name.count <= longest
            && name.allSatisfy { $0.isASCII && (($0.isLetter && $0.isLowercase) || $0.isNumber || $0 == "-") }
    }
}

/// The `--model <id>` a launch may carry, resolved against the manifest.
public enum ModelArguments: Sendable, Hashable {
    case invalid(String)
    case entry(ModelEntry)

    /// A launch that names no model runs the manifest's default, which is its
    /// chat model: the model the app exists for is what a launch that names
    /// nothing means.
    ///
    /// `purpose` is the kind of model the launch opens, and a model of the other
    /// kind is refused because the launch would have nothing to do with it.
    /// Workers that open no model, or work with either kind, pass nil: the
    /// import copies the files the named model's manifest lists and opens
    /// nothing, and the tabs open a model only on the screens that talk to it.
    public init(_ arguments: [String], purpose: ModelEntry.Purpose?) {
        guard let index = arguments.firstIndex(of: "--model"), index + 1 < arguments.count else {
            guard let entry = ModelManifest.defaultEntry(for: purpose ?? .chat) else {
                self = .invalid("the manifest holds no \(purpose?.rawValue ?? "chat") model")
                return
            }
            self = .entry(entry)
            return
        }
        let id = arguments[index + 1]
        guard let entry = ModelManifest.entry(id: id) else {
            self = .invalid("--model takes one of: \(ModelManifest.all.map(\.id).joined(separator: ", "))")
            return
        }
        if let purpose, entry.purpose != purpose {
            self = .invalid("--model: \(entry.id) is a \(entry.purpose.rawValue) model")
            return
        }
        self = .entry(entry)
    }

    /// The model the launch chose, or nil when it chose none.
    public var chosen: ModelEntry? {
        if case .entry(let entry) = self { return entry }
        return nil
    }

    /// Why the launch chose no model, or nil when it chose one.
    public var reason: String? {
        if case .invalid(let reason) = self { return reason }
        return nil
    }
}

/// The `--import <folder>` a launch may carry: the name of a folder in the
/// app's Documents that holds the manifest's files.
public enum ImportArguments: Sendable, Hashable {
    case absent
    case invalid(String)
    case folder(String)

    /// Without `--import` nothing is asked for, whatever else was passed.
    public init(_ arguments: [String]) {
        guard let index = arguments.firstIndex(of: "--import") else { self = .absent; return }
        guard index + 1 < arguments.count else {
            self = .invalid("--import needs the name of a folder in Documents")
            return
        }
        let name = arguments[index + 1]
        guard LaunchName.isValid(name) else {
            self = .invalid("--import takes 1 to \(LaunchName.longest) lowercase letters, digits and dashes, and no path")
            return
        }
        self = .folder(name)
    }
}
