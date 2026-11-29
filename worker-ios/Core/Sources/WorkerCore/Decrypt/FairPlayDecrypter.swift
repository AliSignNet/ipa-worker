import Foundation

public struct DecryptEvent: Sendable {
    public let phase: WorkPhase
    public let percent: Int
    public let message: String

    public init(phase: WorkPhase, percent: Int, message: String) {
        self.phase = phase
        self.percent = percent
        self.message = message
    }
}

public struct DecryptOutcome: Sendable {
    public let outputURL: URL
    public let decrypted: Int
    public let plain: Int
    public let failed: Int
}

public protocol IPADecrypting: Sendable {
    func process(input: URL,
                 app: AppDescriptor,
                 workspace: IPAWorkspace,
                 onEvent: @escaping @Sendable (DecryptEvent) -> Void,
                 isCancelled: @escaping @Sendable () -> Bool) throws -> DecryptOutcome
}

/// 解包 → SINF 复制 → 解密 → 重打包。任何失败项都会导致整体失败，不产出 PARTIAL。
public struct FairPlayDecrypter: IPADecrypting {
    public init() {}

    public func process(input: URL,
                        app: AppDescriptor,
                        workspace: IPAWorkspace,
                        onEvent: @escaping @Sendable (DecryptEvent) -> Void,
                        isCancelled: @escaping @Sendable () -> Bool) throws -> DecryptOutcome {
        guard FairPlayCore.canExecuteEncryptedMemory else {
            throw WorkerError(.deviceCapabilityMissing,
                              message: "dynamic-codesigning unavailable")
        }
        try workspace.prepare()
        let inputSize = (try? FileHasher.size(of: input)) ?? 0
        try workspace.requireFreeSpace(forInputBytes: inputSize)

        onEvent(DecryptEvent(phase: .unpacking, percent: 5, message: "unpacking"))
        try FairPlayCore.unpack(ipa: input, into: workspace.extracted)
        try checkCancellation(isCancelled)

        let payload = workspace.extracted.appendingPathComponent("Payload", isDirectory: true)
        let apps = ((try? FileManager.default.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "app" }
        guard apps.count == 1, let appDir = apps.first else {
            throw WorkerError(.invalidIPA, message: "payload app missing")
        }

        onEvent(DecryptEvent(phase: .processing, percent: 12, message: "replicating sinf"))
        try replicateSinf(appDir: appDir)

        let targets = FairPlayCore.countTargets(appDirectory: appDir)
        guard targets.count > 0 else {
            // 未加密包：按原样输出，交给验证器判定。
            let copy = workspace.output.appendingPathComponent(input.lastPathComponent)
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: input, to: copy)
            onEvent(DecryptEvent(phase: .repacking, percent: 90, message: "already plain"))
            return DecryptOutcome(outputURL: copy, decrypted: 0, plain: 0, failed: 0)
        }

        try checkCancellation(isCancelled)
        onEvent(DecryptEvent(phase: .processing, percent: 20,
                             message: "decrypting \(targets.count) targets"))
        var processed = 0
        let result = try FairPlayCore.decryptTree(
            appDirectory: appDir,
            onProgress: { _, status, _ in
                guard status == 0 else { return }
                processed += 1
                let percent = 20 + min(60, Int(Double(processed) / Double(max(targets.count, 1)) * 60))
                onEvent(DecryptEvent(phase: .processing, percent: percent, message: "decrypting"))
            },
            onLine: { _ in },
            isCancelled: isCancelled
        )

        guard result.failed == 0 else {
            throw WorkerError(.decryptFailed, message: "partial decrypt rejected",
                              detail: "failed=\(result.failed) decrypted=\(result.decrypted)")
        }
        if result.decrypted == 0 {
            // 包本身不加密：按原样输出，由验证器判定是否可交付。
            let copy = workspace.output.appendingPathComponent(input.lastPathComponent)
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: input, to: copy)
            onEvent(DecryptEvent(phase: .repacking, percent: 90, message: "already plain"))
            return DecryptOutcome(outputURL: copy, decrypted: 0, plain: result.skipped, failed: 0)
        }
        try checkCancellation(isCancelled)

        onEvent(DecryptEvent(phase: .repacking, percent: 85, message: "repacking"))
        let outputName = "\(app.bundleId)-\(app.version)-\(UUID().uuidString.prefix(8)).ipa"
        let outputURL = workspace.output.appendingPathComponent(outputName)
        try FairPlayCore.pack(directory: workspace.extracted, to: outputURL)

        onEvent(DecryptEvent(phase: .validating, percent: 92, message: "validating"))
        return DecryptOutcome(outputURL: outputURL,
                              decrypted: result.decrypted,
                              plain: result.skipped,
                              failed: result.failed)
    }

    private func checkCancellation(_ isCancelled: () -> Bool) throws {
        if isCancelled() {
            throw WorkerError(.taskCanceled, message: "task canceled")
        }
    }

    private func replicateSinf(appDir: URL) throws {
        let fm = FileManager.default
        let manifestURL = appDir.appendingPathComponent("SC_Info/Manifest.plist")
        guard let data = try? Data(contentsOf: manifestURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let manifest = plist as? [String: Any] else { return }
        let sources = manifest["SinfPaths"] as? [String] ?? []
        guard let first = sources.first else { return }
        guard let sourceURL = safeJoin(base: appDir, relative: first),
              fm.fileExists(atPath: sourceURL.path) else { return }
        let targets = manifest["SinfReplicationPaths"] as? [String] ?? []
        for relative in targets {
            guard let destination = safeJoin(base: appDir, relative: relative) else { continue }
            guard !fm.fileExists(atPath: destination.path) else { continue }
            try? fm.createDirectory(at: destination.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
            try? fm.copyItem(at: sourceURL, to: destination)
        }
    }

    /// Manifest 里的路径不可信，必须限制在 .app 目录内。
    private func safeJoin(base: URL, relative: String) -> URL? {
        guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.contains("..") else { return nil }
        let url = base.appendingPathComponent(relative).standardizedFileURL
        let basePath = base.standardizedFileURL.path
        guard url.path == basePath || url.path.hasPrefix(basePath + "/") else { return nil }
        return url
    }
}
