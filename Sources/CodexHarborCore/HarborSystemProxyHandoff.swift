/// Primary-service changes request one takeover. Notifications for Harbor's
/// own proxy writes do not request another takeover on the same service.
package struct HarborSystemProxyHandoff {
    private var activeServiceID: String?
    private var pendingServiceID: String?

    package init(serviceID: String? = nil) {
        activeServiceID = serviceID
    }

    package mutating func observe(serviceID: String?) {
        guard serviceID != activeServiceID else { return }
        activeServiceID = serviceID
        pendingServiceID = serviceID
    }

    package mutating func takePendingService() -> String? {
        defer { pendingServiceID = nil }
        return pendingServiceID
    }
}
