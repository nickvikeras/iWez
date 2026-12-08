#if canImport(UIKit)
import IWezRender
import SwiftUI

/// The Reader (DESIGN §10.5 "Reading"): a read-only view of
/// the pane's logical lines, re-wrapped to the available width in the terminal's font (the system
/// monospaced font, SF Mono, which the renderer also uses first, §6.5) and the pane's colors on
/// its own background.
///
/// Lines wrap like any SwiftUI text: at word boundaries, and inside a word longer than the width.
/// The text size is its own setting, independent of Dynamic Type. It opens at the latest output
/// and follows new output while scrolled to the bottom; scrolled up, it stays on the lines shown.
/// Each line can be selected and copied.
struct ReaderView: View {
    static let fontSizeRange: ClosedRange<Double> = 9...28
    /// Scrolled this close to the end still counts as following new output.
    private static let bottomSlack: CGFloat = 24

    let model: ReaderModel

    @AppStorage("reader.fontSize") private var fontSize = 13.0
    @State private var position = ScrollPosition(edge: .bottom)
    /// Whether new output scrolls the view to the end. Only the user's scrolling changes it: new
    /// lines growing the content leave it as it is.
    @State private var isFollowing = true
    /// Whether the latest scroll geometry ends at the bottom.
    @State private var geometryAtBottom = true
    @State private var isUserScrolling = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.lines) { line in
                        // An empty line keeps its height.
                        (line.text.characters.isEmpty ? Text(verbatim: " ") : Text(line.text))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .scrollPosition($position)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.visibleRect.maxY >= geometry.contentSize.height - Self.bottomSlack
            } action: { _, atBottom in
                geometryAtBottom = atBottom
                if isUserScrolling { isFollowing = atBottom }
            }
            .onScrollPhaseChange { _, phase in
                switch phase {
                case .tracking, .interacting, .decelerating:
                    isUserScrolling = true
                    isFollowing = geometryAtBottom
                case .idle, .animating:
                    // The user's scroll settled where the geometry says.
                    if isUserScrolling { isFollowing = geometryAtBottom }
                    isUserScrolling = false
                @unknown default:
                    isUserScrolling = false
                }
            }
            .onChange(of: model.revision) {
                if isFollowing { position.scrollTo(edge: .bottom) }
            }
            .font(.system(size: fontSize, design: .monospaced))
            .foregroundStyle(ReaderReflow.color(model.foreground))
            .textSelection(.enabled)
            .background(ReaderReflow.color(model.background))
            .overlay {
                if model.lines.isEmpty, !isFetching {
                    ContentUnavailableView("No Output", systemImage: "text.alignleft")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { statusBar }
            .navigationTitle("Reader")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Stepper(value: $fontSize, in: Self.fontSizeRange, step: 1) {
                        Text("Text size")
                    }
                    .labelsHidden()
                    .accessibilityLabel("Text size")
                    .accessibilityValue("\(Int(fontSize)) points")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear { model.open() }
        .onDisappear { model.close() }
    }

    private var isFetching: Bool {
        if case .fetching = model.status { true } else { false }
    }

    /// Fetch progress, a fetch that ran out of time, or the pane closing; nothing otherwise.
    @ViewBuilder private var statusBar: some View {
        if let message = statusMessage {
            HStack(spacing: 8) {
                if isFetching { ProgressView() }
                Text(verbatim: message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("reader.status")
        }
    }

    private var statusMessage: String? {
        if let closed = model.closedMessage { return closed }
        switch model.status {
        case let .fetching(have, want): return "Fetching older rows… \(have) of \(want)"
        case .incomplete: return "Older rows did not arrive in time."
        case .complete: return nil
        }
    }
}

/// The Reader's entry in the terminal's pane menu (DESIGN §10.5 "Reading", §7.10): disabled, with
/// the reason, while the pane grabs the mouse.
struct ReaderMenuButton: View {
    let entry: ReaderEntry

    var body: some View {
        Button {
            entry.open()
        } label: {
            Label("Reader", systemImage: "text.justify.left")
            if entry.isMouseGrabbed { Text(verbatim: ReaderEntry.mouseGrabbedReason) }
        }
        .disabled(entry.isMouseGrabbed)
        .accessibilityHint(entry.isMouseGrabbed ? ReaderEntry.mouseGrabbedReason : "Shows the output reflowed to the screen width")
        .accessibilityIdentifier("terminal.reader")
    }
}

extension View {
    /// Follows `feed` (the pane on screen) for `entry` and presents its Reader as a sheet
    /// (DESIGN §10.5 "Reading").
    func readerPresentation(
        _ entry: ReaderEntry, feed: TerminalPaneFeed, title: String, onDismiss: @escaping @MainActor () -> Void
    ) -> some View {
        modifier(ReaderPresentation(entry: entry, feed: feed, title: title, onDismiss: onDismiss))
    }
}

private struct ReaderPresentation: ViewModifier {
    @Bindable var entry: ReaderEntry
    let feed: TerminalPaneFeed
    let title: String
    let onDismiss: @MainActor () -> Void
    @Environment(\.isCoveredByAppLock) private var isCovered

    func body(content: Content) -> some View {
        content
            .onAppear { entry.track(feed) }
            .onChange(of: ObjectIdentifier(feed)) { entry.track(feed) }
            .onChange(of: title, initial: true) { entry.paneTitle = title }
            .onDisappear { entry.untrack() }
            .sheet(item: $entry.model.hidden(whileCovered: isCovered), onDismiss: onDismiss) { model in
                ReaderView(model: model)
                    .presentationDetents([.large])
                    .presentationSizing(.page)
            }
    }
}
#endif
