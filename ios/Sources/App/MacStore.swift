import CryptoKit
import Foundation
import PigeonPhone
import Security

/// What the phone remembers about the Macs it paired with:
/// - the list (`PairedMac`: name, the Mac's public key, addresses) in a
///   JSON file in Application Support, protected until first unlock;
/// - this phone's private key for each Mac in the Keychain, this device
///   only (a backup restored elsewhere has to pair again, which is right:
///   the key is what the Mac trusts).
enum MacStore {
    private static let keyService = "dev.ahpx.pigeon.mobile.phone-key"

    private static var fileURL: URL {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return directory.appendingPathComponent("macs.json")
    }

    static func load() -> [PairedMac] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([PairedMac].self, from: data)) ?? []
    }

    static func save(_ macs: [PairedMac]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(macs)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    // MARK: Keys

    static func phoneKey(for macID: String) -> Curve25519.KeyAgreement.PrivateKey? {
        var query = baseQuery(macID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data)
    }

    static func storePhoneKey(_ key: Curve25519.KeyAgreement.PrivateKey, for macID: String) throws {
        SecItemDelete(baseQuery(macID) as CFDictionary)
        var item = baseQuery(macID)
        item[kSecValueData as String] = key.rawRepresentation
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "Couldn't save the key for this Mac (\(status))."])
        }
    }

    static func deletePhoneKey(for macID: String) {
        SecItemDelete(baseQuery(macID) as CFDictionary)
    }

    private static func baseQuery(_ macID: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: keyService,
         kSecAttrAccount as String: macID]
    }
}
