import AppKit
import SwiftUI

struct HistoryEntry: Identifiable, Codable, Equatable {
    var id = UUID()
    var original: String
    var revised: String
    var tone: Tone
    var mode: RewriteMode?
    var date = Date()

    var preview: String {
        revised.split(whereSeparator: \.isWhitespace).suffix(14).joined(separator: " ")
    }
}

@MainActor
final class RewriteStore: ObservableObject {
    enum Page {
        case message
        case history
        case settings
    }

    enum Feedback: Equatable {
        case idle
        case copied
        case error(String)
    }

    enum VoicePhase {
        case preparing, listening, finishing, ready
    }

    enum SettingsSection: CaseIterable {
        case general, language, input, prompts, cli, proxy

        var title: TextKey {
            switch self {
            case .general: .general
            case .language: .language
            case .input: .input
            case .prompts: .prompts
            case .cli: .cli
            case .proxy: .proxy
            }
        }
    }

    struct ProcessedMessage {
        let entry: HistoryEntry
        let copied: Bool
    }

    static let fontSizes = 12...28
    typealias Insertion = (ProcessedMessage) -> Void

    @Published var draft = ""
    @Published var promptMode: RewriteMode = .edit
    @Published var settingsSection: SettingsSection = .general
    @Published var cliDraft: CLISettings
    @Published var languageChoice: String {
        didSet {
            preferences.set(languageChoice, forKey: "language")
            languageDidChange?()
        }
    }
    @Published var dictationChoice: String {
        didSet { preferences.set(dictationChoice, forKey: "dictationLanguage") }
    }
    @Published var fontSize: Int {
        didSet { preferences.set(fontSize, forKey: "messageFontSize") }
    }
    @Published var autoInsert: Bool {
        didSet { preferences.set(autoInsert, forKey: "autoInsertAfterReturn") }
    }
    @Published var interactiveReview: Bool {
        didSet { preferences.set(interactiveReview, forKey: "interactiveReview") }
    }
    @Published var externalReview: Bool {
        didSet {
            preferences.set(externalReview, forKey: "externalReview")
            externalReviewDidChange?()
        }
    }
    @Published private(set) var visualSpelling: Bool
    @Published private(set) var externalReviewApps: Set<String> {
        didSet {
            preferences.set(externalReviewApps.sorted(), forKey: "externalReviewApps")
            externalReviewDidChange?()
        }
    }
    @Published private(set) var proxySettings: ProxySettings
    @Published private(set) var accessibilityAllowed = false
    @Published private(set) var startAtLogin = false
    @Published private(set) var loginNeedsApproval = false
    @Published private(set) var loginChangeFailed = false
    @Published var bubble = BubbleAnchor()
    @Published private var promptDrafts: [RewriteMode: String] = [:]
    @Published private var promptModelDrafts: [RewriteMode: PromptModelSettings] = [:]
    @Published private(set) var codexModels: [CodexModel] = []
    @Published private(set) var loadingModels = false
    @Published private(set) var modelCatalogUnavailable = false
    @Published private(set) var draftMode: RewriteMode = .edit
    @Published private(set) var voicePhase: VoicePhase?
    @Published private(set) var voiceMode: RewriteMode = .edit
    @Published private var transcript = ""
    @Published private(set) var page: Page = .message
    @Published private(set) var history: [HistoryEntry]
    @Published private(set) var selection: HistoryEntry?
    @Published private(set) var showingOriginal = false
    @Published private(set) var isProcessing = false
    @Published private(set) var feedback: Feedback = .idle
    @Published private(set) var focusRequest = 0
    @Published private(set) var hotKeyAvailable = true
    @Published private(set) var failedDraft: String?
    @Published var tone: Tone {
        didSet { preferences.set(tone.rawValue, forKey: "tone") }
    }

    private let preferences: UserDefaults
    private let clipboard: NSPasteboard
    var languageDidChange: (() -> Void)?
    var externalReviewDidChange: (() -> Void)?
    private var savedPrompts: [RewriteMode: String]
    private var savedPromptModels: [RewriteMode: PromptModelSettings]
    private var cliSettings: CLISettings
    private var modelCatalogTask: Task<Void, Never>?
    private var presentation = UUID()
    private var permissionTask: Task<Void, Never>?
    private var dictation: SpeechDictation?
    private var dictationID: UUID?
    private var dictationInsertion: Insertion?
    private var failedMode: RewriteMode = .edit

    init(preferences: UserDefaults = .standard, clipboard: NSPasteboard = .general) {
        self.preferences = preferences
        self.clipboard = clipboard
        let entries = preferences.data(forKey: "history")
            .flatMap { try? JSONDecoder().decode([HistoryEntry].self, from: $0) } ?? []
        history = Array(entries.prefix(10))
        var overrides: [RewriteMode: String] = [:]
        for mode in RewriteMode.allCases {
            if let existing = preferences.string(forKey: Self.promptKey(mode)), !existing.isEmpty,
               !RewritePrompt.isLegacyDefault(existing, for: mode) {
                overrides[mode] = existing
            }
        }
        savedPrompts = overrides
        let cli = preferences.data(forKey: "cliSettings")
            .flatMap { try? JSONDecoder().decode(CLISettings.self, from: $0) } ?? CLISettings()
        cliSettings = cli
        cliDraft = cli
        let previousModel = cli.model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        savedPromptModels = preferences.data(forKey: "promptModels")
            .flatMap { try? JSONDecoder().decode([RewriteMode: PromptModelSettings].self, from: $0) }
            ?? [.edit: PromptModelSettings(model: previousModel), .compose: PromptModelSettings(model: previousModel)]
        let preferredLanguage = preferences.string(forKey: "language") ?? ""
        languageChoice = AppLanguage.codes.contains(preferredLanguage) ? preferredLanguage : ""
        dictationChoice = preferences.string(forKey: "dictationLanguage") ?? ""
        let size = preferences.object(forKey: "messageFontSize") as? Int ?? 14
        fontSize = Self.fontSizes.contains(size) ? size : 14
        autoInsert = preferences.bool(forKey: "autoInsertAfterReturn")
        interactiveReview = preferences.bool(forKey: "interactiveReview")
        externalReview = preferences.bool(forKey: "externalReview")
        visualSpelling = preferences.bool(forKey: "visualSpelling")
        externalReviewApps = Set(preferences.stringArray(forKey: "externalReviewApps")
                                 ?? ["ru.keepcoder.Telegram", "org.telegram.desktop"])
        if let data = preferences.data(forKey: "proxySettings") {
            // Keep the CLI blocked if a previously saved routing policy cannot be loaded.
            proxySettings = (try? JSONDecoder().decode(ProxySettings.self, from: data)) ?? ProxySettings(activeID: UUID())
        } else {
            proxySettings = ProxySettings()
        }
        tone = preferences.string(forKey: "tone").flatMap(Tone.init(rawValue:)) ?? .informal
    }

    var canSubmit: Bool {
        canDictate &&
            !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canDictate: Bool {
        page == .message && selection == nil && !isProcessing && voicePhase == nil
    }

    var language: AppLanguage { AppLanguage.resolve(languageChoice) }
    var dictationCode: String { dictationChoice.isEmpty ? language.code : dictationChoice }
    var speechLocale: Locale? { SpeechDictation.locale(for: dictationCode) }
    var promptDraft: String { promptDrafts[promptMode] ?? language.prompt(for: promptMode) }
    var usesCodex: Bool { cliSettings.provider == .codex }
    var promptModelDraft: PromptModelSettings { promptModelDrafts[promptMode] ?? PromptModelSettings() }

    var promptEfforts: [String] {
        let model = promptModelDraft.model
        return codexModels.first { model.isEmpty ? $0.isDefault == true : $0.id == model }?.efforts ?? []
    }

    var editorText: String {
        guard voicePhase != nil, !transcript.isEmpty else { return draft }
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return transcript }
        return draft + "\n" + transcript
    }

    var visibleResult: String {
        guard let selection else { return "" }
        return showingOriginal ? selection.original : selection.revised
    }

    var reviewsSpelling: Bool { interactiveReview && canDictate && draftMode == .edit }

    var reviewRequest: LiveReview.Request? {
        reviewsSpelling ? makeReviewRequest(for: draft) : nil
    }

    func review(_ request: LiveReview.Request) async -> LiveReview.Result? {
        guard reviewRequest == request else { return nil }
        return await performReview(request)
    }

    func externalReviewRequest(for text: String) -> LiveReview.Request? {
        externalReview ? makeReviewRequest(for: text) : nil
    }

    func reviewExternal(_ request: LiveReview.Request) async -> LiveReview.Result? {
        guard externalReviewRequest(for: request.text) == request else { return nil }
        return await performReview(request)
    }

    func setExternalReviewApp(_ id: String, allowed: Bool) {
        if allowed { externalReviewApps.insert(id) } else { externalReviewApps.remove(id) }
    }

    func setVisualSpelling(_ enabled: Bool) {
        visualSpelling = enabled
        preferences.set(enabled, forKey: "visualSpelling")
        externalReviewDidChange?()
        if enabled { DraftTextRecognition.requestAccess() }
    }

    private func makeReviewRequest(for text: String) -> LiveReview.Request? {
        guard usesCodex, (16...LiveReview.maxLength).contains(text.utf16.count),
              text.split(whereSeparator: \.isWhitespace).count >= 3 else { return nil }
        return LiveReview.Request(text: text, tone: tone)
    }

    private func performReview(_ request: LiveReview.Request) async -> LiveReview.Result? {
        let settings = cliSettings
        let prompt = savedPrompts[.edit] ?? language.prompt(for: .edit)
        let model = savedPromptModels[.edit] ?? PromptModelSettings()
        let routing = proxySettings
        let job = Task.detached(priority: .utility) {
            try LiveReview.review(request, prompt: prompt, settings: settings, model: model,
                                  proxy: routing.activeProfile())
        }
        return await withTaskCancellationHandler {
            try? await job.value
        } onCancel: {
            job.cancel()
        }
    }

    func open() {
        page = .message
        refreshAccessibility()
        newMessage()
    }

    func close() {
        stopDictation()
        presentation = UUID()
        page = .message
        draft = ""
        draftMode = .edit
        promptDrafts = [:]
        promptModelDrafts = [:]
        selection = nil
        showingOriginal = false
        feedback = .idle
    }

    func newMessage() {
        presentation = UUID()
        draft = ""
        draftMode = .edit
        selection = nil
        showingOriginal = false
        feedback = .idle
        focusEditor()
    }

    func draftChanged(_ text: String) {
        draft = text
        if feedback != .idle { feedback = .idle }
    }

    func setHotKeyAvailability(_ available: Bool) {
        hotKeyAvailable = available
    }

    func showHistory() {
        guard voicePhase == nil else { return }
        if page == .history {
            backToMessage()
        } else {
            page = .history
        }
    }

    func select(_ entry: HistoryEntry) {
        selection = entry
        showingOriginal = false
        feedback = .idle
        page = .message
    }

    func flipMessage() {
        guard selection != nil else { return }
        showingOriginal.toggle()
        feedback = .idle
    }

    func openSettings() {
        guard voicePhase == nil else { return }
        if page == .settings {
            backToMessage()
        } else {
            refreshAccessibility()
            refreshLoginItem()
            promptDrafts = savedPrompts
            promptModelDrafts = savedPromptModels
            cliDraft = cliSettings
            page = .settings
        }
    }

    func refreshLoginItem() {
        let status = LoginItem.status
        loginNeedsApproval = status == .requiresApproval
        startAtLogin = status == .enabled || loginNeedsApproval
    }

    func setStartAtLogin(_ enabled: Bool) {
        loginChangeFailed = false
        do {
            try LoginItem.setEnabled(enabled)
        } catch {
            loginChangeFailed = true
        }
        refreshLoginItem()
    }

    func requestAccessibility() {
        ExternalTextTarget.requestAccess()
        refreshAccessibility()
    }

    private func refreshAccessibility() {
        accessibilityAllowed = ExternalTextTarget.isTrusted
    }

    func promptChanged(_ text: String) {
        promptDrafts[promptMode] = text
    }

    func resetPrompt() {
        promptDrafts.removeValue(forKey: promptMode)
    }

    func choosePromptModel(_ model: String) {
        guard model != promptModelDraft.model else { return }
        promptModelDrafts[promptMode] = PromptModelSettings(model: model)
    }

    func choosePromptEffort(_ effort: String) {
        var selection = promptModelDraft
        selection.effort = effort
        promptModelDrafts[promptMode] = selection
    }

    func refreshModelCatalog() {
        guard usesCodex, modelCatalogTask == nil else { return }
        let settings = cliSettings
        let routing = proxySettings
        loadingModels = true
        modelCatalogUnavailable = false
        modelCatalogTask = Task { [weak self] in
            let request = Task.detached(priority: .userInitiated) {
                try CodexModelCatalog.load(settings: settings, proxy: routing.activeProfile())
            }
            let result = await withTaskCancellationHandler {
                await request.result
            } onCancel: {
                request.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            modelCatalogTask = nil
            loadingModels = false
            switch result {
            case .success(let models): codexModels = models
            case .failure: modelCatalogUnavailable = true
            }
        }
    }

    func savePrompt() {
        for mode in RewriteMode.allCases {
            let clean = (promptDrafts[mode] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let value = clean.isEmpty || clean == language.prompt(for: mode) ? nil : clean
            savedPrompts[mode] = value
            preferences.set(value, forKey: Self.promptKey(mode))
        }
        savedPromptModels = promptModelDrafts
        if let data = try? JSONEncoder().encode(savedPromptModels) {
            preferences.set(data, forKey: "promptModels")
        }
        backToMessage()
    }

    func saveCLI() {
        if cliSettings.provider != cliDraft.provider || cliSettings.executable != cliDraft.executable {
            invalidateModelCatalog()
        }
        cliSettings = cliDraft
        if let data = try? JSONEncoder().encode(cliSettings) {
            preferences.set(data, forKey: "cliSettings")
        }
        externalReviewDidChange?()
        backToMessage()
    }

    func selectProxy(_ id: UUID?) {
        guard !isProcessing else { return }
        proxySettings.activeID = id
        saveProxySettings()
    }

    func saveProxy(_ profile: ProxyProfile, credential: String, clearCredential: Bool) throws {
        guard !isProcessing else { throw ProxyFailure.unavailable }
        var profile = profile
        profile.address = profile.address.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.username = profile.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let previous = proxySettings.profiles.first { $0.id == profile.id }
        let keep = credential.isEmpty && !clearCredential && previous?.hasCredential == true
            && previous?.transport == profile.transport && previous?.address == profile.address
            && previous?.username == profile.username
        try profile.validate(credential: keep ? "stored" : credential)
        if !keep { try ProxyKeychain.save(credential, for: profile.id) }
        profile.hasCredential = keep || !credential.isEmpty
        if let index = proxySettings.profiles.firstIndex(where: { $0.id == profile.id }) {
            proxySettings.profiles[index] = profile
        } else {
            proxySettings.profiles.append(profile)
        }
        proxySettings.activeID = profile.id
        saveProxySettings()
    }

    func removeProxy(_ profile: ProxyProfile) throws {
        guard !isProcessing else { throw ProxyFailure.unavailable }
        if profile.hasCredential { try ProxyKeychain.save("", for: profile.id) }
        proxySettings.profiles.removeAll { $0.id == profile.id }
        if proxySettings.activeID == profile.id { proxySettings.activeID = nil }
        saveProxySettings()
    }

    private func saveProxySettings() {
        if let data = try? JSONEncoder().encode(proxySettings) {
            preferences.set(data, forKey: "proxySettings")
        }
        invalidateModelCatalog()
        externalReviewDidChange?()
    }

    private func invalidateModelCatalog() {
        modelCatalogTask?.cancel()
        modelCatalogTask = nil
        codexModels = []
        loadingModels = false
        modelCatalogUnavailable = false
    }

    private static func promptKey(_ mode: RewriteMode) -> String {
        mode == .edit ? "systemPrompt" : "compositionPrompt"
    }

    func backToMessage() {
        page = .message
        focusEditor()
    }

    func restoreFailedDraft() {
        guard let failedDraft, selection == nil, draft.isEmpty, !isProcessing else { return }
        draft = failedDraft
        draftMode = failedMode
        feedback = .idle
        focusEditor()
    }

    func submit(insertion: Insertion? = nil) {
        guard canSubmit else { return }
        let original = draft
        let currentPresentation = presentation
        let mode = draftMode
        failedDraft = nil
        feedback = .idle

        process(original, mode: mode, copyResult: insertion == nil) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                if presentation == currentPresentation && selection == nil {
                    selection = message.entry
                    showingOriginal = false
                    if insertion == nil {
                        feedback = message.copied ? .copied : .error(language.text(.clipboardError))
                    }
                    if page == .message { insertion?(message) }
                }
            case .failure(let error):
                failedDraft = original
                failedMode = mode
                if presentation == currentPresentation && selection == nil {
                    feedback = .error(cliError(error))
                    focusEditor()
                }
            }
        }
    }

    func submitSelectedText(_ text: String, completion: @escaping (Result<ProcessedMessage, Error>) -> Void) -> Bool {
        guard !isProcessing, voicePhase == nil, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        process(text, mode: .edit, copyResult: false, completion: completion)
        return true
    }

    func cliError(_ error: Error) -> String {
        if error is ProxyFailure { return language.text(.proxyError) }
        return (error as? CodexCLI.Failure)?.description(in: language) ?? language.text(.cliError)
    }

    private func process(_ original: String, mode: RewriteMode, copyResult: Bool,
                         completion: @escaping (Result<ProcessedMessage, Error>) -> Void) {
        let prompt = savedPrompts[mode] ?? language.prompt(for: mode)
        let settings = cliSettings
        let routing = proxySettings
        let model = savedPromptModels[mode] ?? PromptModelSettings()
        let tone = tone
        isProcessing = true
        Task {
            let result: Result<ProcessedMessage, Error>
            do {
                let revised = try await Task.detached(priority: .userInitiated) {
                    try CodexCLI.rewrite(original, prompt: prompt, tone: tone, mode: mode, settings: settings,
                                         model: model, proxy: routing.activeProfile())
                }.value
                let entry = HistoryEntry(original: original, revised: revised, tone: tone, mode: mode)
                history.insert(entry, at: 0)
                history = Array(history.prefix(10))
                if let data = try? JSONEncoder().encode(history) {
                    preferences.set(data, forKey: "history")
                }
                result = .success(ProcessedMessage(entry: entry, copied: copyResult && writeToClipboard(revised)))
            } catch {
                result = .failure(error)
            }
            isProcessing = false
            completion(result)
        }
    }

    func startDictation(_ mode: RewriteMode) {
        guard canDictate else { return }
        guard let speechLocale else {
            feedback = .error(language.text(.speechNotSupported))
            return
        }
        let id = UUID()
        dictationID = id
        voiceMode = mode
        voicePhase = .preparing
        feedback = .idle
        permissionTask = Task { [weak self] in
            do {
                try await SpeechDictation.requestPermissions()
                guard let self, dictationID == id else { return }
                let session = SpeechDictation(
                    onTranscript: { [weak self] in self?.transcript = $0 },
                    onCompletion: { [weak self] in self?.completeDictation($0) }
                )
                dictation = session
                try session.start(locale: speechLocale)
                voicePhase = .listening
                permissionTask = nil
            } catch {
                guard let self, dictationID == id else { return }
                stopDictation()
                feedback = .error(language.text((error as? SpeechDictation.Failure)?.key ?? .speechInterrupted))
                focusEditor()
            }
        }
    }

    func finishDictation(insertion: Insertion? = nil) {
        switch voicePhase {
        case .listening:
            dictationInsertion = insertion
            voicePhase = .finishing
            dictation?.finish()
        case .ready:
            submitDictation(insertion: insertion)
        default:
            break
        }
    }

    func cancelDictation() {
        stopDictation()
        focusEditor()
    }

    private func completeDictation(_ result: Result<String, SpeechDictation.Failure>) {
        dictation = nil
        switch result {
        case .success(let text):
            transcript = text
            if voicePhase == .finishing {
                submitDictation(insertion: dictationInsertion)
            } else {
                voicePhase = .ready
            }
        case .failure(let error):
            if !transcript.isEmpty {
                draft = editorText
                draftMode = voiceMode
            }
            stopDictation()
            feedback = .error(language.text(error.key))
            focusEditor()
        }
    }

    private func submitDictation(insertion: Insertion?) {
        draft = editorText
        draftMode = voiceMode
        stopDictation()
        submit(insertion: insertion)
    }

    private func stopDictation() {
        dictationID = nil
        permissionTask?.cancel()
        permissionTask = nil
        dictation?.cancel()
        dictation = nil
        dictationInsertion = nil
        transcript = ""
        voicePhase = nil
    }

    func copyVisibleMessage() {
        guard selection != nil else { return }
        feedback = writeToClipboard(visibleResult) ? .copied : .error(language.text(.clipboardError))
    }

    private func focusEditor() {
        if page == .message && selection == nil { focusRequest += 1 }
    }

    private func writeToClipboard(_ text: String) -> Bool {
        clipboard.clearContents()
        return clipboard.setString(text, forType: .string)
    }
}
