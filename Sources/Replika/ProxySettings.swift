import Foundation
import Security

struct ProxyProfile: Codable, Identifiable, Sendable {
    enum Transport: String, CaseIterable, Codable, Sendable {
        case http = "HTTP"
        case https = "HTTPS"
        case socks5 = "SOCKS5"
    }

    var id = UUID()
    var transport: Transport = .https
    var address = ""
    var username = ""
    var hasCredential = false

    var title: String { "\(transport.rawValue) · \(address)" }

    var endpoint: ProxyEndpoint? { ProxyEndpoint(address) }

    func validate(credential: String) throws {
        guard endpoint != nil else { throw ProxyFailure.invalid }
        switch transport {
        case .http, .https:
            guard !username.contains(":"), username.utf8.count <= 1024, credential.utf8.count <= 2048 else {
                throw ProxyFailure.invalid
            }
            if username.isEmpty, !credential.utf8.allSatisfy({ (33...126).contains($0) }) {
                throw ProxyFailure.invalid
            }
        case .socks5:
            guard username.utf8.count <= 255, credential.utf8.count <= 255,
                  username.isEmpty == credential.isEmpty else { throw ProxyFailure.invalid }
        }
    }
}

struct ProxyEndpoint: Sendable {
    let host: String
    let port: UInt16

    init?(_ address: String) {
        guard !address.isEmpty, address.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || [45, 46, 58, 91, 93, 95].contains($0)
        }), let components = URLComponents(string: "http://\(address)"),
              let name = components.host, !name.isEmpty, let number = components.port,
              let port = UInt16(exactly: number), port > 0 else { return nil }
        host = name.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !host.isEmpty else { return nil }
        self.port = port
    }

    var authority: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
}

struct ProxySettings: Codable, Sendable {
    var profiles: [ProxyProfile] = []
    var activeID: UUID?

    func activeProfile() throws -> ProxyProfile? {
        guard let activeID else { return nil }
        guard let profile = profiles.first(where: { $0.id == activeID }) else { throw ProxyFailure.invalid }
        return profile
    }
}

enum ProxyFailure: Error {
    case invalid, credential, unavailable
}

enum ProxyKeychain {
    private static func query(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.replika.message-editor.proxy",
            kSecAttrAccount as String: id.uuidString
        ]
    }

    static func credential(_ id: UUID) throws -> String {
        var attributes = query(id)
        attributes[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(attributes as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let secret = String(data: data, encoding: .utf8), !secret.isEmpty else {
            throw ProxyFailure.credential
        }
        return secret
    }

    static func save(_ secret: String, for id: UUID) throws {
        let attributes = query(id)
        if secret.isEmpty {
            let result = SecItemDelete(attributes as CFDictionary)
            guard result == errSecSuccess || result == errSecItemNotFound else { throw ProxyFailure.credential }
            return
        }
        let value = [kSecValueData as String: Data(secret.utf8)]
        let updated = SecItemUpdate(attributes as CFDictionary, value as CFDictionary)
        if updated == errSecItemNotFound {
            let added = SecItemAdd(attributes.merging(value) { _, value in value } as CFDictionary, nil)
            guard added == errSecSuccess else { throw ProxyFailure.credential }
        } else if updated != errSecSuccess {
            throw ProxyFailure.credential
        }
    }
}
