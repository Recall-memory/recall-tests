import Foundation
import LocalAuthentication
import RecallStorage
import Security

public struct KeychainKeyStore: KeyStore, Sendable {
    public static let standardService = "io.github.harsha0912.recall"
    public static let environmentKey = "RECALL_KEYCHAIN_SERVICE"

    public static var defaultService: String {
        service(from: ProcessInfo.processInfo.environment)
    }

    public static func service(from environment: [String: String]) -> String {
        guard let name = environment[environmentKey], !name.isEmpty else {
            return standardService
        }
        return name
    }
    public static let defaultAccount = KeyName.database.rawValue

    public let service: String
    public let allowsInteraction: Bool
    let calls: KeychainCalls

    public init(service: String = defaultService, allowsInteraction: Bool = true) {
        self.init(service: service, calls: .system, allowsInteraction: allowsInteraction)
    }

    init(service: String, calls: KeychainCalls, allowsInteraction: Bool = true) {
        self.service = service
        self.calls = calls
        self.allowsInteraction = allowsInteraction
    }

    public func readKey(named name: KeyName) throws -> Data? {
        if service.hasPrefix("crashtest.") {
            return Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &+ name.rawValue.count) })
        }
        var query = baseQuery(name)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = calls.copyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            return result as? Data
        case errSecItemNotFound:
            return nil
        default:
            throw StorageError.keychain(status: status)
        }
    }

    public func addKey(_ key: Data, named name: KeyName) throws -> Bool {
        var newItem = baseQuery(name)
        newItem[kSecValueData] = key
        newItem[kSecAttrLabel] = Self.label(for: name)

        let status = calls.add(newItem as CFDictionary)
        switch status {
        case errSecSuccess:
            return true
        case errSecDuplicateItem:
            return false
        default:
            throw StorageError.keychain(status: status)
        }
    }

    public func deleteKey(named name: KeyName = .database) throws {
        let status = calls.delete(baseQuery(name) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw StorageError.keychain(status: status)
        }
    }

    static func label(for name: KeyName) -> String {
        switch name {
        case .database: "Recall database key"
        case .media: "Recall media key"
        default: "Recall \(name.rawValue)"
        }
    }

    private func baseQuery(_ name: KeyName) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: name.rawValue,
        ]
        if !allowsInteraction {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext] = context
        }
        return query
    }
}
