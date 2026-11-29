import Foundation
import XCTest
@testable import WorkerCore

final class CoreLogicTests: XCTestCase {

    // MARK: - 状态机

    func testStateMachineRejectsBackwardPhase() throws {
        var machine = TaskStateMachine()
        try machine.start()
        try machine.advance(to: .unpacking, progress: 10)
        XCTAssertThrowsError(try machine.advance(to: .preflight, progress: 5)) { error in
            XCTAssertEqual((error as? WorkerError)?.code, .protocolViolation)
        }
    }

    func testCancellationProducesCanceledState() throws {
        var machine = TaskStateMachine()
        try machine.start()
        machine.requestCancellation()
        machine.finish()
        XCTAssertEqual(machine.state, .canceled)
    }

    // MARK: - 幂等键

    func testIdempotencyKeyIsStableAndAttemptScoped() {
        let a = IdempotencyKeys.key(workerId: "w1", taskId: "t1", attempt: 1, action: .complete)
        let b = IdempotencyKeys.key(workerId: "w1", taskId: "t1", attempt: 1, action: .complete)
        let c = IdempotencyKeys.key(workerId: "w1", taskId: "t1", attempt: 2, action: .complete)
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, c)
        XCTAssertEqual(a.count, 64)
    }

    func testProgressKeysAreMonotonicButDistinct() {
        let first = IdempotencyKeys.progressKey(workerId: "w", taskId: "t", attempt: 1, sequence: 1)
        let second = IdempotencyKeys.progressKey(workerId: "w", taskId: "t", attempt: 1, sequence: 2)
        XCTAssertNotEqual(first, second)
    }

    // MARK: - 协议解码

    func testTaskAssignmentDecoding() throws {
        let json = """
        {
          "task_id": "task_uuid",
          "request_id": "request_uuid",
          "worker_id": "worker_uuid",
          "lease_token": "lease",
          "lease_expires_at": "2026-11-29T12:00:00Z",
          "attempt": 1,
          "app": {
            "store_id": "123456789",
            "country": "cn",
            "bundle_id": "com.example.app",
            "version": "1.0.0",
            "expected_price": "0"
          },
          "input": { "type": "app_store" }
        }
        """
        let task = try JSONDecoder().decode(TaskAssignment.self, from: Data(json.utf8))
        XCTAssertEqual(task.app.bundleId, "com.example.app")
        XCTAssertEqual(task.input.type, .appStore)
        XCTAssertEqual(task.attempt, 1)
        XCTAssertFalse(task.lease.isExpired(now: Date(timeIntervalSince1970: 0)))
    }

    func testUploadPlanDecoding() throws {
        let json = """
        {
          "upload_session_id": "s1",
          "artifact_id": "a1",
          "storage_driver": "local",
          "staging_object_key": "staging/outputs/x.ipa",
          "upload_method": "PUT",
          "upload_url": "https://example.com/upload",
          "required_headers": {"X-Token": "abc"},
          "max_file_size": 2147483648,
          "expires_at": "2026-11-29T12:00:00Z"
        }
        """
        let plan = try JSONDecoder().decode(UploadPlan.self, from: Data(json.utf8))
        XCTAssertEqual(plan.uploadSessionId, "s1")
        XCTAssertEqual(plan.requiredHeaders["X-Token"], "abc")
    }

    // MARK: - Mach-O 解析

    func testEncryptedMachOSliceDetection() throws {
        let url = try makeMachO(cryptid: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        let info = try MachOInspector.inspect(url: url)
        XCTAssertTrue(info.hasArm64)
        XCTAssertTrue(info.anyEncrypted)
    }

    func testDecryptedMachOSliceDetection() throws {
        let url = try makeMachO(cryptid: 0)
        defer { try? FileManager.default.removeItem(at: url) }
        let info = try MachOInspector.inspect(url: url)
        XCTAssertFalse(info.anyEncrypted)
    }

    // MARK: - 输出验证（真实打包 → 解包 → 校验）

    func testValidatorAcceptsWellFormedOutput() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("worker-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

        let workspace = try IPAWorkspace(base: base, taskId: "task-1")
        try workspace.prepare()

        let stage = workspace.temp.appendingPathComponent("stage", isDirectory: true)
        let appDir = stage.appendingPathComponent("Payload/Test.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)

        let plist: [String: Any] = [
            "CFBundleIdentifier": "com.example.test",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "CFBundleExecutable": "Test"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: appDir.appendingPathComponent("Info.plist"))
        try copyMachO(cryptid: 0, to: appDir.appendingPathComponent("Test"))

        let ipa = workspace.output.appendingPathComponent("out.ipa")
        try FairPlayCore.pack(directory: stage, to: ipa)
        XCTAssertGreaterThan((try? FileHasher.size(of: ipa)) ?? 0, 0)

        let validator = IPAResultValidator(expectedBundleId: "com.example.test", expectedVersion: "1.0")
        let outcome = try validator.validate(ipa: ipa, workspace: workspace)
        XCTAssertTrue(outcome.report.isValid)
        XCTAssertEqual(outcome.sha256.count, 64)
    }

    func testValidatorRejectsEncryptedOutput() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("worker-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

        let workspace = try IPAWorkspace(base: base, taskId: "task-2")
        try workspace.prepare()

        let stage = workspace.temp.appendingPathComponent("stage", isDirectory: true)
        let appDir = stage.appendingPathComponent("Payload/Test.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": "com.example.test",
            "CFBundleShortVersionString": "1.0",
            "CFBundleExecutable": "Test"
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: appDir.appendingPathComponent("Info.plist"))
        try copyMachO(cryptid: 1, to: appDir.appendingPathComponent("Test"))

        let ipa = workspace.output.appendingPathComponent("out.ipa")
        try FairPlayCore.pack(directory: stage, to: ipa)

        let validator = IPAResultValidator(expectedBundleId: "com.example.test", expectedVersion: "1.0")
        XCTAssertThrowsError(try validator.validate(ipa: ipa, workspace: workspace)) { error in
            XCTAssertEqual((error as? WorkerError)?.code, .outputValidationFailed)
        }
    }

    // MARK: - Helpers

    private func makeMachO(cryptid: UInt32) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("macho-\(UUID().uuidString)")
        try copyMachO(cryptid: cryptid, to: url)
        return url
    }

    private func copyMachO(cryptid: UInt32, to url: URL) throws {
        var data = Data()
        data.appendLE(UInt32(0xfeed_facf))   // MH_MAGIC_64
        data.appendLE(UInt32(0x0100_000C))   // CPU_TYPE_ARM64
        data.appendLE(UInt32(0))             // cpusubtype
        data.appendLE(UInt32(2))             // MH_EXECUTE
        data.appendLE(UInt32(1))             // ncmds
        data.appendLE(UInt32(24))            // sizeofcmds
        data.appendLE(UInt32(0))             // flags
        data.appendLE(UInt32(0))             // reserved
        data.appendLE(UInt32(0x2C))          // LC_ENCRYPTION_INFO_64
        data.appendLE(UInt32(24))            // cmdsize
        data.appendLE(UInt32(0x4000))        // cryptoff
        data.appendLE(UInt32(0x4000))        // cryptsize
        data.appendLE(cryptid)               // cryptid
        data.appendLE(UInt32(0))             // pad
        try data.write(to: url)
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt32) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}
