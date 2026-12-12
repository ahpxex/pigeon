import Foundation

/// API-key store: a user-only JSON file at credentials.json in the
/// variant's config dir (~/.config/pigeon, or ~/.config/pigeon-dev for
/// the dev build) mapping provider ID → key.
///
/// Deliberately NOT the macOS Keychain: Keychain item ACLs are bound to
/// the app's code identity, and for an app built from source that means
/// authorization prompts whenever the identity shifts — unusable in a
/// rebuild-heavy dev loop, and confusing after every update. A 0600 file
/// is the same trust model used by gh/aws/claude CLI credentials; full-
/// disk encryption covers at rest.
///
/// Entries are keyed by a stable UUID string: an AgentProvider's id, or a
/// fixed constant for single-slot services (see SystemOneSettings).
enum CredentialsStore {
    static var url: URL {
        AppVariant.configDirectoryURL.appendingPathComponent("credentials.json")
    }

    /// A fresh dev environment starts from a copy of the production keys
    /// (built-in provider UUIDs are fixed constants, so the entries map
    /// cleanly). A copy, not a shared file: the two apps must never write
    /// into each other's store. Runs once, before the first read or write,
    /// whichever caller gets there first.
    private static let seeded: Void = seedFromProductionIfNeeded()

    private static func seedFromProductionIfNeeded() {
        let fm = FileManager.default
        guard AppVariant.isDev, !fm.fileExists(atPath: url.path) else { return }
        let production = AppVariant.productionConfigDirectoryURL
            .appendingPathComponent("credentials.json")
        guard let data = try? Data(contentsOf: production) else { return }
        try? fm.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(
            atPath: url.path, contents: data,
            attributes: [.posixPermissions: 0o600])
    }

    enum StoreError: LocalizedError {
        case unreadable(String)
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .unreadable(let reason):
                return "\(AppVariant.configDirectoryDisplayPath)/credentials.json \(reason), "
                    + "so keys can't be saved (saving would drop the others). Fix or remove the file."
            case .writeFailed(let reason):
                return "Couldn't save the key: \(reason)"
            }
        }
    }

    static func read(account: String) -> String? {
        (try? load())?[account]
    }

    /// Every mutation reads the whole file first and refuses to write if
    /// it can't: rewriting from an empty map after a failed read would
    /// silently delete every other stored key.
    static func write(account: String, value: String) throws {
        var all = try load()
        guard all[account] != value else { return }
        all[account] = value
        try save(all)
    }

    static func delete(account: String) throws {
        var all = try load()
        guard all.removeValue(forKey: account) != nil else { return }
        try save(all)
    }

    /// Re-key an entry to a new account, keeping the existing value at the
    /// destination if both exist. Used when a provider's ID is migrated to
    /// its stable form.
    static func move(from oldAccount: String, to newAccount: String) throws {
        guard oldAccount != newAccount else { return }
        var all = try load()
        guard let value = all.removeValue(forKey: oldAccount) else { return }
        if all[newAccount] == nil { all[newAccount] = value }
        try save(all)
    }

    /// The stored map; empty when there is no file yet. A file that
    /// exists but can't be read or decoded throws.
    private static func load() throws -> [String: String] {
        _ = seeded
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return [:]
        } catch {
            throw StoreError.unreadable("couldn't be read (\(error.localizedDescription))")
        }
        guard let all = try? JSONDecoder().decode([String: String].self, from: data) else {
            throw StoreError.unreadable("isn't a JSON map of keys")
        }
        return all
    }

    private static func save(_ all: [String: String]) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try encoder.encode(all)
            // Write-then-rename so the file is never observable partially
            // written, and is 0600 from the moment it exists. rename(2)
            // replaces atomically and also works when there is no file yet.
            let tmp = dir.appendingPathComponent(".credentials.\(UUID().uuidString).tmp")
            guard fm.createFile(
                atPath: tmp.path, contents: data,
                attributes: [.posixPermissions: 0o600])
            else { throw StoreError.writeFailed("couldn't create a file in \(dir.path)") }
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
