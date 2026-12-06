import CryptoKit
import Foundation
import Security

/// Where the key that protects a backup repository comes from.
///
/// - `generated`: a random 256-bit key created by the app and shown once as a
///   recovery key. This is the default and the strongest option.
/// - `passphrase`: a key derived from a passphrase the user chooses. Whoever
///   remembers the passphrase can restore the backup; a forgotten passphrase
///   cannot be recovered.
/// - `none`: no encryption. Anyone with access to the storage location can read
///   every backed-up file. Integrity is still verified, confidentiality is not.
public enum RepositoryKeyMode: String, Codable, Sendable, CaseIterable {
    case generated
    case passphrase
    case none

    public var displayName: String {
        switch self {
        case .generated: return "程序生成密钥"
        case .passphrase: return "我的口令"
        case .none: return "不加密"
        }
    }

    public var isEncrypted: Bool { self != .none }
}

/// A master key together with the public parameters that reproduce or verify it.
public struct RepositoryKey: Sendable {
    public let mode: RepositoryKeyMode
    public let masterKey: Data

    /// Present for `passphrase`: the salt and cost the key was derived with, so
    /// the same passphrase derives the same key on another Mac.
    public var derivation: PassphraseDerivation?
    /// Present for `passphrase`: a verifier that proves a passphrase is right
    /// without storing it.
    public var verifier: PassphraseVerifier?

    public init(
        mode: RepositoryKeyMode,
        masterKey: Data,
        derivation: PassphraseDerivation? = nil,
        verifier: PassphraseVerifier? = nil
    ) {
        self.mode = mode
        self.masterKey = masterKey
        self.derivation = derivation
        self.verifier = verifier
    }

    public static func generated() -> RepositoryKey {
        RepositoryKey(
            mode: .generated,
            masterKey: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        )
    }

    /// The `none` mode still keys the deduplication names, with a public
    /// constant, so content is stored once and names stay stable across Macs.
    public static let unencrypted = RepositoryKey(
        mode: .none,
        masterKey: Data("codetime.v3.unencrypted.repository".utf8)
    )
}

public struct PassphraseDerivation: Codable, Sendable, Equatable {
    public static let currentRounds: UInt32 = 600_000

    public var salt: Data
    public var rounds: UInt32

    public init(salt: Data, rounds: UInt32 = PassphraseDerivation.currentRounds) {
        self.salt = salt
        self.rounds = rounds
    }
}

public struct PassphraseVerifier: Codable, Sendable, Equatable {
    public static let version = 1

    public var version: Int
    public var tag: Data

    public init(version: Int = PassphraseVerifier.version, tag: Data) {
        self.version = version
        self.tag = tag
    }
}

public enum RepositoryKeyError: Error, LocalizedError, Equatable {
    case emptyPassphrase
    case wrongPassphrase
    case unsupportedVerifier(Int)

    public var errorDescription: String? {
        switch self {
        case .emptyPassphrase: return "口令不能为空。"
        case .wrongPassphrase: return "口令不正确。"
        case .unsupportedVerifier(let version): return "无法识别的口令校验格式（版本 \(version)）。"
        }
    }
}

public enum RepositoryKeyDerivation {
    /// Derives the master key from a passphrase with PBKDF2-HMAC-SHA256.
    public static func key(
        fromPassphrase passphrase: String,
        derivation: PassphraseDerivation? = nil
    ) throws -> RepositoryKey {
        let normalized = Self.normalize(passphrase)
        guard !normalized.isEmpty else { throw RepositoryKeyError.emptyPassphrase }
        let actual = derivation ?? PassphraseDerivation(salt: randomSalt())
        let derived = pbkdf2(
            passphrase: Data(normalized.utf8),
            salt: actual.salt,
            rounds: actual.rounds,
            length: 32
        )
        return RepositoryKey(
            mode: .passphrase,
            masterKey: derived,
            derivation: actual,
            verifier: Self.verifier(masterKey: derived)
        )
    }

    /// Recomputes the key from a passphrase and checks it against the verifier.
    public static func verify(
        passphrase: String,
        derivation: PassphraseDerivation,
        verifier: PassphraseVerifier
    ) throws -> RepositoryKey {
        guard verifier.version == PassphraseVerifier.version else {
            throw RepositoryKeyError.unsupportedVerifier(verifier.version)
        }
        var candidate = try key(fromPassphrase: passphrase, derivation: derivation)
        guard Self.verifier(masterKey: candidate.masterKey).tag == verifier.tag else {
            throw RepositoryKeyError.wrongPassphrase
        }
        candidate.verifier = verifier
        return candidate
    }

    /// Leading and trailing whitespace is not part of the passphrase; what is
    /// typed on another Mac must derive the same key.
    static func normalize(_ passphrase: String) -> String {
        passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A keyed hash of a public constant under the master key. It reveals
    /// nothing about the key, but a different key produces a different tag.
    static func verifier(masterKey: Data) -> PassphraseVerifier {
        let tag = HMAC<SHA256>.authenticationCode(
            for: Data("codetime.v3.passphrase.verifier".utf8),
            using: SymmetricKey(data: masterKey)
        )
        return PassphraseVerifier(tag: Data(tag))
    }

    static func randomSalt() -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "system random generator unavailable")
        return Data(bytes)
    }

    /// PBKDF2-HMAC-SHA256 (RFC 8018) built on CryptoKit's HMAC.
    static func pbkdf2(passphrase: Data, salt: Data, rounds: UInt32, length: Int) -> Data {
        let key = SymmetricKey(data: passphrase)
        var output = Data()
        var block: UInt32 = 1
        while output.count < length {
            var chainInput = salt
            withUnsafeBytes(of: block.bigEndian) { chainInput.append(contentsOf: $0) }
            var chain = Data(HMAC<SHA256>.authenticationCode(for: chainInput, using: key))
            var accumulator = chain
            for _ in 1..<max(rounds, 1) {
                chain = Data(HMAC<SHA256>.authenticationCode(for: chain, using: key))
                for index in accumulator.indices {
                    accumulator[index] ^= chain[index]
                }
            }
            output.append(accumulator)
            block += 1
        }
        return output.prefix(length)
    }
}
