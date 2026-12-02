import Testing
import CodexHarborCore
@testable import HarborProxyRuntime

@Test func auxiliaryDiagnosticCategories() {
    #expect(HarborAuxiliaryLogCapture.category("AUTH_FAILED private value") == "authentication")
    #expect(HarborAuxiliaryLogCapture.category("make openvpn handshake: context deadline exceeded") == "tunnel_timeout")
    #expect(HarborAuxiliaryLogCapture.category("handshake complete: selected") == "handshake_complete")
    #expect(HarborAuxiliaryLogCapture.category("connect openvpn server: connection refused") == "port_unreachable")
    #expect(HarborAuxiliaryLogCapture.category("no such host") == "dns_failed")
    #expect(HarborAuxiliaryLogCapture.category("arbitrary secret value") == nil)
}

@Test func vpnGateDownloadScreeningRetainsLatency() {
    let good = HarborVPNGateMeasurement(firstResponseMilliseconds: 3_000, attempts: 2,
        successfulSamples: [120, 160], reusedTunnel: true,
        downloadCheck: .measured(bytesPerSecond: HarborVPNGateProbePolicy.minimumBytesPerSecond))
    let slow = HarborVPNGateMeasurement(firstResponseMilliseconds: 3_000, attempts: 2,
        successfulSamples: [120, 160], reusedTunnel: true,
        downloadCheck: .measured(bytesPerSecond: HarborVPNGateProbePolicy.minimumBytesPerSecond - 1))
    let failed = HarborVPNGateMeasurement(firstResponseMilliseconds: 3_000, attempts: 2,
        successfulSamples: [120, 160], reusedTunnel: true, downloadCheck: .failed)
    #expect(good.status == .stable)
    #expect(slow.status == .retry)
    #expect(failed.status == .retry)
    #expect(slow.medianMilliseconds == 140)
    #expect(failed.medianMilliseconds == 140)
    #expect(!HarborProxyProbeIssue.downloadTooSlow.countsAsNetworkFailure)
    #expect(!HarborProxyProbeIssue.downloadFailed.countsAsNetworkFailure)
}
