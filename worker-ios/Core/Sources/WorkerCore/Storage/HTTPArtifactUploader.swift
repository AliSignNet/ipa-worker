import Foundation

public protocol ArtifactUploading: Sendable {
    func upload(file: URL, plan: UploadPlan,
                onProgress: @escaping @Sendable (Double) -> Void) async throws
}

/// 按 upload-plan 执行上传：local 走主站内部地址的 multipart，OSS/COS 走限时签名 URL 的 PUT。
/// Worker 只使用主站下发的地址与对象键，不能改写任何存储位置。
public struct HTTPArtifactUploader: ArtifactUploading {
    private let allowsInsecureHTTP: Bool

    public init(allowsInsecureHTTP: Bool = false) {
        self.allowsInsecureHTTP = allowsInsecureHTTP
    }

    public func upload(file: URL, plan: UploadPlan,
                       onProgress: @escaping @Sendable (Double) -> Void) async throws {
        guard plan.expiresAt > Date() else {
            throw WorkerError(.uploadFailed, message: "upload plan expired")
        }
        let scheme = plan.uploadURL.scheme?.lowercased()
        guard scheme == "https" || (scheme == "http" && allowsInsecureHTTP) else {
            throw WorkerError(.uploadFailed, message: "upload URL must be HTTPS")
        }
        let size = (try? FileHasher.size(of: file)) ?? 0
        guard size > 0, size <= plan.maxFileSize else {
            throw WorkerError(.uploadFailed, message: "artifact size invalid")
        }

        var request = URLRequest(url: plan.uploadURL)
        request.timeoutInterval = 3600
        for (key, value) in plan.requiredHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let bodyURL: URL
        let isLocal = plan.storageDriver.lowercased() == "local"
        if isLocal {
            let built = try makeMultipart(plan: plan, file: file)
            bodyURL = built.url
            request.httpMethod = "POST"
            request.setValue("multipart/form-data; boundary=\(built.boundary)",
                             forHTTPHeaderField: "Content-Type")
        } else {
            request.httpMethod = plan.uploadMethod.isEmpty ? "PUT" : plan.uploadMethod
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            bodyURL = file
        }
        defer { if isLocal { try? FileManager.default.removeItem(at: bodyURL) } }

        onProgress(0)
        let response: URLResponse
        do {
            (_, response) = try await URLSession.shared.upload(for: request, fromFile: bodyURL)
        } catch {
            throw WorkerError(.uploadFailed, message: "upload failed", detail: error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw WorkerError(.uploadFailed, message: "upload rejected", detail: "HTTP \(status)")
        }
        onProgress(1)
    }

    /// 把 multipart 头、文件内容与尾部写入临时文件，避免把整个 IPA 读入内存。
    private func makeMultipart(plan: UploadPlan, file: URL) throws -> (url: URL, boundary: String) {
        let boundary = "worker-\(UUID().uuidString)"
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-\(UUID().uuidString).multipart")
        _ = FileManager.default.createFile(atPath: temp.path, contents: nil)
        let out = try FileHandle(forWritingTo: temp)
        defer { try? out.close() }

        func field(_ name: String, _ value: String) {
            let part = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
            try? out.write(contentsOf: Data(part.utf8))
        }

        field("upload_session_id", plan.uploadSessionId)
        field("artifact_id", plan.artifactId)
        let header = "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"artifact.ipa\"\r\nContent-Type: application/octet-stream\r\n\r\n"
        try out.write(contentsOf: Data(header.utf8))

        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        while true {
            let chunk = try input.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            try out.write(contentsOf: chunk)
        }
        try out.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
        return (temp, boundary)
    }
}
