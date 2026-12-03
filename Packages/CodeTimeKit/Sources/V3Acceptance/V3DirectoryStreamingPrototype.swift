import CodeTimeSecurity
import CryptoKit
import Foundation
import SharedModels

/// A synthetic format experiment. Production V3 continues to use CryptoBox and
/// the existing directory budget. Ruby/OpenSSL is used only by this command.
enum V3DirectoryStreamingPrototype {
    private static let key = Data("codetime-streaming-prototype-fixture".utf8)

    static func run() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("codetime-streaming-\(UUID())")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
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
        var hash = SHA256()
        try emit(path: path, modified: modified, child: child, id: "", files: files, encoder: canonical) {
            hash.update(data: $0)
        }
        let nodeID = CanonicalHashing.hexBytes(hash.finalize())
        let plaintext = work.appendingPathComponent("node.json")
        let ciphertext = work.appendingPathComponent("node.ctm")
        guard FileManager.default.createFile(atPath: plaintext.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try writeDocument(path: path, modified: modified, child: child, id: nodeID, files: files, to: plaintext)
        let context = "v3:node:\(nodeID)"
        let ruby = Process()
        ruby.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        ruby.arguments = ["ruby", "-ropenssl", "-e", seal, plaintext.path, ciphertext.path, context]
        try ruby.run()
        ruby.waitUntilExit()
        guard ruby.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }

        // Verify with the unchanged buffered V3 reader, independently of the
        // streaming writer. This step describes reader cost, not writer cost.
        let sealed = try Data(contentsOf: ciphertext)
        let opened = try CryptoBox.open(sealed, masterKey: key, context: context)
        let decoded = try JSONDecoder().decode(DirectoryNode.self, from: opened)
        guard opened.count > 16 * 1024 * 1024, decoded.computedNodeID == nodeID,
              decoded.nodeID == nodeID, decoded.files.count == count, decoded.directories == [child] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        print("V3_STREAMING_PROTOTYPE PASS files=\(count) plaintextBytes=\(opened.count) nodeID=\(nodeID) sealedBytes=\(sealed.count)")
    }

    private static func writeDocument(path: String, modified: Date, child: DirectoryEntry, id: String,
                                      files: some Sequence<FileNode>, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let handle = try FileHandle(forWritingTo: url)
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
