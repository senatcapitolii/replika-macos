import Foundation
import Network
import os

final class CodexProxy: Sendable {
    private struct Tunnel: Sendable {
        let client: NWConnection
        let upstream: NWConnection

        func close() {
            client.cancel()
            upstream.cancel()
        }
    }

    private struct State: Sendable {
        var tunnels: [UUID: Tunnel] = [:]
        var stopped = false
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "replika.proxy")
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let profile: ProxyProfile
    private let endpoint: ProxyEndpoint
    private let credential: String
    private let localPassword = UUID().uuidString

    init(profile: ProxyProfile, credential: String) throws {
        try profile.validate(credential: credential)
        guard let endpoint = profile.endpoint else { throw ProxyFailure.invalid }
        self.profile = profile
        self.endpoint = endpoint
        self.credential = credential
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.preferNoProxies = true
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] client in
            guard let self else { client.cancel(); return }
            self.accept(client)
        }
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + .seconds(3)) == .success, listener.port != nil else {
            stop()
            throw ProxyFailure.unavailable
        }
    }

    deinit { stop() }

    static func constrain(_ process: Process, to profile: ProxyProfile?) throws -> CodexProxy? {
        guard let profile else { return nil }
        let secret = try profile.hasCredential ? ProxyKeychain.credential(profile.id) : ""
        let relay = try CodexProxy(profile: profile, credential: secret)
        try relay.configure(process)
        return relay
    }

    // Seatbelt limits the entire CLI process tree to this listener, even if a client ignores proxy variables.
    func configure(_ process: Process) throws {
        let seatbelt = "/usr/bin/sandbox-exec"
        guard FileManager.default.isExecutableFile(atPath: seatbelt),
              let executable = process.executableURL, let port = listener.port else {
            throw ProxyFailure.unavailable
        }
        let proxyURL = "http://replika:\(localPassword)@127.0.0.1:\(port.rawValue)"
        let proxies = ["http_proxy", "https_proxy", "all_proxy", "no_proxy"]
        var environment = (process.environment ?? ProcessInfo.processInfo.environment).filter {
            !proxies.contains($0.key.lowercased())
        }
        for name in proxies.dropLast() {
            environment[name] = proxyURL
            environment[name.uppercased()] = proxyURL
        }
        process.environment = environment
        process.executableURL = URL(fileURLWithPath: seatbelt)
        process.arguments = ["-p", """
        (version 1)
        (allow default)
        (deny network*)
        (allow network-outbound (remote tcp "localhost:\(port.rawValue)"))
        """, executable.path] + (process.arguments ?? [])
    }

    func stop() {
        listener.cancel()
        let active = state.withLock { state in
            state.stopped = true
            let tunnels = Array(state.tunnels.values)
            state.tunnels.removeAll()
            return tunnels
        }
        active.forEach { $0.close() }
    }

    private func accept(_ client: NWConnection) {
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else { client.cancel(); return }
        let parameters: NWParameters = profile.transport == .https ? .tls : .tcp
        parameters.preferNoProxies = true
        let upstream = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: parameters)
        let tunnel = Tunnel(client: client, upstream: upstream)
        let id = UUID()
        let accepted = state.withLock { state in
            guard !state.stopped, state.tunnels.count < 16 else { return false }
            state.tunnels[id] = tunnel
            return true
        }
        guard accepted else { tunnel.close(); return }
        client.start(queue: queue)
        let transport = profile.transport
        let username = profile.username
        let credential = credential
        let queue = queue
        let authorization = "Basic " + Data("replika:\(localPassword)".utf8).base64EncodedString()
        Task { [weak self] in
            defer {
                tunnel.close()
                _ = self?.state.withLock { $0.tunnels.removeValue(forKey: id) }
            }
            do {
                let request = try await Self.header(from: client)
                let lines = request.text.components(separatedBy: "\r\n")
                let requestLine = lines.first?.split(separator: " ") ?? []
                guard requestLine.count == 3, requestLine[0] == "CONNECT",
                      let destination = ProxyEndpoint(String(requestLine[1])),
                      lines.dropFirst().contains(where: { line in
                          let fields = line.split(separator: ":", maxSplits: 1)
                          return fields.count == 2 && fields[0].lowercased() == "proxy-authorization"
                              && fields[1].trimmingCharacters(in: .whitespaces) == authorization
                      }) else { throw ProxyFailure.invalid }
                upstream.start(queue: queue)
                let buffered: Data
                switch transport {
                case .http, .https:
                    buffered = try await Self.httpConnect(to: destination, via: upstream, username: username,
                                                          credential: credential)
                case .socks5:
                    try await Self.socksConnect(to: destination, via: upstream, username: username, credential: credential)
                    buffered = Data()
                }
                try await Self.send(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8) + buffered, to: client)
                if !request.extra.isEmpty { try await Self.send(request.extra, to: upstream) }
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await Self.forward(from: client, to: upstream) }
                    group.addTask { try await Self.forward(from: upstream, to: client) }
                    defer { tunnel.close() }
                    _ = try await group.next()
                }
            } catch {
                // The relay surfaces failures to Codex as transport errors, without including credentials.
                client.cancel()
            }
        }
    }

    private static func httpConnect(to destination: ProxyEndpoint, via connection: NWConnection,
                                    username: String, credential: String) async throws -> Data {
        let target = destination.authority
        var request = "CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\n"
        if !username.isEmpty {
            let encoded = Data("\(username):\(credential)".utf8).base64EncodedString()
            request += "Proxy-Authorization: Basic \(encoded)\r\n"
        } else if !credential.isEmpty {
            request += "Proxy-Authorization: Bearer \(credential)\r\n"
        }
        try await send(Data((request + "\r\n").utf8), to: connection)
        let response = try await header(from: connection)
        let status = response.text.components(separatedBy: "\r\n").first?.split(separator: " ") ?? []
        guard status.count >= 2, status[0].hasPrefix("HTTP/"),
              let code = Int(status[1]), (200..<300).contains(code) else { throw ProxyFailure.unavailable }
        return response.extra
    }

    private static func socksConnect(to destination: ProxyEndpoint, via connection: NWConnection,
                                     username: String, credential: String) async throws {
        let method: UInt8 = username.isEmpty ? 0 : 2
        try await send(Data([5, 1, method]), to: connection)
        guard try await exact(2, from: connection) == Data([5, method]) else { throw ProxyFailure.unavailable }
        if method == 2 {
            let user = Data(username.utf8)
            let secret = Data(credential.utf8)
            try await send(Data([1, UInt8(user.count)]) + user + Data([UInt8(secret.count)]) + secret, to: connection)
            guard try await exact(2, from: connection) == Data([1, 0]) else { throw ProxyFailure.credential }
        }
        let host = Data(destination.host.utf8)
        guard let size = UInt8(exactly: host.count) else { throw ProxyFailure.invalid }
        // Domain form leaves destination DNS resolution to the SOCKS proxy.
        try await send(Data([5, 1, 0, 3, size]) + host
            + Data([UInt8(destination.port >> 8), UInt8(truncatingIfNeeded: destination.port)]), to: connection)
        let reply = Array(try await exact(4, from: connection))
        guard reply[0] == 5, reply[1] == 0 else { throw ProxyFailure.unavailable }
        let addressLength: Int
        switch reply[3] {
        case 1: addressLength = 4
        case 3: addressLength = Int(try await exact(1, from: connection).first ?? 0)
        case 4: addressLength = 16
        default: throw ProxyFailure.unavailable
        }
        _ = try await exact(addressLength + 2, from: connection)
    }

    private static func header(from connection: NWConnection) async throws -> (text: String, extra: Data) {
        let delimiter = Data([13, 10, 13, 10])
        var buffer = Data()
        while buffer.count < 32_768 {
            let (bytes, end) = try await receive(from: connection, min: 1, max: 4096)
            buffer.append(bytes)
            if let range = buffer.range(of: delimiter), range.upperBound <= 32_768,
               let text = String(data: buffer[..<range.lowerBound], encoding: .utf8) {
                return (text, Data(buffer[range.upperBound...]))
            }
            if end { break }
        }
        throw ProxyFailure.unavailable
    }

    private static func exact(_ count: Int, from connection: NWConnection) async throws -> Data {
        let (bytes, _) = try await receive(from: connection, min: count, max: count)
        guard bytes.count == count else { throw ProxyFailure.unavailable }
        return bytes
    }

    private static func forward(from source: NWConnection, to destination: NWConnection) async throws {
        while true {
            let (bytes, end) = try await receive(from: source, min: 1, max: 65_536)
            if !bytes.isEmpty { try await send(bytes, to: destination) }
            if end { return }
        }
    }

    private static func send(_ data: Data, to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private static func receive(from connection: NWConnection, min: Int, max: Int) async throws -> (Data, Bool) {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: min, maximumLength: max) { data, _, complete, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: (data ?? Data(), complete)) }
            }
        }
    }
}
