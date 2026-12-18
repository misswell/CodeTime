import Foundation
import SharedModels
import BackupEngine
import Persistence

extension CodeTimeService {
    /// A local history view, never evidence that a snapshot still exists remotely.
    /// Previews, restore and verification always use the authoritative engine.
    public func timelineDirectory(snapshotID: String, path: String) async throws -> [FileEntry] {
        let parts = try timelinePathComponents(path)
        guard let (projectID, root, createdAt) = try await timelineRoot(snapshotID) else {
            let started = Date()
            let entries = try await listDirectory(snapshotID: snapshotID, path: path)
            await logger.info(
                "旧版目录读取完成：\(path.isEmpty ? "/" : path)"
                    + "（\(Int(Date().timeIntervalSince(started) * 1000))ms，\(entries.count) 项）"
            )
            return entries
        }
        let page = try await timelinePage(
            projectID: projectID,
            root: root,
            parts: parts,
            originalPath: path,
            near: createdAt,
            refreshMissingFileNodes: false
        )
        return page.entries
    }

    /// Previews a file using the local authenticated directory projection when
    /// available. Only the file's referenced chunks are read; the commit,
    /// manifest, and directory path do not have to be fetched again.
    public func readTimelineFile(
        snapshotID: String,
        path: String,
        maxBytes: Int = 2 * 1024 * 1024
    ) async throws -> Data {
        let started = Date()
        await logger.info("时间机器预览开始：\(path)")
        let parts = try timelinePathComponents(path)
        do {
            guard let (projectID, root, createdAt) = try await timelineRoot(snapshotID) else {
                await logger.info("时间机器预览无本机目录索引：\(path)")
                let data = try await readFile(snapshotID: snapshotID, path: path, maxBytes: maxBytes)
                await logTimelinePreview(path: path, started: started, note: "回退快照读取")
                return data
            }
            guard !parts.isEmpty else {
                throw CloudRestoreError.pathNotFound(path)
            }
            let parentParts = Array(parts.dropLast())
            let parentPath = parentParts.joined(separator: "/")
            await logger.info("时间机器预览读取父目录：\(parentPath)")
            let parent = try await timelinePage(
                projectID: projectID,
                root: root,
                parts: parentParts,
                originalPath: parentPath,
                near: createdAt,
                refreshMissingFileNodes: true
            )
            await logger.info("时间机器预览父目录就绪：\(parentPath)")
            guard let file = parent.fileNode(for: path) else {
                // Old or partial projections are never trusted to report a missing
                // file; let the authoritative manifest path decide.
                let data = try await readFile(snapshotID: snapshotID, path: path, maxBytes: maxBytes)
                await logTimelinePreview(path: path, started: started, note: "回退清单读取")
                return data
            }
            guard file.kind == .file else {
                throw CloudRestoreError.pathNotFound(path)
            }
            guard !file.nodeID.isEmpty, file.computedNodeID == file.nodeID else {
                let data = try await readFile(snapshotID: snapshotID, path: path, maxBytes: maxBytes)
                await logTimelinePreview(path: path, started: started, note: "回退校验读取")
                return data
            }
            await logger.info("时间机器预览定位完成：\(path)，\(file.chunks.count) 个分块")
            let engine = try await currentV3Engine()
            await logger.info("时间机器预览引擎就绪：\(path)")
            let data = try await engine.readFile(
                snapshotID: snapshotID,
                file: file,
                maxBytes: maxBytes
            )
            await logTimelinePreview(path: path, started: started, note: "读取完成")
            return data
        } catch {
            await logger.warning(
                "时间机器预览失败：\(path)（\(Int(Date().timeIntervalSince(started) * 1000))ms）："
                + error.localizedDescription
            )
            throw error
        }
    }

    private func logTimelinePreview(path: String, started: Date, note: String) async {
        await logger.info(
            "时间机器预览\(note)：\(path)（\(Int(Date().timeIntervalSince(started) * 1000))ms）"
        )
    }

    private func timelinePathComponents(_ path: String) throws -> [String] {
        let parts = path.isEmpty
            ? []
            : path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw CloudRestoreError.invalidPath(path)
        }
        return parts
    }

    private func timelinePage(
        projectID: UUID,
        root: String,
        parts: [String],
        originalPath: String,
        near timestamp: Date?,
        refreshMissingFileNodes: Bool
    ) async throws -> TimelineDirectory {
        var current = ""
        var id = root
        for depth in 0...parts.count {
            try Task.checkCancellation()
            let page: TimelineDirectory
            let cached = try? await database.cachedDirectory(projectID: projectID, nodeID: id)
            let needsLeafFileNodes = refreshMissingFileNodes
                && depth == parts.count
                && cached?.fileNodes == nil
            if let cached, cached.path == current, !needsLeafFileNodes {
                await logger.info("时间机器预览目录缓存命中：depth=\(depth)")
                page = cached
            } else {
                await logger.info("时间机器预览读取目录节点：depth=\(depth)")
                let source = try await currentV3Source()
                let node = try await source.readNode(id, near: timestamp)
                try Task.checkCancellation()
                guard node.nodeID == id, node.computedNodeID == id, node.path == current else {
                    throw CodeTimeError.manifestCorrupted("时间机器目录与快照不匹配")
                }
                page = TimelineDirectory(node)
                try? await database.cacheDirectory(page, projectID: projectID)
                await logger.info("时间机器预览目录节点读取完成：depth=\(depth)")
            }
            if depth == parts.count { return page }
            let name = parts[depth]
            guard let next = page.children[name] else {
                throw CloudRestoreError.pathNotFound(originalPath)
            }
            id = next
            current = current.isEmpty ? name : current + "/" + name
        }
        throw CloudRestoreError.pathNotFound(originalPath)
    }

    private func timelineRoot(_ snapshotID: String) async throws -> (UUID, String, Date)? {
        guard let snapshot = try await database.snapshot(id: snapshotID) else {
            throw CodeTimeError.snapshotNotFound(snapshotID)
        }
        let local = try await database.snapshotRecord(snapshotID)
        let remote = try await database.storedRemoteSnapshot(snapshotID)
        let root: String
        if let remote, remote.discoveryStatus == .verified, remote.projectID == snapshot.projectID,
           remote.formatVersion == CloudFormatV3.version, !remote.rootNodeID.isEmpty {
            root = remote.rootNodeID
        } else if let local, local.isCommitted, local.projectID == snapshot.projectID,
                  remote == nil, !local.rootNodeID.isEmpty {
            root = local.rootNodeID
        } else {
            return nil
        }
        return (snapshot.projectID, root, snapshot.createdAt)
    }

    /// Walk only immutable nodes reachable from this exact snapshot. Never
    /// search the latest project index or fetch uncached pages from iCloud.
    public func searchTimelineIndex(
        snapshotID: String, query: String, limits: SearchLimits = .default
    ) async throws -> FileSearchResult {
        let start = ProcessInfo.processInfo.systemUptime
        guard let (projectID, root, _) = try await timelineRoot(snapshotID) else {
            return FileSearchResult(truncated: true, truncationReason: "此版本没有本机目录索引，请搜索整个快照")
        }
        var result = FileSearchResult()
        var missing = 0
        var stack: [(String, String, Int)] = [(root, "", 0)]
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        func truncate(_ message: String) {
            result.truncated = true
            result.truncationReason = message
        }
        search: while let (id, path, depth) = stack.popLast() {
            try Task.checkCancellation()
            guard result.visitedDirectories < limits.maxDirectories,
                  ProcessInfo.processInfo.systemUptime - start < limits.maxDuration else {
                truncate("已达到目录数量或搜索时间上限")
                break
            }
            result.visitedDirectories += 1
            guard let page = try await database.cachedDirectory(projectID: projectID, nodeID: id),
                  page.path == path else {
                missing += 1
                continue
            }
            for entry in page.entries {
                if entry.isDirectory {
                    guard depth < limits.maxDepth, stack.count < limits.maxDirectories,
                          let child = page.children[entry.name] else {
                        truncate("部分子目录超出搜索范围")
                        continue
                    }
                    stack.append((child, entry.path, depth + 1))
                    continue
                }
                guard result.visitedFiles < limits.maxFiles else {
                    truncate("已达到文件数量上限")
                    break search
                }
                result.visitedFiles += 1
                guard needle.isEmpty || entry.path.localizedCaseInsensitiveContains(needle) else { continue }
                guard result.entries.count < limits.maxResults else {
                    truncate("已达到搜索结果上限")
                    break search
                }
                result.entries.append(entry)
            }
        }
        if missing > 0 {
            let message = String(missing) + " 个目录尚未索引，可搜索整个快照"
            truncate(result.truncationReason.map { $0 + "，" + message } ?? message)
        }
        result.duration = ProcessInfo.processInfo.systemUptime - start
        result.entries.sort { $0.path < $1.path }
        return result
    }
}
