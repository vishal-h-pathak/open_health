import Foundation

/// A pre-made ring key that the Mac copies into the app's Documents folder as `ring.key`,
/// so it never has to be typed or go through the pasteboard. The key is only handed to
/// pairing and the Keychain: never log it or put it in a status string.
enum RingKeyFile {
    static let name = "ring.key"

    static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(name)
    }

    enum State: Equatable { case absent, invalid, ready }

    /// What a request to pair a factory-reset ring may do.
    enum PairAction: Equatable {
        case installKeyFile
        case refuseInvalidFile
        case confirmNewKey(replacesSavedKey: Bool)
    }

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

    static func state(at url: URL) -> State {
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        return read(at: url) == nil ? .invalid : .ready
    }

    /// A new key may only be minted when there is no key file at all, valid or not.
    static func pairAction(file: State, hasSavedKey: Bool) -> PairAction {
        switch file {
        case .ready: return .installKeyFile
        case .invalid: return .refuseInvalidFile
        case .absent: return .confirmNewKey(replacesSavedKey: hasSavedKey)
        }
    }

    /// True when a pairing failure shows the ring was asked to take the key, so it may
    /// already hold it. A failed connection or serial read says nothing about that.
    static func ringMayHoldKey(afterPairingError message: String) -> Bool {
        message.contains("set_auth_key") || message.contains("verification failed")
    }

    /// Save `key`, read it back, and only then delete the file it came from.
    @MainActor
    static func adopt(_ key: String, from url: URL,
                      save: @MainActor (String) -> OSStatus,
                      load: () -> String?) -> Adoption {
        guard save(key) == errSecSuccess, load() == key else { return .notSaved }
        // Leave a file that has since been replaced with a different key.
        guard read(at: url) == key.lowercased() else { return .savedButNotDeleted }
        do { try FileManager.default.removeItem(at: url) } catch { return .savedButNotDeleted }
        return .adopted
    }
}
