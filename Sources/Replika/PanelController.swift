import AppKit
import Carbon.HIToolbox
import OSLog
import SwiftUI

@MainActor
final class PanelController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private final class FloatingPanel: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }

    private let store = RewriteStore()
    private var statusItem: NSStatusItem?
    private var panel: FloatingPanel?
    private var targetAtOpen: ExternalTextTarget?
    private lazy var inlineProgress = InlineProgress()
    private lazy var externalReview = ExternalLiveReview(store: store) { [weak self] in
        guard let self else { return false }
        return panel?.isVisible != true && captureTask == nil && insertionTask == nil && !rewritingSelection
    }
    private var captureTask: Task<Void, Never>?
    private var rewritingSelection = false
    private var insertionTask: Task<Void, Never>?
    private var hotKey: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?
    private var outsideMonitor: Any?
    private var keyboardMonitor: Any?
    private var isDismissing = false
    private var openingPanel: UUID?
    private var previousApplication: NSRunningApplication?
    private static let hotKeySignature: OSType = 0x52706c6b
    private static let logger = Logger(subsystem: "local.replika.message-editor", category: "Panel")

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item
        item.button?.image = IconArtwork.menuImage()
        item.button?.target = self
        item.button?.action = #selector(statusPressed)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        store.languageDidChange = { [weak self] in self?.applyLanguage() }
        store.externalReviewDidChange = { [weak self] in self?.externalReview.refresh() }
        applyLanguage()

        registerShortcut()
        let events = NSWorkspace.shared.notificationCenter
        events.addObserver(self, selector: #selector(activeSpaceChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        events.addObserver(self, selector: #selector(activeApplicationChanged(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        events.addObserver(self, selector: #selector(sessionResigned), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        events.addObserver(self, selector: #selector(sessionResumed), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        events.addObserver(self, selector: #selector(sessionResigned), name: NSWorkspace.screensDidSleepNotification, object: nil)
        events.addObserver(self, selector: #selector(sessionResumed), name: NSWorkspace.screensDidWakeNotification, object: nil)
        externalReview.refresh()
    }

    private func applyLanguage() {
        let language = store.language
        statusItem?.button?.toolTip = language.appName
        statusItem?.button?.setAccessibilityLabel(language.appName)
        panel?.title = language.appName
        NSApp.mainMenu = Replika.makeMainMenu(language)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        presentFromStatusItem()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        store.close()
        captureTask?.cancel()
        insertionTask?.cancel()
        inlineProgress.hide()
        externalReview.stop()
        stopMonitoring()
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let hotKeyHandler { RemoveEventHandler(hotKeyHandler) }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func statusPressed() {
        guard let button = statusItem?.button else { return }
        captureTask?.cancel()
        if NSApp.currentEvent?.type == .rightMouseUp {
            dismiss()
            let menu = NSMenu()
            let quit = NSMenuItem(title: store.language.text(.quit), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            quit.target = NSApp
            menu.addItem(quit)
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.minY - 2), in: button)
            return
        }
        if panel?.isVisible == true {
            dismiss()
        } else {
            presentFromStatusItem()
        }
    }

    private func presentFromStatusItem() {
        let target = store.autoInsert && panel?.isVisible != true ? ExternalTextTarget.capture() : nil
        guard let button = statusItem?.button, let window = button.window, window.isVisible else {
            present(at: NSRect(origin: NSEvent.mouseLocation, size: .zero), fromStatusItem: true, target: target)
            return
        }
        let bounds = window.convertToScreen(button.convert(button.bounds, to: nil))
        present(at: CGRect(x: bounds.midX, y: bounds.minY, width: 0, height: 0), fromStatusItem: true, target: target)
    }

    private func registerShortcut() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let target = GetApplicationEventTarget()
        let status = InstallEventHandler(target, { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var identifier = EventHotKeyID()
            let result = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                MemoryLayout<EventHotKeyID>.size, nil, &identifier
            )
            guard result == noErr, identifier.signature == 0x52706c6b, identifier.id == 1 else {
                return OSStatus(eventNotHandledErr)
            }
            let controller = Unmanaged<PanelController>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { controller.shortcutPressed() }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &hotKeyHandler)
        guard status == noErr else {
            Self.logger.error("Could not install the shortcut handler (\(status))")
            store.setHotKeyAvailability(false)
            return
        }
        let identifier = EventHotKeyID(signature: Self.hotKeySignature, id: 1)
        let registration = RegisterEventHotKey(
            UInt32(kVK_Space), UInt32(controlKey | optionKey | cmdKey), identifier, target, 0, &hotKey
        )
        store.setHotKeyAvailability(registration == noErr)
        if registration == noErr {
            Self.logger.notice("Registered the global shortcut")
        } else {
            Self.logger.error("Could not register the global shortcut (\(registration))")
        }
    }

    private func shortcutPressed() {
        guard !rewritingSelection, captureTask == nil, insertionTask == nil else { return }
        externalReview.reset()
        let cursor = NSEvent.mouseLocation
        guard panel?.isVisible != true else { return }
        if store.autoInsert, !ExternalTextTarget.isTrusted {
            inlineProgress.show(store.language.text(.accessibilityNeeded), bounds: NSRect(origin: cursor, size: .zero),
                                icon: "accessibility", rightToLeft: store.language.isRightToLeft)
            return
        }
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        captureTask = Task { [weak self] in
            guard let self else { return }
            let autoInsert = store.autoInsert
            let target = autoInsert ? await ExternalTextTarget.captureForShortcut() : ExternalTextTarget.capture()
            captureTask = nil
            guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            if autoInsert, let target, store.submitSelectedText(target.selectedText, completion: { [weak self] result in
                self?.selectionProcessed(result, target: target, cursor: cursor)
            }) {
                rewritingSelection = true
                inlineProgress.showProcessing(store.language.text(.working), at: cursor)
                return
            }
            let anchor = target?.popupAnchor() ?? ExternalTextTarget.focusedFieldBounds()
            guard let anchor = anchor ?? NSScreen.main.map({
                CGRect(x: $0.visibleFrame.midX, y: $0.visibleFrame.midY, width: 0, height: 0)
            }) else { return }
            present(at: anchor, fromStatusItem: false, target: autoInsert ? target : nil)
        }
    }

    private func selectionProcessed(_ result: Result<RewriteStore.ProcessedMessage, Error>, target: ExternalTextTarget,
                                    cursor: NSPoint) {
        rewritingSelection = false
        let anchor = NSRect(origin: cursor, size: .zero)
        switch result {
        case .success(let message):
            insert(message, into: target, feedbackBounds: anchor)
        case .failure(let error):
            inlineProgress.show(store.cliError(error), bounds: anchor, icon: "exclamationmark.circle",
                                rightToLeft: store.language.isRightToLeft)
        }
    }

    private func insertionForReturn() -> RewriteStore.Insertion? {
        guard store.autoInsert, let target = targetAtOpen else { return nil }
        return { [weak self] message in
            guard let self, store.autoInsert, let panel, panel.isVisible else { return }
            let restoresFocus = previousApplication != nil
            dismiss()
            insert(message, into: target, restoresFocus: restoresFocus)
        }
    }

    private func insert(_ message: RewriteStore.ProcessedMessage, into target: ExternalTextTarget,
                        feedbackBounds: NSRect? = nil, restoresFocus: Bool = false) {
        insertionTask = Task { [weak self] in
            guard let self else { return }
            // Order out the composition panel before checking the original app's focused field.
            await Task.yield()
            if restoresFocus { await target.waitForApplicationFocus() }
            let outcome = await target.replace(with: message.entry.revised)
            insertionTask = nil
            guard !Task.isCancelled else { return }
            switch outcome {
            case .replaced:
                Self.logger.info("Inserted the processed text into its source editor")
                inlineProgress.hide()
            case .pasteSent:
                Self.logger.info("Sent the processed text to its source editor")
                inlineProgress.hide()
            case .failed:
                Self.logger.info("Could not replace the original selection")
                inlineProgress.show(store.language.text(.insertError), bounds: feedbackBounds ?? target.bounds,
                                    icon: "exclamationmark.circle",
                                    rightToLeft: store.language.isRightToLeft)
            }
        }
    }

    private func makePanel() -> FloatingPanel {
        let window = FloatingPanel(
            contentRect: NSRect(origin: .zero, size: PanelView.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.title = store.language.appName
        window.isFloatingPanel = true
        window.level = .popUpMenu
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = false
        window.acceptsMouseMovedEvents = true
        window.animationBehavior = .utilityWindow
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PanelView(store: store, submitWithReturn: { [weak self] in
            guard let self else { return }
            store.submit(insertion: insertionForReturn())
        }))
        window.delegate = self
        return window
    }

    private func present(at anchor: NSRect, fromStatusItem: Bool, target: ExternalTextTarget?) {
        let point = NSPoint(x: anchor.midX, y: anchor.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main else { return }
        externalReview.reset()
        let window = panel ?? makePanel()
        panel = window
        let wasVisible = window.isVisible
        let placement = BubbleAnchor.placement(around: anchor, size: PanelView.size,
                                               in: screen.visibleFrame.insetBy(dx: 8, dy: 8),
                                               preferBelow: fromStatusItem)
        window.setFrameOrigin(placement.frame.origin)
        store.bubble = placement.tail
        if !wasVisible {
            targetAtOpen = target
            store.open()
        }
        let presentation = UUID()
        openingPanel = presentation
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        window.orderFrontRegardless()
        window.makeKey()
        if !window.isKeyWindow {
            let frontmost = NSWorkspace.shared.frontmostApplication
            if let frontmost, frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                previousApplication = frontmost
            }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(180)) { [weak self] in
            guard let self, openingPanel == presentation else { return }
            openingPanel = nil
        }
        window.invalidateShadow()
        Self.logger.info("Opened the panel (status item: \(fromStatusItem))")
        startMonitoring()
    }

    func windowDidResignKey(_ notification: Notification) {
        dismissOnFocusLoss()
    }

    @objc private func activeSpaceChanged() {
        captureTask?.cancel()
        dismiss()
        inlineProgress.hide()
        externalReview.reset()
    }

    @objc private func activeApplicationChanged(_ notification: Notification) {
        externalReview.reset()
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        dismissOnFocusLoss()
    }

    @objc private func sessionResigned() {
        externalReview.setSessionAvailable(false)
    }

    @objc private func sessionResumed() {
        externalReview.setSessionAvailable(true)
    }

    private func startMonitoring() {
        if outsideMonitor == nil {
            outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
                DispatchQueue.main.async { self?.dismissOnFocusLoss() }
            }
        }
        if keyboardMonitor == nil {
            keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.panel?.isVisible == true else { return event }
                if event.keyCode == UInt16(kVK_Escape) {
                    if self.store.voicePhase != nil {
                        self.store.cancelDictation()
                    } else if self.store.page == .message {
                        self.dismiss()
                    } else {
                        self.store.backToMessage()
                    }
                    return nil
                }
                if self.store.voicePhase == .listening || self.store.voicePhase == .ready,
                   event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter),
                   !event.modifierFlags.contains(.shift), !event.isARepeat {
                    self.store.finishDictation(insertion: self.insertionForReturn())
                    return nil
                }
                return event
            }
        }
    }

    private func dismissOnFocusLoss() {
        // The system permission alerts briefly take focus away from the panel.
        if openingPanel == nil, store.voicePhase != .preparing { dismiss() }
    }

    private func stopMonitoring() {
        if let outsideMonitor { NSEvent.removeMonitor(outsideMonitor) }
        if let keyboardMonitor { NSEvent.removeMonitor(keyboardMonitor) }
        outsideMonitor = nil
        keyboardMonitor = nil
    }

    private func dismiss() {
        guard !isDismissing, let panel, panel.isVisible else { return }
        isDismissing = true
        defer { isDismissing = false }
        openingPanel = nil
        stopMonitoring()
        targetAtOpen = nil
        store.close()
        panel.orderOut(nil)
        let returnApp = previousApplication
        previousApplication = nil
        if NSApp.isActive, returnApp?.isTerminated == false {
            _ = returnApp?.activate(options: [])
        }
    }
}
