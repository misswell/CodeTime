import Foundation

/// Semantic version support for stable and prerelease Temvra GitHub tags.
///
/// Build metadata is accepted but ignored, matching SemVer precedence rules.
public struct TemvraUpdateVersion: Comparable, Hashable, CustomStringConvertible, Sendable {
    private let core: [Int]
    private let prerelease: [String]

    public init?(_ rawValue: String) {
        var value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.first == "v" || value.first == "V" {
            value.removeFirst()
        }
        if let buildSeparator = value.firstIndex(of: "+") {
            value = String(value[..<buildSeparator])
        }

        let pieces = value.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard pieces.count == 1 || pieces.count == 2 else { return nil }

        let corePieces = pieces[0].split(separator: ".", omittingEmptySubsequences: false)
        guard corePieces.count == 3,
              corePieces.allSatisfy({
                  !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber }
              }),
              let major = Int(corePieces[0]),
              let minor = Int(corePieces[1]),
              let patch = Int(corePieces[2]) else {
            return nil
        }
        core = [major, minor, patch]

        if pieces.count == 2 {
            let identifiers = pieces[1].split(separator: ".", omittingEmptySubsequences: false)
            guard !identifiers.isEmpty,
                  identifiers.allSatisfy({ identifier in
                      !identifier.isEmpty
                          && identifier.allSatisfy {
                              $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-")
                          }
                          && !(identifier.count > 1 && identifier.first == "0" && identifier.allSatisfy(\.isNumber))
                  }) else {
                return nil
            }
            prerelease = identifiers.map(String.init)
        } else {
            prerelease = []
        }
    }

    public var isPrerelease: Bool {
        !prerelease.isEmpty
    }

    public var description: String {
        let base = core.map(String.init).joined(separator: ".")
        return prerelease.isEmpty ? base : "\(base)-\(prerelease.joined(separator: "."))"
    }

    public static func < (lhs: TemvraUpdateVersion, rhs: TemvraUpdateVersion) -> Bool {
        for index in 0..<3 {
            if lhs.core[index] != rhs.core[index] {
                return lhs.core[index] < rhs.core[index]
            }
        }

        if lhs.prerelease.isEmpty {
            return false
        }
        if rhs.prerelease.isEmpty {
            return true
        }

        for index in 0..<min(lhs.prerelease.count, rhs.prerelease.count) {
            let left = lhs.prerelease[index]
            let right = rhs.prerelease[index]
            if left == right { continue }

            let leftIsNumber = left.allSatisfy(\.isNumber)
            let rightIsNumber = right.allSatisfy(\.isNumber)
            switch (leftIsNumber, rightIsNumber) {
            case (true, true):
                return Int(left)! < Int(right)!
            case (true, false):
                return true
            case (false, true):
                return false
            case (false, false):
                return left < right
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}
