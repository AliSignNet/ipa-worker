import Foundation
import Darwin

/// 只允许主站明确配置的 HTTPS 主机，并拒绝解析到内网/回环/链路本地地址的目标。
public final class SafeDownloader: NSObject, @unchecked Sendable, URLSessionTaskDelegate {
    private let allowedHosts: Set<String>
    private let session: URLSession
    private let allowSubdomains: Bool

    public init(allowedHosts: Set<String>, allowSubdomains: Bool = false) {
        self.allowedHosts = Set(allowedHosts.map { $0.lowercased() })
        self.allowSubdomains = allowSubdomains
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 1800
        config.httpMaximumConnectionsPerHost = 1
        self.session = URLSession(configuration: config)
        super.init()
    }

    public func download(_ url: URL, to destination: URL, maxBytes: Int64) async throws {
        try validate(url)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")

        let delegate = RedirectGuard(allowedHosts: allowedHosts, allowSubdomains: allowSubdomains)
        let guardedSession = URLSession(configuration: session.configuration,
                                        delegate: delegate, delegateQueue: nil)
        defer { guardedSession.invalidateAndCancel() }

        let result: (URL, URLResponse)
        do {
            result = try await guardedSession.download(for: request)
        } catch {
            throw WorkerError(.downloadFailed, message: "download failed", detail: error.localizedDescription)
        }
        let (tempURL, response) = result
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw WorkerError(.downloadFailed, message: "download rejected")
        }
        if let finalURL = http.url {
            try validate(finalURL)
        }
        let size = (try? FileHasher.size(of: tempURL)) ?? 0
        guard size > 0, size <= maxBytes else {
            throw WorkerError(.downloadFailed, message: "download size invalid")
        }
        try? FileManager.default.removeItem(at: destination)
        do {
            try FileManager.default.moveItem(at: tempURL, to: destination)
        } catch {
            throw WorkerError(.downloadFailed, message: "cannot store download")
        }
    }

    public func validate(_ url: URL) throws {
        guard url.scheme?.lowercased() == "https" else {
            throw WorkerError(.downloadFailed, message: "only HTTPS downloads allowed")
        }
        guard url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), !host.isEmpty else {
            throw WorkerError(.downloadFailed, message: "invalid download host")
        }
        guard hostAllowed(host) else {
            throw WorkerError(.downloadFailed, message: "download host not allowed")
        }
        guard !Self.resolvesToPrivateAddress(host) else {
            throw WorkerError(.downloadFailed, message: "download host resolves to private address")
        }
    }

    private func hostAllowed(_ host: String) -> Bool {
        if allowedHosts.contains(host) { return true }
        guard allowSubdomains else { return false }
        return allowedHosts.contains { host.hasSuffix("." + $0) }
    }

    /// getaddrinfo 解析所有地址，只要有一个非公网地址就拒绝，避免 DNS 轮询绕过。
    static func resolvesToPrivateAddress(_ host: String) -> Bool {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "443", &hints, &info) == 0, let head = info else {
            return true
        }
        defer { freeaddrinfo(head) }
        var cursor: UnsafeMutablePointer<addrinfo>? = head
        var sawAddress = false
        while let current = cursor {
            if let addr = current.pointee.ai_addr {
                sawAddress = true
                if isPrivate(addr) { return true }
            }
            cursor = current.pointee.ai_next
        }
        return !sawAddress
    }

    private static func isPrivate(_ addr: UnsafeMutablePointer<sockaddr>) -> Bool {
        switch addr.pointee.sa_family {
        case sa_family_t(AF_INET):
            let raw = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in.self)
            let host = UInt32(bigEndian: raw.pointee.sin_addr.s_addr)
            let first = UInt8((host >> 24) & 0xFF)
            let second = UInt8((host >> 16) & 0xFF)
            if first == 10 || first == 127 || first == 0 { return true }
            if first == 169 && second == 254 { return true }
            if first == 172 && (16...31).contains(second) { return true }
            if first == 192 && second == 168 { return true }
            if first == 100 && (64...127).contains(second) { return true }
            if first >= 224 { return true }
            return false
        case sa_family_t(AF_INET6):
            let raw = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in6.self)
            var bytes = raw.pointee.sin6_addr
            let isLoopback = withUnsafeBytes(of: &bytes) { buf -> Bool in
                let p = buf.bindMemory(to: UInt8.self)
                return p.dropLast().allSatisfy { $0 == 0 } && p.last == 1
            }
            if isLoopback { return true }
            let firstByte = withUnsafeBytes(of: &bytes) { $0[0] }
            if (firstByte & 0xFE) == 0xFC { return true } // fc00::/7
            if firstByte == 0xFE { return true }          // fe80::/10 及其他链路本地
            return false
        default:
            return true
        }
    }
}

private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
    private let allowedHosts: Set<String>
    private let allowSubdomains: Bool

    init(allowedHosts: Set<String>, allowSubdomains: Bool) {
        self.allowedHosts = allowedHosts
        self.allowSubdomains = allowSubdomains
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url,
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              allowedHosts.contains(host) || (allowSubdomains && allowedHosts.contains(where: { host.hasSuffix("." + $0) })),
              !SafeDownloader.resolvesToPrivateAddress(host) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
