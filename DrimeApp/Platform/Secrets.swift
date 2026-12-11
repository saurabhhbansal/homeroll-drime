import Foundation
import Security
import LocalAuthentication
import CryptoKit

enum Secrets {
    static let token = "drime.personal-token"
    static let quarantineKey = "quarantine-key"
    private static let service = "net.cloudroll.photos"

    private static func query(_ name: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: name]
    }

    static func read(_ name: String, context: LAContext? = nil) throws -> Data? {
        var request = query(name)
        request[kSecReturnData as String] = true
        if let context { request[kSecUseAuthenticationContext as String] = context }
        var value: CFTypeRef?
        let result = SecItemCopyMatching(request as CFDictionary, &value)
        if result == errSecItemNotFound { return nil }
        guard result == errSecSuccess, let bytes = value as? Data else { throw RollError.locked }
        return bytes
    }

    static func save(_ bytes: Data, name: String, biometric: Bool = false) throws {
        var record = query(name)
        record[kSecValueData as String] = bytes
        if biometric {
            guard let control = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                               .biometryCurrentSet, nil) else { throw RollError.locked }
            record[kSecAttrAccessControl as String] = control
        } else {
            record[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }
        let status = SecItemAdd(record as CFDictionary, nil)
        if status == errSecDuplicateItem && !biometric {
            guard SecItemUpdate(query(name) as CFDictionary, [kSecValueData as String: bytes] as CFDictionary)
                == errSecSuccess else { throw RollError.locked }
        } else if status != errSecSuccess {
            throw RollError.locked
        }
    }

    static func remove(_ name: String) throws {
        let status = SecItemDelete(query(name) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw RollError.locked }
    }

    static func localQuarantineKey(createIfMissing: Bool) throws -> SymmetricKey {
        if let bytes = try read(quarantineKey) {
            guard bytes.count == 32 else { throw RollError.integrity }
            return SymmetricKey(data: bytes)
        }
        guard createIfMissing else { throw RollError.locked }
        let key = SymmetricKey(size: .bits256)
        try save(key.withUnsafeBytes { Data($0) }, name: quarantineKey)
        return key
    }

    static func biometrics() throws -> LAContext {
        let context = LAContext()
        context.localizedFallbackTitle = ""
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else {
            throw RollError.locked
        }
        return context
    }
}
