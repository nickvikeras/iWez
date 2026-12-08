import CryptoKit
import Foundation
import Security
#if canImport(UIKit)
import UIKit
#endif

/// Which kind of key signs for this install (§6.3). Reported as it is: the iOS 27 simulator on
/// the build Mac has a Secure Enclave, so it gets an enclave key too (week 1).
public enum DeviceKeyKind: String, Sendable, Hashable, Codable {
    /// Secure Enclave P-256 key with `.privateKeyUsage` only: signing never prompts.
    case secureEnclave = "secure-enclave"
    /// Software P-256 key where `SecureEnclave.isAvailable` is false; only a throwaway sshd's
    /// `authorized_keys` should list it.
    case softwareDevKey = "software-dev-key"

    public var label: String {
        switch self {
        case .secureEnclave: "Secure Enclave key"
        case .softwareDevKey: "dev key"
        }
    }
}

/// Where the key's blob lives: the Keychain in the app, anything else in tests.
public protocol DeviceKeyStorage: Sendable {
    /// The stored blob, or nil when there is none.
    func read(account: String) throws -> Data?
    func add(account: String, label: String, data: Data) throws
}

public enum DeviceKeyError: Error, CustomStringConvertible, Equatable {
    case accessControl
    case create(kind: DeviceKeyKind, underlying: String)
    case reload(kind: DeviceKeyKind, underlying: String)
    case keychain(operation: String, status: OSStatus)
    case sign(String)

    public var description: String {
        switch self {
        case .accessControl: "SecAccessControlCreateWithFlags failed"
        case let .create(kind, error): "creating the \(kind.rawValue) key failed: \(error)"
        case let .reload(kind, error): "the stored \(kind.rawValue) key cannot be loaded: \(error)"
        case let .keychain(operation, status):
            "Keychain \(operation) failed: \(status) \(SecCopyErrorMessageString(status, nil).map { $0 as String } ?? "")"
        case let .sign(error): "signing failed: \(error)"
        }
    }
}

/// Generic-password Keychain items, accessible after first unlock on this device only, so a
/// relaunch while the screen is locked still finds the blob.
public struct KeychainKeyStorage: DeviceKeyStorage {
    public let service: String

    public init(service: String = "dev.nickv.iwez.devicekey") {
        self.service = service
    }

    public func read(account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw DeviceKeyError.keychain(operation: "read", status: status) }
            return data
        case errSecItemNotFound:
            return nil
        default:
            throw DeviceKeyError.keychain(operation: "read", status: status)
        }
    }

    public func add(account: String, label: String, data: Data) throws {
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrLabel as String: label,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data,
        ]
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw DeviceKeyError.keychain(operation: "add", status: status) }
    }
}

/// The device's SSH user key (§6.3): P-256, `ecdsa-sha2-nistp256`.
public final class DeviceKey: Sendable {
    private enum PrivateKey: @unchecked Sendable {
        // CryptoKit keys are immutable values.
        case secureEnclave(SecureEnclave.P256.Signing.PrivateKey)
        case software(P256.Signing.PrivateKey)
    }

    public static let keyType = "ecdsa-sha2-nistp256"
    static let curveName = "nistp256"

    public let kind: DeviceKeyKind
    /// Uncompressed SEC1 point (65 bytes: 0x04 ‖ X ‖ Y).
    public let publicKeySEC1: Data
    private let privateKey: PrivateKey

    private init(_ privateKey: PrivateKey) {
        self.privateKey = privateKey
        switch privateKey {
        case let .secureEnclave(key):
            kind = .secureEnclave
            publicKeySEC1 = key.publicKey.x963Representation
        case let .software(key):
            kind = .softwareDevKey
            publicKeySEC1 = key.publicKey.x963Representation
        }
    }

    /// A software key (tests, harnesses).
    public convenience init(softwareKey: P256.Signing.PrivateKey) {
        self.init(.software(softwareKey))
    }

    /// Returns the stored key, or creates and stores one when none exists: a Secure Enclave key
    /// where available, else a software "dev key". A stored blob that cannot be loaded is an error;
    /// the key is never replaced silently, because hosts authorize it by its public key.
    public static func loadOrCreate(
        storage: some DeviceKeyStorage,
        secureEnclaveAvailable: Bool = SecureEnclave.isAvailable
    ) throws -> (key: DeviceKey, created: Bool) {
        let kind: DeviceKeyKind = secureEnclaveAvailable ? .secureEnclave : .softwareDevKey
        if let blob = try storage.read(account: kind.rawValue) {
            do {
                switch kind {
                case .secureEnclave:
                    let enclaveKey = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob)
                    return (DeviceKey(.secureEnclave(enclaveKey)), false)
                case .softwareDevKey:
                    let softwareKey = try P256.Signing.PrivateKey(rawRepresentation: blob)
                    return (DeviceKey(.software(softwareKey)), false)
                }
            } catch {
                throw DeviceKeyError.reload(kind: kind, underlying: String(describing: error))
            }
        }
        let key: DeviceKey
        let blob: Data
        switch kind {
        case .secureEnclave:
            guard let access = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .privateKeyUsage, nil
            ) else { throw DeviceKeyError.accessControl }
            do {
                let enclaveKey = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
                key = DeviceKey(.secureEnclave(enclaveKey))
                blob = enclaveKey.dataRepresentation
            } catch {
                throw DeviceKeyError.create(kind: kind, underlying: String(describing: error))
            }
        case .softwareDevKey:
            let softwareKey = P256.Signing.PrivateKey()
            key = DeviceKey(.software(softwareKey))
            blob = softwareKey.rawRepresentation
        }
        try storage.add(account: kind.rawValue, label: kind == .secureEnclave ? "iWez device key" : "iWez dev key", data: blob)
        return (key, true)
    }

    /// ECDSA P-256 over SHA-256 of `data` (CryptoKit hashes it); raw 64-byte r ‖ s.
    public func sign(_ data: Data) async throws -> Data {
        do {
            switch privateKey {
            case let .secureEnclave(key): return try key.signature(for: data).rawRepresentation
            case let .software(key): return try key.signature(for: data).rawRepresentation
            }
        } catch {
            throw DeviceKeyError.sign(String(describing: error))
        }
    }

    /// SSH wire encoding of the public key: string "ecdsa-sha2-nistp256", string "nistp256", string Q.
    public var publicKeyBlob: Data {
        Self.publicKeyBlob(sec1: publicKeySEC1)
    }

    /// `ecdsa-sha2-nistp256 AAAA… <comment>`, one `authorized_keys` line.
    public func authorizedKeysLine(comment: String) -> String {
        "\(Self.keyType) \(publicKeyBlob.base64EncodedString()) \(comment)"
    }

    /// The line with this device's comment, `iwez@<device name>-<model id>`.
    @MainActor
    public func authorizedKeysLine() -> String {
        authorizedKeysLine(comment: DeviceIdentity.defaultKeyComment)
    }

    static func publicKeyBlob(sec1: Data) -> Data {
        var blob = Data()
        for field in [Data(keyType.utf8), Data(curveName.utf8), sec1] {
            let length = UInt32(field.count)
            blob.append(contentsOf: [UInt8(length >> 24), UInt8(length >> 16 & 0xff), UInt8(length >> 8 & 0xff), UInt8(length & 0xff)])
            blob.append(field)
        }
        return blob
    }
}

/// Names this device shows to hosts.
public enum DeviceIdentity {
    /// Hardware model identifier, e.g. `iPad16,3` (the simulated model in the simulator).
    public static var modelIdentifier: String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !simulated.isEmpty {
            return simulated
        }
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: info.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }

    /// The device's name as the system reports it (iOS gives the generic model name, e.g. "iPad",
    /// without the user-assigned-name entitlement).
    @MainActor
    public static var deviceName: String {
        #if canImport(UIKit)
        UIDevice.current.name
        #else
        ProcessInfo.processInfo.hostName
        #endif
    }

    /// `iwez@<device name>-<model id>`, whitespace replaced by `-` so the comment stays one token.
    public static func keyComment(deviceName: String, modelIdentifier: String) -> String {
        "iwez@" + String("\(deviceName)-\(modelIdentifier)".map { $0.isWhitespace ? "-" : $0 })
    }

    @MainActor
    public static var defaultKeyComment: String {
        keyComment(deviceName: deviceName, modelIdentifier: modelIdentifier)
    }
}
