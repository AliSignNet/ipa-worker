import Foundation

/// 内部 Worker API 客户端。只允许主站配置的 HTTPS 地址，不接受用户输入。
public final class WorkerAPIClient: WorkerAPI, @unchecked Sendable {
    public enum Endpoint {
        public static let register = "/internal/worker/register"
        public static let poll = "/internal/worker/poll"
        public static func heartbeat(_ taskId: String) -> String { "/internal/worker/tasks/\(taskId)/heartbeat" }
        public static func progress(_ taskId: String) -> String { "/internal/worker/tasks/\(taskId)/progress" }
        public static func preflight(_ taskId: String) -> String { "/internal/worker/tasks/\(taskId)/preflight" }
        public static func uploadPlan(_ taskId: String) -> String { "/internal/worker/tasks/\(taskId)/upload-plan" }
        public static func complete(_ taskId: String) -> String { "/internal/worker/tasks/\(taskId)/complete" }
        public static func fail(_ taskId: String) -> String { "/internal/worker/tasks/\(taskId)/fail" }
    }

    private let baseURL: URL
    private let authenticator: WorkerAuthenticator
    private let session: URLSession
    private let workerIdProvider: @Sendable () -> String?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    /// - Parameter allowsInsecureHTTP: 仅供本机/内网联调，生产必须为 false。
    public init(baseURL: URL,
                identity: DeviceIdentity,
                session: URLSession = .shared,
                allowsInsecureHTTP: Bool = false,
                workerIdProvider: @escaping @Sendable () -> String?) throws {
        guard let scheme = baseURL.scheme?.lowercased() else {
            throw WorkerError(.protocolViolation, message: "invalid API base URL")
        }
        guard scheme == "https" || (scheme == "http" && allowsInsecureHTTP) else {
            throw WorkerError(.protocolViolation, message: "API base URL must be HTTPS")
        }
        guard baseURL.user == nil, baseURL.password == nil else {
            throw WorkerError(.protocolViolation, message: "API base URL must not embed credentials")
        }
        self.baseURL = baseURL
        self.authenticator = WorkerAuthenticator(identity: identity)
        self.session = session
        self.workerIdProvider = workerIdProvider
    }

    // MARK: - WorkerAPI

    public func register(info: RegistrationInfo) async throws -> Registration {
        let body = try encoder.encode(info)
        let key = IdempotencyKeys.key(workerId: "enrollment",
                                      taskId: IdempotencyKeys.sha256Hex(Data(info.enrollmentToken.utf8)),
                                      attempt: 0, action: .register)
        let request = try makeRequest(path: Endpoint.register, body: body,
                                      idempotencyKey: key, workerId: nil,
                                      enrollmentToken: info.enrollmentToken)
        return try await send(request, as: Registration.self, timeout: 30)
    }

    public func poll() async throws -> TaskAssignment? {
        guard let workerId = workerIdProvider() else {
            throw WorkerError(.protocolViolation, message: "worker not registered")
        }
        let body = Data("{}".utf8)
        let key = IdempotencyKeys.key(workerId: workerId, taskId: "poll", attempt: 0,
                                      action: .poll, discriminator: UUID().uuidString)
        let request = try makeRequest(path: Endpoint.poll, body: body,
                                      idempotencyKey: key, workerId: workerId)
        let data = try await rawSend(request, timeout: 45)
        if data.isEmpty { return nil }
        return try decoder.decode(TaskAssignment.self, from: data)
    }

    public func preflight(_ lease: Lease) async throws {
        let body = try encoder.encode(LeaseBody(lease: lease,
                                                idempotencyKey: idempotency(for: lease, action: .preflight)))
        try await sendNoContent(path: Endpoint.preflight(lease.taskId), body: body,
                                lease: lease, action: .preflight)
    }

    public func heartbeat(_ lease: Lease) async throws -> HeartbeatResponse {
        let key = idempotency(for: lease, action: .heartbeat)
        let body = try encoder.encode(LeaseBody(lease: lease, idempotencyKey: key))
        let request = try makeRequest(path: Endpoint.heartbeat(lease.taskId), body: body,
                                      idempotencyKey: key, workerId: lease.workerId)
        let data = try await rawSend(request, timeout: 20)
        if data.isEmpty {
            return HeartbeatResponse(leaseExpiresAt: lease.expiresAt, canceled: false)
        }
        return try decoder.decode(HeartbeatResponse.self, from: data)
    }

    public func progress(_ lease: Lease, phase: WorkPhase, percent: Int,
                         message: String, sequence: Int) async throws {
        let key = IdempotencyKeys.progressKey(workerId: lease.workerId, taskId: lease.taskId,
                                              attempt: lease.attempt, sequence: sequence)
        let payload = ProgressRequest(lease: lease, idempotencyKey: key,
                                      phase: phase, progress: percent, message: message)
        let body = try encoder.encode(payload)
        try await sendNoContent(path: Endpoint.progress(lease.taskId), body: body,
                                lease: lease, action: .progress, explicitKey: key)
    }

    public func uploadPlan(_ lease: Lease, request: UploadPlanRequest) async throws -> UploadPlan {
        let body = try encoder.encode(request)
        let httpRequest = try makeRequest(path: Endpoint.uploadPlan(lease.taskId), body: body,
                                          idempotencyKey: request.idempotencyKey,
                                          workerId: lease.workerId)
        return try await send(httpRequest, as: UploadPlan.self, timeout: 30)
    }

    public func complete(_ lease: Lease, request: CompleteRequest) async throws {
        let body = try encoder.encode(request)
        try await sendNoContent(path: Endpoint.complete(lease.taskId), body: body,
                                lease: lease, action: .complete)
    }

    public func fail(_ lease: Lease, request: FailRequest) async throws {
        let body = try encoder.encode(request)
        try await sendNoContent(path: Endpoint.fail(lease.taskId), body: body,
                                lease: lease, action: .fail)
    }

    // MARK: - Transport

    private struct LeaseBody: Encodable {
        let workerId: String
        let taskId: String
        let attempt: Int
        let leaseToken: String
        let idempotencyKey: String

        init(lease: Lease, idempotencyKey: String) {
            self.workerId = lease.workerId
            self.taskId = lease.taskId
            self.attempt = lease.attempt
            self.leaseToken = lease.token
            self.idempotencyKey = idempotencyKey
        }

        enum CodingKeys: String, CodingKey {
            case workerId = "worker_id"
            case taskId = "task_id"
            case attempt
            case leaseToken = "lease_token"
            case idempotencyKey = "idempotency_key"
        }
    }

    private func idempotency(for lease: Lease, action: IdempotencyAction) -> String {
        IdempotencyKeys.key(workerId: lease.workerId, taskId: lease.taskId,
                            attempt: lease.attempt, action: action)
    }

    /// 只允许内部 Worker API 的固定形态，避免 task_id 等字段影响实际请求路径。
    private func endpointURL(_ path: String) throws -> URL {
        guard path.hasPrefix("/internal/worker/"),
              !path.contains(".."), !path.contains("\\"),
              !path.contains("//"), !path.contains("?"), !path.contains("#"),
              let baseComponents = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw WorkerError(.protocolViolation, message: "invalid endpoint")
        }
        var comps = baseComponents
        var basePath = comps.path
        if basePath.hasSuffix("/") { basePath.removeLast() }
        comps.path = basePath + path
        guard let url = comps.url else {
            throw WorkerError(.protocolViolation, message: "invalid endpoint")
        }
        return url
    }

    private func makeRequest(path: String, body: Data, idempotencyKey: String,
                             workerId: String?, enrollmentToken: String? = nil) throws -> URLRequest {
        let url = try endpointURL(path)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try authenticator.sign(request, body: body, idempotencyKey: idempotencyKey,
                                      workerId: workerId, enrollmentToken: enrollmentToken)
    }

    private func sendNoContent(path: String, body: Data, lease: Lease,
                               action: IdempotencyAction, explicitKey: String? = nil) async throws {
        let key = explicitKey ?? idempotency(for: lease, action: action)
        let request = try makeRequest(path: path, body: body, idempotencyKey: key, workerId: lease.workerId)
        _ = try await rawSend(request, timeout: 30)
    }

    private func send<T: Decodable>(_ request: URLRequest, as type: T.Type, timeout: TimeInterval) async throws -> T {
        let data = try await rawSend(request, timeout: timeout)
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw WorkerError(.protocolViolation, message: "invalid server response",
                              detail: error.localizedDescription)
        }
    }

    private struct ErrorEnvelope: Decodable {
        struct Body: Decodable {
            let code: String?
            let message: String?
        }
        let error: Body?
    }

    @discardableResult
    private func rawSend(_ request: URLRequest, timeout: TimeInterval) async throws -> Data {
        var request = request
        request.timeoutInterval = timeout
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw WorkerError(.networkFailed, message: "worker API unreachable",
                              detail: error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw WorkerError(.protocolViolation, message: "invalid server response")
        }
        if (200..<300).contains(http.statusCode) {
            return data
        }
        let envelope = try? decoder.decode(ErrorEnvelope.self, from: data)
        let code = envelope?.error?.code.flatMap(WorkerErrorCode.init(rawValue:)) ?? .protocolViolation
        let message = envelope?.error?.message ?? "HTTP \(http.statusCode)"
        if http.statusCode == 409 && code == .protocolViolation {
            throw WorkerError(.leaseExpired, message: "lease rejected")
        }
        throw WorkerError(code, message: message)
    }
}
