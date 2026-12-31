import CryptoKit
import Foundation

enum Hashing {
    static func sha256(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hex(hasher.finalize())
    }

    static func sha256(of data: Data) -> String {
        hex(SHA256.hash(data: data))
    }

    static func sha256(of string: String) -> String {
        hex(SHA256.hash(data: Data(string.utf8)))
    }

    /// Combined hash of an item: order-independent over (path, file hash) pairs.
    static func itemHash(files: [(path: String, sha256: String)]) -> String {
        let lines = files
            .sorted { $0.path < $1.path }
            .map { "\($0.path)\t\($0.sha256)" }
            .joined(separator: "\n")
        return sha256(of: lines)
    }

    private static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
