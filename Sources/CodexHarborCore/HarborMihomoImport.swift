import CoreFoundation
import Foundation
import Yams

/// Import individual outbounds, without applying subscription routing, listeners,
/// external providers or proxy chains supplied by a feed.
enum HarborMihomoImport {
    typealias Options = [String: Any]
    private static let maximumOutboundBytes = 64 * 1024
    private static let endpointKeys: Set<String> = ["type", "server", "port", "udp", "ip-version"]
    private static let tlsKeys: Set<String> = ["skip-cert-verify", "name-cert-verify", "fingerprint"]
    private static let v2rayTLSKeys = tlsKeys.union(["alpn", "client-fingerprint"])
    private static let transportKeys: Set<String> = ["network", "ws-opts", "grpc-opts"]
    private static let protocolKeys: [String: Set<String>] = [
        "vless": transportKeys.union(v2rayTLSKeys).union(["uuid", "flow", "tls", "servername", "encryption",
            "reality-opts", "xhttp-opts", "packet-encoding", "packet-addr", "xudp"]),
        "vmess": transportKeys.union(v2rayTLSKeys).union(["uuid", "alterId", "cipher", "tls", "servername",
            "packet-encoding", "packet-addr", "xudp", "global-padding", "authenticated-length", "reality-opts"]),
        "trojan": transportKeys.union(v2rayTLSKeys).union(["password", "sni", "reality-opts"]),
        "ss": ["password", "cipher", "plugin", "plugin-opts", "udp-over-tcp", "udp-over-tcp-version", "client-fingerprint"],
        "hysteria2": tlsKeys.union(["sni", "alpn", "password", "ports", "hop-interval", "obfs", "obfs-password", "up", "down",
            "initial-stream-receive-window", "max-stream-receive-window",
            "initial-connection-receive-window", "max-connection-receive-window"]),
        "tuic": tlsKeys.union(["sni", "alpn", "uuid", "password", "token", "congestion-controller", "udp-relay-mode",
            "reduce-rtt", "disable-sni", "heartbeat-interval", "request-timeout", "max-udp-relay-packet-size",
            "max-open-streams", "fast-open", "recv-window-conn", "recv-window", "max-datagram-frame-size"]),
        "http": tlsKeys.union(["username", "password", "tls", "sni", "headers"]),
        "socks5": tlsKeys.union(["username", "password", "tls"]),
        "wireguard": ["ip", "ipv6", "private-key", "public-key", "pre-shared-key", "reserved", "mtu",
            "allowed-ips", "persistent-keepalive", "remote-dns-resolve", "dns"]
    ]
    private static let nestedKeys: [String: Set<String>] = [
        "ws-opts": ["path", "headers", "max-early-data", "early-data-header-name",
            "v2ray-http-upgrade", "v2ray-http-upgrade-fast-open"],
        "grpc-opts": ["grpc-service-name", "grpc-user-agent", "ping-interval", "max-connections", "min-streams", "max-streams"],
        "reality-opts": ["public-key", "short-id"],
        "xhttp-opts": ["path", "host", "mode", "headers", "no-grpc-header", "x-padding-bytes",
            "x-padding-obfs-mode", "x-padding-key", "x-padding-header", "x-padding-placement", "x-padding-method",
            "uplink-http-method", "session-placement", "session-key", "session-table", "session-length",
            "seq-placement", "seq-key", "uplink-data-placement", "uplink-data-key", "uplink-chunk-size",
            "sc-max-each-post-bytes", "sc-min-posts-interval-ms", "reuse-settings"],
        "reuse-settings": ["max-concurrency", "max-connections", "c-max-reuse-times", "h-max-request-times",
            "h-max-reusable-secs", "h-keep-alive-period"]
    ]
    // These fields take strings even if a YAML scalar looks like a number.
    private static let stringKeys: Set<String> = v2rayTLSKeys.subtracting(["alpn", "skip-cert-verify"])
        .union(["type", "name", "server", "uuid", "password", "username", "token", "obfs-password", "cipher",
            "public-key", "private-key", "pre-shared-key", "short-id", "ports", "up", "down", "ip", "ipv6",
            "path", "host", "sni", "servername", "grpc-service-name", "x-padding-bytes", "sc-max-each-post-bytes",
            "sc-min-posts-interval-ms", "uplink-chunk-size", "session-length", "max-concurrency",
            "max-connections", "c-max-reuse-times", "h-max-request-times", "h-max-reusable-secs"])

    static func clashCatalog(_ text: String, limit: Int, allowInsecureHysteria2: Bool = false) -> (nodes: [HarborProxyNode], rejected: Int)? {
        let hasYAMLKey = text.split(whereSeparator: \.isNewline).contains { line in
            let key = line.prefix(while: { $0 != ":" }).trimmingCharacters(in: .whitespaces)
            return ["proxies", "\"proxies\"", "'proxies'"].contains(key)
        }
        guard hasYAMLKey || text.hasPrefix("{") && text.contains("\"proxies\"") else { return nil }
        guard text.utf8.count <= 4 * 1024 * 1024,
              let root = try? Yams.compose(yaml: text), case .mapping = root,
              let proxies = root["proxies"], case .sequence(let sequence) = proxies else { return ([], 1) }
        var nodes: [HarborProxyNode] = []
        var rejected = max(0, sequence.count - limit)
        for entry in sequence.prefix(limit) {
            var remaining = 256
            if let object = jsonValue(entry, at: nil, depth: 0, remaining: &remaining) as? Options,
               let node = nodeFromOptions(object, allowInsecureHysteria2: allowInsecureHysteria2) {
                nodes.append(node)
            } else {
                rejected += 1
            }
        }
        return (nodes, rejected)
    }

    private static func jsonValue(_ node: Node, at key: String?, depth: Int, remaining: inout Int) -> Any? {
        guard depth <= 8, remaining > 0 else { return nil }
        remaining -= 1
        switch node {
        case .scalar(let scalar):
            if key == "port" { return Int(scalar.string) }
            if let key, stringKeys.contains(key) { return scalar.string }
            if let boolean = node.bool { return boolean }
            if let number = node.int { return number }
            if let number = node.float, number.isFinite { return number }
            return scalar.string
        case .sequence(let sequence):
            var values: [Any] = []
            for element in sequence {
                guard let value = jsonValue(element, at: key, depth: depth + 1, remaining: &remaining) else { return nil }
                values.append(value)
            }
            return values
        case .mapping(let mapping):
            var values: Options = [:]
            for (mappingKey, element) in mapping {
                guard case .scalar(let scalar) = mappingKey, values[scalar.string] == nil else { return nil }
                if key == "headers", case .scalar(let header) = element {
                    guard remaining > 0 else { return nil }
                    remaining -= 1
                    values[scalar.string] = header.string
                    continue
                }
                guard let value = jsonValue(element, at: scalar.string, depth: depth + 1, remaining: &remaining)
                else { return nil }
                values[scalar.string] = value
            }
            return values
        case .alias:
            return nil
        }
    }

    static func nodeFromOptions(_ options: Options, allowInsecureHysteria2: Bool = false) -> HarborProxyNode? {
        var outbound = options
        let name = outbound.removeValue(forKey: "name") as? String
        guard let type = outbound["type"] as? String, let host = outbound["server"] as? String,
              let port = outbound["port"] as? Int else { return nil }
        let protocolName = type == "ss" ? "shadowsocks" : type
        let credential = (outbound["uuid"] ?? outbound["password"] ?? outbound["token"] ?? outbound["private-key"])
            as? String ?? ""
        let network = outbound["network"] as? String ?? (type == "hysteria2" || type == "tuic" || type == "wireguard" ? "udp" : "tcp")
        let security = outbound["reality-opts"] != nil ? "reality" : (outbound["tls"] as? Bool == true ? "tls" : "none")
        var node = HarborProxyNode(name: name.flatMap { $0.isEmpty ? nil : String($0.prefix(160)) } ?? host,
            protocolName: protocolName, host: host, port: port, credential: credential,
            encryption: outbound["cipher"] as? String ?? "none", network: network, security: security,
            sni: (outbound["servername"] ?? outbound["sni"]) as? String ?? "")
        if type == "hysteria2", boolean(outbound["skip-cert-verify"] ?? false) == true {
            guard allowInsecureHysteria2 else { return nil }
            node.allowInsecureHysteria2 = true
        }
        if type == "wireguard" {
            // Canonicalize the single-peer full-tunnel representation across
            // .conf and YAML imports, including bare interface IP literals.
            guard let canonical = canonicalWireGuard(outbound) else { return nil }
            outbound = canonical
        }
        return storing(outbound, on: node)
    }

    private static func storing(_ options: Options, on node: HarborProxyNode) -> HarborProxyNode? {
        var options = options
        options.removeValue(forKey: "name")
        guard JSONSerialization.isValidJSONObject(options),
              let data = try? JSONSerialization.data(withJSONObject: options, options: [.sortedKeys]),
              (try? validatedOptions(data, for: node)) != nil else { return nil }
        var result = node
        result.mihomoOptions = data
        return result
    }

    static func validatedOptions(_ data: Data, for node: HarborProxyNode) throws -> Options {
        let invalid = HarborProxyError.invalid("节点包含不支持或不安全的 Mihomo 出站参数")
        let type = node.protocolName == "shadowsocks" ? "ss" : node.protocolName
        guard data.count <= maximumOutboundBytes, let allowed = protocolKeys[type],
              let options = try? JSONSerialization.jsonObject(with: data) as? Options,
              Set(options.keys).isSubset(of: endpointKeys.union(allowed)),
              options["type"] as? String == type, options["server"] as? String == node.host,
              !node.host.isEmpty, node.host.utf8.count <= 253, !node.host.contains(where: \.isWhitespace),
              let port = options["port"] as? NSNumber, CFGetTypeID(port) != CFBooleanGetTypeID(),
              port.doubleValue == Double(node.port), (1...65535).contains(node.port),
              options["skip-cert-verify"].map({ boolean($0) == false ||
                  (type == "hysteria2" && node.allowInsecureHysteria2 == true && boolean($0) == true)
              }) ?? true else { throw invalid }
        if let network = options["network"] {
            guard let transport = network as? String,
                  ["tcp", "ws", "grpc", "xhttp"].contains(transport),
                  transport != "xhttp" || type == "vless" else { throw invalid }
        }
        for (key, value) in options where nestedKeys[key] != nil || key == "headers" {
            guard validNested(key, value: value) else { throw invalid }
        }
        if type == "ss" {
            guard nonempty(options["cipher"]), nonempty(options["password"]),
                  validShadowsocksPlugin(options) else { throw invalid }
        } else if type == "vless" || type == "vmess" || type == "tuic" && options["token"] == nil {
            guard let uuid = options["uuid"] as? String, UUID(uuidString: uuid) != nil,
                  type != "tuic" || nonempty(options["password"]) else { throw invalid }
        } else if type == "trojan" || type == "hysteria2" {
            guard nonempty(options["password"]) else { throw invalid }
        } else if type == "wireguard" {
            guard let canonical = canonicalWireGuard(options) else { throw invalid }
            return canonical
        }
        return options
    }

    private static func canonicalWireGuard(_ input: Options) -> Options? {
        guard let secret = input["private-key"] as? String,
              let peer = input["public-key"] as? String,
              HarborWARPWireGuardProfile.validKey(secret),
              HarborWARPWireGuardProfile.validKey(peer),
              input["pre-shared-key"].map({ ($0 as? String).map(HarborWARPWireGuardProfile.validKey) == true }) ?? true
        else { return nil }
        var result = input
        var families: [String] = []
        for (key, v6, full) in [("ip", false, "0.0.0.0/0"), ("ipv6", true, "::/0")] {
            guard let raw = input[key] else { continue }
            guard let address = raw as? String else { return nil }
            let parts = address.split(separator: "/", omittingEmptySubsequences: false)
            let maximum = v6 ? 128 : 32
            guard (1...2).contains(parts.count),
                  let literal = HarborIPAddress.normalizedLiteral(String(parts[0])),
                  literal.contains(":") == v6 else { return nil }
            let prefix = parts.count == 2 ? Int(parts[1]) : maximum
            guard let prefix, (1...maximum).contains(prefix) else { return nil }
            result[key] = "\(literal)/\(prefix)"
            families.append(full)
        }
        guard !families.isEmpty else { return nil }
        if let allowed = input["allowed-ips"] {
            guard let list = allowed as? [String], let routes = try? HarborWARPWireGuardProfile.fullRoutes(list),
                  Set(families).isSubset(of: Set(routes)) else { return nil }
            result["allowed-ips"] = routes
        } else {
            result["allowed-ips"] = families
        }
        for (key, range) in [("mtu", 1280...1500), ("persistent-keepalive", 0...65535)] {
            if let raw = input[key] {
                guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                      value.doubleValue.isFinite, Double(value.intValue) == value.doubleValue,
                      range.contains(value.intValue) else { return nil }
            }
        }
        if let raw = input["reserved"] {
            guard let bytes = raw as? [Int], bytes.count == 3, bytes.allSatisfy({ (0...255).contains($0) }) else { return nil }
        }
        if let raw = input["dns"] {
            guard let servers = raw as? [String], servers.count <= 4,
                  servers.allSatisfy({ HarborIPAddress.normalizedLiteral($0) != nil }) else { return nil }
        }
        result["udp"] = input["udp"] ?? true
        return result
    }

    private static func validNested(_ key: String, value: Any) -> Bool {
        if key == "headers" { return value is [String: String] }
        guard let fields = value as? Options, let allowed = nestedKeys[key],
              Set(fields.keys).isSubset(of: allowed) else { return false }
        for (child, value) in fields where nestedKeys[child] != nil || child == "headers" {
            guard validNested(child, value: value) else { return false }
        }
        return true
    }

    private static func boolean(_ value: Any) -> Bool? {
        guard let value = value as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }

    private static func nonempty(_ value: Any?) -> Bool {
        (value as? String).map { !$0.isEmpty } ?? false
    }

    private static func validShadowsocksPlugin(_ options: Options) -> Bool {
        guard let plugin = options["plugin"] else { return options["plugin-opts"] == nil }
        guard let name = plugin as? String, let parameters = options["plugin-opts"] as? Options else { return false }
        switch name {
        case "obfs":
            return Set(parameters.keys).isSubset(of: ["mode", "host"]) &&
                ["http", "tls"].contains(parameters["mode"] as? String ?? "")
        case "v2ray-plugin":
            return Set(parameters.keys).isSubset(of: ["mode", "host", "path", "tls", "mux", "headers", "skip-cert-verify"]) &&
                (parameters["mode"] as? String ?? "websocket") == "websocket" &&
                (parameters["skip-cert-verify"].map { boolean($0) == false } ?? true) &&
                (parameters["headers"].map { $0 is [String: String] } ?? true)
        default:
            return false
        }
    }

    static func queryItems(_ items: [URLQueryItem]) -> [String: String]? {
        var values: [String: String] = [:]
        for item in items {
            guard values[item.name] == nil else { return nil }
            values[item.name] = item.value ?? ""
        }
        return values
    }

    private static func supportsQueries(_ query: [String: String], keys: Set<String>) -> Bool {
        query.allSatisfy { keys.contains($0.key) || $0.value.isEmpty }
    }

    private static func flag(_ raw: String) -> Bool? {
        if ["1", "true"].contains(raw.lowercased()) { return true }
        if ["0", "false", ""].contains(raw.lowercased()) { return false }
        return nil
    }

    static func shareLink(_ url: URLComponents, scheme: String, host: String, query: [String: String],
                          allowInsecureHysteria2: Bool = false) -> HarborProxyNode? {
        guard url.path.isEmpty || url.path == "/" else { return nil }
        let type: String
        let defaultPort: Int
        switch scheme {
        case "hysteria2", "hy2", "tuic":
            type = scheme == "hy2" ? "hysteria2" : scheme
            defaultPort = 443
        case "http", "https":
            type = "http"
            defaultPort = scheme == "https" ? 443 : 80
        case "socks", "socks5":
            type = "socks5"
            defaultPort = 1080
        default:
            return nil
        }
        var options: Options = ["type": type, "server": host, "port": url.port ?? defaultPort, "name": url.fragment ?? host]
        switch type {
        case "hysteria2":
            guard supportsQueries(query, keys: ["sni", "insecure", "pinSHA256", "obfs", "obfs-password",
                "mport", "up", "down", "alpn"]), let insecure = flag(query["insecure"] ?? ""),
                !insecure || allowInsecureHysteria2,
                (query["pinSHA256"] ?? "").isEmpty, let user = url.user, !user.isEmpty else { return nil }
            options["password"] = url.password.map { user + ":" + $0 } ?? user
            options["skip-cert-verify"] = insecure
            for key in ["sni", "up", "down"] {
                if let value = query[key], !value.isEmpty { options[key] = value }
            }
            let obfs = query["obfs"] ?? ""
            let obfsPassword = query["obfs-password"] ?? ""
            if obfs.isEmpty || obfs == "none" {
                guard obfsPassword.isEmpty else { return nil }
            } else {
                guard ["salamander", "gecko"].contains(obfs), !obfsPassword.isEmpty else { return nil }
                options["obfs"] = obfs
                options["obfs-password"] = obfsPassword
            }
            if let alpn = query["alpn"], !alpn.isEmpty {
                options["alpn"] = alpn.split(separator: ",").map(String.init)
            }
            if let ports = query["mport"], !ports.isEmpty { options["ports"] = ports }
        case "tuic":
            guard supportsQueries(query, keys: ["allow_insecure", "insecure", "alpn", "sni", "disable_sni",
                "congestion_control", "udp_relay_mode", "reduce_rtt"]),
                flag(query["allow_insecure"] ?? query["insecure"] ?? "") == false,
                let uuid = url.user, let password = url.password, !password.isEmpty else { return nil }
            options["uuid"] = uuid
            options["password"] = password
            for (input, output) in [("sni", "sni"), ("congestion_control", "congestion-controller"), ("udp_relay_mode", "udp-relay-mode")] {
                if let value = query[input], !value.isEmpty { options[output] = value }
            }
            for (input, output) in [("disable_sni", "disable-sni"), ("reduce_rtt", "reduce-rtt")] {
                if let raw = query[input] {
                    guard let value = flag(raw) else { return nil }
                    options[output] = value
                }
            }
            if let alpn = query["alpn"], !alpn.isEmpty { options["alpn"] = alpn.split(separator: ",").map(String.init) }
        default:
            guard supportsQueries(query, keys: ["sni", "tls", "udp", "allowInsecure"]),
                  flag(query["allowInsecure"] ?? "") == false,
                  let tls = flag(query["tls"] ?? (scheme == "https" ? "true" : "false")),
                  let udp = flag(query["udp"] ?? (type == "socks5" ? "true" : "false")),
                  scheme != "https" || tls else { return nil }
            options["username"] = url.user
            options["password"] = url.password
            options["tls"] = tls
            if type == "socks5" { options["udp"] = udp }
            else if udp { return nil }
            options["sni"] = query["sni"]
        }
        return nodeFromOptions(options, allowInsecureHysteria2: allowInsecureHysteria2)
    }

    static func shadowsocksOptions(_ node: HarborProxyNode, query raw: String) -> HarborProxyNode? {
        guard let url = URLComponents(string: "http://127.0.0.1/?" + raw),
              let query = queryItems(url.queryItems ?? []),
              supportsQueries(query, keys: ["plugin"]) else { return nil }
        guard let specification = query["plugin"], !specification.isEmpty else { return node }
        guard let separator = specification.firstIndex(of: ";"),
              var options = try? HarborMihomoCatalog.outbound(for: node) else { return nil }
        let name = String(specification[..<separator])
        var parameters: Options = [:]
        for option in specification[specification.index(after: separator)...].split(separator: ";") {
            let fields = option.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(fields[0])
            guard parameters[key] == nil else { return nil }
            if ["tls", "mux"].contains(key) {
                guard let value = fields.count == 1 ? true : flag(String(fields[1])) else { return nil }
                parameters[key] = value
            } else {
                guard fields.count == 2 else { return nil }
                parameters[key] = String(fields[1])
            }
        }
        if name == "obfs-local" || name == "simple-obfs" || name == "obfs" {
            guard Set(parameters.keys).isSubset(of: ["obfs", "obfs-host", "mode", "host"]),
                  !(parameters["mode"] != nil && parameters["obfs"] != nil),
                  !(parameters["host"] != nil && parameters["obfs-host"] != nil) else { return nil }
            options["plugin"] = "obfs"
            options["plugin-opts"] = ["mode": parameters["obfs"] ?? parameters["mode"],
                "host": parameters["obfs-host"] ?? parameters["host"]].compactMapValues { $0 }
        } else {
            options["plugin"] = name
            options["plugin-opts"] = parameters
        }
        return storing(options, on: node)
    }

    static func vmessOptions(_ node: HarborProxyNode, source: Options) -> HarborProxyNode? {
        let known: Set<String> = ["v", "ps", "add", "port", "id", "aid", "scy", "net", "type", "host", "path",
            "tls", "sni", "fp", "alpn"]
        guard source.allSatisfy({ known.contains($0.key) || ($0.value as? String) == "" }) else { return nil }
        guard let alpn = source["alpn"] as? String, !alpn.isEmpty else { return source["alpn"] == nil || source["alpn"] is String ? node : nil }
        guard var options = try? HarborMihomoCatalog.outbound(for: node) else { return nil }
        options["alpn"] = alpn.split(separator: ",").map(String.init)
        return storing(options, on: node)
    }

    static func v2rayOptions(_ node: HarborProxyNode, query: [String: String]) -> HarborProxyNode? {
        guard supportsQueries(query, keys: ["type", "security", "encryption", "sni", "host", "path", "serviceName", "fp",
            "pbk", "sid", "flow", "alpn", "allowInsecure", "spx", "mode", "extra", "headerType", "ed", "eh"]),
            flag(query["allowInsecure"] ?? "") == false, ["", "/"].contains(query["spx"] ?? ""),
            ["", "none"].contains(query["headerType"] ?? "") else { return nil }
        let transport = node.network.isEmpty ? "tcp" : node.network
        guard ["tcp", "ws", "grpc", "xhttp", "httpupgrade"].contains(transport) else { return nil }
        let mode = query["mode"] ?? ""
        let extra = query["extra"] ?? ""
        guard transport == "xhttp" || (extra.isEmpty && (mode.isEmpty || transport == "grpc" && mode == "gun")),
              transport == "ws" || ((query["ed"] ?? "").isEmpty && (query["eh"] ?? "").isEmpty) else { return nil }
        let alpn = query["alpn"] ?? ""
        guard transport == "xhttp" || transport == "httpupgrade" || !alpn.isEmpty ||
              !(query["ed"] ?? "").isEmpty || !(query["eh"] ?? "").isEmpty else { return node }
        var base = node
        if transport == "httpupgrade" { base.network = "ws" }
        if transport == "xhttp" {
            guard node.protocolName == "vless", node.flow.isEmpty,
                  ["", "auto", "packet-up", "stream-up", "stream-one"].contains(mode) else { return nil }
            base.network = "tcp"
            base.path = ""
            base.headerHost = ""
        }
        guard var options = try? HarborMihomoCatalog.outbound(for: base) else { return nil }
        if transport == "httpupgrade" || transport == "ws" {
            var webSocket = options["ws-opts"] as? Options ?? [:]
            if transport == "httpupgrade" { webSocket["v2ray-http-upgrade"] = true }
            if let raw = query["ed"], !raw.isEmpty {
                guard let value = Int(raw), (0...65_535).contains(value) else { return nil }
                webSocket["max-early-data"] = value
            }
            if let header = query["eh"], !header.isEmpty { webSocket["early-data-header-name"] = header }
            options["ws-opts"] = webSocket
        } else if transport == "xhttp" {
            guard let extended = xhttpOptions(extra) else { return nil }
            var settings = extended
            if !node.headerHost.isEmpty { settings["host"] = node.headerHost }
            if !node.path.isEmpty { settings["path"] = node.path }
            if !mode.isEmpty { settings["mode"] = mode }
            options["network"] = "xhttp"
            options["xhttp-opts"] = settings
        }
        if !alpn.isEmpty { options["alpn"] = alpn.split(separator: ",").map(String.init) }
        return storing(options, on: node)
    }

    private static func xhttpOptions(_ raw: String) -> Options? {
        if raw.isEmpty { return [:] }
        guard let source = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? Options else { return nil }
        let fields = ["headers": "headers", "noGRPCHeader": "no-grpc-header", "xPaddingBytes": "x-padding-bytes",
            "xPaddingObfsMode": "x-padding-obfs-mode", "xPaddingKey": "x-padding-key", "xPaddingHeader": "x-padding-header",
            "xPaddingPlacement": "x-padding-placement", "xPaddingMethod": "x-padding-method",
            "uplinkHTTPMethod": "uplink-http-method", "sessionPlacement": "session-placement", "sessionKey": "session-key",
            "sessionTable": "session-table", "sessionLength": "session-length", "seqPlacement": "seq-placement",
            "seqKey": "seq-key", "uplinkDataPlacement": "uplink-data-placement", "uplinkDataKey": "uplink-data-key",
            "uplinkChunkSize": "uplink-chunk-size", "scMaxEachPostBytes": "sc-max-each-post-bytes",
            "scMinPostsIntervalMs": "sc-min-posts-interval-ms"]
        var result: Options = [:]
        for (key, value) in source {
            guard let name = fields[key] else { return nil }
            result[name] = (stringKeys.contains(name) ? (value as? NSNumber)?.stringValue : nil) ?? value
        }
        return result
    }
}
