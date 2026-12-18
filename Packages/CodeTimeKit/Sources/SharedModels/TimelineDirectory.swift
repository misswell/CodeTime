import Foundation

/// A disposable browsing projection. No chunk locations, file bodies or restore authority.
public struct TimelineDirectory: Codable, Sendable {
    public let nodeID: String
    public let path: String
    public let entries: [FileEntry]
    public let children: [String: String]
    /// Exact snapshot file metadata for files directly in this directory.
    /// Older cached rows decode with nil and remain usable for listing.
    public let fileNodes: [FileNode]?

    public init(_ node: DirectoryNode) {
        nodeID = node.nodeID
        path = node.path
        var result: [FileEntry] = []
        var subtrees: [String: String] = [:]
        for directory in node.directories {
            let child = node.path.isEmpty ? directory.name : node.path + "/" + directory.name
            result.append(FileEntry(path: child, name: directory.name, isDirectory: true, size: directory.totalBytes))
            subtrees[directory.name] = directory.nodeID
        }
        for file in node.files {
            result.append(FileEntry(
                path: file.path, name: file.path.split(separator: "/").last.map(String.init) ?? file.path,
                isDirectory: file.kind == .directory, isSymlink: file.kind == .symlink,
                size: file.size, modifiedAt: file.modifiedAt, objectID: file.contentHash
            ))
        }
        children = subtrees
        fileNodes = node.files
        entries = result.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory && !$1.isDirectory }
            return $0.path < $1.path
        }
    }

    public func fileNode(for path: String) -> FileNode? {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        return fileNodes?.first { file in
            file.path == path
                || (file.path.split(separator: "/").last.map(String.init) ?? file.path) == name
        }
    }
}

public protocol TimelineDirectoryIndex: Sendable {
    func cacheDirectory(_ page: TimelineDirectory, projectID: UUID) async throws
}
