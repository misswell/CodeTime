import Foundation

public struct TemvraUpdateRelease: Equatable, Sendable {
    public let version: TemvraUpdateVersion
    public let tagName: String
    public let notes: String
    public let archiveURL: URL
    public let archiveSize: Int64
    public let sha256: String

    public func isNewer(than currentVersion: String) -> Bool {
        guard let current = TemvraUpdateVersion(currentVersion) else { return false }
        return version > current
    }

    /// Decodes GitHub's releases-list response and selects the newest release
    /// valid for the running channel. Stable installs receive stable releases;
    /// prerelease installs may advance to a newer prerelease or stable release.
    public static func newestEligible(from data: Data, currentVersion: String) throws -> Self? {
        guard let current = TemvraUpdateVersion(currentVersion) else {
            throw TemvraUpdateError.invalidRelease
        }

        let responses: [Response]
        do {
            responses = try JSONDecoder().decode([Response].self, from: data)
        } catch {
            throw TemvraUpdateError.invalidRelease
        }

        let releases = responses.compactMap { response -> Self? in
            try? decode(response)
        }
        return releases
            .filter { release in
                release.version > current && (current.isPrerelease || !release.version.isPrerelease)
            }
            .max { $0.version < $1.version }
    }

    private struct Response: Decodable {
        struct Asset: Decodable {
            let name: String
            let browserDownloadURL: URL
            let digest: String?
            let size: Int64
            let state: String

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
                case digest
                case size
                case state
            }
        }

        let tagName: String
        let body: String?
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case body
            case draft
            case prerelease
            case assets
        }
    }

    private static func decode(_ response: Response) throws -> Self {
        guard !response.draft,
              response.tagName.hasPrefix("v"),
              let version = TemvraUpdateVersion(response.tagName),
              response.prerelease == version.isPrerelease else {
            throw TemvraUpdateError.invalidRelease
        }

        let archiveName = TemvraUpdateIdentity.archiveName(for: version)
        let expectedURL = URL(
            string: "https://github.com/\(TemvraUpdateIdentity.repository)/releases/download/\(response.tagName)/\(archiveName)"
        )
        guard let expectedURL,
              let asset = response.assets.first(where: { $0.name == archiveName }),
              asset.state == "uploaded",
              asset.browserDownloadURL == expectedURL,
              asset.size > 0,
              asset.size <= TemvraUpdateIdentity.maximumArchiveSize,
              let digest = asset.digest?.lowercased(),
              digest.hasPrefix("sha256:") else {
            throw TemvraUpdateError.invalidRelease
        }

        let sha256 = String(digest.dropFirst("sha256:".count))
        guard sha256.count == 64,
              sha256.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw TemvraUpdateError.invalidRelease
        }

        return Self(
            version: version,
            tagName: response.tagName,
            notes: response.body ?? "",
            archiveURL: expectedURL,
            archiveSize: asset.size,
            sha256: sha256
        )
    }
}

public enum TemvraUpdateError: LocalizedError, Sendable {
    case invalidRelease
    case network(Int)
    case checksum
    case invalidApplication
    case signature
    case incompatibleSystem
    case cannotInstall
    case helperMissing
    case operationInProgress(String)
    case parentRunning
    case lifecycleBusy
    case launchFailed
    case rollbackFailed(String)
    case commandFailed
    case updateJobUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .invalidRelease:
            return "更新服务器没有返回可验证的新版本。"
        case .network(let status):
            return "更新服务器返回 HTTP \(status)，请稍后重试。"
        case .checksum:
            return "下载的更新包完整性校验失败，请重新下载。"
        case .invalidApplication:
            return "更新包中的应用标识、版本或架构不正确。"
        case .signature:
            return "更新包未由当前 Temvra 开发者签名，或签名已被修改。"
        case .incompatibleSystem:
            return "此更新需要更高版本的 macOS。"
        case .cannotInstall:
            return "Temvra 当前所在位置不可写。请先将它移到可写的“应用程序”文件夹。"
        case .helperMissing:
            return "当前安装缺少在线更新组件，请先手动安装包含该组件的新版本。"
        case .operationInProgress(let detail):
            return "当前仍有 Temvra 任务在运行，暂时不能更新：\(detail)"
        case .parentRunning:
            return "Temvra 未能在限定时间内安全退出，现有安装未被修改。"
        case .lifecycleBusy:
            return "后台备份仍在运行，更新已安全终止。请稍后重试。"
        case .launchFailed:
            return "新版本未能启动，已恢复之前的应用。"
        case .rollbackFailed(let detail):
            return "更新失败，旧版本恢复也失败：\(detail)"
        case .commandFailed:
            return "更新包无法解压或验证。"
        case .updateJobUnavailable(let detail):
            return "在线更新任务描述不可用：\(detail)"
        }
    }
}
