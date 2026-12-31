import CryptoKit
import Foundation

enum Hashing: Sendable {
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

    /// Combined hash of an item: order-independent over (path, file hash)
    /// pairs. Length-prefixing UTF-8 fields avoids delimiter ambiguity even
    /// when paths contain tabs, newlines, or other control characters.
    static func itemHash(files: [(path: String, sha256: String)]) -> String {
        var encoded = Data("ConfigMate-itemHash-v2\0".utf8)

        func appendField(_ field: String) {
            let bytes = Data(field.utf8)
            var length = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { encoded.append(contentsOf: $0) }
            encoded.append(bytes)
        }

        for file in files.sorted(by: { $0.path < $1.path }) {
            appendField(file.path)
            appendField(file.sha256)
        }
        return hex(SHA256.hash(data: encoded))
    }

    private static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
