import Foundation

/// Authenticated loopback control plane. Never routes controller traffic
/// through the system proxy or logs response bodies containing configuration.
public actor HarborMihomoController {
    private let base: URL
    private let secret: String
    private let session: URLSession

    public init(port: Int, secret: String) throws {
        guard (1024...65535).contains(port), secret.utf8.count >= 32,
              let base = URL(string: "http://127.0.0.1:\(port)") else {
            throw HarborProxyError.invalid("本地控制接口配置无效")
        }
        self.base = base
        self.secret = secret
        let configuration = HarborProxyHTTP.configuration()
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = 16
        configuration.timeoutIntervalForResource = 40
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    public func close() { session.invalidateAndCancel() }

    public func selected() async throws -> String {
        try await selected(in: HarborMihomoCatalog.selector)
    }

    package func selected(in group: String) async throws -> String {
        let data = try await request(["proxies", group])
        return try JSONDecoder().decode(Selection.self, from: data).now
    }

    /// API listener readiness is earlier than file Provider initialization.
    /// Only startup and Provider updates need the complete member list.
    public func selectorMembers() async throws -> Set<String> {
        try await members(of: HarborMihomoCatalog.selector)
    }

    package func members(of group: String) async throws -> Set<String> {
        let data = try await request(["proxies", group])
        return Set(try JSONDecoder().decode(Members.self, from: data).all)
    }

    public func select(_ name: String) async throws {
        let data = try JSONEncoder().encode(Choice(name: name))
        _ = try await request(["proxies", HarborMihomoCatalog.selector],
                              method: "PUT", body: data)
    }

    package func resetAutomaticSelection() async throws {
        _ = try await request(["proxies", HarborMihomoCatalog.automaticGroup], method: "DELETE")
    }

    package func reloadConfiguration(file: URL) async throws {
        guard file.isFileURL, file.lastPathComponent == "config.json" else {
            throw HarborProxyError.invalid("热更新配置路径无效")
        }
        let body = try JSONEncoder().encode(["path": file.path])
        _ = try await request(["configs"], method: "PUT", body: body,
            query: [URLQueryItem(name: "force", value: "true")], timeout: 10)
    }

    public func updateProvider() async throws {
        try await updateProvider(named: HarborMihomoCatalog.provider)
    }

    package func updateProvider(named name: String) async throws {
        _ = try await request(["providers", "proxies", name],
                              method: "PUT")
    }

    public func delay(name: String, provider: Bool = true,
                      url: URL, timeoutMilliseconds: Int = 5000,
                      expectedStatus: Int? = 204,
                      providerName: String = HarborMihomoCatalog.provider) async throws -> Int {
        guard (1...32767).contains(timeoutMilliseconds),
              expectedStatus.map({ (100...599).contains($0) }) != false,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil else {
            throw HarborProxyError.invalid("测速参数无效")
        }
        let proxyPath = provider ? ["providers", "proxies", providerName, name] : ["proxies", name]
        let data = try await request(proxyPath + [provider ? "healthcheck" : "delay"], query: [
            URLQueryItem(name: "url", value: url.absoluteString),
            URLQueryItem(name: "timeout", value: String(timeoutMilliseconds)),
            URLQueryItem(name: "expected", value: expectedStatus.map(String.init) ?? "200-299")
        ], timeout: Double(timeoutMilliseconds) / 1000 + 2)
        let value = try JSONDecoder().decode(Delay.self, from: data).delay
        guard value > 0 else { throw HarborProxyError.invalid("代理测速未成功") }
        // Mihomo can return a positive elapsed time even for a response with
        // the wrong HTTP status. The per-URL history marks it as a failure.
        let observation = try JSONDecoder().decode(ProxyHistory.self, from: await request(proxyPath))
        guard let result = observation.extra[url.absoluteString], result.alive,
              result.history.last?.delay == value else { throw DelayError.unexpectedStatus }
        return value
    }

    public enum DelayError: Error { case unexpectedStatus }

    public func hasConnections(using name: String, startedBefore cutoff: Date? = nil) async throws -> Bool {
        let connections = try await connectionSnapshot()
        return connections.contains { connection in
            connection.chains.contains(name) && (cutoff.map(connection.started(before:)) ?? true)
        }
    }

    /// Only close connections that traversed the selector; never use DELETE
    /// /connections (which would also interrupt unrelated direct flows).
    package func closeSelectedConnections(excluding currentName: String, startedBefore cutoff: Date) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        for connection in try await connectionSnapshot() {
            guard connection.chains.contains(HarborMihomoCatalog.selector),
                  !connection.chains.contains(currentName), connection.started(before: cutoff) else { continue }
            guard .now < deadline else { throw HarborProxyError.invalid("旧代理连接清理超时") }
            do { _ = try await request(["connections", connection.id], method: "DELETE", timeout: 1) }
            catch let error as ControllerError where error.status == 404 { continue }
        }
    }

    private func connectionSnapshot() async throws -> [Connection] {
        let data = try await request(["connections"], timeout: 2, bodyLimit: 8 * 1024 * 1024)
        return try JSONDecoder().decode(Connections.self, from: data).connections ?? []
    }

    package func activeRoutes() async throws -> [HarborProxyRouteObservation] {
        try await connectionSnapshot().sorted { ($0.start ?? "") > ($1.start ?? "") }
            .prefix(50).compactMap(\.observation)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private struct Choice: Encodable { let name: String }
    private struct Selection: Decodable { let now: String }
    private struct Members: Decodable { let all: [String] }
    private struct Delay: Decodable { let delay: Int }
    private struct ProxyHistory: Decodable {
        struct Observation: Decodable {
            let alive: Bool
            let history: [Delay]
        }
        let extra: [String: Observation]
    }
    private struct Connections: Decodable { let connections: [Connection]? }
    private struct Connection: Decodable {
        let id: String
        let chains: [String]
        let start: String?
        private let metadata: Metadata?
        let rule: String?
        let rulePayload: String?

        private struct Metadata: Decodable {
            let host: String?
            let sniffHost: String?
            let destinationIP: String?
            let destinationPort: Port?
            let network: String?
        }

        struct Port: Decodable {
            let value: Int?
            init(from decoder: any Decoder) throws {
                let container = try decoder.singleValueContainer()
                let decoded = (try? container.decode(Int.self)) ??
                    (try? container.decode(String.self)).flatMap(Int.init)
                value = decoded.flatMap { (1...65535).contains($0) ? $0 : nil }
            }
        }

        private func limited(_ text: String?, to limit: Int) -> String {
            String((text ?? "").unicodeScalars.lazy
                .filter { !CharacterSet.controlCharacters.contains($0) }.prefix(limit).map(String.init).joined())
        }

        var observation: HarborProxyRouteObservation? {
            guard let host = [metadata?.sniffHost, metadata?.host, metadata?.destinationIP]
                .lazy.map({ limited($0, to: 253) }).first(where: { !$0.isEmpty }) else { return nil }
            let target = host.contains(":") ? "[\(host)]" : host
            let destination = metadata?.destinationPort?.value.map { "\(target):\($0)" } ?? host
            return .init(id: limited(id, to: 64), destination: destination,
                network: limited(metadata?.network, to: 8), rule: limited(rule, to: 32),
                rulePayload: limited(rulePayload, to: 253),
                chains: chains.prefix(8).map { limited($0, to: 96) })
        }

        func started(before cutoff: Date) -> Bool {
            guard let start,
                  let time = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(start))
                    ?? (try? Date.ISO8601FormatStyle().parse(start)) else { return false }
            return time < cutoff
        }
    }
    public struct ControllerError: Error, LocalizedError, Sendable {
        public let status: Int
        public var errorDescription: String? { "Mihomo 控制接口请求失败（HTTP \(status)）" }
    }

    private func request(_ segments: [String], method: String = "GET",
                         body: Data? = nil, query: [URLQueryItem] = [],
                         timeout: TimeInterval = 5, bodyLimit: Int? = nil) async throws -> Data {
        try Task.checkCancellation()
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/%?#")
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        components.percentEncodedPath = "/" + segments.map {
            $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        }.joined(separator: "/")
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw HarborProxyError.invalid("控制接口路径无效") }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let bodyLimit {
            return try await HarborProxyHTTPBody.data(for: request, configuration: HarborProxyHTTP.configuration(),
                limit: bodyLimit, timeout: timeout, allowRedirects: false).0
        }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode) else {
            throw ControllerError(status: (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        return data
    }
}
