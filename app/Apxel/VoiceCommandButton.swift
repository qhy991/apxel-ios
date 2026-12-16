import ApxelKit
import SwiftUI

struct VoiceCommandButton: View {
    let phase: VoiceCommand.Phase
    let elapsed: Int
    let level: CGFloat
    let start: () -> Void
    let move: (Double) -> Void
    let release: () -> Void
    let cancel: () -> Void
    let hint: () -> Void

    private var label: String {
        switch phase {
        case .idle: word("Hold to talk")
        case .holding: word("Release to send")
        case .cancelling: word("Release to cancel")
        case .transcribing: word("Transcribing…")
        }
    }

    var body: some View {
        HStack(spacing: 9) {
            switch phase {
            case .idle:
                Image(systemName: "waveform").font(.title3.bold())
            case .holding:
                HStack(spacing: 3) {
                    ForEach(0..<5) { i in
                        Capsule().frame(width: 3, height: 5 + level * CGFloat(21 - abs(i - 2) * 7))
                    }
                }.frame(height: 26).animation(.linear(duration: 0.1), value: level)
            case .cancelling:
                Image(systemName: "xmark.circle.fill")
            case .transcribing:
                ProgressView().tint(.white)
            }
            Text(label).font(.headline).lineLimit(1).minimumScaleFactor(0.7)
            if phase == .holding {
                Text(verbatim: "0:" + String(format: "%02d", elapsed)).font(.subheadline.monospacedDigit())
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, minHeight: 52)
        .background(phase == .cancelling ? Color.red.gradient :
                        Color(red: 0.32, green: 0.20, blue: 0.84).gradient, in: Capsule())
        .overlay {
            HoldSurface(start: start, move: move, release: release, cancel: cancel, hint: hint)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("assistant.voice")
        .accessibilityLabel(Text(label))
        .accessibilityHint("Activate to record, then activate again to send.")
        .accessibilityAction {
            if phase == .idle { start() }
            else if phase == .holding { release() }
        }
        .accessibilityAction(named: Text("Cancel")) { cancel() }
    }
}

/// UIKit distinguishes an intentional lift from a gesture cancelled by the system.
private struct HoldSurface: UIViewRepresentable {
    let start: () -> Void
    let move: (Double) -> Void
    let release: () -> Void
    let cancel: () -> Void
    let hint: () -> Void

    func makeCoordinator() -> Handler { Handler(self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Handler.press))
        hold.minimumPressDuration = 0.18
        hold.allowableMovement = 24
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Handler.tap))
        tap.require(toFail: hold)
        view.addGestureRecognizer(hold)
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.surface = self
    }

    @MainActor final class Handler: NSObject {
        var surface: HoldSurface
        private var origin: CGFloat = 0
        init(_ surface: HoldSurface) { self.surface = surface }

        @objc func tap() { surface.hint() }

        @objc func press(_ gesture: UILongPressGestureRecognizer) {
            let y = gesture.location(in: gesture.view?.window).y
            switch gesture.state {
            case .began:
                origin = y
                surface.start()
            case .changed:
                surface.move(origin - y)
            case .ended:
                surface.move(origin - y)
                surface.release()
            case .cancelled, .failed:
                surface.cancel()
            default: break
            }
        }
    }
}
