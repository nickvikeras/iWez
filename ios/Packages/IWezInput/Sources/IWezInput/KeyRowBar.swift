#if canImport(SwiftUI)
import SwiftUI

/// The key row (§6.6, §7.5): the configured keys as a row of buttons. A tap reaches `onKey` only
/// when `gate` accepts the moment the touch started, so a scroll or page swipe that ends on a key
/// sends nothing. Whether the row shows at all (`KeyRowTapGate.isVisible` and the configuration's
/// visibility) is the caller's decision.
public struct KeyRowBar: View {
    public var configuration: KeyRowConfiguration
    public var gate: KeyRowTapGate
    public var onKey: (KeyRowKey) -> Void

    public init(
        configuration: KeyRowConfiguration,
        gate: KeyRowTapGate,
        onKey: @escaping (KeyRowKey) -> Void
    ) {
        self.configuration = configuration
        self.gate = gate
        self.onKey = onKey
    }

    public var body: some View {
        HStack(spacing: 6) {
            ForEach(configuration.keys) { key in
                KeyRowButton(key: key, gate: gate, onKey: onKey)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 36)
    }
}

private struct KeyRowButton: View {
    let key: KeyRowKey
    let gate: KeyRowTapGate
    let onKey: (KeyRowKey) -> Void
    @State private var pressStartedAt: ContinuousClock.Instant?

    var body: some View {
        Button {
            // VoiceOver and keyboard activation never press the button, so they count as now.
            let startedAt = pressStartedAt ?? .now
            pressStartedAt = nil
            if gate.accepts(tapAt: startedAt) { onKey(key) }
        } label: {
            Text(key.label)
                .font(.system(.callout, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(KeyRowButtonStyle { pressStartedAt = .now })
        .accessibilityLabel(key.accessibilityLabel)
    }
}

/// Reports the moment a touch lands on the key, which a `Button` action does not see.
private struct KeyRowButtonStyle: ButtonStyle {
    let onPressStart: () -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(configuration.isPressed ? Color.accentColor.opacity(0.3) : Color.secondary.opacity(0.15))
            )
            .onChange(of: configuration.isPressed) { _, pressed in
                if pressed { onPressStart() }
            }
    }
}
#endif
