#if canImport(UIKit)
import IWezModel
import SwiftUI

/// Activity marks (§7.8): 🔔 bell, the notification text, a progress indicator animated with
/// `symbolEffect`, and • new output. Reads as one VoiceOver element.
struct MarksView: View {
    let marks: ActivityMarks
    /// Show the notification text (pane and tab rows); roll-ups elsewhere show only the symbols.
    var showsNotificationText = true

    var body: some View {
        if !marks.isEmpty {
            HStack(spacing: 4) {
                if showsNotificationText, let notification = marks.notification {
                    Text(verbatim: notification)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if marks.notification != nil {
                    Image(systemName: "text.bubble")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ProgressMark(progress: marks.progress)
                if marks.bell { Text(verbatim: "🔔").font(.caption) }
                if marks.newOutput {
                    Text(verbatim: "•")
                        .font(.body.weight(.bold))
                        .foregroundStyle(.tint)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(BoardText.marksAccessibilityLabel(marks) ?? "")
        }
    }
}

/// OSC 9;4 progress (§4.7): animated locally with `symbolEffect`, never by relayout (§7.8).
struct ProgressMark: View {
    let progress: PaneProgress

    var body: some View {
        switch progress {
        case .none:
            EmptyView()
        case .indeterminate:
            Image(systemName: "progress.indicator")
                .font(.caption)
                .symbolEffect(.variableColor.iterative, options: .repeating)
                .foregroundStyle(.tint)
        case let .percent(value):
            HStack(spacing: 2) {
                Image(systemName: "progress.indicator", variableValue: Double(value) / 100)
                    .symbolEffect(.pulse, options: .repeating)
                Text(verbatim: BoardText.progressText(progress) ?? "")
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.tint)
        case .error:
            HStack(spacing: 2) {
                Image(systemName: "exclamationmark.circle.fill")
                    .symbolEffect(.pulse, options: .repeating)
                Text(verbatim: BoardText.progressText(progress) ?? "")
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.red)
        }
    }
}
#endif
