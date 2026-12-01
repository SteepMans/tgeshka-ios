import Foundation
import Network
import SwiftSignalKit

// TGeshka: every MTProto connection goes through the gateway (WebSocket, see
// SteepMans/api-gateway docs/tg-protocol-v1.md). Settings live in the app group
// container, so the app and its extensions (notification service, share, widget)
// use the same gateway address and access key.
//
// When the WebSocket does not open (in a zone of mobile white lists the SYN to the
// gateway is simply lost), a connection goes through the CDN entry over the HTTP
// transport (docs/tg-protocol-h2.md). The route that worked last is remembered;
// while connections go through the CDN, the direct entry is checked from time to time
// and the connections return to it.

public struct TGeshkaGatewaySettings: Codable, Equatable {
    public var url: String
    public var token: String

    public init(url: String, token: String) {
        self.url = url
        self.token = token
    }
}

public enum TGeshkaGatewayRoute: String, Codable, Equatable {
    /// WebSocket to the gateway (v1).
    case direct
    /// HTTP transport through the CDN entry (h2).
    case cdn
}

public struct TGeshkaGatewayStats: Equatable {
    public var activeConnections: Int
    public var openedConnections: Int
    public var bytesIn: Int64
    public var bytesOut: Int64
    public var lastHandshakeMs: Int?
    public var lastError: String?
    public var lastErrorDate: Date?
    public var lastConnectedDate: Date?
    public var activeDirect: Int
    public var activeCdn: Int
    /// The route new connections take first.
    public var route: TGeshkaGatewayRoute
}

public struct TGeshkaGatewayInfo: Equatable {
    public var description: String
    public var maxConnections: Int
    public var activeConnections: Int
    public var status: String
    public var rttMs: Int
}

public enum TGeshkaGatewayInfoError: Equatable {
    case noKey
    case badUrl
    case rejected
    case network(String)
}

public final class TGeshkaGateway {
    public static let shared = TGeshkaGateway()

    public static let linkScheme = "tgeshka"

    /// How long a WebSocket may take to open before the connection goes through the CDN.
    static let directFallbackTimeout: Double = 4.0
    /// While connections go through the CDN, the direct entry is checked this often (doubled up to an hour when
    /// the check passes and the WebSocket still does not open).
    static let probeInterval: Double = 300.0
    static let maxProbeInterval: Double = 3600.0

    private let lock = NSLock()
    private var currentSettings: TGeshkaGatewaySettings
    private var stats = TGeshkaGatewayStats(activeConnections: 0, openedConnections: 0, bytesIn: 0, bytesOut: 0, lastHandshakeMs: nil, lastError: nil, lastErrorDate: nil, lastConnectedDate: nil, activeDirect: 0, activeCdn: 0, route: .direct)
    private var liveConnections: [Int: () -> Void] = [:]
    private var cdnConnections = Set<Int>()
    private var nextConnectionId: Int = 0
    private let settingsPromise: ValuePromise<TGeshkaGatewaySettings>

    private var route: TGeshkaGatewayRoute
    private var probeInterval = TGeshkaGateway.probeInterval
    private var lastProbe: Double?
    private var lastProbeSuccess: Double?
    private var probeInFlight = false
    private let probeDisposable = MetaDisposable()
    private var probeTimer: SwiftSignalKit.Timer?
    private var pathMonitor: AnyObject?

    private init() {
        let loaded = TGeshkaGateway.loadSettings() ?? TGeshkaGatewaySettings(url: "", token: "")
        self.currentSettings = loaded
        self.settingsPromise = ValuePromise(loaded, ignoreRepeated: true)
        self.route = TGeshkaGateway.loadRoute() ?? .direct
        self.stats.route = self.route
    }

    // MARK: Settings

    public var settings: TGeshkaGatewaySettings {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.currentSettings
    }

    public var settingsSignal: Signal<TGeshkaGatewaySettings, NoError> {
        return self.settingsPromise.get()
    }

    public static var defaultUrl: String {
        return TGeshkaBuildDefaults.gatewayUrl
    }

    public var effectiveUrl: String {
        let value = self.settings.url.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? TGeshkaGateway.defaultUrl : value
    }

    /// The CDN entry of the gateway of this build (the HTTP transport), nil when the build has none or the user
    /// set another gateway: the CDN only leads to the gateway of the build.
    var cdnUrl: String? {
        let cdn = TGeshkaBuildDefaults.cdnUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cdn.isEmpty, let cdnParsed = URL(string: cdn), cdnParsed.scheme?.lowercased() == "https", cdnParsed.host != nil else {
            return nil
        }
        let configured = self.settings.url.trimmingCharacters(in: .whitespacesAndNewlines)
        if configured.isEmpty {
            return cdn
        }
        guard let host = URL(string: configured)?.host?.lowercased(), let defaultHost = URL(string: TGeshkaGateway.defaultUrl)?.host?.lowercased(), host == defaultHost else {
            return nil
        }
        return cdn
    }

    public var hasKey: Bool {
        return !self.settings.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public static var clientHeader: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        return "ios/\(version)"
    }

    public static func isValidKey(_ token: String) -> Bool {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("tc_"), value.count >= 20 else {
            return false
        }
        return value.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "_" }
    }

    public static func isValidUrl(_ url: String) -> Bool {
        guard let parsed = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)), let scheme = parsed.scheme?.lowercased(), let host = parsed.host, !host.isEmpty else {
            return false
        }
        return scheme == "wss"
    }

    /// Saves the settings for the app and its extensions and drops every live
    /// connection, so MtProtoKit reconnects through the new gateway.
    public func update(_ settings: TGeshkaGatewaySettings) {
        let cleaned = TGeshkaGatewaySettings(url: settings.url.trimmingCharacters(in: .whitespacesAndNewlines), token: settings.token.trimmingCharacters(in: .whitespacesAndNewlines))
        self.lock.lock()
        let changed = cleaned != self.currentSettings
        self.currentSettings = cleaned
        self.lock.unlock()
        TGeshkaGateway.storeSettings(cleaned)
        self.settingsPromise.set(cleaned)
        if changed {
            self.reconnectAll()
        }
    }

    /// Re-reads the shared file: the app may have changed the key while an
    /// extension process was alive.
    public func reloadFromDisk() {
        guard let loaded = TGeshkaGateway.loadSettings() else {
            return
        }
        self.lock.lock()
        let changed = loaded != self.currentSettings
        self.currentSettings = loaded
        self.lock.unlock()
        if changed {
            self.settingsPromise.set(loaded)
            self.reconnectAll()
        }
    }

    /// `tgeshka://gateway?url=wss://...&token=tc_...` (url is optional).
    public static func parseLink(_ url: URL) -> TGeshkaGatewaySettings? {
        guard url.scheme?.lowercased() == TGeshkaGateway.linkScheme, url.host?.lowercased() == "gateway" else {
            return nil
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        var gatewayUrl = ""
        var token = ""
        for item in components.queryItems ?? [] {
            switch item.name {
            case "url":
                gatewayUrl = item.value ?? ""
            case "token", "key":
                token = item.value ?? ""
            default:
                break
            }
        }
        guard isValidKey(token) else {
            return nil
        }
        if !gatewayUrl.isEmpty && !isValidUrl(gatewayUrl) {
            return nil
        }
        return TGeshkaGatewaySettings(url: gatewayUrl, token: token)
    }

    // MARK: Connections

    /// Drops every connection; new ones try the direct entry first again.
    public func reconnectAll() {
        self.setRoute(.direct)
        self.lock.lock()
        self.probeInterval = TGeshkaGateway.probeInterval
        let disconnects = Array(self.liveConnections.values)
        self.lock.unlock()
        for disconnect in disconnects {
            disconnect()
        }
    }

    func registerConnection(disconnect: @escaping () -> Void) -> Int {
        self.lock.lock()
        defer { self.lock.unlock() }
        let id = self.nextConnectionId
        self.nextConnectionId += 1
        self.liveConnections[id] = disconnect
        return id
    }

    func unregisterConnection(_ id: Int) {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.liveConnections.removeValue(forKey: id)
        self.cdnConnections.remove(id)
    }

    /// The connection goes through the CDN: a passed check of the direct entry moves it back.
    func connectionUsesCdn(_ id: Int) {
        self.lock.lock()
        defer { self.lock.unlock() }
        if self.liveConnections[id] != nil {
            self.cdnConnections.insert(id)
        }
    }

    func connectionOpened(handshakeMs: Int, route: TGeshkaGatewayRoute) {
        self.lock.lock()
        self.stats.activeConnections += 1
        self.stats.openedConnections += 1
        self.stats.lastHandshakeMs = handshakeMs
        self.stats.lastConnectedDate = Date()
        switch route {
        case .direct:
            self.stats.activeDirect += 1
        case .cdn:
            self.stats.activeCdn += 1
        }
        let startTimer = route == .cdn && self.stats.activeCdn == 1
        self.lock.unlock()
        if startTimer {
            self.updateProbeTimer()
        }
    }

    func connectionClosed(route: TGeshkaGatewayRoute) {
        self.lock.lock()
        self.stats.activeConnections = max(0, self.stats.activeConnections - 1)
        switch route {
        case .direct:
            self.stats.activeDirect = max(0, self.stats.activeDirect - 1)
        case .cdn:
            self.stats.activeCdn = max(0, self.stats.activeCdn - 1)
        }
        let stopTimer = route == .cdn && self.stats.activeCdn == 0
        self.lock.unlock()
        if stopTimer {
            self.updateProbeTimer()
        }
    }

    func addTraffic(incoming: Int, outgoing: Int) {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.stats.bytesIn += Int64(incoming)
        self.stats.bytesOut += Int64(outgoing)
    }

    func reportError(_ text: String) {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.stats.lastError = text
        self.stats.lastErrorDate = Date()
    }

    public var currentStats: TGeshkaGatewayStats {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.stats
    }

    /// Polled once a second for the status screen.
    public var statsSignal: Signal<TGeshkaGatewayStats, NoError> {
        return Signal { subscriber in
            subscriber.putNext(TGeshkaGateway.shared.currentStats)
            let timer = SwiftSignalKit.Timer(timeout: 1.0, repeat: true, completion: {
                subscriber.putNext(TGeshkaGateway.shared.currentStats)
            }, queue: Queue.mainQueue())
            timer.start()
            return ActionDisposable {
                timer.invalidate()
            }
        }
    }

    // MARK: Route

    private static func monotonicNow() -> Double {
        return ProcessInfo.processInfo.systemUptime
    }

    /// The route of a new connection: the one that worked last (direct when the build has no CDN entry).
    func routeForNewConnection() -> TGeshkaGatewayRoute {
        if self.cdnUrl == nil {
            return .direct
        }
        self.lock.lock()
        let route = self.route
        self.lock.unlock()
        self.startPathMonitorIfNeeded()
        if route == .cdn {
            self.probeDirectIfDue()
        }
        return route
    }

    func directSucceeded() {
        self.lock.lock()
        self.probeInterval = TGeshkaGateway.probeInterval
        self.lock.unlock()
        self.setRoute(.direct)
    }

    /// The WebSocket did not open in time: new connections go through the CDN. The failed attempt counts as a
    /// check of the direct entry.
    func directFailed() {
        self.lock.lock()
        self.lastProbe = TGeshkaGateway.monotonicNow()
        if let success = self.lastProbeSuccess, TGeshkaGateway.monotonicNow() - success < 120.0 {
            // The check of the direct entry passed, but the WebSocket still does not open: check less often.
            self.probeInterval = min(self.probeInterval * 2.0, TGeshkaGateway.maxProbeInterval)
            self.lastProbeSuccess = nil
        }
        self.lock.unlock()
        self.setRoute(.cdn)
    }

    func cdnSucceeded() {
        self.probeDirectIfDue()
    }

    /// The CDN did not open either: the next connection tries the direct entry first.
    func cdnFailed() {
        self.setRoute(.direct)
    }

    private func setRoute(_ route: TGeshkaGatewayRoute) {
        self.lock.lock()
        let changed = self.route != route
        self.route = route
        self.stats.route = route
        self.lock.unlock()
        if changed {
            TGeshkaGateway.storeRoute(route)
            self.updateProbeTimer()
        }
    }

    private func updateProbeTimer() {
        self.lock.lock()
        let needed = self.route == .cdn || self.stats.activeCdn > 0
        let running = self.probeTimer != nil
        var timer: SwiftSignalKit.Timer?
        if needed && !running {
            timer = SwiftSignalKit.Timer(timeout: 60.0, repeat: true, completion: {
                TGeshkaGateway.shared.probeDirectIfDue()
            }, queue: Queue.concurrentDefaultQueue())
            self.probeTimer = timer
        } else if !needed && running {
            self.probeTimer?.invalidate()
            self.probeTimer = nil
        }
        self.lock.unlock()
        timer?.start()
    }

    /// Checks the direct entry (GET /v1/info, same host and port as the WebSocket) when connections go through
    /// the CDN and the last check is older than the interval. When it answers, connections return to it.
    private func probeDirectIfDue(force: Bool = false) {
        let now = TGeshkaGateway.monotonicNow()
        self.lock.lock()
        let useful = self.route == .cdn || !self.cdnConnections.isEmpty
        let interval = self.probeInterval
        let due = force || self.lastProbe.map { now - $0 >= interval } ?? true
        if !useful || !due || self.probeInFlight || self.currentSettings.token.isEmpty {
            self.lock.unlock()
            return
        }
        self.probeInFlight = true
        self.lastProbe = now
        self.lock.unlock()

        self.probeDisposable.set(self.fetchInfo(timeout: 5.0).start(next: { [weak self] _ in
            guard let self = self else {
                return
            }
            self.lock.lock()
            self.probeInFlight = false
            self.lastProbeSuccess = TGeshkaGateway.monotonicNow()
            let moved = self.cdnConnections.compactMap { self.liveConnections[$0] }
            self.cdnConnections.removeAll()
            self.lock.unlock()
            self.setRoute(.direct)
            for disconnect in moved {
                disconnect()
            }
        }, error: { [weak self] _ in
            guard let self = self else {
                return
            }
            self.lock.lock()
            self.probeInFlight = false
            self.lock.unlock()
        }))
    }

    /// A new network (Wi-Fi, another cell) may open the direct entry: check it soon.
    fileprivate func networkPathChanged() {
        self.probeDirectIfDue(force: true)
    }

    private func startPathMonitorIfNeeded() {
        if #available(iOS 13.0, macOS 14.0, *) {
            self.lock.lock()
            let started = self.pathMonitor != nil
            if !started {
                self.pathMonitor = TGeshkaGatewayPathMonitor()
            }
            let monitor = self.pathMonitor as? TGeshkaGatewayPathMonitor
            self.lock.unlock()
            if !started {
                monitor?.start()
            }
        }
    }

    // MARK: /v1/info

    static func infoUrl(gatewayUrl: String) -> URL? {
        guard var components = URLComponents(string: gatewayUrl) else {
            return nil
        }
        components.scheme = "https"
        components.path = "/v1/info"
        components.query = nil
        return components.url
    }

    public func fetchInfo(settings: TGeshkaGatewaySettings? = nil, timeout: Double = 15.0) -> Signal<TGeshkaGatewayInfo, TGeshkaGatewayInfoError> {
        let settings = settings ?? self.settings
        let gatewayUrl = settings.url.isEmpty ? TGeshkaGateway.defaultUrl : settings.url
        let token = settings.token
        return Signal { subscriber in
            if token.isEmpty {
                subscriber.putError(.noKey)
                return EmptyDisposable
            }
            guard let url = TGeshkaGateway.infoUrl(gatewayUrl: gatewayUrl) else {
                subscriber.putError(.badUrl)
                return EmptyDisposable
            }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(TGeshkaGateway.clientHeader, forHTTPHeaderField: "X-TGeshka-Client")
            let configuration = URLSessionConfiguration.ephemeral
            configuration.connectionProxyDictionary = [:]
            configuration.timeoutIntervalForResource = timeout
            let session = URLSession(configuration: configuration)
            let start = CFAbsoluteTimeGetCurrent()
            let task = session.dataTask(with: request, completionHandler: { data, response, error in
                let rttMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0)
                if let error = error {
                    subscriber.putError(.network(error.localizedDescription))
                    return
                }
                guard let response = response as? HTTPURLResponse, response.statusCode == 200, let data = data, let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    subscriber.putError(.rejected)
                    return
                }
                let info = TGeshkaGatewayInfo(
                    description: json["description"] as? String ?? "",
                    maxConnections: (json["max_connections"] as? NSNumber)?.intValue ?? 0,
                    activeConnections: (json["active_connections"] as? NSNumber)?.intValue ?? 0,
                    status: json["status"] as? String ?? "",
                    rttMs: rttMs
                )
                subscriber.putNext(info)
                subscriber.putCompletion()
            })
            task.resume()
            return ActionDisposable {
                task.cancel()
                session.finishTasksAndInvalidate()
            }
        }
    }

    // MARK: Storage

    static func sharedContainerUrl() -> URL? {
        guard var bundleId = Bundle.main.bundleIdentifier else {
            return nil
        }
        if Bundle.main.bundlePath.hasSuffix(".appex") {
            var parts = bundleId.components(separatedBy: ".")
            if parts.count > 1 {
                parts.removeLast()
            }
            bundleId = parts.joined(separator: ".")
        }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.\(bundleId)")
    }

    private static func settingsFileUrl() -> URL? {
        return sharedContainerUrl()?.appendingPathComponent("tgeshka-gateway.json")
    }

    private static func loadSettings() -> TGeshkaGatewaySettings? {
        guard let url = settingsFileUrl(), let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(TGeshkaGatewaySettings.self, from: data)
    }

    private static func storeSettings(_ settings: TGeshkaGatewaySettings) {
        guard let url = settingsFileUrl(), let data = try? JSONEncoder().encode(settings) else {
            return
        }
        #if os(iOS)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: url, options: [.atomic])
        #endif
    }

    private struct StoredRoute: Codable {
        var route: TGeshkaGatewayRoute
    }

    /// The route that worked last, shared with the extensions and kept between launches: in a white-list zone
    /// the first connection after a launch goes through the CDN at once.
    private static func routeFileUrl() -> URL? {
        return sharedContainerUrl()?.appendingPathComponent("tgeshka-route.json")
    }

    private static func loadRoute() -> TGeshkaGatewayRoute? {
        guard let url = routeFileUrl(), let data = try? Data(contentsOf: url) else {
            return nil
        }
        return (try? JSONDecoder().decode(StoredRoute.self, from: data))?.route
    }

    private static func storeRoute(_ route: TGeshkaGatewayRoute) {
        guard let url = routeFileUrl(), let data = try? JSONEncoder().encode(StoredRoute(route: route)) else {
            return
        }
        #if os(iOS)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: url, options: [.atomic])
        #endif
    }
}

@available(iOS 13.0, macOS 14.0, *)
private final class TGeshkaGatewayPathMonitor {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "TGeshkaGatewayPathMonitor")
    private var lastInterfaces: [NWInterface.InterfaceType]?

    func start() {
        self.monitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else {
                return
            }
            var interfaces: [NWInterface.InterfaceType] = []
            for type in [NWInterface.InterfaceType.wifi, .cellular, .wiredEthernet, .other] where path.usesInterfaceType(type) {
                interfaces.append(type)
            }
            let previous = self.lastInterfaces
            self.lastInterfaces = interfaces
            if previous != nil && previous != interfaces && path.status == .satisfied {
                TGeshkaGateway.shared.networkPathChanged()
            }
        }
        self.monitor.start(queue: self.queue)
    }
}
