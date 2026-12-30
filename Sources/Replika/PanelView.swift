import AppKit
import SwiftUI

struct PanelView: View {
    @ObservedObject var store: RewriteStore
    let submitWithReturn: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var liveResult: LiveReview.Result?
    @State private var choosingReviewApps = false

    static let size = CGSize(width: 462, height: 346)

    private var dark: Bool { scheme == .dark }
    private var surface: Color { dark ? Color(red: 0.122, green: 0.137, blue: 0.145) : Color(red: 0.97, green: 0.975, blue: 0.979) }
    private var field: Color { dark ? Color(red: 0.154, green: 0.171, blue: 0.18) : .white }
    private var accent: Color { dark ? Color(red: 0.43, green: 0.83, blue: 0.71) : Color(red: 0.04, green: 0.39, blue: 0.31) }
    private var divider: Color { .primary.opacity(dark ? 0.13 : 0.09) }
    private var copied: Bool { store.feedback == .copied }
    private var bubble: MessageBubble { MessageBubble(anchor: store.bubble) }

    private func t(_ key: TextKey) -> String { store.language.text(key) }

    private func toneTitle(_ tone: Tone) -> String { t(tone == .informal ? .informal : .formal) }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 12)
                .frame(height: 51)
            Rectangle().fill(divider).frame(height: 1)
            Group {
                switch store.page {
                case .message: message
                case .history: history
                case .settings: settings
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(store.bubble.isBelow ? .top : .bottom, MessageBubble.tailHeight)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(surface, in: bubble)
        .clipShape(bubble)
        .overlay {
            bubble.stroke(divider, lineWidth: 1).allowsHitTesting(false)
        }
        .tint(accent)
        .environment(\.locale, store.language.locale)
        .environment(\.layoutDirection, store.language.isRightToLeft ? .rightToLeft : .leftToRight)
    }

    private var header: some View {
        HStack(spacing: 4) {
            Button(action: store.showHistory) {
                HStack(spacing: 9) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(store.page == .history ? accent : .secondary)
                    Text(store.history.first?.preview ?? t(.history))
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.head)
                    Image(systemName: store.page == .history ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .frame(height: 31)
                .contentShape(Rectangle())
            }
            .buttonStyle(ChromeButtonStyle(selected: store.page == .history))
            .accessibilityLabel(t(.history))
            .help(t(.history))
            .disabled(store.voicePhase != nil)

            iconButton(
                "arrow.clockwise",
                label: store.showingOriginal ? t(.revised) : t(.original),
                selected: store.showingOriginal,
                action: store.flipMessage
            )
            .disabled(store.selection == nil || store.page != .message)
            iconButton("gearshape", label: t(.settings), selected: store.page == .settings, action: store.openSettings)
                .disabled(store.voicePhase != nil)
        }
    }

    private var message: some View {
        let request = store.reviewRequest
        return messageBody
            .task(id: request) {
                liveResult = nil
                guard let request else { return }
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                let result = await store.review(request)
                guard !Task.isCancelled, request == store.reviewRequest else { return }
                liveResult = result
            }
    }

    private var messageBody: some View {
        VStack(spacing: 10) {
            messageField
                .frame(maxHeight: .infinity)
            if let phase = store.voicePhase {
                voiceControls(phase)
            } else {
                if store.canDictate { voiceButtons }
                messageFooter
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 13)
        .padding(.bottom, 13)
    }

    private var messageField: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let selection = store.selection {
                Text(resultTitle(for: selection))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(copied ? accent : .secondary)
                FlipSides(
                    angle: store.showingOriginal ? 180 : 0,
                    front: MessageEditor(text: selection.revised, editable: false, accessibilityName: t(.revised),
                                         fontSize: CGFloat(store.fontSize)),
                    back: MessageEditor(text: selection.original, editable: false, accessibilityName: t(.original),
                                        fontSize: CGFloat(store.fontSize))
                )
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.36), value: store.showingOriginal)
            } else {
                if store.voicePhase != nil {
                    Text(store.voiceMode == .compose ? t(.voiceInstruction) : t(.dictate))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(accent)
                }
                ZStack(alignment: .topLeading) {
                    MessageEditor(
                        text: store.editorText,
                        editable: !store.isProcessing && store.voicePhase == nil,
                        focusRequest: store.focusRequest,
                        followsText: store.voicePhase != nil,
                        accessibilityName: t(.empty),
                        fontSize: CGFloat(store.fontSize),
                        liveSpelling: store.reviewsSpelling,
                        improvements: liveResult?.request == store.reviewRequest ? liveResult?.annotations ?? [] : [],
                        onChange: store.draftChanged,
                        onSubmit: submitWithReturn
                    )
                    if store.editorText.isEmpty {
                        Text(store.voicePhase == nil ? t(.empty) : t(.dictate))
                            .font(.system(size: CGFloat(store.fontSize)))
                            .foregroundStyle(.secondary)
                            .padding(.top, store.reviewsSpelling ? 8 : 1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
            if case .error(let detail) = store.feedback {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .lineLimit(3)
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(copied ? accent.opacity(dark ? 0.18 : 0.105) : field, in: .rect(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(copied ? accent.opacity(0.48) : divider, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: copied)
    }

    private func resultTitle(for entry: HistoryEntry) -> String {
        if entry.mode == .compose {
            return store.showingOriginal ? t(.voiceInstruction) : t(.composed)
        }
        return store.showingOriginal ? t(.original) : t(.revised)
    }

    private var voiceButtons: some View {
        HStack(spacing: 8) {
            actionButton(t(.instruction), systemImage: "waveform") {
                store.startDictation(.compose)
            }
            actionButton(t(.dictate), systemImage: "mic") {
                store.startDictation(.edit)
            }
            Spacer(minLength: 0)
        }
        .frame(height: 30)
    }

    private func voiceControls(_ phase: RewriteStore.VoicePhase) -> some View {
        HStack(spacing: 8) {
            switch phase {
            case .preparing:
                ProgressView().controlSize(.small)
                Text(t(.preparing))
            case .listening:
                Image(systemName: "record.circle")
                    .foregroundStyle(.red)
                Text(t(.recording))
            case .finishing:
                ProgressView().controlSize(.small)
                Text(t(.transcribing))
            case .ready:
                Image(systemName: "checkmark.circle")
                    .foregroundStyle(accent)
                Text(t(.ready))
            }
            Spacer(minLength: 0)
            actionButton(t(.cancel), systemImage: "xmark", action: store.cancelDictation)
            if phase == .listening || phase == .ready {
                actionButton(t(.submit), systemImage: "checkmark", filled: true) { store.finishDictation() }
            }
        }
        .font(.system(size: 12, weight: .medium))
        .frame(height: 32)
    }

    private var messageFooter: some View {
        HStack(spacing: 8) {
            if store.selection != nil {
                if copied {
                    Label(t(.copied), systemImage: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(accent)
                }
                Spacer(minLength: 0)
                iconButton("doc.on.doc", label: t(.copy), action: store.copyVisibleMessage)
                actionButton(t(.new), systemImage: "square.and.pencil", action: store.newMessage)
            } else if store.isProcessing {
                ProgressView().controlSize(.small)
                Text(t(.working))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                tones
                Spacer(minLength: 0)
                if store.failedDraft != nil && store.draft.isEmpty {
                    Button(t(.restore), action: store.restoreFailedDraft)
                        .buttonStyle(ChromeButtonStyle())
                        .font(.system(size: 11))
                } else {
                    Text("⇧↵ " + t(.newline))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                actionButton(store.draftMode == .compose ? t(.compose) : t(.edit),
                             systemImage: "return", filled: true) { store.submit() }
                    .disabled(!store.canSubmit)
            }
        }
        .frame(height: 32)
    }

    private var tones: some View {
        HStack(spacing: 2) {
            ForEach(Tone.allCases, id: \.self) { tone in
                Button {
                    store.tone = tone
                } label: {
                    Text(toneTitle(tone))
                        .font(.system(size: 11, weight: store.tone == tone ? .semibold : .medium))
                        .foregroundStyle(store.tone == tone ? accent : .secondary)
                        .padding(.horizontal, 7)
                        .frame(height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ChromeButtonStyle(selected: store.tone == tone))
                .accessibilityAddTraits(store.tone == tone ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Color.primary.opacity(0.045), in: .rect(cornerRadius: 9))
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(t(.history)).font(.system(size: 15, weight: .semibold))
                Spacer()
                if !store.history.isEmpty {
                    Text("\(store.history.count) / 10")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if store.history.isEmpty {
                Text(t(.noHistory))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(store.history) { entry in
                            Button {
                                store.select(entry)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(entry.preview)
                                        .lineLimit(1)
                                        .truncationMode(.head)
                                        .font(.system(size: 13, weight: .medium))
                                    Text("\(toneTitle(entry.tone)) · \(entry.date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: store.language.locale)))")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(ChromeButtonStyle(selected: store.selection?.id == entry.id))
                        }
                    }
                }
            }
        }
        .padding(16)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker(t(.settings), selection: $store.settingsSection) {
                ForEach(RewriteStore.SettingsSection.allCases, id: \.self) { section in
                    Text(t(section.title)).tag(section)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            switch store.settingsSection {
            case .general: generalSettings
            case .language: languageSettings
            case .input:
                if choosingReviewApps {
                    reviewAppsSettings
                } else {
                    inputSettings
                }
            case .prompts: promptSettings
            case .cli: cliSettings
            case .proxy: ProxyPanel(store: store)
            }
        }
        .padding(16)
        .onChange(of: store.settingsSection) { _, _ in choosingReviewApps = false }
        .onDisappear { choosingReviewApps = false }
    }

    private var generalSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(t(.startAtLogin), isOn: Binding(
                get: { store.startAtLogin },
                set: store.setStartAtLogin
            ))
            .toggleStyle(.checkbox)
            if store.loginNeedsApproval {
                Button(t(.loginApproval), action: LoginItem.openSettings)
                    .font(.system(size: 12))
            }
            if store.loginChangeFailed {
                Text(t(.loginError))
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
            }
            Spacer()
            Label(store.hotKeyAvailable ? "⌃⌥⌘Space" : "⌃⌥⌘Space ✕", systemImage: "keyboard")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear(perform: store.refreshLoginItem)
    }

    private var inputSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(t(.fontSize)).accessibilityHidden(true)
                Slider(value: Binding(
                    get: { Double(store.fontSize) },
                    set: { store.fontSize = Int($0) }
                ), in: Double(RewriteStore.fontSizes.lowerBound)...Double(RewriteStore.fontSizes.upperBound), step: 1)
                .accessibilityLabel(t(.fontSize))
                .frame(maxWidth: 136)
                Text(store.fontSize, format: .number)
                    .monospacedDigit()
                    .frame(width: 24, alignment: .trailing)
            }
            Text(t(.empty))
                .font(.system(size: CGFloat(store.fontSize)))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(height: 26, alignment: .leading)
            Toggle(t(.autoInsert), isOn: $store.autoInsert)
                .toggleStyle(.checkbox)
            Toggle(t(.interactiveReview), isOn: $store.interactiveReview)
                .toggleStyle(.checkbox)
                .help(t(.interactiveReviewHelp))
            HStack {
                Toggle(t(.externalReview), isOn: $store.externalReview)
                    .toggleStyle(.checkbox)
                    .help(t(.externalReviewHelp))
                Spacer(minLength: 4)
                Button(t(.reviewApps)) { choosingReviewApps = true }
            }
            Toggle(t(.visualSpelling), isOn: Binding(get: { store.visualSpelling }, set: store.setVisualSpelling))
                .toggleStyle(.checkbox)
                .disabled(!store.externalReview)
            if !store.accessibilityAllowed {
                VStack(alignment: .leading, spacing: 6) {
                    Text(t(.accessibilityNeeded))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    actionButton(t(.grantAccess), systemImage: "accessibility", action: store.requestAccessibility)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var reviewAppsSettings: some View {
        let workspace = NSWorkspace.shared
        var names = Dictionary(uniqueKeysWithValues: store.externalReviewApps.map { id in
            let url = workspace.urlForApplication(withBundleIdentifier: id)
            let fallback = id == "ru.keepcoder.Telegram" ? "Telegram" : id == "org.telegram.desktop" ? "Telegram Desktop" : id
            return (id, url?.deletingPathExtension().lastPathComponent ?? fallback)
        })
        for app in workspace.runningApplications where app.activationPolicy == .regular {
            if let id = app.bundleIdentifier { names[id] = app.localizedName ?? id }
        }
        let apps = names.sorted { lhs, rhs in lhs.value.localizedStandardCompare(rhs.value) == .orderedAscending }
        return VStack(alignment: .leading, spacing: 8) {
            Button(t(.input), systemImage: store.language.isRightToLeft ? "chevron.right" : "chevron.left") {
                choosingReviewApps = false
            }
            Text(t(.externalReviewHelp))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(apps, id: \.key) { id, name in
                        Toggle(name, isOn: Binding(
                            get: { store.externalReviewApps.contains(id) },
                            set: { store.setExternalReviewApp(id, allowed: $0) }
                        ))
                        .toggleStyle(.checkbox)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var languageSettings: some View {
        VStack(alignment: .leading, spacing: 13) {
            Picker(t(.language), selection: $store.languageChoice) {
                Text(t(.automatic)).tag("")
                ForEach(AppLanguage.codes, id: \.self) { code in
                    Text(AppLanguage.nativeName(for: code)).tag(code)
                }
            }
            Picker(t(.dictate), selection: $store.dictationChoice) {
                Text(t(.automatic)).tag("")
                ForEach(AppLanguage.codes.filter { SpeechDictation.locale(for: $0) != nil }, id: \.self) { code in
                    Text(AppLanguage.nativeName(for: code)).tag(code)
                }
            }
            if store.speechLocale == nil {
                Label(t(.speechNotSupported), systemImage: "mic.slash")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .pickerStyle(.menu)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var promptSettings: some View {
        VStack(alignment: .leading, spacing: 9) {
            Picker(t(.prompts), selection: $store.promptMode) {
                ForEach(RewriteMode.allCases, id: \.self) { mode in
                    Text(t(mode.titleKey)).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            if store.usesCodex {
                promptModelSettings
            }
            MessageEditor(
                text: store.promptDraft,
                editable: true,
                accessibilityName: t(.prompts),
                fontSize: CGFloat(store.fontSize),
                onChange: store.promptChanged
            )
            .padding(11)
            .background(field, in: .rect(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10).strokeBorder(divider, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            HStack {
                Spacer()
                actionButton(t(.reset), systemImage: "arrow.counterclockwise", action: store.resetPrompt)
                actionButton(t(.save), systemImage: "checkmark", filled: true, action: store.savePrompt)
            }
            .frame(height: 32)
        }
        .onAppear(perform: store.refreshModelCatalog)
    }

    private var promptModelSettings: some View {
        let selection = store.promptModelDraft
        let efforts = store.promptEfforts
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Picker(t(.model), selection: Binding(
                    get: { store.promptModelDraft.model },
                    set: store.choosePromptModel
                )) {
                    Text(t(.automatic)).tag("")
                    if !selection.model.isEmpty, !store.codexModels.contains(where: { $0.id == selection.model }) {
                        Text(selection.model).tag(selection.model)
                    }
                    ForEach(store.codexModels) { model in
                        Text(model.displayName).tag(model.id)
                    }
                }
                if store.loadingModels {
                    ProgressView().controlSize(.small)
                        .frame(width: 32, height: 24)
                        .accessibilityLabel(t(.working))
                } else {
                    iconButton("arrow.clockwise", label: t(.refreshModels), action: store.refreshModelCatalog)
                        .frame(height: 24)
                }
            }
            Picker(t(.reasoningEffort), selection: Binding(
                get: { store.promptModelDraft.effort },
                set: store.choosePromptEffort
            )) {
                Text(t(.automatic)).tag("")
                if !selection.effort.isEmpty, !efforts.contains(selection.effort) {
                    Text(selection.effort).tag(selection.effort)
                }
                ForEach(efforts, id: \.self) { effort in
                    Text(effort).tag(effort)
                }
            }
            if store.modelCatalogUnavailable {
                Text(t(.modelCatalogUnavailable))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(t(.modelCatalogUnavailable))
            }
        }
        .pickerStyle(.menu)
    }

    private var cliSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(t(.cli), selection: $store.cliDraft.provider) {
                Text("Codex (OpenAI)").tag(CLISettings.Provider.codex)
                Text(t(.custom)).tag(CLISettings.Provider.custom)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            LabeledContent(t(.executable)) {
                TextField(t(.executable), text: $store.cliDraft.executable,
                          prompt: Text(store.cliDraft.provider == .codex ? t(.automatic) : "/path/to/cli"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
            }
            if store.cliDraft.provider == .codex {
                Spacer()
            } else {
                Text(t(.arguments)).font(.system(size: 11)).foregroundStyle(.secondary)
                MessageEditor(text: store.cliDraft.arguments, editable: true, accessibilityName: t(.arguments),
                              onChange: { store.cliDraft.arguments = $0 })
                .padding(8)
                .background(field, in: .rect(cornerRadius: 8))
                Text("UTF-8 stdin → CLI → UTF-8 stdout")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .environment(\.layoutDirection, .leftToRight)
            }
            HStack {
                Spacer()
                actionButton(t(.save), systemImage: "checkmark", filled: true, action: store.saveCLI)
            }
        }
    }

    private func iconButton(_ icon: String, label: String, selected: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 32, height: 31)
                .contentShape(Rectangle())
        }
        .buttonStyle(ChromeButtonStyle(selected: selected))
        .accessibilityLabel(label)
        .help(label)
    }

    private func actionButton(_ title: String, systemImage: String, filled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.76)
                .foregroundStyle(filled ? (dark ? .black : .white) : .primary)
                .padding(.horizontal, 10)
                .frame(height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(ChromeButtonStyle(fill: filled ? accent : nil, selected: !filled))
    }
}

private struct ChromeButtonStyle: ButtonStyle {
    var fill: Color?
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        ChromeButton(label: configuration.label, pressed: configuration.isPressed, fill: fill, selected: selected)
    }

    private struct ChromeButton<Label: View>: View {
        let label: Label
        let pressed: Bool
        let fill: Color?
        let selected: Bool
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            label
                .background {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(fill ?? .primary.opacity(selected ? 0.075 : 0))
                        .overlay {
                            RoundedRectangle(cornerRadius: 7)
                                .fill(Color.primary.opacity(pressed ? 0.12 : 0))
                        }
                }
                .opacity(enabled ? 1 : 0.33)
        }
    }
}

private struct FlipSides<Front: View, Back: View>: View, Animatable {
    nonisolated var angle: Double
    let front: Front
    let back: Back

    nonisolated var animatableData: Double {
        get { angle }
        set { angle = newValue }
    }

    var body: some View {
        if angle < 90 {
            front.rotation3DEffect(.degrees(angle), axis: (x: 0, y: 1, z: 0))
        } else {
            back.rotation3DEffect(.degrees(angle - 180), axis: (x: 0, y: 1, z: 0))
        }
    }
}
