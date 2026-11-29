import Foundation

/// 线程安全的取消标记，供心跳协程与解密回调共享。
public final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var canceled = false

    public init() {}

    public var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return canceled
    }

    public func cancel() {
        lock.lock(); canceled = true; lock.unlock()
    }
}

public actor TaskExecutor {
    private let api: WorkerAPI
    private let inputProvider: TaskInputProviding
    private let decrypter: IPADecrypting
    private let uploader: ArtifactUploading
    private let workspaceBase: URL
    private let heartbeatInterval: TimeInterval
    private var progressSequence = 0

    public init(api: WorkerAPI,
                inputProvider: TaskInputProviding,
                decrypter: IPADecrypting = FairPlayDecrypter(),
                uploader: ArtifactUploading = HTTPArtifactUploader(),
                workspaceBase: URL,
                heartbeatInterval: TimeInterval = 20) {
        self.api = api
        self.inputProvider = inputProvider
        self.decrypter = decrypter
        self.uploader = uploader
        self.workspaceBase = workspaceBase
        self.heartbeatInterval = heartbeatInterval
    }

    public func run(_ task: TaskAssignment) async {
        let lease = task.lease
        let flag = CancellationFlag()
        var state = TaskStateMachine()
        progressSequence = 0

        guard let workspace = try? IPAWorkspace(base: workspaceBase, taskId: task.taskId) else {
            try? await api.fail(lease, request: FailRequest(
                lease: lease,
                idempotencyKey: IdempotencyKeys.key(workerId: lease.workerId, taskId: lease.taskId,
                                                    attempt: lease.attempt, action: .fail),
                error: WorkerError(.protocolViolation, message: "workspace unavailable")))
            return
        }
        defer { workspace.cleanup() }

        let monitor = startHeartbeat(lease: lease, flag: flag)
        defer { monitor.cancel() }

        do {
            try state.start()
            try await api.preflight(lease)

            await report(.downloading, 2, "downloading", lease: lease, flag: flag)
            let input = try await inputProvider.fetch(task, into: workspace, onEvent: { [weak self] event in
                Task { await self?.publish(event, lease: lease) }
            }, isCancelled: { flag.isCancelled })

            await report(.processing, 15, "processing", lease: lease, flag: flag)
            let decrypter = self.decrypter
            let outcome = try await Task.detached(priority: .userInitiated) {
                try decrypter.process(input: input, app: task.app, workspace: workspace,
                                      onEvent: { event in
                                          Task { await self.publish(event, lease: lease) }
                                      },
                                      isCancelled: { flag.isCancelled })
            }.value
            try ensureNotCancelled(flag, lease: lease)

            await report(.validating, 92, "validating", lease: lease, flag: flag)
            let validator = IPAResultValidator(expectedBundleId: task.app.bundleId,
                                               expectedVersion: task.app.version)
            let validation = try validator.validate(ipa: outcome.outputURL, workspace: workspace)
            try ensureNotCancelled(flag, lease: lease)

            let planKey = IdempotencyKeys.key(workerId: lease.workerId, taskId: lease.taskId,
                                              attempt: lease.attempt, action: .uploadPlan)
            let planRequest = UploadPlanRequest(lease: lease,
                                                idempotencyKey: planKey,
                                                originalName: outcome.outputURL.lastPathComponent,
                                                size: validation.size,
                                                sha256: validation.sha256)
            let plan = try await api.uploadPlan(lease, request: planRequest)

            await report(.uploading, 95, "uploading", lease: lease, flag: flag)
            try await uploader.upload(file: outcome.outputURL, plan: plan, onProgress: { _ in })

            await report(.reporting, 99, "reporting", lease: lease, flag: flag)
            let completeKey = IdempotencyKeys.key(workerId: lease.workerId, taskId: lease.taskId,
                                                  attempt: lease.attempt, action: .complete)
            let complete = CompleteRequest(lease: lease,
                                           idempotencyKey: completeKey,
                                           uploadSessionId: plan.uploadSessionId,
                                           artifactId: plan.artifactId,
                                           size: validation.size,
                                           sha256: validation.sha256,
                                           validation: validation.report)
            try await api.complete(lease, request: complete)
            state.finish()
        } catch {
            state.fail()
            let workerError = error as? WorkerError
                ?? WorkerError(.protocolViolation, message: "unexpected failure",
                               detail: error.localizedDescription)
            let key = IdempotencyKeys.key(workerId: lease.workerId, taskId: lease.taskId,
                                          attempt: lease.attempt, action: .fail)
            try? await api.fail(lease, request: FailRequest(lease: lease,
                                                            idempotencyKey: key,
                                                            error: workerError))
        }
    }

    // MARK: - Progress

    private func report(_ phase: WorkPhase, _ percent: Int, _ message: String,
                        lease: Lease, flag: CancellationFlag) async {
        guard !flag.isCancelled else { return }
        progressSequence += 1
        try? await api.progress(lease, phase: phase, percent: percent,
                                message: message, sequence: progressSequence)
    }

    private func publish(_ event: DecryptEvent, lease: Lease) async {
        progressSequence += 1
        try? await api.progress(lease, phase: event.phase, percent: event.percent,
                                message: event.message, sequence: progressSequence)
    }

    private func ensureNotCancelled(_ flag: CancellationFlag, lease: Lease) throws {
        if flag.isCancelled {
            throw WorkerError(.taskCanceled, message: "task canceled")
        }
        if lease.isExpired() {
            throw WorkerError(.leaseExpired, message: "lease expired")
        }
    }

    private func startHeartbeat(lease: Lease, flag: CancellationFlag) -> Task<Void, Never> {
        let api = self.api
        let interval = self.heartbeatInterval
        return Task {
            while !Task.isCancelled && !flag.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled else { return }
                if let response = try? await api.heartbeat(lease), response.canceled {
                    flag.cancel()
                    return
                }
            }
        }
    }
}
