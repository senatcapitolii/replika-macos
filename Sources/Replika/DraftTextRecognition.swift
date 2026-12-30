import AppKit
import CoreText
import NaturalLanguage
import ScreenCaptureKit
import Vision

enum DraftTextRecognition {
    typealias Field = ExternalTextTarget.ReviewField

    static var allowed: Bool { CGPreflightScreenCaptureAccess() }

    @MainActor
    static func requestAccess() {
        if !allowed { _ = CGRequestScreenCaptureAccess() }
    }

    static func locate(_ annotations: [EditorAnnotation], in field: Field,
                       while enabled: @Sendable @MainActor () -> Bool) async -> [Field.AnnotationGeometry] {
        guard allowed, !annotations.isEmpty, let windowFrame = field.windowFrame,
              field.frame.width >= 24, field.frame.height >= 14, windowFrame.contains(field.frame),
              await enabled(), await isCurrent(field),
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        else { return [] }
        let windows = content.windows.filter {
            $0.owningApplication?.processID == field.pid && $0.isOnScreen && sameFrame($0.frame, windowFrame)
        }
        guard windows.count == 1, let window = windows.first,
              let display = content.displays.first(where: { $0.frame.contains(field.frame) }) else { return [] }

        let filter = SCContentFilter(display: display, including: [window])
        // A window-style stream ignores sourceRect. Only a cropped display-style capture is allowed.
        let displayBounds = CGRect(origin: .zero, size: display.frame.size)
        guard filter.style == .display,
              sameFrame(filter.contentRect, display.frame) || sameFrame(filter.contentRect, displayBounds),
              let source = captureRect(field.frame, on: display.frame), await enabled(), await isCurrent(field)
        else { return [] }

        let scale = min(2, max(1, CGFloat(filter.pointPixelScale)), 3_200 / source.width, 1_800 / source.height)
        let config = SCStreamConfiguration()
        config.sourceRect = source
        config.width = Int((source.width * scale).rounded(.up))
        config.height = Int((source.height * scale).rounded(.up))
        config.showsCursor = false
        config.capturesAudio = false
        config.ignoreShadowsDisplay = true
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
              !Task.isCancelled, image.width == config.width, image.height == config.height,
              await enabled(), await isCurrent(field)
        else { return [] }

        return locate(annotations, in: field.text, image: image, region: field.frame)
    }

    private static func isCurrent(_ field: Field) async -> Bool {
        guard !Task.isCancelled,
              await MainActor.run(body: { NSWorkspace.shared.frontmostApplication?.processIdentifier == field.pid }),
              let active = Field.capture(pid: field.pid) else { return false }
        return field.isSameDraft(as: active)
    }

    private static func sameFrame(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) <= 2 && abs(lhs.minY - rhs.minY) <= 2
            && abs(lhs.width - rhs.width) <= 2 && abs(lhs.height - rhs.height) <= 2
    }

    static func captureRect(_ field: CGRect, on display: CGRect) -> CGRect? {
        guard !field.isEmpty, display.contains(field) else { return nil }
        return field.offsetBy(dx: -display.minX, dy: -display.minY)
    }

    static func locate(_ annotations: [EditorAnnotation], in text: String, image: CGImage, region: CGRect) -> [Field.AnnotationGeometry] {
        let language = NLLanguageRecognizer.dominantLanguage(for: text)
        let preferred = language?.rawValue ?? Locale.current.identifier
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
        func recognize(_ level: VNRequestTextRecognitionLevel) -> [VNRecognizedTextObservation] {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = level
            request.usesLanguageCorrection = false
            if let supported = try? request.supportedRecognitionLanguages() {
                let language = Locale(identifier: preferred).language.languageCode
                if let chosen = supported.first(where: { Locale(identifier: $0).language.languageCode == language }) {
                    request.recognitionLanguages = [chosen]
                }
            }
            guard (try? handler.perform([request])) != nil else { return [] }
            return request.results ?? []
        }

        let fast = recognize(.fast)
        var marks = positions(for: annotations, in: text, observations: fast, region: region)
        if marks.count < annotations.count, !Task.isCancelled {
            let missing = annotations.filter { item in !marks.contains { $0.annotation == item } }
            marks += positions(for: missing, in: text, observations: recognize(.accurate), region: region)
        }
        return marks
    }

    private static func positions(for annotations: [EditorAnnotation], in text: String,
                                  observations: [VNRecognizedTextObservation], region: CGRect) -> [Field.AnnotationGeometry] {
        let source = text as NSString
        let candidates = observations.map { $0.topCandidates(3) }
        return annotations.compactMap { annotation in
            let matches = candidates.compactMap { variants in
                variants.lazy.compactMap { candidate in glyph(for: annotation, in: source, candidate: candidate) }.first
            }
            guard matches.count == 1, let normalized = matches.first else { return nil }
            let rect = CGRect(x: region.minX + normalized.minX * region.width,
                              y: region.minY + (1 - normalized.maxY) * region.height,
                              width: normalized.width * region.width, height: normalized.height * region.height)
            guard region.contains(rect), rect.width >= 1, (5...55).contains(rect.height) else { return nil }
            let font = ReviewVisuals.Typeface(name: "", pointSize: min(28, max(9, rect.height)))
            return Field.AnnotationGeometry(annotation: annotation, rectangles: [rect], typeface: font)
        }
    }

    private static func glyph(for annotation: EditorAnnotation, in source: NSString, candidate: VNRecognizedText) -> CGRect? {
        let line = candidate.string
        guard candidate.confidence >= 0.25, !line.isEmpty else { return nil }
        let match = source.range(of: line, options: .literal)
        let unique = match.location != NSNotFound && source.range(of: line, options: [.literal, .backwards]) == match
        let word: NSRange
        if unique, NSIntersectionRange(match, annotation.range) == annotation.range {
            word = NSRange(location: annotation.range.location - match.location, length: annotation.range.length)
        } else {
            guard source.range(of: annotation.original, options: .literal) == annotation.range,
                  source.range(of: annotation.original, options: [.literal, .backwards]) == annotation.range else { return nil }
            let recognized = line as NSString
            word = recognized.range(of: annotation.original, options: .literal)
            guard word.location != NSNotFound,
                  recognized.range(of: annotation.original, options: [.literal, .backwards]) == word,
                  wholeWord(word, in: line) else { return nil }
        }
        let changed = NSRange(location: word.location + annotation.changedRange.location - annotation.range.location,
                              length: annotation.changedRange.length)
        guard NSIntersectionRange(word, changed) == changed,
              let wordRange = Range(word, in: line), let glyphRange = Range(changed, in: line),
              let wordBox = try? candidate.boundingBox(for: wordRange)?.boundingBox,
              let glyphBox = try? candidate.boundingBox(for: glyphRange)?.boundingBox else { return nil }
        if changed == word || glyphBox.width < wordBox.width * 0.85 { return glyphBox }

        // Vision's accurate mode reports whole-word bounds. Place the character within that box using glyph advances.
        let wordText = String(line[wordRange])
        let layout = CTLineCreateWithAttributedString(NSAttributedString(string: wordText))
        let width = CTLineGetTypographicBounds(layout, nil, nil, nil)
        guard width > 0 else { return nil }
        let start = CTLineGetOffsetForStringIndex(layout, changed.location - word.location, nil)
        let end = CTLineGetOffsetForStringIndex(layout, NSMaxRange(changed) - word.location, nil)
        let x = wordBox.minX + wordBox.width * min(start, end) / width
        return CGRect(x: x, y: wordBox.minY, width: wordBox.width * abs(end - start) / width, height: wordBox.height)
    }

    private static func wholeWord(_ range: NSRange, in line: String) -> Bool {
        guard let match = Range(range, in: line) else { return false }
        if match.lowerBound != line.startIndex {
            let previous = line[line.index(before: match.lowerBound)]
            if previous.isLetter || previous.isNumber { return false }
        }
        guard match.upperBound != line.endIndex else { return true }
        let next = line[match.upperBound]
        return !next.isLetter && !next.isNumber
    }
}
