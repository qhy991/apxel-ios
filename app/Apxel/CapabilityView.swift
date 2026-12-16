import ApxelKit
import Charts
import SwiftUI

/// Screen 3. Every number here was measured on this device, in this launch,
/// by the calls on this page. Nothing is hard-coded and nothing is carried
/// over from a previous launch.
struct CapabilityView: View {
    let model: ApxelModel

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    controls
                    if model.isOpen {
                        if let sample = model.samples(arm: model.selectedArm).last {
                            latest(sample)
                        }
                        if !model.samples.isEmpty {
                            steady
                            ttft
                            identity
                            flash
                        }
                        conditions
                        memory
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .task { if model.hasEngine { await model.openModel() } }
            .navigationTitle("Capability")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var controls: some View {
        Panel {
            Label(model.entry.displayName, systemImage: "cpu").font(.headline)
            VStack(alignment: .leading, spacing: 10) {
                Picker("Arm", selection: Binding(get: { model.selectedArm }, set: { model.selectedArm = $0 })) {
                    ForEach(DecodeArm.allCases) { arm in
                        Text(arm.name).tag(arm)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(!model.isOpen || model.busy)
                Text(describe(model.selectedArm)).font(.caption2).foregroundStyle(.secondary)
                Button {
                    Task { await model.runSelectedArm() }
                } label: {
                    Label("Run \(model.selectedArm.name) once", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.isOpen || model.busy)
                Button {
                    Task { await model.runInterleaved(rounds: 3) }
                } label: {
                    Label("All arms × 3", systemImage: "repeat")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!model.isOpen || model.busy)
                if let arm = model.measuringArm {
                    ProgressView(value: Double(model.callsCompleted), total: Double(model.callsPlanned)) {
                        Text("\(arm.name) · \(model.callsCompleted + 1) of \(model.callsPlanned)")
                    }.font(.footnote)
                    if model.callsCompleted + 1 < model.callsPlanned {
                        Button("Stop after this run") { model.stopMeasurement() }
                            .disabled(model.stopAfterArm)
                    }
                }
                if !model.samples.isEmpty {
                    Button("Clear results", role: .destructive) { model.clearSamples() }
                        .font(.footnote)
                        .disabled(model.busy)
                }
                if !model.isOpen {
                    NeedsModel(model: model)
                }
                FailureLine(failure: model.failure)
            }
        }
    }

    private func latest(_ sample: CapabilitySample) -> some View {
        Panel("Latest run") {
            if let rate = sample.steady {
                ViewThatFits(in: .horizontal) {
                    HStack { metrics(sample, rate) }
                    VStack(alignment: .leading) { metrics(sample, rate) }
                }
                Text("\(rate.steps) steps of \(rate.tokensGenerated) tokens")
                    .font(.caption).foregroundStyle(.secondary)
                let stamps = sample.run.stampsMs
                Chart(2..<(stamps.count - 1), id: \.self) { index in
                    BarMark(x: .value("Token", index + 1),
                            y: .value("ms", stamps[index] - stamps[index - 1]))
                        .foregroundStyle(Color.apxel.gradient)
                        .cornerRadius(3)
                }
                .chartYAxisLabel("ms")
                .frame(height: 120)
                .accessibilityLabel("Steady decode")
            }
        }
    }

    @ViewBuilder private func metrics(_ sample: CapabilitySample, _ rate: SteadyRate) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Steady decode").font(.caption).foregroundStyle(.secondary)
            Text(Format.rate(rate.tokensPerSecond))
                .font(.system(.title2, design: .rounded, weight: .bold)).foregroundStyle(Color.apxel)
        }.frame(maxWidth: .infinity, alignment: .leading)
        VStack(alignment: .leading, spacing: 4) {
            Text("Time to first token").font(.caption).foregroundStyle(.secondary)
            Text(Format.ms(sample.run.firstTokenMs))
                .font(.system(.title2, design: .rounded, weight: .bold))
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var steady: some View {
        Panel("Steady decode", note: "First token, first decode step and last interval excluded, as probe-steady.py does.") {
            if model.samples.isEmpty {
                Text("Not measured yet.").font(.footnote).foregroundStyle(.secondary)
            } else {
                ForEach(DecodeArm.allCases) { arm in
                    let runs = model.samples(arm: arm)
                    if let latest = runs.last, let rate = latest.steady {
                        MeasureRow(name: word("\(arm.name), last run"), value: Format.rate(rate.tokensPerSecond),
                                   detail: word("\(rate.steps) steps of \(rate.tokensGenerated) tokens"))
                        if let all = model.steadyRate(arm: arm), all.count > 1 {
                            DistributionRows(distribution: all) { Format.rate($0) }
                        }
                    } else if !runs.isEmpty {
                        Text("\(arm.name): too few tokens for the steady definition.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var ttft: some View {
        Panel("Time to first token",
              note: "Cold is the first engine call after the model was opened in this launch. Whether the page cache held the file is not measured here; a cold start that restarts the process is a script.") {
            ForEach(DecodeArm.allCases.filter { !model.samples(arm: $0).isEmpty }) { arm in
                VStack(alignment: .leading, spacing: 4) {
                    Text(arm.name).font(.subheadline.weight(.semibold))
                    Text("cold, first call after open").font(.caption2).foregroundStyle(.secondary)
                    DistributionRows(distribution: model.coldTtft(arm: arm)) { Format.ms($0) }
                    Text("warm, later calls").font(.caption2).foregroundStyle(.secondary)
                    DistributionRows(distribution: model.warmTtft(arm: arm)) { Format.ms($0) }
                }
                .padding(.vertical, 2)
            }
        }
    }

    @ViewBuilder private var memory: some View {
        Panel("Memory", note: "The footprint is what the system charges this process; jetsam accounts against it.") {
            if let ledger = model.ledger, let counters = model.counters {
                VStack(alignment: .leading, spacing: 6) {
                    SourcedRow(name: word("mapped"), value: Format.gib(ledger.mapped.bytes), source: describe(ledger.mapped.source))
                    SourcedRow(name: word("copied"), value: Format.gib(ledger.copied.bytes), source: describe(ledger.copied.source))
                    SourcedRow(name: word("footprint now"), value: Format.gib(counters.footprintBytes),
                               source: "task_vm_info.phys_footprint")
                    SourcedRow(name: word("external now"), value: Format.gib(counters.externalBytes),
                               source: "task_vm_info.external")
                    if let ratio = ledger.footprintOfMapped {
                        MeasureRow(name: word("footprint of mapped at open"),
                                   value: Format.percent(ratio),
                                   detail: word("phys_footprint over the loader's mapped bytes"))
                    }
                    if ledger.loaderSaysNothingCopied {
                        Label("The loader reports 0 bytes copied.", systemImage: "checkmark.circle")
                            .font(.footnote).foregroundStyle(.green)
                    }
                }
            } else {
                Text("Not measured yet.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var flash: some View {
        Panel("Disk read during decode",
              note: "Bytes the kernel counted as read from storage during each arm call, over that call's wall time. This is what the decode pulled from disk, not a drive benchmark.") {
            ForEach(DecodeArm.allCases.filter { !model.samples(arm: $0).isEmpty }) { arm in
                VStack(alignment: .leading, spacing: 4) {
                    Text(arm.name).font(.subheadline.weight(.semibold))
                    if let latest = model.samples(arm: arm).last?.flash {
                        SourcedRow(name: word("last call"), value: Format.megabytesPerSecond(latest.bytesPerSecond),
                                   source: word("\(Format.bytes(latest.bytes)) B in \(Format.seconds(latest.seconds)); rusage_info_v4.ri_diskio_bytesread, before and after the call"))
                    }
                    if let all = model.flashRate(arm: arm), all.count > 1 {
                        DistributionRows(distribution: all) { Format.megabytesPerSecond($0) }
                    }
                }
                .padding(.vertical, 2)
            }
            if model.samples.allSatisfy({ $0.flash == nil }) {
                Text("Not measured yet.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var conditions: some View {
        Panel("Device state", note: "Read at the start of every arm call. A rate taken while the phone is throttling says so here.") {
            let latest = model.samples.last
            SourcedRow(name: word("thermal"), value: describe((latest?.conditions.thermal ?? DeviceConditions.read().thermal)),
                       source: "ProcessInfo.thermalState")
            SourcedRow(name: word("low power mode"),
                       value: (latest?.conditions.lowPowerMode ?? DeviceConditions.read().lowPowerMode) ? word("on") : word("off"),
                       source: "ProcessInfo.isLowPowerModeEnabled")
            if let latest {
                Text("from the last call: \(latest.run.arm.name), round \(latest.round)")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var identity: some View {
        Panel("Arm token-id check",
              note: "Greedy decoding, so all three arms must produce the same ids. The reference is the capture the phone's first arm run and the llama.cpp reference agree on.") {
            if let identity = model.armIdentity {
                VStack(alignment: .leading, spacing: 6) {
                    if identity.identical {
                        Label("The three arms produced identical ids.", systemImage: "checkmark.circle")
                            .font(.footnote).foregroundStyle(.green)
                    } else if let difference = identity.difference {
                        let left = difference.left.map(String.init) ?? word("no token")
                        let right = difference.right.map(String.init) ?? word("no token")
                        Label(word("\(difference.arm.name) and \(difference.other.name) differ at index \(difference.index): \(left) against \(right)."),
                              systemImage: "xmark.circle")
                            .font(.footnote).foregroundStyle(.red)
                    }
                    if let matches = identity.matchesReference {
                        Label(matches ? "They match the 24-id reference."
                            : "They do not match the 24-id reference.", systemImage: matches ? "checkmark.circle" : "xmark.circle")
                            .font(.footnote)
                            .foregroundStyle(matches ? .green : .red)
                    }
                    ForEach(identity.runs, id: \.arm) { run in
                        Text("\(run.arm.name): " + run.ids.map(String.init).joined(separator: ","))
                            .font(.caption2).monospaced().foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("Run all three arms in one round to compare them.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}
