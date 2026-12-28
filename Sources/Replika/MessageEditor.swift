import AppKit
import SwiftUI

struct MessageEditor: NSViewRepresentable {
    var text: String
    var editable: Bool
    var focusRequest: Int?
    var followsText = false
    var accessibilityName = ""
    var fontSize: CGFloat = 14
    var liveSpelling = false
    var improvements: [EditorAnnotation] = []
    var onChange: (String) -> Void = { _ in }
    var onSubmit: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    final class Editor: InteractiveTextView {
        var onSubmit: (() -> Void)?

        override var needsPanelToBecomeKey: Bool { true }

        override func keyDown(with event: NSEvent) {
            if let onSubmit, isEditable, !hasMarkedText(), event.keyCode == 36 || event.keyCode == 76 {
                if event.modifierFlags.contains(.shift) {
                    insertNewline(nil)
                } else if !event.isARepeat {
                    onSubmit()
                }
                return
            }
            super.keyDown(with: event)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onChange: (String) -> Void = { _ in }
        var requestedFocus: Int?

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, !editor.hasMarkedText() else { return }
            onChange(editor.string)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .automatic

        let editor = Editor(frame: scroll.contentView.bounds)
        editor.delegate = context.coordinator
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.font = .systemFont(ofSize: fontSize)
        editor.textColor = .labelColor
        editor.insertionPointColor = .labelColor
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isGrammarCheckingEnabled = false
        editor.isHorizontallyResizable = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = .width
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.lineFragmentPadding = 0
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? Editor else { return }
        context.coordinator.onChange = onChange
        editor.onSubmit = onSubmit
        editor.isEditable = editable
        editor.isSelectable = true
        editor.setAccessibilityLabel(accessibilityName)
        if editor.font?.pointSize != fontSize { editor.font = .systemFont(ofSize: fontSize) }
        editor.reduceMotion = reduceMotion
        if editor.string != text, !editor.hasMarkedText() {
            editor.string = text
            editor.reviewTextChanged()
            editor.undoManager?.removeAllActions()
            let location = followsText || (editable && onSubmit != nil) ? text.utf16.count : 0
            editor.setSelectedRange(NSRange(location: location, length: 0))
            editor.scrollRangeToVisible(NSRange(location: location, length: 0))
        }
        editor.updateReview(enabled: editable && liveSpelling, improvements: improvements)
        if let focusRequest, editable, context.coordinator.requestedFocus != focusRequest {
            context.coordinator.requestedFocus = focusRequest
            DispatchQueue.main.async { [weak editor] in
                guard let editor, editor.isEditable, let window = editor.window, window.isVisible else { return }
                window.makeFirstResponder(editor)
            }
        }
    }
}
