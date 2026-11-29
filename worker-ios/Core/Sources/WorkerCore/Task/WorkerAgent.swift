import Foundation

public struct WorkerConfiguration: Sendable {
    public let apiBaseURL: URL
    public let enrollmentToken: String?
    public let allowsInsecureHTTP: Bool
    public let ipaInputHosts: Set<String>
    public let pollInterval: TimeInterval
    public let maxPollBackoff: TimeInterval
    public let heartbeatInterval: TimeInterval

    public init(apiBaseURL: URL,
                enrollmentToken: String? = nil,
                allowsInsecureHTTP: Bool = false,
                ipaInputHosts: Set<String> = [],
                pollInterval: TimeInterval = 5,
                maxPollBackoff: TimeInterval = 60,
                heartbeatInterval: TimeInterval = 20) {
        self.apiBaseURL = apiBaseURL
        self.enrollmentToken = enrollmentToken
        self.allowsInsecureHTTP = allowsInsecureHTTP
        self.ipaInputHosts = ipaInputHosts
        self.pollInterval = pollInterval
        self.maxPollBackoff = maxPollBackoff
        self.heartbeatInterval = heartbeatInterval
    }
}

public struct SelfCheckResult: Sendable {
    public let capabilities: [String: Bool]
    public let freeDiskBytes: Int64
    public let failure: WorkerError?

    public var canAcceptTasks: Bool { failure == nil }
}

public enum WorkerSelfCheck {
    /// 每次启动和领取任务前执行；不通过时只能上报离线原因，不能领任务。
    public static func run(minimumFreeDisk: Int64 = 2 << 30) -> SelfCheckResult {
        let fm = FileManager.default
        let appGroup = fm.containerURL(forSecurityApplicationGroupIdentifier: WorkerConstants.appGroupIdentifier) != nil
        #if arch(arm64)
        let arm64 = true
        #else
        let arm64 = false
        #endif
        let execMemory = FairPlayCore.canExecuteEncryptedMemory
        let osOK = ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0))

        var free: Int64 = 0
        if let container = fm.containerURL(forSecurityApplicationGroupIdentifier: WorkerConstants.appGroupIdentifier) {
            free = (try? container.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage ?? 0
        }

        let capabilities = [
            "app_group": appGroup,
            "executable_memory": execMemory,
            "arm64": arm64,
            "os_version_supported": osOK
        ]

        let failure: WorkerError?
        if !appGroup {
            failure = WorkerError(.appGroupUnavailable, message: "app group unavailable")
        } else if !arm64 || !execMemory {
            failure = WorkerError(.deviceCapabilityMissing, message: "device capability missing")
        } else if !osOK {
            failure = WorkerError(.osVersionUnsupported, message: "OS version unsupported")
        } else if free < minimumFreeDisk {
            failure = WorkerError(.diskSpaceInsufficient, message: "insufficient disk space")
        } else {
            failure = nil
        }
        return SelfCheckResult(capabilities: capabilities, freeDiskBytes: free, failure: failure)
    }
}

public enum WorkerStatus: Sendable {
    case starting
    case selfCheckFailed(WorkerError)
    case idle
    case running(taskId: String)
    case failure(WorkerError)
    case stopped
}

/// 保存主站签发的 worker_id。密钥材料在 Keychain，绝不写进 JSON。
public final class WorkerIdentityStore: @unchecked Sendable {
    private let keychain = KeychainStore(service: "com.example.ipaworker.identity")
    private let account = "worker-id"

    public init() {}

    public var workerId: String? {
        guard let data = try? keychain.data(for: account),
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else { return nil }
        return value
    }

    public func save(workerId: String) throws {
        try keychain.set(Data(workerId.utf8), for: account)
    }
}

public actor WorkerAgent {
    private let configuration: WorkerConfiguration
    private let identity: DeviceIdentity
    private let inputProvider: TaskInputProviding
    private let onStatus: @Sendable (WorkerStatus) -> Void
    private let identityStore = WorkerIdentityStore()

    private var loop: Task<Void, Never>?
    private var api: WorkerAPI?
    private var executor: TaskExecutor?

    public init(configuration: WorkerConfiguration,
                identity: DeviceIdentity? = nil,
                inputProvider: TaskInputProviding,
                onStatus: @escaping @Sendable (WorkerStatus) -> Void = { _ in }) throws {
        self.configuration = configuration
        self.identity = try identity ?? DeviceIdentity()
        self.inputProvider = inputProvider
        self.onStatus = onStatus
    }

    public func start() throws {
        guard loop == nil else { return }
        let api = try WorkerAPIClient(
            baseURL: configuration.apiBaseURL,
            identity: identity,
            allowsInsecureHTTP: configuration.allowsInsecureHTTP,
            workerIdProvider: { [identityStore] in identityStore.workerId }
        )
        self.api = api
        self.executor = TaskExecutor(api: api,
                                     inputProvider: inputProvider,
                                     workspaceBase: try IPAWorkspace.defaultBase(),
                                     heartbeatInterval: configuration.heartbeatInterval)
        onStatus(.starting)
        loop = Task { [weak self] in
            await self?.runLoop(api: api)
        }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
        onStatus(.stopped)
    }

    // MARK: - Loop

    private func runLoop(api: WorkerAPI) async {
        var backoff = configuration.pollInterval
        let base = (try? IPAWorkspace.defaultBase()) ?? FileManager.default.temporaryDirectory
        IPAWorkspace.purgeStale(base: base)

        while !Task.isCancelled {
            let check = WorkerSelfCheck.run()
            guard check.canAcceptTasks else {
                onStatus(.selfCheckFailed(check.failure ?? WorkerError(.deviceCapabilityMissing,
                                                                       message: "self check failed")))
                try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
                continue
            }

            do {
                if identityStore.workerId == nil {
                    try await register(api: api, check: check)
                }
                if let task = try await api.poll() {
                    onStatus(.running(taskId: task.taskId))
                    await executor?.run(task)
                    onStatus(.idle)
                } else {
                    try? await Task.sleep(nanoseconds: UInt64(configuration.pollInterval * 1_000_000_000))
                }
                backoff = configuration.pollInterval
            } catch let error as WorkerError {
                onStatus(.failure(error))
                if error.code == .networkFailed {
                    backoff = min(backoff * 2, configuration.maxPollBackoff)
                }
                try? await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
            } catch {
                onStatus(.failure(WorkerError(.protocolViolation, message: "worker loop failed")))
                try? await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
            }
        }
    }

    private func register(api: WorkerAPI, check: SelfCheckResult) async throws {
        guard let token = configuration.enrollmentToken, !token.isEmpty else {
            throw WorkerError(.authRequired, message: "enrollment token missing")
        }
        let info = RegistrationInfo(enrollmentToken: token,
                                    publicKey: try identity.publicKeyBase64,
                                    deviceModel: DeviceInfo.model,
                                    osVersion: DeviceInfo.osVersion,
                                    workerVersion: WorkerConstants.workerVersion,
                                    capabilities: check.capabilities,
                                    freeDiskBytes: check.freeDiskBytes)
        let registration = try await api.register(info: info)
        try identityStore.save(workerId: registration.workerId)
    }
}

enum DeviceInfo {
    static var model: String {
        var system = utsname()
        uname(&system)
        let machine = withUnsafeBytes(of: &system.machine) { buffer in
            String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        }
        return machine.isEmpty ? "iPhone" : machine
    }

    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }
}
