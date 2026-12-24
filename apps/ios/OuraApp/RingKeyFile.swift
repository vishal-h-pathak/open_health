import Foundation
import Security

/// A pre-made ring key that the Mac copies into the app's Documents folder as `ring.key`,
/// so it never has to be typed or go through the pasteboard. The key is only handed to
/// pairing and the Keychain: never log it or put it in a status string.
enum RingKeyFile {
    static let name = "ring.key"

    static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(name)
    }

    enum State: Equatable { case absent, invalid, ready }

    /// Where a key that is not yet proven against the ring comes from.
    enum Source: Equatable { case keyFile, pendingKey }

    /// What a request to pair a factory-reset ring may do.
    enum PairAction: Equatable {
        case installKeyFile
        case refuseInvalidFile
        case installPendingKey
        case confirmNewKey(replacesSavedKey: Bool)
    }

    /// `.adopted`: the key is saved and no key file holding it is left.
    enum Adoption: Equatable { case adopted, notSaved, savedButNotDeleted }

    /// Exactly 32 hex characters, ignoring case and surrounding whitespace.
    static func parse(_ data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.utf8.count == 32, key.utf8.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }) else { return nil }
        return key.lowercased()
    }

    static func read(at url: URL) -> String? {
        (try? Data(contentsOf: url)).flatMap(parse)
    }

    /// Every detected key file is also kept out of iCloud and computer backups.
    static func state(at url: URL) -> State {
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        var file = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? file.setResourceValues(values)
        return read(at: url) == nil ? .invalid : .ready
    }

    /// A new key may only be minted when there is no key file at all, valid or not,
    /// and no key left over from an unfinished attempt.
    static func pairAction(file: State, hasSavedKey: Bool, hasPendingKey: Bool) -> PairAction {
        switch file {
        case .ready: return .installKeyFile
        case .invalid: return .refuseInvalidFile
        case .absent: return hasPendingKey ? .installPendingKey : .confirmNewKey(replacesSavedKey: hasSavedKey)
        }
    }

    /// False only for failures known to happen before the pair command is sent.
    /// Interruptions, dropped links and timeouts leave open that the ring took the key.
    static func ringMayHoldKey(afterPairingError message: String) -> Bool {
        !message.contains("reading the ring serial") && !message.contains("auth key must be")
    }
}

/// One Keychain entry, or an in-memory stand-in under test.
struct KeySlot {
    var load: () -> String?
    var save: @MainActor (String) -> OSStatus
    var clear: () -> Void

    /// Save and read back.
    @MainActor func store(_ key: String) -> Bool {
        save(key) == errSecSuccess && load() == key
    }
}

/// The life of a ring key on this iPhone. A key counts as proven only once the ring
/// has authenticated with it, and no copy of an unproven key is dropped before that.
@MainActor
struct KeyLedger {
    /// The key sync uses.
    let current: KeySlot
    /// A key minted here whose installation has not been confirmed.
    let pending: KeySlot
    /// The key a recovery attempt replaced, so it can be put back.
    let previous: KeySlot
    let defaults: UserDefaults
    let keyFile: URL

    /// Holds a timestamp, never anything derived from the key.
    static let installAttemptKey = "ring.key-install-attempted-at"

    /// A key from `ring.key` may have been sent to the ring without being adopted.
    var installAttempted: Bool { defaults.object(forKey: Self.installAttemptKey) != nil }

    func markInstallAttempt() {
        defaults.set(Date().timeIntervalSince1970, forKey: Self.installAttemptKey)
    }

    static func newKey() -> String? {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// The key to mint onto a ring, stored as pending BEFORE it is sent. A later
    /// attempt gets the same one. Nil when there is a key file, or it cannot be stored.
    func keyForMinting(generate: () -> String? = KeyLedger.newKey) -> String? {
        guard RingKeyFile.state(at: keyFile) == .absent else { return nil }
        if let key = pending.load() { return key }
        guard let key = generate(), pending.store(key) else { return nil }
        return key
    }

    /// Call once the ring has authenticated with `key`. This is the only place that
    /// deletes `ring.key`.
    @discardableResult
    func authenticated(with key: String) -> RingKeyFile.Adoption {
        let key = key.lowercased()
        if current.load()?.lowercased() != key, !current.store(key) { return .notSaved }
        if pending.load() == key { pending.clear() }
        previous.clear()
        if FileManager.default.fileExists(atPath: keyFile.path) {
            // A file holding some other key stays, with its recovery action.
            guard RingKeyFile.read(at: keyFile) == key else { return .adopted }
            do { try FileManager.default.removeItem(at: keyFile) } catch { return .savedButNotDeleted }
        }
        defaults.removeObject(forKey: Self.installAttemptKey)
        return .adopted
    }

    /// Whether trying `key` would replace a different saved key.
    func replacesSavedKey(_ key: String) -> Bool {
        current.load().map { $0.lowercased() != key.lowercased() } ?? false
    }

    /// Save `key` so a sync can try it, setting aside any different saved key.
    func beginTrial(_ key: String) -> Bool {
        if let saved = current.load() {
            if saved.lowercased() != key, !previous.store(saved) { return false }
        } else {
            previous.clear()
        }
        if current.store(key) { return true }
        endTrial(key, rejected: false)
        return false
    }

    /// The trial did not authenticate. Puts a replaced key back, and drops a rejected
    /// one that replaced nothing. True when an earlier key was restored.
    @discardableResult
    func endTrial(_ key: String, rejected: Bool) -> Bool {
        if let old = previous.load() {
            guard current.store(old) else { return false }
            previous.clear()
            return true
        }
        if rejected, current.load() == key { current.clear() }
        return false
    }
}
