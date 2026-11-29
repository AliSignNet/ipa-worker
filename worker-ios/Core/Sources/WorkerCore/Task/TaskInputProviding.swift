import Foundation

/// 任务输入的获取方式。生产默认只允许 app_store；ipa_url 仅供主站联调。
public protocol TaskInputProviding: Sendable {
    func fetch(_ task: TaskAssignment,
               into workspace: IPAWorkspace,
               onEvent: @escaping @Sendable (DecryptEvent) -> Void,
               isCancelled: @escaping @Sendable () -> Bool) async throws -> URL
}

/// 主站签发的限时下载地址。普通用户不能提交或间接控制该 URL。
public struct DirectIPAInputProvider: TaskInputProviding {
    private let downloader: SafeDownloader
    private let maxBytes: Int64

    public init(downloader: SafeDownloader, maxBytes: Int64 = 2 << 30) {
        self.downloader = downloader
        self.maxBytes = maxBytes
    }

    public func fetch(_ task: TaskAssignment,
                      into workspace: IPAWorkspace,
                      onEvent: @escaping @Sendable (DecryptEvent) -> Void,
                      isCancelled: @escaping @Sendable () -> Bool) async throws -> URL {
        guard task.input.type == .ipaURL, let url = task.input.url else {
            throw WorkerError(.protocolViolation, message: "direct input not allowed")
        }
        onEvent(DecryptEvent(phase: .downloading, percent: 2, message: "downloading"))
        let destination = workspace.input.appendingPathComponent("input.ipa")
        try await downloader.download(url, to: destination, maxBytes: maxBytes)
        if isCancelled() {
            throw WorkerError(.taskCanceled, message: "task canceled")
        }
        return destination
    }
}

/// App Store 获取需要设备上的合法账户会话，属 Phase 4 范围；未配置前必须显式失败。
public struct AppStoreInputProvider: TaskInputProviding {
    public init() {}

    public func fetch(_ task: TaskAssignment,
                      into workspace: IPAWorkspace,
                      onEvent: @escaping @Sendable (DecryptEvent) -> Void,
                      isCancelled: @escaping @Sendable () -> Bool) async throws -> URL {
        guard task.input.type == .appStore else {
            throw WorkerError(.protocolViolation, message: "unexpected input type")
        }
        throw WorkerError(.authRequired, message: "app store session not configured")
    }
}
