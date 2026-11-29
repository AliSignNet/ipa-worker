import Foundation
import CryptoKit

/// 幂等键必须由稳定输入派生：同一 task attempt 的同一动作重复提交时得到同一结果，
/// 不能让 Worker 每次重试都生成新键。
public enum IdempotencyAction: String, Sendable {
    case register
    case poll
    case preflight
    case heartbeat
    case uploadPlan = "upload_plan"
    case complete
    case fail
    case cancel
    case progress
}

public enum IdempotencyKeys {
    public static func key(workerId: String, taskId: String, attempt: Int,
                           action: IdempotencyAction, discriminator: String = "") -> String {
        let canonical = [workerId, taskId, String(attempt), action.rawValue, discriminator]
            .joined(separator: "\u{1F}")
        return sha256Hex(Data(canonical.utf8))
    }

    /// 进度上报允许同阶段多次提交，用单调序号区分，避免主站丢弃。
    public static func progressKey(workerId: String, taskId: String, attempt: Int, sequence: Int) -> String {
        key(workerId: workerId, taskId: taskId, attempt: attempt,
            action: .progress, discriminator: "seq:\(sequence)")
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
