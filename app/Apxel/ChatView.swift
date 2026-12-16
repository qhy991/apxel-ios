import ApxelKit
import SwiftUI

struct ChatView: View {
    let model: ApxelModel

    @State private var draft = ""
    @State private var rerollText = ""
    @State private var editing = false
    @State private var confirmingReset = false
    @State private var following = true
    @State private var nearBottom = true
    @State private var stopping = false
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !model.isOpen {
                    NeedsModel(model: model).padding()
                }
                FailureLine(failure: model.failure).padding(.horizontal)
                transcript
                composer
            }
            .task {
                guard model.hasEngine else { return }
                await model.openModel()
                if CommandLine.arguments.contains("--smoke-chat"), model.isOpen, model.messages.isEmpty {
                    model.thinking = false
                    model.maxTokens = 64
                    await model.send("用中文说你好")
                }
            }
            .navigationTitle(model.entry.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("Reply limit", selection: Binding(get: { model.maxTokens }, set: { model.maxTokens = $0 })) {
                            ForEach([64, 128, 256, 512], id: \.self) { count in
                                Text("\(count) tokens").tag(count)
                            }
                        }
                    } label: {
                        Label("Reply limit", systemImage: "slider.horizontal.3")
                    }.disabled(model.busy)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { confirmingReset = true } label: {
                        Label("New", systemImage: "square.and.pencil")
                    }
                    .disabled(model.busy || model.messages.isEmpty)
                }
            }
            .confirmationDialog("Clear this conversation?", isPresented: $confirmingReset, titleVisibility: .visible) {
                Button("New", role: .destructive) {
                    editing = false
                    rerollText = ""
                    following = true
                    model.newConversation()
                }
                Button("Cancel", role: .cancel) {}
            }
            .onChange(of: model.isOpen) {
                if !model.isOpen { editing = false; rerollText = "" }
            }
            .onChange(of: model.turnRunning) { if !model.turnRunning { stopping = false } }
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            GeometryReader { viewport in
                let height = viewport.size.height
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if model.messages.isEmpty && model.streamingText == nil {
                            emptyState.frame(minHeight: max(0, viewport.size.height - 40))
                        }
                        ForEach(model.messages) { message in
                            bubble(message.text, fromUser: message.role == .user)
                            if message.id == model.messages.last?.id && message.role == .assistant {
                                replyTools
                            }
                        }
                        if let stream = model.streamingText {
                            if stream.isEmpty {
                                HStack {
                                    ProgressView().controlSize(.small)
                                    if stopping { Text("Stopping…") } else { Text("Preparing reply…") }
                                }.font(.subheadline).foregroundStyle(.secondary)
                            } else {
                                bubble(stream, fromUser: false)
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 18)
                    Color.clear.frame(height: 14).id("end")
                        .onGeometryChange(for: Bool.self) { geometry in
                            geometry.frame(in: .named("transcript")).maxY <= height + 12
                        } action: { atBottom in
                            nearBottom = atBottom
                            if atBottom { following = true }
                        }
                }
                .coordinateSpace(name: "transcript")
                .scrollDismissesKeyboard(.interactively)
                .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { value in
                    if !nearBottom && value.translation.height > 8 { following = false }
                })
                .onChange(of: model.streamingText) { old, new in
                    if old == nil && new != nil { following = true }
                    if following { proxy.scrollTo("end", anchor: .bottom) }
                }
                .onChange(of: viewport.size.height) {
                    if following && !model.messages.isEmpty { proxy.scrollTo("end", anchor: .bottom) }
                }
                .overlay(alignment: .bottom) {
                    if !following && !model.messages.isEmpty {
                        Button {
                            following = true
                            proxy.scrollTo("end", anchor: .bottom)
                        } label: {
                            Label("Latest message", systemImage: "arrow.down").labelStyle(.iconOnly)
                                .frame(width: 44, height: 44)
                                .background(.regularMaterial, in: Circle())
                        }.padding(.bottom, 6)
                    }
                }
            }
        }
    }

    @ViewBuilder private func bubble(_ text: String, fromUser: Bool) -> some View {
        if fromUser {
            Text(text)
                .textSelection(.enabled)
                .padding(.vertical, 11).padding(.horizontal, 15)
                .background(Color.apxel.opacity(0.12), in: RoundedRectangle(cornerRadius: 18))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 28)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Label(model.entry.displayName, systemImage: "cpu").font(.subheadline.bold()).foregroundStyle(Color.apxel)
                if text.isEmpty {
                    Text("No text generated.").foregroundStyle(.secondary)
                } else {
                    Text(text).lineSpacing(4).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var replyTools: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let stats = model.turnStats {
                let first = stats.firstTokenSeconds >= 0
                    ? word("first token at \(Format.seconds(stats.firstTokenSeconds))")
                    : word("no token was produced")
                Text([first, word("\(stats.tokens) tokens in \(Format.seconds(stats.seconds))"),
                      model.lastRate.map { word("\(Format.rate($0)) after the first token") }]
                    .compactMap { $0 }.joined(separator: " · "))
                    .foregroundStyle(.secondary).font(.caption).monospacedDigit()
            }
            Button {
                guard let question = model.messages.dropLast().last else { return }
                rerollText = question.text
                editing = true
                typing = true
            } label: {
                Label("Edit question", systemImage: "pencil").font(.subheadline)
                    .frame(minHeight: 44)
            }.disabled(model.busy)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "bubble.left.and.bubble.right.fill")
                .font(.largeTitle).foregroundStyle(Color.apxel.gradient)
                .frame(width: 76, height: 76)
                .background(Color.apxel.opacity(0.1), in: RoundedRectangle(cornerRadius: 24))
                .accessibilityHidden(true)
            Text(model.entry.displayName).font(.system(.title3, design: .rounded, weight: .bold))
            if model.hasEngine {
                Label("Runs on this iPhone", systemImage: "iphone")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .padding(.bottom, 10)
            }
            suggestion(word("Explain how a mixture of experts works"), "lightbulb")
            suggestion(word("Help me plan a weekend trip"), "map")
        }
        .frame(maxWidth: .infinity)
    }

    private func suggestion(_ text: String, _ symbol: String) -> some View {
        Button {
            draft = text
            typing = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).foregroundStyle(Color.apxel).frame(width: 22)
                Text(text).multilineTextAlignment(.leading).font(.subheadline)
                Spacer()
                Image(systemName: "arrow.up.left").font(.footnote).foregroundStyle(.secondary)
            }
            .padding(15)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
    }

    private var composer: some View {
        VStack(spacing: 8) {
            HStack {
                Toggle(isOn: Binding(get: { model.thinking }, set: { model.thinking = $0 })) {
                    Label("Thinking", systemImage: "brain")
                }
                .toggleStyle(.button)
                .buttonBorderShape(.capsule)
                .disabled(model.busy)
                Spacer()
                if editing {
                    Button("Cancel") { editing = false; typing = false }
                } else if model.turnRunning, let rate = model.liveRate {
                    Text("\(model.liveTokens) tokens · \(Format.rate(rate))").monospacedDigit()
                } else if model.turnCount > 0 {
                    Text("turn \(model.turnCount)").foregroundStyle(.secondary)
                }
            }
            .font(.footnote.weight(.medium))
            HStack(alignment: .bottom, spacing: 6) {
                TextField(editing ? "New words for the last question" : "Message",
                          text: editing ? $rerollText : $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.plain)
                    .focused($typing)
                    .padding(.horizontal, 12).padding(.vertical, 11)
                if model.turnRunning {
                    Button {
                        stopping = true
                        model.stop()
                    } label: {
                        Label("Stop", systemImage: "stop.fill").labelStyle(.iconOnly)
                            .frame(width: 44, height: 44).foregroundStyle(.white).background(.red, in: Circle())
                    }.disabled(stopping)
                } else {
                    Button(action: send) {
                        Image(systemName: editing ? "arrow.clockwise" : "arrow.up")
                            .font(.title3.bold()).frame(width: 44, height: 44)
                            .foregroundStyle(.white).background(Color.indigo, in: Circle())
                    }
                    .accessibilityLabel(editing ? "Re-roll" : "Send")
                    .disabled(!canSend).opacity(canSend ? 1 : 0.42)
                }
            }
            .padding(5)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 26))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var canSend: Bool {
        model.isOpen && !model.busy && !(editing ? rerollText : draft)
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func send() {
        guard canSend else { return }
        typing = false
        let replace = editing
        let text = replace ? rerollText : draft
        if replace { editing = false } else { draft = "" }
        Task {
            if replace { await model.reroll(text) } else { await model.send(text) }
            if model.failure != nil {
                if replace { editing = true } else if draft.isEmpty { draft = text }
            }
        }
    }
}
