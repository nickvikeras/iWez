#if canImport(UIKit)
import SwiftUI
import UIKit

/// Selectable monospaced text that wraps at any character and never hyphenates. It is used for
/// strings that are copied by eye (the `authorized_keys` line), where an inserted hyphen would be
/// read as part of the key. Selection copies exactly `text`.
struct CharacterWrappedText: UIViewRepresentable {
    let text: String
    var textStyle: UIFont.TextStyle = .caption1
    /// A property, so covering or uncovering the view updates it.
    @Environment(\.isCoveredByAppLock) private var isCoveredByAppLock

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.adjustsFontForContentSizeCategory = true
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byCharWrapping
        paragraph.hyphenationFactor = 0
        // The style's size at the default text size, scaled once for the user's setting.
        let defaultSize = UIFont.preferredFont(
            forTextStyle: textStyle, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)
        ).pointSize
        let font = UIFontMetrics(forTextStyle: textStyle)
            .scaledFont(for: UIFont.monospacedSystemFont(ofSize: defaultSize, weight: .regular))
        view.attributedText = NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: UIColor.label,
            .paragraphStyle: paragraph,
        ])
        view.hide(whileCovered: isCoveredByAppLock)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? UIView.layoutFittingExpandedSize.width
        let fitted = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: proposal.width ?? fitted.width, height: ceil(fitted.height))
    }
}
#endif
