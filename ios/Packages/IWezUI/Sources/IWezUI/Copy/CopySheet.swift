#if canImport(UIKit)
import SwiftUI

/// The M1 copy sheet (DESIGN §7.3), opened from the terminal's selection menu ("Copy visible /
/// last N lines…", §10.5): copies the rows on screen or the last N lines to the pasteboard,
/// through the screen's ``CopySheetModel``.
struct CopySheet: View {
    @Bindable private var model: CopySheetModel
    private let title: String
    @Environment(\.dismiss) private var dismiss

    /// - Parameters:
    ///   - model: The terminal screen's copy model.
    ///   - title: The pane's `host · workspace › tab` (§7.2 header).
    init(model: CopySheetModel, title: String) {
        self.model = model
        self.title = title
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button("Copy visible") { model.copyVisible() }
                        .accessibilityHint("Copies the rows on screen")
                } footer: {
                    Text(verbatim: title)
                }
                Section {
                    Picker("Lines", selection: $model.lineCount) {
                        ForEach(model.lineCountOptions, id: \.self) { Text(verbatim: "\($0)").tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Stepper(value: $model.lineCount, in: CopySheetModel.lineCountRange, step: CopySheetModel.lineCountStep) {
                        Text(verbatim: "Last \(model.lineCount) lines")
                    }
                    .accessibilityValue("\(model.lineCount) lines")
                    Button("Copy last \(model.lineCount) lines") { model.copyLastLines() }
                        .accessibilityHint("Fetches older rows if needed, then copies")
                }
                .disabled(model.isFetching)
                Section {
                    status
                }
            }
            .navigationTitle("Copy")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.isCopied ? "Done" : "Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onDisappear { model.sheetClosed() }
    }

    @ViewBuilder private var status: some View {
        switch model.phase {
        case .idle:
            EmptyView()
        case let .fetching(have, want):
            HStack(spacing: 8) {
                ProgressView()
                Text(verbatim: "Fetching older rows… \(have) of \(want) lines")
            }
            .accessibilityElement(children: .combine)
        case .copied:
            if let message = model.confirmation {
                Label { Text(verbatim: message) } icon: { Image(systemName: "checkmark.circle") }
            }
        }
    }
}
#endif
