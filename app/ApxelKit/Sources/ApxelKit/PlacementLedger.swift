import Foundation

/// Where a byte count came from. The deploy screen prints the source next to
/// every number, so that a reader knows what was measured and what was not.
public enum ByteSource: Sendable, Hashable {
    /// `stat` on the file: its size on the file system.
    case fileSystem
    /// The engine loader's mapping line, parsed. It prints GiB with two
    /// decimals, so the value carries that rounding.
    case loaderMappingLine
    /// `task_vm_info.phys_footprint`, the number jetsam accounts against.
    case physFootprint
    /// `task_vm_info.external`, pages that are not the app's anonymous memory.
    case taskVMExternal
    /// `task_events_info.pageins`, a count with no verified unit. Not bytes.
    case pageInCount
    /// Nothing on the device was read, for one of these reasons.
    case notMeasured(Unmeasured)

    /// Why a count was not measured.
    public enum Unmeasured: Sendable, Hashable {
        /// The loader printed no mapping line.
        case noMappingLine
        /// The kernel did not answer `task_info`.
        case noKernelAnswer
    }

    /// False when nothing on the device was read for this count.
    public var isMeasured: Bool {
        if case .notMeasured = self { return false }
        return true
    }

    /// The source's name for a report or a log line, in English.
    public var label: String {
        switch self {
        case .fileSystem: return "file size (stat)"
        case .loaderMappingLine: return "engine loader mapping line"
        case .physFootprint: return "task_vm_info.phys_footprint"
        case .taskVMExternal: return "task_vm_info.external"
        case .pageInCount: return "task_events_info.pageins (count, unit not verified)"
        case .notMeasured(.noMappingLine): return "not measured: the loader printed no mapping line"
        case .notMeasured(.noKernelAnswer): return "not measured: task_info did not answer"
        }
    }
}

/// A byte count and where it came from. A count without a source is not shown.
public struct SourcedBytes: Sendable, Hashable {
    public let bytes: Int64
    public let source: ByteSource

    public init(bytes: Int64, source: ByteSource) {
        self.bytes = bytes
        self.source = source
    }

    public var gibibytes: Double { Double(bytes) / 1_073_741_824.0 }
}

/// The placement ledger: how much of the model the engine mapped, how much it
/// copied into memory, and what the process is charged for right now.
///
/// The claim the app makes visible is that `copied` is zero and that `mapped`
/// is file-backed, so the footprint stays far below the model size.
public struct PlacementLedger: Sendable, Hashable {
    public let file: SourcedBytes
    public let mapped: SourcedBytes
    public let copied: SourcedBytes
    public let footprint: SourcedBytes
    public let external: SourcedBytes
    public let pageIns: SourcedBytes?
    /// The loader's line verbatim, when the open produced one.
    public let mappingLine: String?

    public init(file: SourcedBytes, mapped: SourcedBytes, copied: SourcedBytes,
                footprint: SourcedBytes, external: SourcedBytes,
                pageIns: SourcedBytes? = nil, mappingLine: String? = nil) {
        self.file = file
        self.mapped = mapped
        self.copied = copied
        self.footprint = footprint
        self.external = external
        self.pageIns = pageIns
        self.mappingLine = mappingLine
    }

    /// Footprint as a share of the mapped bytes. Nil when either number was
    /// not measured or the mapped size is not positive: the screen shows
    /// nothing rather than a ratio of two unknowns.
    public var footprintOfMapped: Double? {
        guard mapped.bytes > 0, footprint.bytes >= 0, !isUnmeasured(mapped.source), !isUnmeasured(footprint.source) else {
            return nil
        }
        return Double(footprint.bytes) / Double(mapped.bytes)
    }

    /// True when the loader's own counters say nothing was copied. This is the
    /// statement the engine prints and the app repeats; it is not derived from
    /// the footprint.
    public var loaderSaysNothingCopied: Bool {
        copied.bytes == 0 && !isUnmeasured(copied.source)
    }

    private func isUnmeasured(_ source: ByteSource) -> Bool {
        if case .notMeasured = source { return true }
        return false
    }

    public var rows: [LedgerRow] {
        [LedgerRow(name: "file", value: file), LedgerRow(name: "mapped", value: mapped),
         LedgerRow(name: "copied", value: copied), LedgerRow(name: "footprint", value: footprint),
         LedgerRow(name: "external", value: external)]
    }
}

/// One line of the ledger, named for a list.
public struct LedgerRow: Identifiable, Sendable, Hashable {
    public let name: String
    public let value: SourcedBytes

    public var id: String { name }

    public init(name: String, value: SourcedBytes) {
        self.name = name
        self.value = value
    }
}

/// What the open spent, in seconds, by stage.
public struct OpenTiming: Sendable, Hashable {
    public let tokenizerSeconds: Double
    public let loadSeconds: Double

    public init(tokenizerSeconds: Double, loadSeconds: Double) {
        self.tokenizerSeconds = tokenizerSeconds
        self.loadSeconds = loadSeconds
    }

    public var totalSeconds: Double { tokenizerSeconds + loadSeconds }
}

public extension PlacementLedger {
    /// Builds the ledger from what the bridge reports after an open.
    ///
    /// `mapped` and `copied` come from the loader's line. When the loader
    /// printed none, the bridge reports -1 for both, and they are recorded as
    /// not measured rather than as zero: the app must not show "0 B copied"
    /// for something nobody read.
    static func fromOpen(fileBytes: Int64, mappedBytes: Double, copiedBytes: Double,
                         footprintBytes: Int64, externalBytes: Int64,
                         pageIns: Int64?, mappingLine: String?) -> PlacementLedger {
        let mapped = mappedBytes >= 0
            ? SourcedBytes(bytes: Int64(mappedBytes.rounded()), source: .loaderMappingLine)
            : SourcedBytes(bytes: -1, source: .notMeasured(.noMappingLine))
        let copied = copiedBytes >= 0
            ? SourcedBytes(bytes: Int64(copiedBytes.rounded()), source: .loaderMappingLine)
            : SourcedBytes(bytes: -1, source: .notMeasured(.noMappingLine))
        return PlacementLedger(
            file: SourcedBytes(bytes: fileBytes, source: .fileSystem),
            mapped: mapped, copied: copied,
            footprint: footprintBytes >= 0
                ? SourcedBytes(bytes: footprintBytes, source: .physFootprint)
                : SourcedBytes(bytes: -1, source: .notMeasured(.noKernelAnswer)),
            external: externalBytes >= 0
                ? SourcedBytes(bytes: externalBytes, source: .taskVMExternal)
                : SourcedBytes(bytes: -1, source: .notMeasured(.noKernelAnswer)),
            pageIns: pageIns.map { SourcedBytes(bytes: $0, source: .pageInCount) },
            mappingLine: mappingLine
        )
    }
}
