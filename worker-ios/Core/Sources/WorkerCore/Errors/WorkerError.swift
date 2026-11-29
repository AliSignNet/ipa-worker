import Foundation

/// 与主站约定的错误码。rawValue 直接作为协议字段使用，不要随意改名。
public enum WorkerErrorCode: String, Codable, Sendable, CaseIterable, Equatable {
    case deviceCapabilityMissing = "DEVICE_CAPABILITY_MISSING"
    case appGroupUnavailable = "APP_GROUP_UNAVAILABLE"
    case diskSpaceInsufficient = "DISK_SPACE_INSUFFICIENT"
    case osVersionUnsupported = "OS_VERSION_UNSUPPORTED"
    case workerDisabled = "WORKER_DISABLED"
    case authRequired = "AUTH_REQUIRED"
    case licenseRequired = "LICENSE_REQUIRED"
    case priceChangedToPaid = "PRICE_CHANGED_TO_PAID"
    case storeRegionUnavailable = "STORE_REGION_UNAVAILABLE"
    case accountLocked = "ACCOUNT_LOCKED"
    case tooManyRequests = "TOO_MANY_REQUESTS"
    case downloadFailed = "DOWNLOAD_FAILED"
    case invalidIPA = "INVALID_IPA"
    case unsupportedMachO = "UNSUPPORTED_MACHO"
    case decryptFailed = "DECRYPT_FAILED"
    case outputValidationFailed = "OUTPUT_VALIDATION_FAILED"
    case uploadFailed = "UPLOAD_FAILED"
    case leaseExpired = "LEASE_EXPIRED"
    case taskCanceled = "TASK_CANCELED"
    case partialFailed = "PARTIAL_FAILED"
    case networkFailed = "NETWORK_FAILED"
    case protocolViolation = "PROTOCOL_VIOLATION"

    /// 主站侧决定是否重新调度时使用的建议，仅作参考。
    public var isRetryable: Bool {
        switch self {
        case .diskSpaceInsufficient, .tooManyRequests, .downloadFailed, .uploadFailed, .networkFailed:
            return true
        case .decryptFailed:
            return true
        default:
            return false
        }
    }
}

/// Worker 内部错误。`detail` 只写本地日志，`message` 才允许上报。
public struct WorkerError: Error, Sendable, Equatable {
    public let code: WorkerErrorCode
    public let message: String
    public let detail: String?
    public let retryable: Bool

    public init(_ code: WorkerErrorCode, message: String, detail: String? = nil, retryable: Bool? = nil) {
        self.code = code
        self.message = message
        self.detail = detail
        self.retryable = retryable ?? code.isRetryable
    }

    /// 上报给主站的脱敏描述：不含路径、账户、令牌或堆栈。
    public var safeMessage: String {
        message.isEmpty ? code.rawValue : message
    }
}
