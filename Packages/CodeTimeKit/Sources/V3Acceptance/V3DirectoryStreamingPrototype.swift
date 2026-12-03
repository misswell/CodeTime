import CodeTimeSecurity
import CryptoKit
import Darwin
import Foundation
import SharedModels

/// A synthetic format experiment. Production V3 continues to use CryptoBox and
/// the existing directory budget. Ruby/OpenSSL is used only by this command.
enum V3DirectoryStreamingPrototype {
    private static let key = Data("codetime-streaming-prototype-fixture".utf8)

    static func run() throws {
        let parent = FileManager.default.temporaryDirectory
        try withWorkspace(in: parent, verify)
        try verifyCleanup(in: parent)
    }

    private static func verify(_ work: URL) throws {
        let path = "父目录/quoted\"name"
        let modified = Date(timeIntervalSince1970: -0.125)
        let child = DirectoryEntry(name: "child\\\n", nodeID: String(repeating: "c", count: 64), fileCount: 0, totalBytes: 0)
        let count = 33_000
        let files = (0..<count).lazy.map { id in
            autoreleasepool {
                let name = "f-\(String(format: "%05d", id))-\(String(repeating: "é", count: 60))"
                let ref = ChunkRef(objectID: String(repeating: "a", count: 64), plaintextSize: 1024, storedSize: 1024,
                                   compression: 0, packID: String(repeating: "b", count: 64), packOffset: Int64(id))
                return FileNode(path: "\(path)/\(name)", kind: .file, size: 1024, modifiedAt: modified, mode: 0o644,
                                contentHash: String(repeating: "d", count: 64), chunks: [ref]).withComputedID()
            }
        }
        let canonical = JSONEncoder()
        canonical.outputFormatting = [.sortedKeys]
        canonical.dateEncodingStrategy = .millisecondsSince1970
        let encodedAt = DispatchTime.now()
        let canonicalURL = work.appendingPathComponent("canonical.json")
        let canonicalFile = try createOutput(canonicalURL)
        defer { try? canonicalFile.close() }
        var hash = SHA256()
        try emit(path: path, modified: modified, child: child, id: "", files: files, encoder: canonical) {
            hash.update(data: $0)
            try canonicalFile.write(contentsOf: $0)
        }
        let nodeID = CanonicalHashing.hexBytes(hash.finalize())
        let plaintext = work.appendingPathComponent("node.json")
        let ciphertext = work.appendingPathComponent("node.ctm")
        try writeDocument(path: path, modified: modified, child: child, id: nodeID, files: files, to: plaintext)
        let encodingMS = milliseconds(since: encodedAt)
        let context = "v3:node:\(nodeID)"
        let encryptedAt = DispatchTime.now()
        let ruby = Process()
        ruby.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        ruby.arguments = ["ruby", "-ropenssl", "-e", seal, plaintext.path, ciphertext.path, context]
        try ruby.run()
        ruby.waitUntilExit()
        guard ruby.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        let encryptionMS = milliseconds(since: encryptedAt)
        let diskPeak = try [canonicalURL, plaintext, ciphertext].reduce(Int64(0)) { sum, url in
            var info = stat()
            guard stat(url.path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
            return sum + Int64(info.st_blocks) * 512
        }

        // Verify with the unchanged buffered V3 reader, independently of the
        // streaming writer. This step describes reader cost, not writer cost.
        let sealed = try Data(contentsOf: ciphertext)
        let decryptedAt = DispatchTime.now()
        let opened = try CryptoBox.open(sealed, masterKey: key, context: context)
        let decryptionMS = milliseconds(since: decryptedAt)
        let decoded = try JSONDecoder().decode(DirectoryNode.self, from: opened)
        var withoutID = decoded
        withoutID.nodeID = ""
        guard opened.count > 16 * 1024 * 1024, decoded.computedNodeID == nodeID,
              decoded.nodeID == nodeID, decoded.files.elementsEqual(files), decoded.directories == [child],
              sealed.prefix(4) == Data("CTM1".utf8), opened == (try Data(contentsOf: plaintext)),
              try canonical.encode(withoutID) == Data(contentsOf: canonicalURL) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try expectAuthenticationFailure(sealed, key: Data("wrong fixture key".utf8), context: context)
        var tampered = sealed
        tampered[tampered.count - 1] ^= 1
        try expectAuthenticationFailure(tampered, key: key, context: context)
        var own = rusage()
        var children = rusage()
        getrusage(RUSAGE_SELF, &own)
        getrusage(RUSAGE_CHILDREN, &children)
        print("V3_STREAMING_PROTOTYPE DATA files=\(count) plaintextBytes=\(opened.count) nodeID=\(nodeID) sealedBytes=\(sealed.count)")
        print("V3_STREAMING_PROTOTYPE RESOURCES encodingMS=\(encodingMS) encryptionMS=\(encryptionMS) decryptionMS=\(decryptionMS) " +
              "peakRSSBytes=\(own.ru_maxrss) childPeakRSSBytes=\(children.ru_maxrss) temporaryDiskPeakBytes=\(diskPeak)")
    }

    private static func withWorkspace(in parent: URL, _ body: (URL) throws -> Void) throws {
        let work = parent.appendingPathComponent("codetime-streaming-\(UUID())")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            try body(work)
        } catch {
            try FileManager.default.removeItem(at: work)
            throw error
        }
        try FileManager.default.removeItem(at: work)
    }

    private static func verifyCleanup(in parent: URL) throws {
        enum Fault: Error { case write }
        for injected: any Error in [CancellationError(), Fault.write] {
            var workspace: URL?
            do {
                try withWorkspace(in: parent) { work in
                    workspace = work
                    let partial = try createOutput(work.appendingPathComponent("partial.json"))
                    defer { try? partial.close() }
                    try partial.write(contentsOf: Data("{\"files\":[".utf8))
                    throw injected
                }
                throw CocoaError(.fileWriteUnknown)
            } catch is CancellationError {
                guard injected is CancellationError else { throw CocoaError(.fileWriteUnknown) }
            } catch Fault.write {
                guard injected is Fault else { throw CocoaError(.fileWriteUnknown) }
            }
            guard let workspace, !FileManager.default.fileExists(atPath: workspace.path) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        print("V3_STREAMING_PROTOTYPE PASS canonical-bytes CTM1 wrong-key tamper cancellation cleanup")
    }

    private static func expectAuthenticationFailure(_ sealed: Data, key: Data, context: String) throws {
        do {
            _ = try CryptoBox.open(sealed, masterKey: key, context: context)
            throw CocoaError(.fileReadCorruptFile)
        } catch CodeTimeSecurity.SecurityError.corruptCiphertext {}
    }

    private static func milliseconds(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }

    private static func createOutput(_ url: URL) throws -> FileHandle {
        guard FileManager.default.createFile(atPath: url.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return try FileHandle(forWritingTo: url)
    }

    private static func writeDocument(path: String, modified: Date, child: DirectoryEntry, id: String,
                                      files: some Sequence<FileNode>, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let handle = try createOutput(url)
        defer { try? handle.close() }
        try emit(path: path, modified: modified, child: child, id: id, files: files, encoder: encoder) {
            try handle.write(contentsOf: $0)
        }
        try handle.synchronize()
    }

    private static func emit(path: String, modified: Date, child: DirectoryEntry, id: String,
                             files: some Sequence<FileNode>, encoder: JSONEncoder,
                             write: (Data) throws -> Void) throws {
        try write(Data(#"{"directories":"#.utf8))
        try write(encoder.encode([child]))
        try write(Data(#","files":["#.utf8))
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            if index > 0 { try write(Data([44])) }
            try autoreleasepool { try write(encoder.encode(file)) }
        }
        try write(Data(#"],"mode":493,"modifiedAt":"#.utf8))
        try write(encoder.encode(modified))
        try write(Data(#","nodeID":"#.utf8))
        try write(encoder.encode(id))
        try write(Data(#","path":"#.utf8))
        try write(encoder.encode(path))
        try write(Data([125]))
    }

    private static let seal = #"""
        source, output, aad = ARGV
        salt = OpenSSL::Random.random_bytes(16)
        key = OpenSSL::KDF.hkdf('codetime-streaming-prototype-fixture', salt: salt,
                                info: 'codetime.cloud.manifest.v1', length: 32, hash: 'SHA256')
        cipher = OpenSSL::Cipher.new('aes-256-gcm').encrypt
        cipher.key = key
        nonce = cipher.random_iv
        cipher.auth_data = aad
        File.open(source, 'rb') do |input|
          File.open(output, 'wb', 0600) do |out|
            out.write('CTM1' + salt + nonce)
            while (bytes = input.read(65536))
              out.write(cipher.update(bytes))
            end
            out.write(cipher.final + cipher.auth_tag(16))
          end
        end
        """#
}
