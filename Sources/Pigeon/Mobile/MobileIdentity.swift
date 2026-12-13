import CryptoKit
import Foundation

/// The Mac's long-term identity for the phone link, and the phones paired
/// with it. Two 0600 files in `<config dir>/mobile/`:
///
/// - identity.json: this Mac's static X25519 key. Phones pin its public
///   half at pairing; losing or replacing the file unpairs every phone.
/// - devices.json: the paired phones' public keys and names.
///
/// Files, not the Keychain, for the same reason as credentials.json
/// (Keychain ACLs follow the code signature, which changes with every
/// build). dev and prod have separate directories, so each pairs on its
/// own.
///
/// Every write reads first and refuses if the existing file can't be
/// understood: rewriting devices.json from an empty list after a failed
/// read would silently unpair every phone; regenerating identity.json
/// would do the same.
enum MobileIdentity {
    struct Device: Codable, Equatable, Identifiable {
        /// Base64 of the phone's static public key: its identity.
        var id: String
        var name: String
        var pairedAt: Date
        var lastSeen: Date?

        var key: Data? { Data(base64Encoded: id) }
    }

    enum StoreError: LocalizedError {
        case unreadable(String, String)
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .unreadable(let file, let reason):
                return "\(AppVariant.configDirectoryDisplayPath)/mobile/\(file) \(reason). "
                    + "Fix or remove the file (removing identity.json unpairs every phone)."
            case .writeFailed(let reason):
                return "Couldn't save phone pairing data: \(reason)"
            }
        }
    }

    static var directory: URL {
        AppVariant.configDirectoryURL.appendingPathComponent("mobile")
    }

    private static var identityURL: URL { directory.appendingPathComponent("identity.json") }
    private static var devicesURL: URL { directory.appendingPathComponent("devices.json") }

    private struct IdentityFile: Codable {
        var key: String
    }

    // MARK: Identity

    /// This Mac's key, created on first use.
    static func macKey() throws -> Curve25519.KeyAgreement.PrivateKey {
        if let data = try read(identityURL, name: "identity.json") {
            guard let file = try? JSONDecoder().decode(IdentityFile.self, from: data),
                  let raw = Data(base64Encoded: file.key),
                  let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
            else { throw StoreError.unreadable("identity.json", "isn't a valid key file") }
            return key
        }
        let key = Curve25519.KeyAgreement.PrivateKey()
        try save(IdentityFile(key: key.rawRepresentation.base64EncodedString()), to: identityURL)
        return key
    }

    // MARK: Devices

    static func devices() throws -> [Device] {
        guard let data = try read(devicesURL, name: "devices.json") else { return [] }
        guard let devices = try? decoder.decode([Device].self, from: data) else {
            throw StoreError.unreadable("devices.json", "isn't a list of paired devices")
        }
        return devices
    }

    /// Add or rename a device (pairing again with the same phone keeps
    /// one entry).
    static func add(key: Data, name: String) throws -> Device {
        var all = try devices()
        let id = key.base64EncodedString()
        let device: Device
        if let index = all.firstIndex(where: { $0.id == id }) {
            all[index].name = name
            all[index].lastSeen = Date()
            device = all[index]
        } else {
            device = Device(id: id, name: name, pairedAt: Date(), lastSeen: Date())
            all.append(device)
        }
        try save(all, to: devicesURL)
        return device
    }

    static func remove(id: String) throws {
        var all = try devices()
        let before = all.count
        all.removeAll { $0.id == id }
        guard all.count != before else { return }
        try save(all, to: devicesURL)
    }

    static func touch(id: String, name: String) throws {
        var all = try devices()
        guard let index = all.firstIndex(where: { $0.id == id }) else { return }
        all[index].lastSeen = Date()
        all[index].name = name
        try save(all, to: devicesURL)
    }

    // MARK: Files

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// The file's bytes, nil when it doesn't exist yet; throws when it
    /// exists but can't be read.
    private static func read(_ url: URL, name: String) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw StoreError.unreadable(name, "couldn't be read (\(error.localizedDescription))")
        }
    }

    /// Write-then-rename: never observable half written, 0600 from the
    /// moment it exists.
    private static func save<T: Encodable>(_ value: T, to url: URL) throws {
        let fm = FileManager.default
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let data = try encoder.encode(value)
            let tmp = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
            guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600])
            else { throw StoreError.writeFailed("couldn't create a file in \(directory.path)") }
            guard rename(tmp.path, url.path) == 0 else {
                let reason = String(cString: strerror(errno))
                try? fm.removeItem(at: tmp)
                throw StoreError.writeFailed(reason)
            }
        } catch let error as StoreError {
            throw error
        } catch {
            throw StoreError.writeFailed(error.localizedDescription)
        }
    }
}
