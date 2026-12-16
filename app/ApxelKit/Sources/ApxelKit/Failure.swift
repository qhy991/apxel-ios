import Foundation

/// Why something the person asked for did not happen.
///
/// The words of the engine and of the system are kept as they were said and
/// are never translated. The other cases carry data, which the screens put
/// into their own language.
public enum Failure: Sendable, Equatable {
    /// The engine refused, in its own words.
    case engine(String)
    /// The system refused, in its own words: the file picker, or a launch
    /// argument a script passed.
    case system(String)
    /// This build links no engine.
    case noEngine
    case notOpen
    /// The download address is not an http or https address with a host.
    case address
    /// No picked file has this name.
    case missingFile(String)
    /// A picked file carries no folder, so a model that keeps a file in one
    /// cannot be imported from picked files.
    case noFolderInPickedFiles(String)
    /// The server answered with this HTTP status.
    case httpStatus(Int)
    /// The model this asked for is not a chat model, so nothing opens it.
    case notAChatModel(String)

    /// The failure in English, for a report or a log line.
    public var message: String {
        switch self {
        case .engine(let text), .system(let text): return text
        case .noEngine: return "this build links no engine"
        case .notOpen: return "the model is not open"
        case .address: return "An address must start with http:// or https:// and name a host."
        case .missingFile(let name): return "no file named \(name) was picked"
        case .noFolderInPickedFiles(let path): return "\(path) sits in a folder, and a picked file carries none"
        case .httpStatus(let code): return "the server answered HTTP \(code)"
        case .notAChatModel(let name): return "\(name) is not a chat model"
        }
    }

    public init(_ error: Error) {
        switch error {
        case let engine as EngineError:
            switch engine {
            case .unavailable: self = .noEngine
            case .notOpen: self = .notOpen
            case .refused(let text), .badArguments(let text): self = .engine(text)
            }
        case let importError as ImportError:
            switch importError {
            case .missingFile(let name): self = .missingFile(name)
            case .noFolderInPickedFiles(let path): self = .noFolderInPickedFiles(path)
            case .httpStatus(let code): self = .httpStatus(code)
            }
        default:
            self = .system(error.localizedDescription)
        }
    }
}
