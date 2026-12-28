import Foundation

struct CLISettings: Codable, Equatable, Sendable {
    enum Provider: String, CaseIterable, Codable, Sendable {
        case codex, custom
    }

    var provider: Provider = .codex
    var executable = ""
    var arguments = ""
    // Older releases stored one model for both prompts here.
    var model: String?

    var argumentList: [String] {
        arguments.split(whereSeparator: \.isNewline).map(String.init)
    }
}

struct PromptModelSettings: Codable, Equatable, Sendable {
    var model = ""
    var effort = ""
}
