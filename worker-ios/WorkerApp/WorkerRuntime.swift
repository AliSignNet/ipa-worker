import Foundation
import SwiftUI
import WorkerCore

/// 运维侧配置。真实值不进入仓库：放在 Documents/worker-config.json。
struct AppConfiguration: Decodable {
    let apiBaseURL: String
    let enrollmentToken: String?
    let allowsInsecureHTTP: Bool?
    let ipaInputHosts: [String]?
}

@MainActor
final class WorkerRuntime: ObservableObject {
    @Published var statusText = "未启动"
    @Published var detailText = ""
    @Published var isRunning = false

    private var agent: WorkerAgent?

    func refreshSelfCheck() {
        let check = WorkerSelfCheck.run()
        let caps = check.capabilities
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value ? "1" : "0")" }
            .joined(separator: "  ")
        let disk = ByteCountFormatter.string(fromByteCount: check.freeDiskBytes, countStyle: .file)
        detailText = "\(caps)\nfree=\(disk)"
        if let failure = check.failure {
            statusText = "自检未通过：\(failure.code.rawValue)"
            if let hint = failure.detail { detailText = "\(detailText)\n\(hint)" }
        } else if !isRunning {
            statusText = "自检通过，未启动"
        }
    }

    func start() {
        guard !isRunning else { return }
        do {
            let config = try loadConfiguration()
            let inputProvider = makeInputProvider(config)
            let agent = try WorkerAgent(configuration: config,
                                        inputProvider: inputProvider,
                                        onStatus: { [weak self] status in
                Task { @MainActor in self?.apply(status) }
            })
            self.agent = agent
            isRunning = true
            statusText = "启动中"
            Task { [weak self] in
                do {
                    try await agent.start()
                } catch let error as WorkerError {
                    await MainActor.run {
                        self?.statusText = "启动失败：\(error.code.rawValue)"
                        self?.detailText = error.detail ?? error.message
                        self?.isRunning = false
                    }
                } catch {
                    await MainActor.run {
                        self?.statusText = "启动失败"
                        self?.detailText = error.localizedDescription
                        self?.isRunning = false
                    }
                }
            }
        } catch let error as WorkerError {
            statusText = "启动失败：\(error.code.rawValue)"
            detailText = error.detail ?? error.message
        } catch {
            statusText = "启动失败"
            detailText = error.localizedDescription
        }
    }

    func stop() {
        Task {
            await agent?.stop()
            await MainActor.run {
                self.agent = nil
                self.isRunning = false
                self.statusText = "已停止"
            }
        }
    }

    private func apply(_ status: WorkerStatus) {
        switch status {
        case .starting:
            statusText = "启动中"
        case .selfCheckFailed(let error):
            statusText = "自检未通过：\(error.code.rawValue)"
        case .idle:
            statusText = "等待任务"
        case .running(let taskId):
            statusText = "处理中：\(taskId)"
        case .failure(let error):
            statusText = "错误：\(error.code.rawValue)"
            detailText = error.safeMessage
        case .stopped:
            statusText = "已停止"
            isRunning = false
        }
    }

    private func loadConfiguration() throws -> WorkerConfiguration {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = documents.appendingPathComponent("worker-config.json")
        guard let data = try? Data(contentsOf: url) else {
            throw WorkerError(.authRequired, message: "worker-config.json missing")
        }
        let raw = try JSONDecoder().decode(AppConfiguration.self, from: data)
        guard let base = URL(string: raw.apiBaseURL) else {
            throw WorkerError(.protocolViolation, message: "invalid api base url")
        }
        return WorkerConfiguration(apiBaseURL: base,
                                   enrollmentToken: raw.enrollmentToken,
                                   allowsInsecureHTTP: raw.allowsInsecureHTTP ?? false,
                                   ipaInputHosts: Set(raw.ipaInputHosts ?? []))
    }

    private func makeInputProvider(_ config: WorkerConfiguration) -> TaskInputProviding {
        if config.ipaInputHosts.isEmpty {
            return AppStoreInputProvider()
        }
        return DirectIPAInputProvider(
            downloader: SafeDownloader(allowedHosts: config.ipaInputHosts)
        )
    }
}
