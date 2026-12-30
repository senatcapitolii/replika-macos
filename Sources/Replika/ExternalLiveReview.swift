import AppKit
import OSLog

@MainActor
final class ExternalLiveReview {
    private typealias Field = ExternalTextTarget.ReviewField

    private let store: RewriteStore
    private let available: () -> Bool
    private let overlay = ExternalReviewOverlay()
    private let letterEffect = ReviewLetterEffect()
    private let spellingTag = NSSpellChecker.uniqueSpellDocumentTag()
    private let log = Logger(subsystem: "local.replika.message-editor", category: "LiveReview")
    private var monitor: Task<Void, Never>?
    private var spellTask: Task<Void, Never>?
    private var styleTask: Task<Void, Never>?
    private var field: Field?
    private var spelling: [EditorAnnotation] = []
    private var suggestions: [EditorAnnotation] = []
    private var nextLayout: TimeInterval = 0
    private var version = 0
    private var applying = false
    private var sessionAvailable = true
    private var preparedPID: pid_t?
    private var visualLayout: (field: Field, geometry: [Field.AnnotationGeometry])?
    private var scrollMonitor: Any?
    private var scrollVersion = 0

    init(store: RewriteStore, available: @escaping () -> Bool) {
        self.store = store
        self.available = available
    }

    func refresh() {
        reset()
        guard store.externalReview, sessionAvailable else {
            monitor?.cancel()
            monitor = nil
            preparedPID = nil
            stopWatchingScroll()
            return
        }
        if store.visualSpelling { watchScroll() } else { stopWatchingScroll() }
        guard monitor == nil else { return }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                try? await Task.sleep(for: .milliseconds(225))
            }
        }
    }

    func setSessionAvailable(_ available: Bool) {
        sessionAvailable = available
        refresh()
    }

    func reset(keepingEffect: Bool = false) {
        version &+= 1
        field = nil
        spellTask?.cancel()
        styleTask?.cancel()
        spellTask = nil
        styleTask = nil
        spelling = []
        suggestions = []
        visualLayout = nil
        overlay.clear()
        if !keepingEffect { letterEffect.stop() }
        nextLayout = 0
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
        stopWatchingScroll()
        reset()
        NSSpellChecker.shared.closeSpellDocument(withTag: spellingTag)
    }

    private func watchScroll() {
        guard scrollMonitor == nil else { return }
        scrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, let field = self.field, self.foreground == field.pid else { return }
                self.scrollVersion &+= 1
                if self.visualLayout?.geometry.isEmpty == false { self.overlay.clear() }
                self.visualLayout = nil
                self.nextLayout = ProcessInfo.processInfo.systemUptime + 0.2
            }
        }
    }

    private func stopWatchingScroll() {
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        scrollMonitor = nil
    }

    private var foreground: pid_t? {
        guard store.externalReview, sessionAvailable, available(), ExternalTextTarget.isTrusted,
              let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier,
              store.externalReviewApps.contains(bundle) else { return nil }
        return app.processIdentifier
    }

    private func poll() async {
        guard !applying else { return }
        guard let pid = foreground else {
            if field != nil { reset() }
            preparedPID = nil
            return
        }
        let snapshotVersion = version
        let prepare = preparedPID != pid
        preparedPID = pid
        let sample = await Task.detached(priority: .utility) {
            if prepare { Field.prepareWebAccessibility(pid: pid) }
            return Field.capture(pid: pid)
        }.value
        guard !Task.isCancelled, version == snapshotVersion, foreground == pid, !applying else { return }
        guard let sample else {
            if field != nil { reset() }
            return
        }
        let sameEditor = field?.matches(sample) == true
        if !sameEditor || field?.text.utf16.elementsEqual(sample.text.utf16) != true {
            reset(keepingEffect: sameEditor)
            field = sample
            check(sample, includeSuggestions: sameEditor)
        } else {
            field = sample
        }
        await layout(sample)
    }

    private func check(_ sample: Field, includeSuggestions: Bool) {
        let snapshot = version
        spellTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled, let self, version == snapshot, foreground == sample.pid else { return }
            spelling = LiveReview.spelling(in: sample.text, tag: spellingTag)
            nextLayout = 0
        }
        guard includeSuggestions, let request = store.externalReviewRequest(for: sample.text) else { return }
        styleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, version == snapshot, foreground == sample.pid else { return }
            let current = await Task.detached(priority: .utility) {
                guard let field = Field.capture(pid: sample.pid), sample.matches(field),
                      field.text.utf16.elementsEqual(sample.text.utf16) else { return false }
                return true
            }.value
            guard current, !Task.isCancelled, version == snapshot, foreground == sample.pid else { return }
            let result = await store.reviewExternal(request)
            guard !Task.isCancelled, version == snapshot, foreground == sample.pid else { return }
            suggestions = result?.annotations ?? []
            nextLayout = 0
        }
    }

    private func layout(_ sample: Field) async {
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= nextLayout, !spelling.isEmpty || !suggestions.isEmpty else { return }
        nextLayout = now + 0.38
        let annotations = suggestions + Array(spelling.prefix(10))
        let currentVersion = version
        var geometry = await Task.detached(priority: .utility) {
            sample.geometry(for: annotations)
        }.value
        let missingSpelling = spelling.prefix(10).filter { annotation in
            geometry?.contains(where: { $0.annotation == annotation && !$0.rectangles.isEmpty }) != true
        }
        if store.visualSpelling, !missingSpelling.isEmpty, DraftTextRecognition.allowed,
           version == currentVersion, foreground == sample.pid, !Task.isCancelled {
            let currentScroll = scrollVersion
            if visualLayout?.field.isSameDraft(as: sample) != true {
                let found = await DraftTextRecognition.locate(missingSpelling, in: sample) { [weak self] in
                    guard let self else { return false }
                    return store.visualSpelling && version == currentVersion
                        && scrollVersion == currentScroll && foreground == sample.pid
                }
                guard version == currentVersion, scrollVersion == currentScroll, foreground == sample.pid else { return }
                visualLayout = (sample, found)
                if !found.isEmpty { log.info("Located \(found.count) spelling corrections with local recognition") }
            }
            if let found = visualLayout?.geometry, !found.isEmpty {
                geometry = (geometry ?? []).filter { !$0.rectangles.isEmpty } + found
            }
        }
        guard !Task.isCancelled, version == currentVersion, foreground == sample.pid, !applying,
              let top = NSScreen.screens.first?.frame.maxY else { return }
        let rect = sample.frame
        let viewport = CGRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
        let marks: [ExternalReviewOverlay.Mark]
        if let geometry {
            marks = geometry.flatMap { result in
                result.rectangles.enumerated().map { index, rect in
                    let bounds = CGRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
                    return ExternalReviewOverlay.Mark(annotation: result.annotation, bounds: bounds,
                                                      showsLetterHint: index == 0, typeface: result.typeface,
                                                      viewport: viewport)
                }
            }
        } else {
            marks = overlay.anchoredMarks(spelling: spelling, suggestions: suggestions, near: viewport)
        }
        let visibleMarks = Array(marks.prefix(32))
        overlay.show(visibleMarks) { [weak self] mark in
            guard let self, version == currentVersion, foreground == sample.pid else { return }
            apply(mark, from: sample, version: currentVersion)
        }
    }

    private func apply(_ mark: ExternalReviewOverlay.Mark, from sample: Field, version snapshot: Int) {
        guard !applying, version == snapshot, foreground == sample.pid else { return }
        applying = true
        overlay.clear()
        Task { [weak self] in
            guard let self else { return }
            defer { applying = false }
            guard version == snapshot, foreground == sample.pid else { return }
            let result = await sample.apply(mark.annotation)
            if result == .applied {
                log.info("Applied an interactive correction to its source field (inline: \(mark.spellingWord == nil && mark.caption == nil))")
                if version == snapshot, foreground == sample.pid, let spelling = mark.annotation.spelling {
                    letterEffect.play(spelling, at: mark.bounds, typeface: mark.typeface)
                }
            } else {
                log.info("Interactive correction stopped: \(result.rawValue, privacy: .public)")
            }
            nextLayout = 0
        }
    }
}
