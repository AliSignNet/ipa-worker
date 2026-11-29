import Foundation

/// 应用层请求签名。双向 TLS 不能替代它：时间戳 + nonce + 幂等键 + 正文哈希都要签。
public final class WorkerAuthenticator: @unchecked Sendable {
    public static let timestampHeader = "X-Worker-Timestamp"
    public static let nonceHeader = "X-Worker-Nonce"
    public static let signatureHeader = "X-Worker-Signature"
    public static let workerHeader = "X-Worker-Id"
    public static let idempotencyHeader = "X-Idempotency-Key"
    public static let enrollmentHeader = "X-Enrollment-Token"

    private let identity: DeviceIdentity
    private let clock: () -> Date

    public init(identity: DeviceIdentity, clock: @escaping () -> Date = Date.init) {
        self.identity = identity
        self.clock = clock
    }

    /// 生成带签名头的请求。`workerId` 为 nil 时表示注册请求，改用 enrollment token。
    public func sign(_ request: URLRequest, body: Data, idempotencyKey: String,
                     workerId: String?, enrollmentToken: String? = nil) throws -> URLRequest {
        var signed = request
        let timestamp = String(Int(clock().timeIntervalSince1970))
        let nonce = UUID().uuidString
        let canonical = [
            request.httpMethod ?? "POST",
            request.url?.path ?? "",
            timestamp,
            nonce,
            idempotencyKey,
            IdempotencyKeys.sha256Hex(body)
        ].joined(separator: "\n")

        let signature = try identity.sign(Data(canonical.utf8))
        signed.setValue(timestamp, forHTTPHeaderField: Self.timestampHeader)
        signed.setValue(nonce, forHTTPHeaderField: Self.nonceHeader)
        signed.setValue(idempotencyKey, forHTTPHeaderField: Self.idempotencyHeader)
        signed.setValue(signature.base64EncodedString(), forHTTPHeaderField: Self.signatureHeader)
        if let workerId {
            signed.setValue(workerId, forHTTPHeaderField: Self.workerHeader)
        }
        if let enrollmentToken {
            signed.setValue(enrollmentToken, forHTTPHeaderField: Self.enrollmentHeader)
        }
        return signed
    }
}
