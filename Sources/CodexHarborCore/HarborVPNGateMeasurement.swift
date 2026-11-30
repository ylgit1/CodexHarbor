import Foundation

public enum HarborProxyProbeIssue: String, Codable, Sendable {
    case incompatibleConfiguration, portUnreachable, dns, handshake, authentication, tunnelTimeout
    case targetTLS, certificate, unexpectedStatus, requestTimeout, targetFailure
    case upstreamFailed, udpUnsupported, resourcesUnavailable, cancelled, networkChanged, unknown
    // Decode issues written by earlier automatic screening builds.
    case downloadFailed, downloadTooSlow, screeningTimeout

    public var title: String {
        switch self {
        case .incompatibleConfiguration: "配置不兼容"
        case .portUnreachable: "入口端口无法连接"
        case .dns: "DNS 解析失败"
        case .handshake: "OpenVPN 握手失败"
        case .authentication: "OpenVPN 认证失败"
        case .tunnelTimeout: "隧道建立超时"
        case .targetTLS: "目标 HTTPS 握手失败"
        case .certificate: "TLS 证书验证失败"
        case .unexpectedStatus: "测速目标返回了非预期 HTTP 状态"
        case .requestTimeout: "请求超时"
        case .targetFailure: "主测速目标异常，备用目标已通过"
        case .upstreamFailed: "底层代理连接失败"
        case .udpUnsupported: "底层代理未启用或不支持 UDP"
        case .resourcesUnavailable: "测速资源暂不可用"
        case .cancelled: "测速已取消"
        case .networkChanged: "网络环境或测速路径已变化"
        case .unknown: "未能确认失败阶段"
        case .downloadFailed: "下载抽样未完成"
        case .downloadTooSlow: "下载速度未达到筛选门槛"
        case .screeningTimeout: "在筛选时限内未完成连接"
        }
    }

    public var countsAsNetworkFailure: Bool {
        switch self {
        case .resourcesUnavailable, .cancelled, .networkChanged, .incompatibleConfiguration, .udpUnsupported,
             .unexpectedStatus, .targetFailure, .downloadFailed, .downloadTooSlow, .screeningTimeout:
            false
        default:
            true
        }
    }
}

public struct HarborVPNGateMeasurement: Codable, Equatable, Sendable {
    public enum DownloadCheck: Codable, Equatable, Sendable {
        case measured(bytesPerSecond: Int)
        case failed

        public var bytesPerSecond: Int? {
            if case .measured(let rate) = self { return rate }
            return nil
        }
    }

    public enum Status: String, Codable, Sendable {
        case stable, intermittent, retry, unavailable

        public var title: String {
            switch self {
            case .stable: "稳定可用"
            case .intermittent: "连接不稳定"
            case .retry: "待复测"
            case .unavailable: "本次未连通"
            }
        }
    }

    public let firstResponseMilliseconds: Int?
    public let attempts: Int
    public let successfulSamples: [Int]
    public let reusedTunnel: Bool
    public let usedAlternateTarget: Bool
    public let downloadCheck: DownloadCheck?

    public init(firstResponseMilliseconds: Int?, attempts: Int, successfulSamples: [Int],
                reusedTunnel: Bool, usedAlternateTarget: Bool = false, downloadCheck: DownloadCheck? = nil) {
        self.firstResponseMilliseconds = firstResponseMilliseconds
        self.attempts = min(3, max(0, attempts))
        self.successfulSamples = Array(successfulSamples.filter { $0 > 0 }.prefix(self.attempts))
        self.reusedTunnel = reusedTunnel
        self.usedAlternateTarget = usedAlternateTarget
        self.downloadCheck = downloadCheck
    }

    public var warmRequestCount: Int { attempts + (downloadCheck == nil ? 0 : 1) }
    public var successfulRequestCount: Int { successfulSamples.count + (downloadCheck?.bytesPerSecond == nil ? 0 : 1) }

    public var successRate: Double? {
        warmRequestCount > 0 ? Double(successfulRequestCount) / Double(warmRequestCount) : nil
    }

    public var medianMilliseconds: Int? {
        guard reusedTunnel, !successfulSamples.isEmpty else { return nil }
        let sorted = successfulSamples.sorted()
        let lower = sorted[(sorted.count - 1) / 2], upper = sorted[sorted.count / 2]
        return lower + (upper - lower) / 2
    }

    public var status: Status {
        guard firstResponseMilliseconds != nil else { return .unavailable }
        guard reusedTunnel else { return .retry }
        if let downloadCheck {
            guard (downloadCheck.bytesPerSecond ?? 0) >= HarborVPNGateProbePolicy.minimumBytesPerSecond else {
                return .retry
            }
        }
        if successfulRequestCount >= 2 && successfulRequestCount == warmRequestCount { return .stable }
        return successfulRequestCount >= 2 ? .intermittent : .retry
    }
}
