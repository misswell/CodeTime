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

/// One key a repository may be read with.
public struct RepositoryKeyMaterial: Codable, Sendable, Equatable {
    public var mode: RepositoryKeyMode
    public var masterKey: Data

    public init(mode: RepositoryKeyMode, masterKey: Data) {
        self.mode = mode
        self.masterKey = masterKey
    }
}

/// The current key plus every key this repository used before.
///
/// Changing the encryption mode does not rewrite cloud data: existing objects,
/// nodes and manifests stay encrypted (or plaintext) exactly as they were, and a
/// new write uses the current key. Reads try the current key first and then the
/// history, so switching is lossless and never re-uploads a finished version.
public struct RepositoryKeyRing: Sendable, Equatable {
    public var current: RepositoryKeyMaterial
    public var previous: [RepositoryKeyMaterial]

    public init(current: RepositoryKeyMaterial, previous: [RepositoryKeyMaterial] = []) {
        self.current = current
        self.previous = previous
    }

    public var mode: RepositoryKeyMode { current.mode }

    /// Current first; the order matters for reads and for diagnostics.
    public var materials: [RepositoryKeyMaterial] { [current] + previous }

    /// Adds the current key to the history and switches to a new one. A key that
    /// is already in the history is not duplicated.
    public func switching(to next: RepositoryKeyMaterial) -> RepositoryKeyRing {
        var history = previous.filter { $0.mode != next.mode || $0.masterKey != next.masterKey }
        if current.mode != next.mode || current.masterKey != next.masterKey {
            history.removeAll { $0.mode == current.mode && $0.masterKey == current.masterKey }
            history.insert(current, at: 0)
        }
        return RepositoryKeyRing(current: next, previous: history)
    }
}

/// What the user supplies to open an existing repository.
///
/// The repository's own `format.json` decides which of these is acceptable; a
/// recovery key cannot open a passphrase repository and a passphrase cannot open
/// a generated-key repository. An unencrypted repository needs nothing at all.
public enum RepositoryRecoveryCredential: Sendable, Equatable {
    /// `CT1-…` text, for a repository with an app-generated key.
    case recoveryKey(String)
    /// The user's passphrase, for a passphrase repository.
    case passphrase(String)
    /// An unencrypted repository.
    case none

    /// Human-readable name used in errors and diagnostics.
    public var displayName: String {
        switch self {
        case .recoveryKey: return "恢复密钥"
        case .passphrase: return "备份口令"
        case .none: return "无需密钥"
        }
    }

    /// True when nothing was typed. An unencrypted repository needs no input at
    /// all, so `.none` is never blank.
    public var isBlank: Bool {
        switch self {
        case .recoveryKey(let text), .passphrase(let text):
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .none:
            return false
        }
    }
}

