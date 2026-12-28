import Darwin
import Foundation

struct CodexModel: Decodable, Identifiable, Sendable {
    struct Effort: Decodable, Sendable {
        let reasoningEffort: String
    }

    let model: String
    let displayName: String
    let supportedReasoningEfforts: [Effort]
    let isDefault: Bool?
    let inputModalities: [String]?

    var id: String { model }

    var efforts: [String] {
        var seen: Set<String> = []
        return supportedReasoningEfforts.map(\.reasoningEffort).filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

enum CodexModelCatalog {
    private struct Page: Decodable {
        let data: [CodexModel]
        let nextCursor: String?
    }

    static func load(settings: CLISettings, proxy: ProxyProfile? = nil) throws -> [CodexModel] {
        let executable = try CodexCLI.configuredExecutable(for: settings)
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = executable
        // Match the OpenAI provider used by the isolated rewrite command.
        process.arguments = ["app-server", "--listen", "stdio://", "-c", "model_provider=\"openai\""]
        process.environment = CodexCLI.environment(for: executable)
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        let writer = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        // The server can exit between requests, for example when a CLI version lacks app-server.
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw CodexCLI.Failure.noOutput }
        let relay = try CodexProxy.constrain(process, to: proxy)
        defer { relay?.stop() }
        try process.run()
        defer {
            try? writer.close()
            try? reader.close()
            if finished.wait(timeout: .now() + .milliseconds(100)) == .timedOut, process.isRunning {
                process.terminate()
                if finished.wait(timeout: .now() + .milliseconds(500)) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    process.waitUntilExit()
                }
            }
        }

        var connection = Connection(input: writer, output: reader)
        try connection.send([
            "id": 1, "method": "initialize",
            "params": ["clientInfo": ["name": "replika", "title": "Replika",
                                      "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"]]
        ])
        _ = try connection.result(for: 1)
        try connection.send(["method": "initialized"])

        var models: [CodexModel] = []
        var ids: Set<String> = []
        var cursors: Set<String> = []
        var cursor: String?
        var requestID = 2
        repeat {
            var params: [String: Any] = ["limit": 100, "includeHidden": false]
            if let cursor { params["cursor"] = cursor }
            try connection.send(["id": requestID, "method": "model/list", "params": params])
            let page = try JSONDecoder().decode(Page.self, from: connection.result(for: requestID))
            models += page.data.filter { model in
                !model.id.isEmpty && model.inputModalities?.contains("text") != false && ids.insert(model.id).inserted
            }
            cursor = page.nextCursor
            if let cursor, !cursors.insert(cursor).inserted { throw CodexCLI.Failure.noOutput }
            requestID += 1
        } while cursor != nil
        guard !models.isEmpty else { throw CodexCLI.Failure.noOutput }
        return models
    }

    private struct Connection {
        let input: FileHandle
        let output: FileHandle
        private let deadline = DispatchTime.now() + .seconds(18)
        private var buffer = Data()

        init(input: FileHandle, output: FileHandle) {
            self.input = input
            self.output = output
        }

        func send(_ object: [String: Any]) throws {
            try Task.checkCancellation()
            var data = try JSONSerialization.data(withJSONObject: object)
            data.append(0x0a)
            try input.write(contentsOf: data)
        }

        mutating func result(for id: Int) throws -> Data {
            while true {
                try Task.checkCancellation()
                let remaining = Int64(deadline.uptimeNanoseconds) - Int64(DispatchTime.now().uptimeNanoseconds)
                guard remaining > 0 else { throw CodexCLI.Failure.timedOut }
                if let newline = buffer.firstIndex(of: 0x0a) {
                    let line = Data(buffer[..<newline])
                    buffer.removeSubrange(...newline)
                    guard let response = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                          response["id"] as? Int == id else { continue }
                    guard let result = response["result"] else { throw CodexCLI.Failure.noOutput }
                    return try JSONSerialization.data(withJSONObject: result)
                }
                guard buffer.count < 4 * 1024 * 1024 else { throw CodexCLI.Failure.noOutput }
                var descriptor = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
                let timeout = Int32(min(250, (remaining + 999_999) / 1_000_000))
                let readable = poll(&descriptor, 1, timeout)
                if readable == 0 || (readable < 0 && errno == EINTR) { continue }
                guard readable > 0 else { throw CodexCLI.Failure.noOutput }
                var bytes = [UInt8](repeating: 0, count: 8192)
                let count = read(output.fileDescriptor, &bytes, bytes.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw CodexCLI.Failure.noOutput }
                buffer.append(contentsOf: bytes.prefix(count))
            }
        }
    }
}
