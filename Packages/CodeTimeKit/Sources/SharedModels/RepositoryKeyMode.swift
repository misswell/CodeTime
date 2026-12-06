import Foundation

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

    public var description: String {
        switch self {
        case .generated: return "程序生成密钥"
        case .passphrase: return "用户口令"
        case .none: return "不加密"
        }
    }

    public var isEncrypted: Bool { self != .none }
}

/// Parameters that reproduce a passphrase-derived key on another Mac. They are
/// public: they travel in the repository metadata.
public struct PassphraseDerivation: Codable, Sendable, Equatable {
    public static let currentRounds: UInt32 = 600_000

    public var salt: Data
    public var rounds: UInt32

    public init(salt: Data, rounds: UInt32 = PassphraseDerivation.currentRounds) {
        self.salt = salt
        self.rounds = rounds
    }
}

/// A keyed hash that proves a passphrase is right without storing it.
public struct PassphraseVerifier: Codable, Sendable, Equatable {
    public static let version = 1

    public var version: Int
    public var tag: Data

    public init(version: Int = PassphraseVerifier.version, tag: Data) {
        self.version = version
        self.tag = tag
    }
}
