import Foundation

public struct TaskCheckpoint: Codable, Sendable, Equatable {
    public let taskId: String
    public let attempt: Int
    public let phase: WorkPhase
    public let outputFileName: String?
    public let sha256: String?
    public let updatedAt: Date

    public init(taskId: String, attempt: Int, phase: WorkPhase,
                outputFileName: String?, sha256: String?, updatedAt: Date = Date()) {
        self.taskId = taskId
        self.attempt = attempt
        self.phase = phase
        self.outputFileName = outputFileName
        self.sha256 = sha256
        self.updatedAt = updatedAt
    }
}

/// 检查点只用于崩溃后判断本地状态；重启后必须先向主站确认租约仍有效。
public final class TaskCheckpointStore {
    private let url: URL

    public init(workspace: IPAWorkspace) {
        self.url = workspace.checkpointURL
    }

    public func save(_ checkpoint: TaskCheckpoint) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(checkpoint)
        try data.write(to: url, options: .atomic)
    }

    public func load() -> TaskCheckpoint? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(TaskCheckpoint.self, from: data)
    }
}
