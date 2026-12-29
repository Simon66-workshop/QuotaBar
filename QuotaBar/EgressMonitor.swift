import Darwin
import Foundation
import Network

struct EgressLocation: Equatable, Sendable {
    let ip: String?
    let country: String?
    let detail: String?

    var isComplete: Bool { ip != nil && country != nil }
    var isRestricted: Bool { country == "CN" || country == "HK" }

    var label: String? {
        guard let country else { return nil }
        return [country, detail].compactMap { $0 }.joined(separator: " · ")
    }

    private init?(ip: String?, country: String?, detail: String?) {
        self.ip = Self.validIP(ip)
        let code = country?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        self.country = code.flatMap {
            $0.utf8.count == 2 && $0.utf8.allSatisfy { (65...90).contains($0) } ? $0 : nil
        }
        guard self.ip != nil || self.country != nil else { return nil }
        self.detail = detail?.isEmpty == false ? detail : nil
    }

    private static func validIP(_ value: String?) -> String? {
        guard let ip = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !ip.utf8.contains(0) else { return nil }
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, ip, &v4) == 1 || inet_pton(AF_INET6, ip, &v6) == 1 ? ip : nil
    }

    static func trace(_ data: Data) -> Self? {
        guard let body = String(data: data, encoding: .utf8) else { return nil }
        var fields: [String: String] = [:]
        for line in body.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { fields[String(pair[0])] = String(pair[1]) }
        }
        return Self(ip: fields["ip"], country: fields["loc"], detail: fields["colo"])
    }

    static func ipInfo(_ data: Data) -> Self? {
        struct Response: Decodable {
            let ip: String?
            let country: String?
            let city: String?
            let region: String?
        }

        guard let response = try? JSONDecoder().decode(Response.self, from: data) else { return nil }
        let detail = [response.city, response.region].compactMap { $0 }.first { !$0.isEmpty }
        return Self(ip: response.ip, country: response.country, detail: detail)
    }
}

enum EgressHealth: Equatable, Sendable {
    case pending, healthy, transient, proxyUnavailable, unexpectedIP, restrictedCountry

    var label: String {
        switch self {
        case .pending: "等待检查"
        case .healthy: "健康"
        case .transient: "警告 · 查询失败或超时"
        case .proxyUnavailable: "异常 · 无法连接本地代理"
        case .unexpectedIP: "异常 · 出口 IP 不符"
        case .restrictedCountry: "异常 · 出口位于 CN/HK"
        }
    }

    var isRed: Bool {
        self == .proxyUnavailable || self == .unexpectedIP || self == .restrictedCountry
    }

    func shouldNotify(at date: Date, lastAlert: Date?) -> Bool {
        isRed && (lastAlert.map { date.timeIntervalSince($0) >= 900 } ?? true)
    }
}

struct EgressSample: Equatable, Sendable {
    enum Proxy: Equatable, Sendable { case reachable, unreachable, unknown }
    var location: EgressLocation?
    var proxy: Proxy = .unknown
    var checkedAt: Date?

    func health(expectedIP: String) -> EgressHealth {
        guard checkedAt != nil else { return .pending }
        if proxy == .unreachable { return .proxyUnavailable }
        guard let location else { return .transient }
        if location.isRestricted { return .restrictedCountry }
        if !expectedIP.isEmpty, let ip = location.ip, ip != expectedIP { return .unexpectedIP }
        return location.isComplete && proxy == .reachable ? .healthy : .transient
    }
}

enum EgressPreferences {
    static let expectedIPKey = "qb.egress.expectedIP"
    static let lastAlertKey = "qb.egress.lastAlert"

    static func defaultIP(hostnames: [String]) -> String {
        let names = hostnames.map { $0.lowercased() }
        if names.contains(where: { $0.contains("studio") }) { return "198.3.17.32" }
        if names.contains(where: { $0.hasPrefix("mini1") }) { return "198.3.19.125" }
        return ""
    }

    static func expectedIP(in defaults: UserDefaults, defaultIP: String) -> String {
        defaults.string(forKey: expectedIPKey) ?? defaultIP
    }
}

enum EgressMonitor {
    enum Endpoint: CaseIterable {
        case trace, ipInfo

        var url: URL {
            switch self {
            case .trace: URL(string: "https://cloudflare.com/cdn-cgi/trace")!
            case .ipInfo: URL(string: "https://ipinfo.io/json")!
            }
        }

        func parse(_ data: Data) -> EgressLocation? {
            switch self {
            case .trace: EgressLocation.trace(data)
            case .ipInfo: EgressLocation.ipInfo(data)
            }
        }
    }

    static let interval: TimeInterval = 300
    private static let host = "127.0.0.1"
    private static let port: UInt16 = 1082
    static let proxyAddress = "\(host):\(port)"

    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [
            "HTTPEnable": 1, "HTTPProxy": host, "HTTPPort": Int(port),
            "HTTPSEnable": 1, "HTTPSProxy": host, "HTTPSPort": Int(port),
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0,
            "ExceptionsList": [String](), "ExcludeSimpleHostnames": 0,
        ]
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!))
        proxy.allowFailover = false
        config.proxyConfigurations = [proxy]
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 8
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }

    static func sample() async -> EgressSample {
        let session = URLSession(configuration: configuration(), delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return await sample(reachability: proxyReachability) { endpoint in
            guard let (data, response) = try? await session.data(from: endpoint.url),
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
            else { return nil }
            return data
        }
    }

    static func sample(
        reachability: () -> EgressSample.Proxy,
        fetch: (Endpoint) async -> Data?
    ) async -> EgressSample {
        let initialProxy = reachability()
        if initialProxy == .unreachable {
            return EgressSample(proxy: .unreachable, checkedAt: Date())
        }
        var partial: EgressLocation?
        for endpoint in Endpoint.allCases {
            guard let data = await fetch(endpoint), let location = endpoint.parse(data) else { continue }
            if location.isComplete { return EgressSample(location: location, proxy: .reachable, checkedAt: Date()) }
            if partial?.isRestricted != true, location.isRestricted || partial?.ip == nil { partial = location }
        }

        let finalProxy = reachability()
        let status: EgressSample.Proxy
        if finalProxy == .unreachable {
            status = .unreachable
        } else if partial != nil || finalProxy == .reachable {
            status = .reachable
        } else {
            status = initialProxy
        }
        return EgressSample(location: partial, proxy: status, checkedAt: Date())
    }

    /// Only this numeric loopback address is contacted by the reachability check.
    /// Run off the main actor. A deadline without a definitive socket error stays unknown.
    private static func proxyReachability() -> EgressSample.Proxy {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return .unknown }
        defer { close(fd) }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return .unknown }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { return .unknown }

        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return .reachable }
        if errno != EINPROGRESS { return classifySocketError(errno) }

        var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&event, 1, 750) > 0 else { return .unknown }
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0 else { return .unknown }
        return classifySocketError(error)
    }

    private static func classifySocketError(_ error: Int32) -> EgressSample.Proxy {
        switch error {
        case 0: .reachable
        case ECONNREFUSED, EHOSTUNREACH, EHOSTDOWN, ENETUNREACH, ENETDOWN: .unreachable
        default: .unknown
        }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
