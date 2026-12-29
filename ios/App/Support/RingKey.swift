import Foundation
import Security

/// The ring's 16-byte key, kept in the Keychain of this iPhone only.
enum RingKey {
    enum Failure: LocalizedError {
        case notSaved(OSStatus)

        var errorDescription: String? {
            switch self {
            case .notSaved(let status): "The key could not be saved on this iPhone (error \(status))."
            }
        }
    }

    private static let item: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "com.akerbalnerd.ouraapp.ring-key",
        kSecAttrAccount: "ring",
    ]

    static func load() -> Data? {
        var query = item
        query[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    static func save(_ key: Data) throws {
        delete()
        var query = item
        query[kSecValueData] = key
        // Background syncs run while the phone is locked.
        query[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw Failure.notSaved(status) }
    }

    static func delete() {
        SecItemDelete(item as CFDictionary)
    }

    /// Reads 32 hexadecimal digits, ignoring spaces and colons.
    static func parse(_ text: String) -> Data? {
        let digits = text.filter { !$0.isWhitespace && $0 != ":" }
        guard digits.count == 32, digits.allSatisfy(\.isHexDigit) else { return nil }
        var bytes = Data()
        var index = digits.startIndex
        while index < digits.endIndex {
            let next = digits.index(index, offsetBy: 2)
            guard let byte = UInt8(digits[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
