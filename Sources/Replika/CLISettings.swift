import Foundation

struct CLISettings: Codable, Equatable, Sendable {
    enum Provider: String, CaseIterable, Codable, Sendable {
        case codex, custom
    }

    var provider: Provider = .codex
    var executable = ""
    var arguments = ""
    var model = ""

    var argumentList: [String] {
        arguments.split(whereSeparator: \.isNewline).map(String.init)
    }
}
