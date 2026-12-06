import XCTest
@testable import BackupEngine
@testable import SharedModels

final class RepositoryKeyTests: XCTestCase {
    private func fastDerivation() -> PassphraseDerivation {
        PassphraseDerivation(salt: Data(repeating: 7, count: 16), rounds: 1_000)
    }

    func testGeneratedKeyIs32RandomBytes() throws {
        let first = RepositoryKey.generated()
        let second = RepositoryKey.generated()
        XCTAssertEqual(first.mode, .generated)
        XCTAssertEqual(first.masterKey.count, 32)
        XCTAssertNotEqual(first.masterKey, second.masterKey, "两次生成的密钥不能相同")
    }

    func testPassphraseDerivationIsDeterministicAndVerifiable() throws {
        let derivation = fastDerivation()
        let first = try RepositoryKeyDerivation.key(fromPassphrase: "  correct horse  ", derivation: derivation)
        let second = try RepositoryKeyDerivation.key(fromPassphrase: "correct horse", derivation: derivation)

        XCTAssertEqual(first.mode, .passphrase)
        XCTAssertEqual(first.masterKey, second.masterKey, "同一口令与盐必须得到同一密钥（首尾空格无关）")
        XCTAssertEqual(first.derivation, derivation)
        XCTAssertEqual(first.verifier, second.verifier)

        let verifier = try XCTUnwrap(first.verifier)
        let verified = try RepositoryKeyDerivation.verify(
            passphrase: "correct horse",
            derivation: derivation,
            verifier: verifier
        )
        XCTAssertEqual(verified.masterKey, first.masterKey)
    }

    func testWrongPassphraseIsRejected() throws {
        let derivation = fastDerivation()
        let key = try RepositoryKeyDerivation.key(fromPassphrase: "right", derivation: derivation)
        let verifier = try XCTUnwrap(key.verifier)

        XCTAssertThrowsError(
            try RepositoryKeyDerivation.verify(
                passphrase: "wrong",
                derivation: derivation,
                verifier: verifier
            )
        ) { error in
            guard case RepositoryKeyError.wrongPassphrase = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
    }

    func testEmptyOrBlankPassphraseIsRefused() {
        XCTAssertThrowsError(try RepositoryKeyDerivation.key(fromPassphrase: "")) { error in
            guard case RepositoryKeyError.emptyPassphrase = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
        XCTAssertThrowsError(try RepositoryKeyDerivation.key(fromPassphrase: "   \n ")) { error in
            guard case RepositoryKeyError.emptyPassphrase = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
    }

    func testDifferentSaltsProduceDifferentKeys() throws {
        let keyA = try RepositoryKeyDerivation.key(
            fromPassphrase: "same",
            derivation: PassphraseDerivation(salt: Data(repeating: 1, count: 16), rounds: 1_000)
        )
        let keyB = try RepositoryKeyDerivation.key(
            fromPassphrase: "same",
            derivation: PassphraseDerivation(salt: Data(repeating: 2, count: 16), rounds: 1_000)
        )
        XCTAssertNotEqual(keyA.masterKey, keyB.masterKey)
    }

    func testProductionRoundsAreExpensive() {
        XCTAssertGreaterThanOrEqual(PassphraseDerivation.currentRounds, 600_000)
    }

    func testUnencryptedModeHasNoEncryptionFlag() {
        XCTAssertEqual(RepositoryKey.unencrypted.mode, .none)
        XCTAssertFalse(RepositoryKey.unencrypted.mode.isEncrypted)
        XCTAssertTrue(RepositoryKeyMode.generated.isEncrypted)
        XCTAssertTrue(RepositoryKeyMode.passphrase.isEncrypted)
    }
}
