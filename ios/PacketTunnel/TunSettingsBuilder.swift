import Foundation
import NetworkExtension

struct TunnelBootConfig {
    let homePath: String
    let platformSecrets: [String: Any]
    let vpnEnable: Bool
    let systemProxy: Bool
    let mixedPort: Int
    let ipv6: Bool
    let dnsHijacking: Bool
    let inet4Address: String
    let inet6Address: String
    let bypassDomain: [String]
    let routes: [String]
    let customRouteAddress: [String]
    let excludedRoutes: [String]
    let bypassPrivateRoute: Bool
    let mtu: Int
    let congestionController: String
    let systemDns: [String]

    static func load(from path: String, fallbackHome: String) -> TunnelBootConfig {
        guard let data = FileManager.default.contents(atPath: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return TunnelBootConfig.defaults(homePath: fallbackHome)
        }

        let vpn = json["vpnOptions"] as? [String: Any] ?? [:]
        let platform = json["platform"] as? [String: Any] ?? [:]
        let home = (json["home"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackHome

        return TunnelBootConfig(
            homePath: home,
            platformSecrets: platform,
            vpnEnable: (vpn["enable"] as? Bool) ?? true,
            systemProxy: (vpn["systemProxy"] as? Bool) ?? true,
            mixedPort: (vpn["port"] as? Int) ?? 7890,
            ipv6: (vpn["ipv6"] as? Bool) ?? false,
            dnsHijacking: (vpn["dnsHijacking"] as? Bool) ?? false,
            inet4Address: (vpn["inet4Address"] as? String) ?? "",
            inet6Address: (vpn["inet6Address"] as? String) ?? "",
            bypassDomain: (vpn["bypassDomain"] as? [String]) ?? [],
            routes: (vpn["routes"] as? [String]) ?? [],
            customRouteAddress: (json["customRouteAddress"] as? [String]) ?? [],
            excludedRoutes: (json["excludedRoutes"] as? [String]) ?? [],
            bypassPrivateRoute: (json["bypassPrivateRoute"] as? Bool) ?? true,
            mtu: (vpn["mtu"] as? Int) ?? 0,
            congestionController: (vpn["congestionController"] as? String) ?? "",
            systemDns: (json["systemDns"] as? [String]) ?? []
        )
    }

    static func defaults(homePath: String) -> TunnelBootConfig {
        return TunnelBootConfig(
            homePath: homePath,
            platformSecrets: [:],
            vpnEnable: true,
            systemProxy: true,
            mixedPort: 7890,
            ipv6: false,
            dnsHijacking: false,
            inet4Address: "",
            inet6Address: "",
            bypassDomain: [],
            routes: [],
            customRouteAddress: [],
            excludedRoutes: [],
            bypassPrivateRoute: true,
            mtu: 0,
            congestionController: "",
            systemDns: []
        )
    }
}

struct BuiltTunSettings {
    let networkSettings: NEPacketTunnelNetworkSettings
    let mtu: Int
    let addresses: [String]
    let tunDns: [String]
    let tunnelDnsHosts: Set<String>
}

enum TunSettingsBuilder {
    static let defaultIpv4Cidr = "198.18.0.1/30"
    static let defaultIpv4Dns = "198.18.0.2"
    static let defaultIpv6Cidr = "fdfe:dcba:9876::1/126"
    static let defaultIpv6Dns = "fdfe:dcba:9876::2"
    /// Fits cleanly inside Concord's 4092-byte UTUN_BATCH_FRAME without 16 KB mbuf ENOBUFS.
    static let defaultIosMtu = 4064

    static let privateIpv4Cidrs = [
        "10.0.0.0/8",
        "100.64.0.0/10",
        "127.0.0.0/8",
        "169.254.0.0/16",
        "172.16.0.0/12",
        "192.0.0.0/24",
        "192.168.0.0/16",
        "224.0.0.0/4",
        "240.0.0.0/4",
        "255.255.255.255/32",
    ]

    static let privateIpv6Cidrs = [
        "::1/128",
        "fc00::/7",
        "fe80::/10",
        "ff00::/8",
    ]

    static func build(from config: TunnelBootConfig) -> BuiltTunSettings {
        let v4Endpoint = parseIpv4Endpoint(config.inet4Address)
            ?? (cidr: defaultIpv4Cidr, ip: "198.18.0.1", mask: "255.255.255.252", dns: defaultIpv4Dns)

        var addresses = [v4Endpoint.cidr]
        var dnsServers = [v4Endpoint.dns]
        var tunnelDnsHosts: Set<String> = [v4Endpoint.dns]

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")

        let effectiveMtu: Int
        if config.mtu > 0 {
            effectiveMtu = min(max(config.mtu, 1280), 9000)
        } else {
            effectiveMtu = defaultIosMtu
        }
        settings.mtu = NSNumber(value: effectiveMtu)

        // IPv4 settings
        let ipv4Settings = NEIPv4Settings(
            addresses: [v4Endpoint.ip],
            subnetMasks: [v4Endpoint.mask]
        )

        let v4Routes = buildIpv4Routes(config: config, dnsIp: v4Endpoint.dns)
        ipv4Settings.includedRoutes = v4Routes.included
        ipv4Settings.excludedRoutes = v4Routes.excluded
        settings.ipv4Settings = ipv4Settings

        // Optional IPv6 settings
        if config.ipv6 {
            let v6Endpoint = parseIpv6Endpoint(config.inet6Address)
                ?? (cidr: defaultIpv6Cidr, ip: "fdfe:dcba:9876::1", prefix: 126, dns: defaultIpv6Dns)
            addresses.append(v6Endpoint.cidr)
            dnsServers.append(v6Endpoint.dns)
            tunnelDnsHosts.insert(v6Endpoint.dns)

            let ipv6Settings = NEIPv6Settings(
                addresses: [v6Endpoint.ip],
                networkPrefixLengths: [NSNumber(value: v6Endpoint.prefix)]
            )
            let v6Routes = buildIpv6Routes(config: config, dnsIp: v6Endpoint.dns)
            ipv6Settings.includedRoutes = v6Routes.included
            ipv6Settings.excludedRoutes = v6Routes.excluded
            settings.ipv6Settings = ipv6Settings
        }

        // DNS settings: empty matchDomains routes all system DNS into the tunnel.
        let dnsSettings = NEDNSSettings(servers: dnsServers)
        dnsSettings.matchDomains = [""]
        settings.dnsSettings = dnsSettings

        // Optional HTTP/HTTPS proxy settings
        if config.systemProxy && config.mixedPort > 0 && config.mixedPort <= 65535 {
            let proxySettings = NEProxySettings()
            let server = NEProxyServer(address: "127.0.0.1", port: config.mixedPort)
            proxySettings.httpEnabled = true
            proxySettings.httpServer = server
            proxySettings.httpsEnabled = true
            proxySettings.httpsServer = server
            proxySettings.excludeSimpleHostnames = true
            let bypass = config.bypassDomain.filter { !$0.isEmpty && $0 != "<local>" }
            if !bypass.isEmpty {
                proxySettings.exceptionList = bypass
            }
            settings.proxySettings = proxySettings
        }

        let tunDns = config.dnsHijacking ? ["0.0.0.0"] : dnsServers
        return BuiltTunSettings(
            networkSettings: settings,
            mtu: effectiveMtu,
            addresses: addresses,
            tunDns: tunDns,
            tunnelDnsHosts: tunnelDnsHosts
        )
    }

    private static func buildIpv4Routes(
        config: TunnelBootConfig,
        dnsIp: String
    ) -> (included: [NEIPv4Route], excluded: [NEIPv4Route]) {
        if !config.customRouteAddress.isEmpty && !config.routes.isEmpty {
            var included = config.routes.compactMap(parseIpv4Route)
            if included.isEmpty {
                included = [NEIPv4Route.default()]
            }
            included.append(NEIPv4Route(destinationAddress: dnsIp, subnetMask: "255.255.255.255"))
            return (included, [])
        }

        var excludedCidrs = config.excludedRoutes
        if config.bypassPrivateRoute {
            excludedCidrs.append(contentsOf: privateIpv4Cidrs)
        }
        var excluded: [NEIPv4Route] = []
        var seen: Set<String> = []
        for cidr in excludedCidrs {
            if seen.insert(cidr).inserted, let route = parseIpv4Route(cidr) {
                excluded.append(route)
            }
        }
        return ([NEIPv4Route.default()], excluded)
    }

    private static func buildIpv6Routes(
        config: TunnelBootConfig,
        dnsIp: String
    ) -> (included: [NEIPv6Route], excluded: [NEIPv6Route]) {
        if !config.customRouteAddress.isEmpty && !config.routes.isEmpty {
            var included = config.routes.compactMap(parseIpv6Route)
            if included.isEmpty {
                included = [NEIPv6Route.default()]
            }
            included.append(NEIPv6Route(destinationAddress: dnsIp, networkPrefixLength: 128))
            return (included, [])
        }

        var excludedCidrs = config.excludedRoutes
        if config.bypassPrivateRoute {
            excludedCidrs.append(contentsOf: privateIpv6Cidrs)
        }
        var excluded: [NEIPv6Route] = []
        var seen: Set<String> = []
        for cidr in excludedCidrs {
            if seen.insert(cidr).inserted, let route = parseIpv6Route(cidr) {
                excluded.append(route)
            }
        }
        return ([NEIPv6Route.default()], excluded)
    }

    private static func parseIpv4Route(_ cidr: String) -> NEIPv4Route? {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2,
              let prefix = Int(parts[1]),
              prefix >= 0 && prefix <= 32 else {
            return nil
        }
        let ip = String(parts[0])
        var addr = in_addr()
        guard ip.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else {
            return nil
        }
        let mask = ipv4SubnetMask(prefix: prefix)
        return NEIPv4Route(destinationAddress: ip, subnetMask: mask)
    }

    private static func parseIpv6Route(_ cidr: String) -> NEIPv6Route? {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2,
              let prefix = Int(parts[1]),
              prefix >= 0 && prefix <= 128 else {
            return nil
        }
        let ip = String(parts[0])
        var addr = in6_addr()
        guard ip.withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1 else {
            return nil
        }
        return NEIPv6Route(destinationAddress: ip, networkPrefixLength: NSNumber(value: prefix))
    }

    private static func ipv4SubnetMask(prefix: Int) -> String {
        let mask: UInt32 = prefix == 0 ? 0 : (~UInt32(0)) << UInt32(32 - prefix)
        return "\((mask >> 24) & 0xff).\((mask >> 16) & 0xff).\((mask >> 8) & 0xff).\(mask & 0xff)"
    }

    private static func parseIpv4Endpoint(
        _ text: String
    ) -> (cidr: String, ip: String, mask: String, dns: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "/")
        guard parts.count == 2,
              let prefix = Int(parts[1]),
              prefix >= 1 && prefix <= 30 else {
            return nil
        }
        let ipStr = String(parts[0])
        var addr = in_addr()
        guard ipStr.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else {
            return nil
        }
        let hostOrder = UInt32(bigEndian: addr.s_addr)
        let nextOrder = hostOrder &+ 1
        var nextAddr = in_addr(s_addr: nextOrder.bigEndian)
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &nextAddr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        let dnsStr = String(cString: buf)
        return (trimmed, ipStr, ipv4SubnetMask(prefix: prefix), dnsStr)
    }

    private static func parseIpv6Endpoint(
        _ text: String
    ) -> (cidr: String, ip: String, prefix: Int, dns: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "/")
        guard parts.count == 2,
              let prefix = Int(parts[1]),
              prefix >= 1 && prefix <= 126 else {
            return nil
        }
        let ipStr = String(parts[0])
        var addr = in6_addr()
        guard ipStr.withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1 else {
            return nil
        }
        var bytes = withUnsafeBytes(of: &addr) { Array($0) }
        for index in stride(from: bytes.count - 1, through: 0, by: -1) {
            bytes[index] &+= 1
            if bytes[index] != 0 {
                break
            }
        }
        var nextAddr = in6_addr()
        withUnsafeMutableBytes(of: &nextAddr) { dst in
            dst.copyBytes(from: bytes)
        }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &nextAddr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil else {
            return nil
        }
        let dnsStr = String(cString: buf)
        return (trimmed, ipStr, prefix, dnsStr)
    }
}
