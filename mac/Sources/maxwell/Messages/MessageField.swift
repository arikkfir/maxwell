import AppKit
import SwiftUI

/// MessageField is the field that a message is written in, which grows with it. SwiftUI's own field either leaves Hebrew at
/// the left side, or ends the typing once its text moves to the right one. A text view of AppKit places each paragraph by
/// its script, and goes on.
struct MessageField: NSViewRepresentable {
    private static let maxLineCount = 8

    let prompt: String
    @Binding var text: String
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(field: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = MessageTextView.scrollableTextView()
        scrollView.drawsBackground = false
        scrollView.autohidesScrollers = true
        let textView = scrollView.documentView as! NSTextView
        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = Self.font
        textView.textColor = .labelColor
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.setAccessibilityLabel(prompt)
        textView.delegate = context.coordinator
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.field = self
        let textView = scrollView.documentView as! NSTextView
        guard textView.string != text else { return }
        textView.string = text
        // What was typed before is no longer there to take back.
        context.coordinator.undoManager.removeAllActions()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let maxHeight = Self.height(of: String(repeating: "\n", count: Self.maxLineCount - 1), width: width)
        return CGSize(width: width, height: min(Self.height(of: text, width: width), maxHeight))
    }

    private static var font: NSFont { .preferredFont(forTextStyle: .body) }

    private static func height(of text: String, width: CGFloat) -> CGFloat {
        // The space gives a line to an empty text, and to the end of one that ends with a new line.
        let size = NSSize(width: width, height: .greatestFiniteMagnitude)
        return ceil((text + " " as NSString).boundingRect(with: size, options: .usesLineFragmentOrigin, attributes: [.font: font]).height)
    }

    /// Coordinator passes on what the owner does in the text view.
    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var field: MessageField
        let undoManager = UndoManager()

        init(field: MessageField) {
            self.field = field
        }

        func undoManager(for view: NSTextView) -> UndoManager? { undoManager }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            field.text = textView.string
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)): field.onSubmit()
            case #selector(NSResponder.insertTab(_:)): textView.window?.selectNextKeyView(nil)
            case #selector(NSResponder.insertBacktab(_:)): textView.window?.selectPreviousKeyView(nil)
            default: return false
            }
            return true
        }
    }
}

/// MessageTextView leaves a file that is dropped on it to the conversation, which attaches it.
private final class MessageTextView: NSTextView {
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { [.string] }
}
