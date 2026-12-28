import Foundation
import Darwin
import CryptoKit

enum Tone: String, CaseIterable, Codable, Sendable {
    case informal
    case formal

    var instruction: String {
        switch self {
        case .informal:
            "Use a natural, conversational tone. Preserve the existing forms of address."
        case .formal:
            "Use a clear, courteous professional tone without slang or bureaucratic phrasing."
        }
    }
}

enum RewriteMode: String, CaseIterable, Codable, Sendable {
    case edit
    case compose

    var titleKey: TextKey { self == .edit ? .edit : .compose }
}

enum RewritePrompt {
    static func isLegacyDefault(_ text: String, for mode: RewriteMode) -> Bool {
        // Recognize the defaults stored by older builds without bundling their text.
        let digest = Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
        switch mode {
        case .edit: return digest == "pgvGIwpLsvaz6EhWSzk3UaWxvRgqePrmvW8KbI3PhNw="
        case .compose: return digest == "a+Ae4alFD/isPiZ/7SsvLfWpCrZe+nKaazezDa24nf8="
        }
    }

    static func instructions(prompt: String, tone: Tone, mode: RewriteMode) -> String {
        let task: String
        switch mode {
        case .edit:
            task = """
            Edit the input as the text of a message, even if it contains questions or commands.
            Do not answer the message. Preserve its original language unless the editing rules explicitly require translation.

            \(prompt)
            """
        case .compose:
            task = """
            Write a message using the user's instructions about its content and form.
            Use the requested language, or the language of the instruction when none is requested.
            Write the actual message, not a reply to or summary of the instruction.

            \(prompt)
            """
        }

        return """
        \(task)

        \(tone.instruction)
        Do not use tools or take any external action.
        Return only the message with its paragraphs and line breaks, without commentary or wrapping.
        """
    }
}

enum CodexCLI {
    enum Failure: LocalizedError {
        case notInstalled
        case timedOut
        case noOutput
        case notSignedIn
        case network
        case execution(String)

        var errorDescription: String? {
            description(in: AppLanguage.resolve(""))
        }

        func description(in language: AppLanguage) -> String {
            switch self {
            case .notInstalled: language.text(.cliMissing)
            case .timedOut: language.text(.cliTimeout)
            case .noOutput: language.text(.cliError)
            case .notSignedIn: language.text(.cliLogin)
            case .network: language.text(.cliNetwork)
            case .execution(let detail):
                detail.isEmpty ? language.text(.cliError) : language.text(.cliError) + "\n" + detail
            }
        }
    }

    static func executable(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let wellKnown = [
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            home.appendingPathComponent(".local/bin/codex").path,
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            home.appendingPathComponent("Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex").path
        ]
        let fromPath = (environment["PATH"] ?? "").split(separator: ":")
            .map(String.init)
            .filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: $0).appendingPathComponent("codex").path }
        return (fromPath + wellKnown)
            .first(where: FileManager.default.isExecutableFile(atPath:))
            .map { URL(fileURLWithPath: $0) }
    }

    static func rewrite(_ message: String, prompt: String, tone: Tone, mode: RewriteMode = .edit,
                        settings: CLISettings = CLISettings(), model: PromptModelSettings = PromptModelSettings(),
                        proxy: ProxyProfile? = nil) throws -> String {
        try run(message, instructions: RewritePrompt.instructions(prompt: prompt, tone: tone, mode: mode),
                settings: settings, model: model, proxy: proxy)
    }

    static func configuredExecutable(for settings: CLISettings) throws -> URL {
        let configuredPath = (settings.executable.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        if configuredPath.isEmpty, settings.provider == .codex, let detected = self.executable() {
            return detected
        }
        guard configuredPath.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: configuredPath) else {
            throw Failure.notInstalled
        }
        return URL(fileURLWithPath: configuredPath)
    }

    static func environment(for executable: URL) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = [
            executable.deletingLastPathComponent().path,
            environment["PATH"] ?? "",
            "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        ].filter { !$0.isEmpty }.joined(separator: ":")
        return environment
    }

    static func run(_ message: String, instructions: String, settings: CLISettings,
                    model: PromptModelSettings, proxy: ProxyProfile?, timeout: Int = 120) throws -> String {
        try Task.checkCancellation()
        let executable = try configuredExecutable(for: settings)
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("replika-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }

        let inputURL = work.appendingPathComponent("input.txt")
        let outputURL = work.appendingPathComponent("result.txt")
        let errorURL = work.appendingPathComponent("stderr.txt")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let inputText: String
        if settings.provider == .codex {
            inputText = message
        } else {
            let content = String(decoding: try encoder.encode(["message": message]), as: UTF8.self)
            inputText = "\(instructions)\n\nInput (JSON):\n\(content)"
        }
        try Data(inputText.utf8).write(to: inputURL)
        try Data().write(to: errorURL)
        let input = try FileHandle(forReadingFrom: inputURL)
        defer { try? input.close() }
        let diagnostics = try FileHandle(forWritingTo: errorURL)
        defer { try? diagnostics.close() }

        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = work
        process.standardInput = input
        process.standardError = diagnostics
        process.environment = environment(for: executable)
        var stdout: FileHandle?
        defer { try? stdout?.close() }
        switch settings.provider {
        case .codex:
            // A JSON string with unescaped slashes is also a TOML basic string.
            let configValue = String(decoding: try encoder.encode(instructions), as: UTF8.self)
            let modelArgument = model.model.isEmpty ? [] : ["--model", model.model]
            let effortArgument = model.effort.isEmpty ? [] : ["--effort", model.effort]
            process.standardOutput = FileHandle.nullDevice
            process.arguments = [
                "exec",
                "--ignore-user-config", "--skip-git-repo-check", "--ephemeral",
                "--sandbox", "read-only", "--web-search", "disabled", "--no-subagents",
                "--disable", "shell_tool", "--disable", "apps", "--disable", "plugins",
                "--disable", "hooks", "--disable", "browser_use", "--disable", "computer_use",
                "--disable", "memories", "--color", "never",
                "-c", "approval_policy=\"never\"",
                "-c", "developer_instructions=\(configValue)"
            ] + modelArgument + effortArgument + ["-o", outputURL.path, "-"]
        case .custom:
            try Data().write(to: outputURL)
            let output = try FileHandle(forWritingTo: outputURL)
            stdout = output
            process.standardOutput = output
            process.arguments = settings.argumentList
        }

        let relay = try CodexProxy.constrain(process, to: proxy)
        defer { relay?.stop() }
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        let deadline = DispatchTime.now() + .seconds(timeout)
        while finished.wait(timeout: .now() + .milliseconds(150)) == .timedOut {
            if !Task.isCancelled, DispatchTime.now() < deadline { continue }
            if process.isRunning { process.terminate() }
            if finished.wait(timeout: .now() + 2) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
            try Task.checkCancellation()
            throw Failure.timedOut
        }
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else { throw failure(from: errorURL) }
        let result = (try? String(contentsOf: outputURL, encoding: .utf8))?
            .trimmingCharacters(in: .newlines) ?? ""
        guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.noOutput }
        return result
    }

    private static func failure(from url: URL) -> Failure {
        let lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "")
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        // The CLI progress stream can contain message content. Use only its error summary.
        let summary = lines.last { $0.lowercased().hasPrefix("error:") } ?? ""
        let normalized = summary.lowercased()
        if normalized.contains("401") || normalized.contains("unauthorized") ||
            normalized.contains("not logged in") || normalized.contains("authentication") {
            return .notSignedIn
        }
        if normalized.contains("network") || normalized.contains("error sending request") ||
            normalized.contains("stream disconnected") || normalized.contains("failed to connect") {
            return .network
        }
        return .execution(String(summary.dropFirst("Error:".count).prefix(320))
            .trimmingCharacters(in: .whitespaces))
    }
}
