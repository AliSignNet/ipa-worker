import Foundation

public enum ISO8601 {
    /// 主站统一使用 RFC3339。允许带小数秒，避免服务端实现差异导致解析失败。
    public static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public static let fallback: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    public static func parse(_ value: String) -> Date? {
        formatter.date(from: value) ?? fallback.date(from: value)
    }

    public static func string(_ date: Date) -> String {
        formatter.string(from: date)
    }
}

public struct AppDescriptor: Codable, Sendable, Equatable {
    public let storeId: String
    public let country: String
    public let bundleId: String
    public let version: String
    public let expectedPrice: String

    public init(storeId: String, country: String, bundleId: String, version: String, expectedPrice: String) {
        self.storeId = storeId
        self.country = country
        self.bundleId = bundleId
        self.version = version
        self.expectedPrice = expectedPrice
    }

    enum CodingKeys: String, CodingKey {
        case storeId = "store_id"
        case country
        case bundleId = "bundle_id"
        case version
        case expectedPrice = "expected_price"
    }
}

public enum TaskInputType: String, Codable, Sendable, Equatable {
    case appStore = "app_store"
    case ipaURL = "ipa_url"
}

public struct TaskInput: Codable, Sendable, Equatable {
    public let type: TaskInputType
    public let url: URL?

    public init(type: TaskInputType, url: URL? = nil) {
        self.type = type
        self.url = url
    }
}

public struct TaskAssignment: Codable, Sendable, Equatable {
    public let taskId: String
    public let requestId: String
    public let workerId: String
    public let leaseToken: String
    public let leaseExpiresAt: Date
    public let attempt: Int
    public let app: AppDescriptor
    public let input: TaskInput

    public init(taskId: String, requestId: String, workerId: String, leaseToken: String,
                leaseExpiresAt: Date, attempt: Int, app: AppDescriptor, input: TaskInput) {
        self.taskId = taskId
        self.requestId = requestId
        self.workerId = workerId
        self.leaseToken = leaseToken
        self.leaseExpiresAt = leaseExpiresAt
        self.attempt = attempt
        self.app = app
        self.input = input
    }

    public var lease: Lease {
        Lease(workerId: workerId, taskId: taskId, attempt: attempt, token: leaseToken, expiresAt: leaseExpiresAt)
    }

    enum CodingKeys: String, CodingKey {
        case taskId = "task_id"
        case requestId = "request_id"
        case workerId = "worker_id"
        case leaseToken = "lease_token"
        case leaseExpiresAt = "lease_expires_at"
        case attempt
        case app
        case input
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        taskId = try c.decode(String.self, forKey: .taskId)
        requestId = try c.decode(String.self, forKey: .requestId)
        workerId = try c.decode(String.self, forKey: .workerId)
        leaseToken = try c.decode(String.self, forKey: .leaseToken)
        attempt = try c.decode(Int.self, forKey: .attempt)
        app = try c.decode(AppDescriptor.self, forKey: .app)
        input = try c.decode(TaskInput.self, forKey: .input)
        let raw = try c.decode(String.self, forKey: .leaseExpiresAt)
        guard let date = ISO8601.parse(raw) else {
            throw DecodingError.dataCorruptedError(forKey: .leaseExpiresAt, in: c,
                                                   debugDescription: "invalid RFC3339 lease_expires_at")
        }
        leaseExpiresAt = date
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(taskId, forKey: .taskId)
        try c.encode(requestId, forKey: .requestId)
        try c.encode(workerId, forKey: .workerId)
        try c.encode(leaseToken, forKey: .leaseToken)
        try c.encode(ISO8601.string(leaseExpiresAt), forKey: .leaseExpiresAt)
        try c.encode(attempt, forKey: .attempt)
        try c.encode(app, forKey: .app)
        try c.encode(input, forKey: .input)
    }
}

/// 任务租约。所有上报都必须带上它，且与 task/attempt 绑定。
public struct Lease: Sendable, Equatable {
    public let workerId: String
    public let taskId: String
    public let attempt: Int
    public let token: String
    public let expiresAt: Date

    public init(workerId: String, taskId: String, attempt: Int, token: String, expiresAt: Date) {
        self.workerId = workerId
        self.taskId = taskId
        self.attempt = attempt
        self.token = token
        self.expiresAt = expiresAt
    }

    public func isExpired(now: Date = Date(), leeway: TimeInterval = 5) -> Bool {
        now.addingTimeInterval(leeway) >= expiresAt
    }
}

public enum WorkPhase: String, Codable, Sendable, CaseIterable, Equatable {
    case idle
    case preflight
    case downloading
    case unpacking
    case processing
    case repacking
    case validating
    case uploading
    case reporting
    case cleaning
}

public struct UploadPlan: Codable, Sendable, Equatable {
    public let uploadSessionId: String
    public let artifactId: String
    public let storageDriver: String
    public let stagingObjectKey: String
    public let uploadMethod: String
    public let uploadURL: URL
    public let requiredHeaders: [String: String]
    public let maxFileSize: Int64
    public let expiresAt: Date

    public init(uploadSessionId: String, artifactId: String, storageDriver: String,
                stagingObjectKey: String, uploadMethod: String, uploadURL: URL,
                requiredHeaders: [String: String], maxFileSize: Int64, expiresAt: Date) {
        self.uploadSessionId = uploadSessionId
        self.artifactId = artifactId
        self.storageDriver = storageDriver
        self.stagingObjectKey = stagingObjectKey
        self.uploadMethod = uploadMethod
        self.uploadURL = uploadURL
        self.requiredHeaders = requiredHeaders
        self.maxFileSize = maxFileSize
        self.expiresAt = expiresAt
    }

    enum CodingKeys: String, CodingKey {
        case uploadSessionId = "upload_session_id"
        case artifactId = "artifact_id"
        case storageDriver = "storage_driver"
        case stagingObjectKey = "staging_object_key"
        case uploadMethod = "upload_method"
        case uploadURL = "upload_url"
        case requiredHeaders = "required_headers"
        case maxFileSize = "max_file_size"
        case expiresAt = "expires_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uploadSessionId = try c.decode(String.self, forKey: .uploadSessionId)
        artifactId = try c.decode(String.self, forKey: .artifactId)
        storageDriver = try c.decode(String.self, forKey: .storageDriver)
        stagingObjectKey = try c.decode(String.self, forKey: .stagingObjectKey)
        uploadMethod = try c.decode(String.self, forKey: .uploadMethod)
        uploadURL = try c.decode(URL.self, forKey: .uploadURL)
        requiredHeaders = try c.decodeIfPresent([String: String].self, forKey: .requiredHeaders) ?? [:]
        maxFileSize = try c.decode(Int64.self, forKey: .maxFileSize)
        let raw = try c.decode(String.self, forKey: .expiresAt)
        guard let date = ISO8601.parse(raw) else {
            throw DecodingError.dataCorruptedError(forKey: .expiresAt, in: c,
                                                   debugDescription: "invalid RFC3339 expires_at")
        }
        expiresAt = date
    }
}

public struct UploadPlanRequest: Encodable, Sendable {
    public let workerId: String
    public let taskId: String
    public let attempt: Int
    public let leaseToken: String
    public let idempotencyKey: String
    public let kind = "output"
    public let originalName: String
    public let size: Int64
    public let sha256: String

    public init(lease: Lease, idempotencyKey: String, originalName: String, size: Int64, sha256: String) {
        self.workerId = lease.workerId
        self.taskId = lease.taskId
        self.attempt = lease.attempt
        self.leaseToken = lease.token
        self.idempotencyKey = idempotencyKey
        self.originalName = originalName
        self.size = size
        self.sha256 = sha256
    }

    enum CodingKeys: String, CodingKey {
        case workerId = "worker_id"
        case taskId = "task_id"
        case attempt
        case leaseToken = "lease_token"
        case idempotencyKey = "idempotency_key"
        case kind
        case originalName = "original_name"
        case size
        case sha256
    }
}

public struct ValidationReport: Codable, Sendable, Equatable {
    public let zipOK: Bool
    public let bundleIdMatch: Bool
    public let versionMatch: Bool
    public let allTargetsChecked: Bool
    public let partial: Bool

    public init(zipOK: Bool, bundleIdMatch: Bool, versionMatch: Bool,
                allTargetsChecked: Bool, partial: Bool) {
        self.zipOK = zipOK
        self.bundleIdMatch = bundleIdMatch
        self.versionMatch = versionMatch
        self.allTargetsChecked = allTargetsChecked
        self.partial = partial
    }

    public var isValid: Bool {
        zipOK && bundleIdMatch && versionMatch && allTargetsChecked && !partial
    }

    enum CodingKeys: String, CodingKey {
        case zipOK = "zip_ok"
        case bundleIdMatch = "bundle_id_match"
        case versionMatch = "version_match"
        case allTargetsChecked = "all_targets_checked"
        case partial
    }
}

public struct CompleteRequest: Encodable, Sendable {
    public let workerId: String
    public let taskId: String
    public let attempt: Int
    public let leaseToken: String
    public let idempotencyKey: String
    public let uploadSessionId: String
    public let artifactId: String
    public let size: Int64
    public let sha256: String
    public let validation: ValidationReport

    public init(lease: Lease, idempotencyKey: String, uploadSessionId: String,
                artifactId: String, size: Int64, sha256: String, validation: ValidationReport) {
        self.workerId = lease.workerId
        self.taskId = lease.taskId
        self.attempt = lease.attempt
        self.leaseToken = lease.token
        self.idempotencyKey = idempotencyKey
        self.uploadSessionId = uploadSessionId
        self.artifactId = artifactId
        self.size = size
        self.sha256 = sha256
        self.validation = validation
    }

    enum CodingKeys: String, CodingKey {
        case workerId = "worker_id"
        case taskId = "task_id"
        case attempt
        case leaseToken = "lease_token"
        case idempotencyKey = "idempotency_key"
        case uploadSessionId = "upload_session_id"
        case artifactId = "artifact_id"
        case size
        case sha256
        case validation
    }
}

public struct FailRequest: Encodable, Sendable {
    public let workerId: String
    public let taskId: String
    public let attempt: Int
    public let leaseToken: String
    public let idempotencyKey: String
    public let errorCode: String
    public let retryable: Bool
    public let message: String

    public init(lease: Lease, idempotencyKey: String, error: WorkerError) {
        self.workerId = lease.workerId
        self.taskId = lease.taskId
        self.attempt = lease.attempt
        self.leaseToken = lease.token
        self.idempotencyKey = idempotencyKey
        self.errorCode = error.code.rawValue
        self.retryable = error.retryable
        self.message = error.safeMessage
    }

    enum CodingKeys: String, CodingKey {
        case workerId = "worker_id"
        case taskId = "task_id"
        case attempt
        case leaseToken = "lease_token"
        case idempotencyKey = "idempotency_key"
        case errorCode = "error_code"
        case retryable
        case message
    }
}

public struct ProgressRequest: Encodable, Sendable {
    public let workerId: String
    public let taskId: String
    public let attempt: Int
    public let leaseToken: String
    public let idempotencyKey: String
    public let phase: String
    public let progress: Int
    public let message: String

    public init(lease: Lease, idempotencyKey: String, phase: WorkPhase, progress: Int, message: String) {
        self.workerId = lease.workerId
        self.taskId = lease.taskId
        self.attempt = lease.attempt
        self.leaseToken = lease.token
        self.idempotencyKey = idempotencyKey
        self.phase = phase.rawValue
        self.progress = min(100, max(0, progress))
        self.message = message
    }

    enum CodingKeys: String, CodingKey {
        case workerId = "worker_id"
        case taskId = "task_id"
        case attempt
        case leaseToken = "lease_token"
        case idempotencyKey = "idempotency_key"
        case phase
        case progress
        case message
    }
}

public struct HeartbeatResponse: Decodable, Sendable {
    public let leaseExpiresAt: Date
    public let canceled: Bool

    public init(leaseExpiresAt: Date, canceled: Bool) {
        self.leaseExpiresAt = leaseExpiresAt
        self.canceled = canceled
    }

    enum CodingKeys: String, CodingKey {
        case leaseExpiresAt = "lease_expires_at"
        case canceled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        canceled = try c.decodeIfPresent(Bool.self, forKey: .canceled) ?? false
        if let raw = try c.decodeIfPresent(String.self, forKey: .leaseExpiresAt),
           let date = ISO8601.parse(raw) {
            leaseExpiresAt = date
        } else {
            leaseExpiresAt = .distantPast
        }
    }
}

public struct Registration: Decodable, Sendable {
    public let workerId: String
    public let capacity: Int?

    enum CodingKeys: String, CodingKey {
        case workerId = "worker_id"
        case capacity
    }
}
