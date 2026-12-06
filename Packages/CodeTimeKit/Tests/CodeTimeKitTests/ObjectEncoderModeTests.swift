import CryptoKit
import Foundation
import XCTest
@testable import BackupEngine

final class ObjectEncoderModeTests: XCTestCase {
    private let encryptedKey = Data(repeating: 3, count: 32)

    private func payload(compresses: Bool) -> Data {
        compresses
            ? Data(String(repeating: "temvra-spiral-", count: 400).utf8)
            : Data((0..<300).map { UInt8(truncatingIfNeeded: $0 &* 37) })
    }

    func testUnencryptedRoundTripKeepsBytesAndCompresses() throws {
        let encoder = ObjectEncoder(masterKey: encryptedKey, mode: .none)
        for compresses in [true, false] {
            let chunk = payload(compresses: compresses)
            let encoded = try encoder.encode(chunk: chunk)
            XCTAssertEqual(encoded.formatVersion, ObjectEnvelope.plaintextFormatVersion)
            let expectedID = Data(SHA256.hash(data: chunk)).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(encoded.objectID, expectedID, "不加密时对象名就是内容的 SHA-256")
            if compresses {
                XCTAssertEqual(encoded.compression, .lzfse)
                XCTAssertLessThan(encoded.storedSize, chunk.count)
            }
            XCTAssertEqual(
                try encoder.decode(encoded.payload, objectID: encoded.objectID),
                chunk
            )
        }
    }

    func testUnencryptedObjectIDsDeduplicateIdenticalContent() throws {
        let encoder = ObjectEncoder(masterKey: encryptedKey, mode: .none)
        let chunk = payload(compresses: false)
        XCTAssertEqual(
            try encoder.encode(chunk: chunk).objectID,
            try encoder.encode(chunk: chunk).objectID
        )
        XCTAssertNotEqual(
            try encoder.encode(chunk: chunk).objectID,
            try encoder.encode(chunk: Data(chunk.reversed())).objectID
        )
    }

    func testUnencryptedPayloadRejectsCorruptedHash() throws {
        let encoder = ObjectEncoder(masterKey: encryptedKey, mode: .none)
        let encoded = try encoder.encode(chunk: payload(compresses: false))
        var tampered = encoded.payload
        tampered[tampered.startIndex + 16] ^= 0xFF
        XCTAssertThrowsError(
            try encoder.decode(tampered, objectID: encoded.objectID)
        ) { error in
            guard case ObjectCodecError.plaintextHashMismatch = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
    }

    func testEncryptedRepositoryRefusesPlaintextObject() throws {
        let plaintext = try ObjectEncoder(masterKey: encryptedKey, mode: .none)
            .encode(chunk: payload(compresses: true))
        let encrypted = ObjectEncoder(masterKey: encryptedKey, mode: .generated)
        XCTAssertThrowsError(
            try encrypted.decode(plaintext.payload, objectID: plaintext.objectID)
        ) { error in
            guard case ObjectCodecError.encryptionMismatch = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
    }

    func testUnencryptedRepositoryRefusesEncryptedObject() throws {
        let encrypted = try ObjectEncoder(masterKey: encryptedKey, mode: .generated)
            .encode(chunk: payload(compresses: true))
        let plaintext = ObjectEncoder(masterKey: encryptedKey, mode: .none)
        XCTAssertThrowsError(
            try plaintext.decode(encrypted.payload, objectID: encrypted.objectID)
        ) { error in
            guard case ObjectCodecError.encryptionMismatch = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
    }

    func testEncryptedRoundTripIsUnchanged() throws {
        let encoder = ObjectEncoder(masterKey: encryptedKey, mode: .generated)
        let chunk = payload(compresses: true)
        let encoded = try encoder.encode(chunk: chunk)
        XCTAssertEqual(encoded.formatVersion, ObjectEnvelope.formatVersion)
        XCTAssertEqual(try encoder.decode(encoded.payload, objectID: encoded.objectID), chunk)
    }
}
