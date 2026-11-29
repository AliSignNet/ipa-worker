import Foundation
import FairPlayedCore

public struct ZipLimits: Sendable {
    public var maxEntries: UInt32
    public var maxTotalBytes: UInt64
    public var maxEntryBytes: UInt64
    public var maxRatio: UInt32
    public var maxPathLength: UInt32

    public init(maxEntries: UInt32 = 200_000,
                maxTotalBytes: UInt64 = 4 << 30,
                maxEntryBytes: UInt64 = 2 << 30,
                maxRatio: UInt32 = 200,
                maxPathLength: UInt32 = 1024) {
        self.maxEntries = maxEntries
        self.maxTotalBytes = maxTotalBytes
        self.maxEntryBytes = maxEntryBytes
        self.maxRatio = maxRatio
        self.maxPathLength = maxPathLength
    }

    var cValue: zip_limits_t {
        zip_limits_t(max_entries: maxEntries, max_total_bytes: maxTotalBytes,
                     max_entry_bytes: maxEntryBytes, max_ratio: maxRatio,
                     max_path_len: maxPathLength)
    }
}

public struct DecryptTreeResult: Sendable {
    public let decrypted: Int
    public let skipped: Int
    public let failed: Int

    public var isClean: Bool { failed == 0 }
}

public enum FairPlayCore {
    /// 运行条件：arm64 真机 + dynamic-codesigning，否则任何页面都无法解密。
    public static var canExecuteEncryptedMemory: Bool {
        fp_exec_memory_available() == 1
    }

    public static func unpack(ipa: URL, into directory: URL, limits: ZipLimits = ZipLimits()) throws {
        var err = [CChar](repeating: 0, count: 1024)
        var cLimits = limits.cValue
        let status = ipa.path.withCString { src in
            directory.path.withCString { dst in
                fp_zip_unpack_ex(src, dst, &cLimits, &err, Int32(err.count))
            }
        }
        guard status == 0 else {
            throw WorkerError(.invalidIPA, message: "invalid IPA archive",
                              detail: String(cString: err))
        }
    }

    public static func pack(directory: URL, to output: URL) throws {
        var err = [CChar](repeating: 0, count: 1024)
        let status = directory.path.withCString { src in
            output.path.withCString { dst in
                fp_zip_pack(src, dst, &err, Int32(err.count))
            }
        }
        guard status == 0 else {
            throw WorkerError(.decryptFailed, message: "repack failed",
                              detail: String(cString: err))
        }
    }

    public static func countTargets(appDirectory: URL) -> (count: Int, bytes: Int64) {
        var bytes: Int64 = 0
        let count = appDirectory.path.withCString { fp_count_targets($0, &bytes) }
        return (Int(count), bytes)
    }

    public static func decryptTree(appDirectory: URL,
                                   onProgress: @escaping (String, Int32, Int64) -> Void,
                                   onLine: @escaping (String) -> Void,
                                   isCancelled: @escaping () -> Bool) throws -> DecryptTreeResult {
        let box = CallbackBox(onProgress: onProgress, onLine: onLine, isCancelled: isCancelled)
        let ctx = Unmanaged.passUnretained(box).toOpaque()
        var failed: Int32 = 0
        var skipped: Int32 = 0
        var err = [CChar](repeating: 0, count: 1024)

        let result = appDirectory.path.withCString { dir in
            fp_decrypt_tree(
                dir,
                fpProgressBridge,
                fpLineBridge,
                fpCancelBridge,
                ctx,
                &failed,
                &skipped,
                &err,
                Int32(err.count)
            )
        }
        withExtendedLifetime(box) {}

        if result == -2 {
            throw WorkerError(.taskCanceled, message: "task canceled")
        }
        guard result >= 0 else {
            throw WorkerError(.decryptFailed, message: "decrypt walk failed",
                              detail: String(cString: err))
        }
        return DecryptTreeResult(decrypted: Int(result), skipped: Int(skipped), failed: Int(failed))
    }
}

private final class CallbackBox {
    let onProgress: (String, Int32, Int64) -> Void
    let onLine: (String) -> Void
    let isCancelled: () -> Bool

    init(onProgress: @escaping (String, Int32, Int64) -> Void,
         onLine: @escaping (String) -> Void,
         isCancelled: @escaping () -> Bool) {
        self.onProgress = onProgress
        self.onLine = onLine
        self.isCancelled = isCancelled
    }
}

private func fpProgressBridge(_ ctx: UnsafeMutableRawPointer?,
                              _ relativePath: UnsafePointer<CChar>?,
                              _ status: Int32,
                              _ size: Int64) {
    guard let ctx, let relativePath else { return }
    let box = Unmanaged<CallbackBox>.fromOpaque(ctx).takeUnretainedValue()
    box.onProgress(String(cString: relativePath), status, size)
}

private func fpLineBridge(_ ctx: UnsafeMutableRawPointer?, _ line: UnsafePointer<CChar>?) {
    guard let ctx, let line else { return }
    let box = Unmanaged<CallbackBox>.fromOpaque(ctx).takeUnretainedValue()
    box.onLine(String(cString: line))
}

private func fpCancelBridge(_ ctx: UnsafeMutableRawPointer?) -> Bool {
    guard let ctx else { return true }
    let box = Unmanaged<CallbackBox>.fromOpaque(ctx).takeUnretainedValue()
    return box.isCancelled()
}
