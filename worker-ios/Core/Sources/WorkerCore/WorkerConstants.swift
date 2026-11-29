import Foundation
import CryptoKit

public enum WorkerConstants {
    /// 必须与 entitlements 中的 App Group 保持一致。
    public static let appGroupIdentifier = "group.com.example.ipaworker"
    public static let workerVersion = "0.1.0"
    public static let apiVersionHeader = "X-Worker-Api-Version"
    public static let apiVersion = "1"
}

public enum FileHasher {
    /// 流式计算 SHA-256，不把整个 IPA 读进内存。
    public static func sha256Hex(of url: URL, chunkSize: Int = 1 << 20) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let hasMore: Bool = autoreleasepool {
                guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                    return false
                }
                hasher.update(data: chunk)
                return true
            }
            if !hasMore { break }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func size(of url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values.fileSize ?? 0)
    }
}
