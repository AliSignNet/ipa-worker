import Foundation

/// 每个任务一个独立随机目录，禁止把 task_id 以外的用户输入拼进路径。
public final class IPAWorkspace: @unchecked Sendable {
    public let root: URL
    public let input: URL
    public let extracted: URL
    public let output: URL
    public let temp: URL
    public let taskId: String

    private let fileManager = FileManager.default

    public init(base: URL, taskId: String) throws {
        guard Self.isSafeIdentifier(taskId) else {
            throw WorkerError(.protocolViolation, message: "invalid task identifier")
        }
        self.taskId = taskId
        self.root = base.appendingPathComponent(taskId, isDirectory: true)
        self.input = root.appendingPathComponent("input", isDirectory: true)
        self.extracted = root.appendingPathComponent("extracted", isDirectory: true)
        self.output = root.appendingPathComponent("output", isDirectory: true)
        self.temp = root.appendingPathComponent("temp", isDirectory: true)
    }

    /// App Group 容器下的 workspaces 目录。
    public static func defaultBase() throws -> URL {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: WorkerConstants.appGroupIdentifier
        ) else {
            throw WorkerError(.appGroupUnavailable, message: "app group unavailable")
        }
        return container.appendingPathComponent("workspaces", isDirectory: true)
    }

    public func prepare() throws {
        for dir in [root, input, extracted, output, temp] {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    public var checkpointURL: URL { root.appendingPathComponent("checkpoint.json") }

    public func cleanup() {
        try? fileManager.removeItem(at: root)
    }

    public func freeDiskBytes() -> Int64? {
        DiskSpace.freeBytes()
    }

    /// 解包前预留空间：默认为输入体积的 4 倍（解包 + 重打包 + 临时副本）。
    public func requireFreeSpace(forInputBytes inputBytes: Int64, multiplier: Int64 = 4) throws {
        guard let free = freeDiskBytes() else { return }
        let needed = max(inputBytes, 1) * multiplier
        if free < needed {
            throw WorkerError(.diskSpaceInsufficient,
                              message: "insufficient disk space",
                              detail: "free=\(free) needed=\(needed)")
        }
    }

    /// 清理崩溃遗留的任务目录，只删除超时的、且不是当前任务的目录。
    public static func purgeStale(base: URL, olderThan interval: TimeInterval = 6 * 3600,
                                  excluding taskId: String? = nil) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: base,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-interval)
        for entry in entries {
            if entry.lastPathComponent == taskId { continue }
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            guard let modified, modified < cutoff else { continue }
            try? fm.removeItem(at: entry)
        }
    }

    private static func isSafeIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 64, value != ".", value != ".." else { return false }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}

/// 剩余空间探测：App Group 不可用时回退到沙盒目录，避免误报 0 字节。
public enum DiskSpace {
    public static func freeBytes(fileManager: FileManager = .default) -> Int64 {
        var candidates: [URL] = []
        if let group = fileManager.containerURL(
            forSecurityApplicationGroupIdentifier: WorkerConstants.appGroupIdentifier
        ) {
            candidates.append(group)
        }
        if let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first {
            candidates.append(documents)
        }
        candidates.append(fileManager.temporaryDirectory)

        var best: Int64 = 0
        for url in candidates {
            let values = try? url.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityForOpportunisticUsageKey
            ])
            let important = values?.volumeAvailableCapacityForImportantUsage ?? 0
            let opportunistic = values?.volumeAvailableCapacityForOpportunisticUsage ?? 0
            let attributes = try? fileManager.attributesOfFileSystem(forPath: url.path)
            let systemFree = (attributes?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
            best = max(best, important, opportunistic, systemFree)
        }
        return best
    }
}
