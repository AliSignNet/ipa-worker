import Foundation
import Security

/// 设备侧唯一的安全存储入口。业务层不允许直接把令牌写进 JSON 或 UserDefaults。
public final class KeychainStore {
    private let service: String

    public init(service: String) {
        self.service = service
    }

    public func data(for account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw WorkerError(.protocolViolation, message: "keychain read failed", detail: "OSStatus \(status)")
        }
        return data
    }

    public func set(_ data: Data, for account: String,
                    accessible: CFString = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessible
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add.merge(attributes) { _, new in new }
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw WorkerError(.protocolViolation, message: "keychain write failed", detail: "OSStatus \(addStatus)")
            }
        } else if status != errSecSuccess {
            throw WorkerError(.protocolViolation, message: "keychain update failed", detail: "OSStatus \(status)")
        }
    }

    public func remove(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Worker 设备身份：P-256 私钥只存在 Keychain / Secure Enclave，主站保存公钥。
public final class DeviceIdentity {
    private let tag: String
    private let privateKey: SecKey

    public init(tag: String = "worker.device.identity") throws {
        self.tag = tag
        if let existing = try Self.loadKey(tag: tag) {
            self.privateKey = existing
            return
        }
        let generated = try Self.generateKey(tag: tag)
        self.privateKey = generated
    }

    /// X9.63 未压缩点（04 || X || Y）的 Base64，注册时提交。
    public var publicKeyBase64: String {
        get throws {
            guard let pub = SecKeyCopyPublicKey(privateKey),
                  let data = SecKeyCopyExternalRepresentation(pub, nil) as Data? else {
                throw WorkerError(.deviceCapabilityMissing, message: "public key unavailable")
            }
            return data.base64EncodedString()
        }
    }

    /// 使用 ECDSA P-256 + SHA-256，返回 DER 签名。
    public func sign(_ data: Data) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            privateKey,
            .ecdsaSignatureMessageX962SHA256,
            data as CFData,
            &error
        ) as Data? else {
            let detail = error?.takeRetainedValue().localizedDescription ?? "unknown"
            throw WorkerError(.protocolViolation, message: "signature failed", detail: detail)
        }
        return signature
    }

    // MARK: - Keychain

    private static func baseQuery(tag: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: Data(tag.utf8),
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom
        ]
    }

    private static func loadKey(tag: String) throws -> SecKey? {
        var query = baseQuery(tag: tag)
        query[kSecReturnRef as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let key = result else {
            throw WorkerError(.deviceCapabilityMissing, message: "identity key unavailable", detail: "OSStatus \(status)")
        }
        return (key as! SecKey)
    }

    private static func generateKey(tag: String) throws -> SecKey {
        var error: Unmanaged<CFError>?
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: Data(tag.utf8),
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
        ]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            let detail = error?.takeRetainedValue().localizedDescription ?? "unknown"
            throw WorkerError(.deviceCapabilityMissing, message: "identity key generation failed", detail: detail)
        }
        return key
    }
}
