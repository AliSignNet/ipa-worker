import Foundation

public enum TaskRunState: String, Sendable, Equatable {
    case idle
    case running
    case succeeded
    case failed
    case canceled
}

/// 任务阶段与状态机。阶段只用于进度与排错，不替代主站任务状态。
public struct TaskStateMachine: Sendable {
    public private(set) var state: TaskRunState = .idle
    public private(set) var phase: WorkPhase = .idle
    public private(set) var lastProgress: Int = 0
    public private(set) var isCancellationRequested = false

    private static let order: [WorkPhase] = [
        .idle, .preflight, .downloading, .unpacking, .processing,
        .repacking, .validating, .uploading, .reporting, .cleaning
    ]

    public init() {}

    public mutating func requestCancellation() {
        isCancellationRequested = true
    }

    public mutating func start() throws {
        guard state == .idle else {
            throw WorkerError(.protocolViolation, message: "task already started")
        }
        state = .running
        phase = .preflight
    }

    /// 阶段只能前进，允许重复上报同一个阶段（用于进度刷新）。
    public mutating func advance(to next: WorkPhase, progress: Int) throws {
        guard state == .running else {
            throw WorkerError(.protocolViolation, message: "task not running")
        }
        if next != phase {
            guard let current = Self.order.firstIndex(of: phase),
                  let target = Self.order.firstIndex(of: next),
                  target > current else {
                throw WorkerError(.protocolViolation, message: "invalid phase transition")
            }
        }
        phase = next
        lastProgress = max(lastProgress, min(100, max(0, progress)))
    }

    public mutating func finish() {
        guard state == .running else { return }
        state = isCancellationRequested ? .canceled : .succeeded
        phase = .cleaning
    }

    public mutating func fail() {
        guard state == .running else { return }
        state = .failed
    }

    public mutating func markCanceled() {
        state = .canceled
    }
}
