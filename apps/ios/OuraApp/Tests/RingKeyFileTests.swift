import XCTest
@testable import OuraApp

/// Every key here is an obvious fake.
final class RingKeyFileTests: XCTestCase {
    private let fake = "00112233445566778899aabbccddeeff"
    private var file: URL!

    override func setUp() {
        super.setUp()
        file = FileManager.default.temporaryDirectory.appendingPathComponent("ring-\(UUID().uuidString).key")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: file)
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

    func testNewKeyIsOnlyOfferedWithoutAKeyFile() {
        for saved in [false, true] {
            XCTAssertEqual(RingKeyFile.pairAction(file: .ready, hasSavedKey: saved), .installKeyFile)
            XCTAssertEqual(RingKeyFile.pairAction(file: .invalid, hasSavedKey: saved), .refuseInvalidFile)
            XCTAssertEqual(RingKeyFile.pairAction(file: .absent, hasSavedKey: saved),
                           .confirmNewKey(replacesSavedKey: saved))
        }
    }

    func testOnlyAKeyExchangeFailureSuggestsTheRingHoldsTheKey() {
        for message in ["auth: set_auth_key status 0x01 — is the ring factory-reset?",
                        "protocol: no set_auth_key response",
                        "key installed on X but verification failed: timeout"] {
            XCTAssertTrue(RingKeyFile.ringMayHoldKey(afterPairingError: message))
        }
        for message in ["reading the ring serial: timeout", "sync interrupted: paused"] {
            XCTAssertFalse(RingKeyFile.ringMayHoldKey(afterPairingError: message))
        }
    }

    @MainActor func testFileIsDeletedOnlyAfterTheKeyReadsBack() throws {
        try write(fake)
        var stored: String?
        let result = RingKeyFile.adopt(fake, from: file,
                                       save: { stored = $0; return errSecSuccess }, load: { stored })
        XCTAssertEqual(result, .adopted)
        XCTAssertEqual(stored, fake)
        XCTAssertEqual(RingKeyFile.state(at: file), .absent)
    }

    @MainActor func testFileIsKeptWhenTheKeyIsNotSaved() throws {
        try write(fake)
        XCTAssertEqual(RingKeyFile.adopt(fake, from: file, save: { _ in errSecInteractionNotAllowed },
                                         load: { self.fake }), .notSaved)
        XCTAssertEqual(RingKeyFile.adopt(fake, from: file, save: { _ in errSecSuccess },
                                         load: { String(repeating: "0", count: 32) }), .notSaved)
        XCTAssertEqual(RingKeyFile.state(at: file), .ready)
    }

    @MainActor func testAReplacedFileIsNotDeleted() throws {
        try write(String(repeating: "ab", count: 16))
        XCTAssertEqual(RingKeyFile.adopt(fake, from: file, save: { _ in errSecSuccess },
                                         load: { self.fake }), .savedButNotDeleted)
        XCTAssertEqual(RingKeyFile.state(at: file), .ready)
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
