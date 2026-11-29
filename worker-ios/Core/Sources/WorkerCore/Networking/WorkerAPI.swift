import Foundation

/// 主站内部 Worker API 的最小契约，便于测试替换与主站联调。
public protocol WorkerAPI: Sendable {
    func register(info: RegistrationInfo) async throws -> Registration
    func poll() async throws -> TaskAssignment?
    func preflight(_ lease: Lease) async throws
    func heartbeat(_ lease: Lease) async throws -> HeartbeatResponse
    func progress(_ lease: Lease, phase: WorkPhase, percent: Int, message: String, sequence: Int) async throws
    func uploadPlan(_ lease: Lease, request: UploadPlanRequest) async throws -> UploadPlan
    func complete(_ lease: Lease, request: CompleteRequest) async throws
    func fail(_ lease: Lease, request: FailRequest) async throws
}

public struct RegistrationInfo: Encodable, Sendable {
    public let enrollmentToken: String
    public let publicKey: String
    public let deviceModel: String
    public let osVersion: String
    public let workerVersion: String
    public let capabilities: [String: Bool]
    public let freeDiskBytes: Int64

    public init(enrollmentToken: String, publicKey: String, deviceModel: String,
                osVersion: String, workerVersion: String,
                capabilities: [String: Bool], freeDiskBytes: Int64) {
        self.enrollmentToken = enrollmentToken
        self.publicKey = publicKey
        self.deviceModel = deviceModel
        self.osVersion = osVersion
        self.workerVersion = workerVersion
        self.capabilities = capabilities
        self.freeDiskBytes = freeDiskBytes
    }

    enum CodingKeys: String, CodingKey {
        case enrollmentToken = "enrollment_token"
        case publicKey = "public_key"
        case deviceModel = "device_model"
        case osVersion = "os_version"
        case workerVersion = "worker_version"
        case capabilities
        case freeDiskBytes = "free_disk_bytes"
    }
}
