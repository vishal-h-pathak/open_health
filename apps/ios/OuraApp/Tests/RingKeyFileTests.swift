import XCTest
@testable import OuraApp

/// Every key here is an obvious fake.
final class RingKeyFileTests: XCTestCase {
    private let fake = "00112233445566778899aabbccddeeff"
    private let old = "ffeeddccbbaa99887766554433221100"
    private var file: URL!
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() {
        super.setUp()
        file = FileManager.default.temporaryDirectory.appendingPathComponent("ring-\(UUID().uuidString).key")
        suite = "ring-key-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: file)
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func write(_ text: String) throws {
        try Data(text.utf8).write(to: file)
    }

    func testParseAcceptsExactly32HexCharactersInAnyCase() {
        XCTAssertEqual(RingKeyFile.parse(Data(fake.utf8)), fake)
        XCTAssertEqual(RingKeyFile.parse(Data("  \(fake.uppercased())\r\n".utf8)), fake)
    }

    func testParseRejectsEverythingElse() {
        for text in ["", String(fake.dropLast()), fake + "0", String(fake.dropLast()) + "g",
                     fake.prefix(16) + " " + fake.suffix(16), fake + "\n" + fake] {
            XCTAssertNil(RingKeyFile.parse(Data(text.utf8)), "accepted \(text.count) characters")
        }
        XCTAssertNil(RingKeyFile.parse(Data([0xff, 0xfe])))
    }

    func testStateFollowsTheFile() throws {
        XCTAssertEqual(RingKeyFile.state(at: file), .absent)
        try write("not a key")
        XCTAssertEqual(RingKeyFile.state(at: file), .invalid)
        try write(fake + "\n")
        XCTAssertEqual(RingKeyFile.state(at: file), .ready)
    }

    /// In-memory Keychain entries. `failing` makes saves to an entry fail.
    private final class Box {
        var value: String?
        var failing = false
        var slot: KeySlot {
            KeySlot(load: { self.value },
                    save: { key in
                        if self.failing { return errSecInteractionNotAllowed }
                        self.value = key
                        return errSecSuccess
                    },
                    clear: { self.value = nil })
        }
    }
    private let current = Box(), pending = Box(), previous = Box()

    @MainActor private var ledger: KeyLedger {
        KeyLedger(current: current.slot, pending: pending.slot, previous: previous.slot,
                  defaults: defaults, keyFile: file)
    }

    func testDetectedKeyFileIsExcludedFromBackup() throws {
        try write(fake)
        XCTAssertEqual(RingKeyFile.state(at: file), .ready)
        let fresh = URL(fileURLWithPath: file.path)
        XCTAssertEqual(try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testNewKeyIsOnlyOfferedWithoutAKeyFileOrPendingKey() {
        for saved in [false, true] {
            for waiting in [false, true] {
                XCTAssertEqual(RingKeyFile.pairAction(file: .ready, hasSavedKey: saved, hasPendingKey: waiting), .installKeyFile)
                XCTAssertEqual(RingKeyFile.pairAction(file: .invalid, hasSavedKey: saved, hasPendingKey: waiting), .refuseInvalidFile)
            }
            XCTAssertEqual(RingKeyFile.pairAction(file: .absent, hasSavedKey: saved, hasPendingKey: false),
                           .confirmNewKey(replacesSavedKey: saved))
            XCTAssertEqual(RingKeyFile.pairAction(file: .absent, hasSavedKey: saved, hasPendingKey: true),
                           .installPendingKey)
        }
    }

    func testOnlyFailuresBeforeThePairCommandRuleOutTheRingHoldingTheKey() {
        for message in ["set_auth_key status 0x01", "protocol: no set_auth_key response",
                        "key installed on X but verification failed: timeout",
                        "sync interrupted: paused", "sync interrupted: transport closed", "ble: link lost"] {
            XCTAssertTrue(RingKeyFile.ringMayHoldKey(afterPairingError: message), message)
        }
        XCTAssertFalse(RingKeyFile.ringMayHoldKey(afterPairingError: "reading the ring serial: timeout"))
    }

    @MainActor func testInstallAttemptSurvivesUntilTheKeyIsAdopted() throws {
        try write(fake)
        XCTAssertFalse(ledger.installAttempted)
        ledger.markInstallAttempt()
        XCTAssertTrue(ledger.installAttempted)
        XCTAssertTrue(defaults.object(forKey: KeyLedger.installAttemptKey) is Double)

        current.failing = true
        XCTAssertEqual(ledger.authenticated(with: fake), .notSaved)
        XCTAssertTrue(ledger.installAttempted)
        XCTAssertEqual(RingKeyFile.state(at: file), .ready)

        current.failing = false
        XCTAssertEqual(ledger.authenticated(with: fake), .adopted)
        XCTAssertFalse(ledger.installAttempted)
        XCTAssertEqual(current.value, fake)
        XCTAssertEqual(RingKeyFile.state(at: file), .absent)
    }

    @MainActor func testAuthenticationWithAnotherKeyKeepsTheFileAndTheAttempt() throws {
        try write(fake)
        ledger.markInstallAttempt()
        XCTAssertEqual(ledger.authenticated(with: old), .adopted)
        XCTAssertTrue(ledger.installAttempted)
        XCTAssertEqual(RingKeyFile.state(at: file), .ready)
    }

    @MainActor func testTrialKeepsTheFileUntilAuthentication() throws {
        try write(fake)
        current.value = old
        XCTAssertTrue(ledger.replacesSavedKey(fake))
        XCTAssertFalse(ledger.replacesSavedKey(old.uppercased()))
        XCTAssertTrue(ledger.beginTrial(fake))
        XCTAssertEqual(current.value, fake)
        XCTAssertEqual(previous.value, old)
        XCTAssertEqual(RingKeyFile.state(at: file), .ready)

        XCTAssertEqual(ledger.authenticated(with: fake), .adopted)
        XCTAssertNil(previous.value)
        XCTAssertEqual(RingKeyFile.state(at: file), .absent)
    }

    @MainActor func testUnconfirmedTrialRestoresTheReplacedKey() throws {
        for rejected in [true, false] {
            try write(fake)
            current.value = old
            XCTAssertTrue(ledger.beginTrial(fake))
            XCTAssertTrue(ledger.endTrial(fake, rejected: rejected))
            XCTAssertEqual(current.value, old)
            XCTAssertNil(previous.value)
            XCTAssertEqual(RingKeyFile.state(at: file), .ready)
        }
    }

    @MainActor func testReplacedKeySurvivesAnAttemptCutShort() {
        current.value = old
        XCTAssertTrue(ledger.beginTrial(fake))
        // The app is killed here, and the user tries again.
        XCTAssertTrue(ledger.beginTrial(fake))
        XCTAssertTrue(ledger.endTrial(fake, rejected: true))
        XCTAssertEqual(current.value, old)
    }

    @MainActor func testRejectedKeyWithNothingToRestoreIsRemoved() {
        XCTAssertTrue(ledger.beginTrial(fake))
        XCTAssertFalse(ledger.endTrial(fake, rejected: false))
        XCTAssertEqual(current.value, fake)
        XCTAssertFalse(ledger.endTrial(fake, rejected: true))
        XCTAssertNil(current.value)
    }

    @MainActor func testTrialDoesNotOverwriteAKeyItCannotSetAside() {
        current.value = old
        previous.failing = true
        XCTAssertFalse(ledger.beginTrial(fake))
        XCTAssertEqual(current.value, old)
    }

    @MainActor func testMintedKeyIsPendingUntilAuthenticated() throws {
        XCTAssertEqual(ledger.keyForMinting { self.fake }, fake)
        XCTAssertEqual(pending.value, fake)
        XCTAssertNil(current.value)
        // A later attempt installs the same key.
        XCTAssertEqual(ledger.keyForMinting { self.old }, fake)

        current.failing = true
        XCTAssertEqual(ledger.authenticated(with: fake), .notSaved)
        XCTAssertEqual(pending.value, fake)
        current.failing = false
        XCTAssertEqual(ledger.authenticated(with: fake), .adopted)
        XCTAssertNil(pending.value)
        XCTAssertEqual(current.value, fake)
    }

    @MainActor func testNothingIsMintedWithAKeyFileOrWithoutStorage() throws {
        try write("not a key")
        XCTAssertNil(ledger.keyForMinting { self.fake })
        try FileManager.default.removeItem(at: file)
        pending.failing = true
        XCTAssertNil(ledger.keyForMinting { self.fake })
        XCTAssertNil(pending.value)
    }

    @MainActor func testNewKeysAreValidAndDistinct() {
        let first = KeyLedger.newKey(), second = KeyLedger.newKey()
        XCTAssertEqual(first.flatMap { RingKeyFile.parse(Data($0.utf8)) }, first)
        XCTAssertNotNil(first)
        XCTAssertNotEqual(first, second)
    }

    func testEmptyDatabaseIsNotShownAsAnError() {
        XCTAssertEqual(EmptyState.message(error: "opening DB", databaseExists: false, hasKey: false),
                       "No ring paired yet")
        XCTAssertEqual(EmptyState.message(error: "opening DB", databaseExists: false, hasKey: true),
                       "No ring data yet. Sync your ring.")
        XCTAssertEqual(EmptyState.message(error: "no decoded events in x", databaseExists: true, hasKey: true),
                       "No ring data yet. Sync your ring.")
        XCTAssertNil(EmptyState.message(error: "opening DB", databaseExists: true, hasKey: true))
    }
}
