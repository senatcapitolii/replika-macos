import Foundation

enum TextKey: String, CaseIterable {
    case automatic, language, settings, history, noHistory, empty
    case instruction, dictate, informal, formal, newline, edit, compose
    case new, copied, copy, original, revised, composed, voiceInstruction
    case preparing, recording, transcribing, ready, submit, cancel, working
    case prompts, reset, save, restore, cli, custom, executable, arguments, model
    case reasoningEffort, refreshModels, modelCatalogUnavailable
    case micPermission, micError, speechNotSupported, noSpeech, speechInterrupted
    case cliMissing, cliLogin, cliNetwork, cliTimeout, cliError, clipboardError, insertError
    case editPrompt, composePrompt, quit, editMenu, undo, redo, cut, paste, selectAll
    case input, fontSize, autoInsert, accessibilityNeeded, grantAccess
    case general, startAtLogin, loginApproval, loginError
    case interactiveReview, interactiveReviewHelp
    case externalReview, reviewApps, externalReviewHelp, visualSpelling
    case proxy, proxyOff, proxyProtocol, proxyAddress, proxyUser, proxyKey, proxyError, remove
}

struct AppLanguage: Equatable {
    static let codes = strings.keys.sorted()

    let code: String
    var locale: Locale { Locale(identifier: code) }
    var isRightToLeft: Bool { locale.language.characterDirection == .rightToLeft }
    var appName: String { "Replika" }

    static func resolve(_ selection: String, preferred: [String] = Locale.preferredLanguages) -> AppLanguage {
        if codes.contains(selection) { return AppLanguage(code: selection) }
        for identifier in preferred {
            if codes.contains(identifier) { return AppLanguage(code: identifier) }
            if let code = normalizedCode(identifier), codes.contains(code) {
                return AppLanguage(code: code)
            }
        }
        return AppLanguage(code: "en")
    }

    static func normalizedCode(_ identifier: String) -> String? {
        let language = Locale(identifier: identifier).language
        guard let code = language.languageCode?.identifier else { return nil }
        switch code {
        case "zh", "yue":
            let traditional = language.script?.identifier == "Hant" ||
                ["TW", "HK", "MO"].contains(language.region?.identifier ?? "")
            return traditional ? "zh-Hant" : "zh-Hans"
        case "pt": return "pt-BR"
        case "no": return "nb"
        case "tl": return "fil"
        case "ku": return "kmr"
        default: return code
        }
    }

    static func nativeName(for code: String) -> String {
        let locale = Locale(identifier: code)
        return locale.localizedString(forIdentifier: code) ?? code
    }

    func text(_ key: TextKey) -> String {
        Self.strings[code]?[key.rawValue] ?? Self.strings["en"]?[key.rawValue] ?? key.rawValue
    }

    func prompt(for mode: RewriteMode) -> String {
        text(mode == .edit ? .editPrompt : .composePrompt)
    }

    static func loadTranslations(from directory: URL) throws -> [String: [String: String]] {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                               options: .skipsHiddenFiles)
        let expected = Set(TextKey.allCases.map(\.rawValue))
        var translations: [String: [String: String]] = [:]
        for file in files where file.pathExtension == "json" {
            let code = file.deletingPathExtension().lastPathComponent
            let strings = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
            guard Set(strings.keys) == expected, strings.values.allSatisfy({ !$0.isEmpty }) else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: file])
            }
            translations[code] = strings
        }
        guard translations["en"] != nil else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSURLErrorKey: directory.appendingPathComponent("en.json")])
        }
        return translations
    }

    private static let strings: [String: [String: String]] = {
        guard let directory = Bundle.main.resourceURL?.appendingPathComponent("Languages") else { return [:] }
        return (try? loadTranslations(from: directory)) ?? [:]
    }()
}
