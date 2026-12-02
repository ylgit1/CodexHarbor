import CodexHarborCore
import CryptoKit
import Darwin
import Foundation

/// Drain child output without ever persisting raw lines, endpoints or secrets.
final class HarborAuxiliaryLogCapture: @unchecked Sendable {
    let pipe = Pipe()
    private let source: DispatchSourceRead
    private let journal: HarborProxyDiagnostics
    private let nodeHash: String
    private let port: Int
    private var line = Data()
    private var dropping = false
    private var last: [String: Date] = [:]

    init(destination: URL, nodeID: String, port: Int) {
        journal = HarborProxyDiagnostics(destination: destination)
        nodeHash = SHA256.hash(data: Data(nodeID.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        self.port = port
        let reader = pipe.fileHandleForReading
        let fd = reader.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "harbor.relay.diagnostics"))
        source.setEventHandler { [weak self] in self?.drain(fd) }
        source.setCancelHandler { try? reader.close() }
        source.resume()
    }

    deinit { source.cancel() }
    func closeWriter() { try? pipe.fileHandleForWriting.close() }

    static func category(_ raw: String) -> String? {
        let s = raw.lowercased()
        if s.contains("auth_failed") { return "authentication" }
        if s.contains("handshake complete:") { return "handshake_complete" }
        if s.contains("connect openvpn server:") {
            return s.contains("refused") ? "port_unreachable" : "upstream_failed"
        }
        if s.contains("make openvpn handshake:") {
            return s.contains("deadline exceeded") ? "tunnel_timeout" : "handshake_failed"
        }
        if s.contains("openvpn link closed") || s.contains("error reading packet from openvpn link") { return "link_closed" }
        if s.contains("no such host") || s.contains("can't resolve ip") { return "dns_failed" }
        if s.contains("certificate") && (s.contains("failed") || s.contains("invalid")) { return "certificate_failed" }
        if s.contains("i/o timeout") || s.contains("deadline exceeded") { return "request_timeout" }
        if s.contains("connection refused") { return "connection_refused" }
        if s.contains("connection reset") { return "connection_reset" }
        if s.contains("level=error") || s.contains("level=fatal") { return "engine_error" }
        return nil
    }

    private func drain(_ fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
            if count == 0 { source.cancel(); return }
            if count < 0 {
                if errno == EINTR { continue }
                return
            }
            for byte in buffer.prefix(count) {
                if byte == 10 {
                    if !dropping, let code = Self.category(String(decoding: line, as: UTF8.self)) {
                        let now = Date()
                        if last[code].map({ now.timeIntervalSince($0) >= 2 }) ?? true {
                            last[code] = now
                            journal.append(.init(event: "relay_engine_event", transactionID: nil, generation: 0,
                                engineID: nil, nodeHash: nodeHash, engineType: "mihomo",
                                connectionState: .validating, networkEpoch: 0, errorCategory: nil,
                                failureStage: code == "handshake_complete" ? nil : "relay_engine",
                                durationMilliseconds: nil, retryCount: 0,
                                fields: ["code": code, "port": String(port)]))
                        }
                    }
                    line.removeAll(keepingCapacity: true)
                    dropping = false
                } else if !dropping {
                    if line.count < 8192 { line.append(byte) }
                    else { line.removeAll(keepingCapacity: true); dropping = true }
                }
            }
        }
    }
}
