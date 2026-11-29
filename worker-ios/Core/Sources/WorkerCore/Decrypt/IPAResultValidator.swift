import Foundation

public struct ValidationOutcome: Sendable {
    public let report: ValidationReport
    public let sha256: String
    public let size: Int64
}

/// 输出 IPA 的独立验证。只验证处理完整性，不对应用本身的行为做任何安全承诺。
public struct IPAResultValidator {
    public let expectedBundleId: String
    public let expectedVersion: String

    public init(expectedBundleId: String, expectedVersion: String) {
        self.expectedBundleId = expectedBundleId
        self.expectedVersion = expectedVersion
    }

    public func validate(ipa: URL, workspace: IPAWorkspace) throws -> ValidationOutcome {
        let size = (try? FileHasher.size(of: ipa)) ?? 0
        guard size > 0 else {
            throw WorkerError(.outputValidationFailed, message: "empty output")
        }

        let verifyDir = workspace.temp.appendingPathComponent("verify-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: verifyDir) }
        try FileManager.default.createDirectory(at: verifyDir, withIntermediateDirectories: true)

        do {
            try FairPlayCore.unpack(ipa: ipa, into: verifyDir)
        } catch {
            throw WorkerError(.outputValidationFailed, message: "output archive invalid",
                              detail: (error as? WorkerError)?.detail)
        }

        let payload = verifyDir.appendingPathComponent("Payload", isDirectory: true)
        let apps = ((try? FileManager.default.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "app" }
        guard apps.count == 1, let app = apps.first else {
            throw WorkerError(.outputValidationFailed, message: "payload app missing")
        }

        let info = try readInfoPlist(app: app)
        let bundleIdMatch = info.bundleId == expectedBundleId
        let versionMatch = info.version == expectedVersion
            || info.shortVersion == expectedVersion
        let executableExists = info.executable.map {
            FileManager.default.fileExists(atPath: app.appendingPathComponent($0).path)
        } ?? false

        guard bundleIdMatch, versionMatch, executableExists else {
            throw WorkerError(.outputValidationFailed, message: "metadata mismatch",
                              detail: "bundle=\(info.bundleId) version=\(info.shortVersion)/\(info.version)")
        }

        let inspection = try inspectTargets(app: app)
        let report = ValidationReport(zipOK: true,
                                      bundleIdMatch: bundleIdMatch,
                                      versionMatch: versionMatch,
                                      allTargetsChecked: inspection.scanned > 0,
                                      partial: inspection.encryptedRemaining > 0)
        guard report.isValid else {
            throw WorkerError(.outputValidationFailed, message: "output still encrypted or unverifiable",
                              detail: "targets=\(inspection.scanned) encrypted=\(inspection.encryptedRemaining)")
        }

        let sha = try FileHasher.sha256Hex(of: ipa)
        return ValidationOutcome(report: report, sha256: sha, size: size)
    }

    private struct InfoPlist {
        let bundleId: String?
        let shortVersion: String?
        let version: String?
        let executable: String?
    }

    private func readInfoPlist(app: URL) throws -> InfoPlist {
        let url = app.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = plist as? [String: Any] else {
            throw WorkerError(.outputValidationFailed, message: "Info.plist unreadable")
        }
        return InfoPlist(bundleId: dict["CFBundleIdentifier"] as? String,
                         shortVersion: dict["CFBundleShortVersionString"] as? String,
                         version: dict["CFBundleVersion"] as? String,
                         executable: dict["CFBundleExecutable"] as? String)
    }

    private struct Inspection {
        var scanned = 0
        var encryptedRemaining = 0
    }

    /// 遍历 app 包内所有文件，检查每个 Mach-O 的加密状态是否已清零。
    private func inspectTargets(app: URL) throws -> Inspection {
        var result = Inspection()
        guard let enumerator = FileManager.default.enumerator(
            at: app,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw WorkerError(.outputValidationFailed, message: "payload not enumerable")
        }
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isRegularFile == true, values?.isSymbolicLink != true else { continue }
            guard MachOInspector.isMachO(url: url) else { continue }
            let info = try MachOInspector.inspect(url: url)
            result.scanned += 1
            if info.anyEncrypted {
                result.encryptedRemaining += 1
            }
        }
        return result
    }
}
