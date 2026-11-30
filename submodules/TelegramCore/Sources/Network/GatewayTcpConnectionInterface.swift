import Foundation
import Network

import MtProtoKit
import SwiftSignalKit

// TGeshka: an MTProto connection carried to the gateway. MtProtoKit keeps building the
// same byte stream it would write to a TCP socket (obfuscated2 init + abridged, empty
// secret); this interface only moves those bytes:
// - directly, inside binary WebSocket messages (SteepMans/api-gateway docs/tg-protocol-v1.md);
// - through the CDN entry over the HTTP transport (docs/tg-protocol-h2.md, TGeshkaH2Session),
//   when the WebSocket does not open in TGeshkaGateway.directFallbackTimeout or fails before
//   opening, or when the CDN is the route that worked last (TGeshkaGateway.routeForNewConnection).
// The DC address MtProtoKit wanted goes to the gateway as `a=IPv4:port`.

@available(iOS 13.0, macOS 14.0, *)
final class GatewayTcpConnectionInterface: NSObject, MTTcpConnectionInterface {
    private struct ReadRequest {
        let length: Int
        let tag: Int
    }

    private final class ExecutingReadRequest {
        let request: ReadRequest
        var data: Data
        var readyLength: Int = 0

        init(request: ReadRequest) {
            self.request = request
            self.data = Data(count: request.length)
        }
    }

    private final class Impl {
        private let queue: Queue

        private weak var delegate: MTTcpConnectionInterfaceDelegate?
        private let delegateQueue: DispatchQueue

        private var connection: NWConnection?
        private var h2: TGeshkaH2Session?
        /// The CDN entry to fall back to while the WebSocket opens; nil when there is none or it is too late.
        private var fallbackCdnUrl: String?
        private var didConnect = false
        private var pendingWrites = Data()
        private var closed = false
        private var reportedDisconnection = false
        private var countedRoute: TGeshkaGatewayRoute?
        private var registrationId: Int?
        private var host = ""
        private var port: UInt16 = 0

        private var currentInterfaceIsWifi = true
        private var connectTimeoutTimer: SwiftSignalKit.Timer?
        private var connectStart: CFAbsoluteTime = 0

        private var usageCalculationInfo: MTNetworkUsageCalculationInfo?
        private var networkUsageManager: MTNetworkUsageManager?

        private var inbound = Data()
        private var readRequests: [ReadRequest] = []
        private var currentReadRequest: ExecutingReadRequest?

        private var getLogPrefix: (() -> String)?
        private var instanceId: String = ""
        private var logId: String = ""

        init(queue: Queue, delegate: MTTcpConnectionInterfaceDelegate, delegateQueue: DispatchQueue) {
            self.queue = queue
            self.delegate = delegate
            self.delegateQueue = delegateQueue
            self.instanceId = String(UInt(bitPattern: ObjectIdentifier(self)), radix: 16)
            self.logId = "[GwWs#\(self.instanceId)]"
        }

        deinit {
            if let connection = self.connection {
                self.connection = nil
                connection.cancel()
            }
            if let h2 = self.h2 {
                self.h2 = nil
                h2.close()
            }
            if let registrationId = self.registrationId {
                TGeshkaGateway.shared.unregisterConnection(registrationId)
            }
            if let route = self.countedRoute {
                TGeshkaGateway.shared.connectionClosed(route: route)
            }
        }

        func setUsageCalculationInfo(_ usageCalculationInfo: MTNetworkUsageCalculationInfo?) {
            if self.usageCalculationInfo !== usageCalculationInfo {
                self.usageCalculationInfo = usageCalculationInfo
                if let usageCalculationInfo = usageCalculationInfo {
                    self.networkUsageManager = MTNetworkUsageManager(info: usageCalculationInfo)
                } else {
                    self.networkUsageManager = nil
                }
            }
        }

        func setGetLogPrefix(_ getLogPrefix: (() -> String)?) {
            self.getLogPrefix = getLogPrefix
        }

        private static func isIPv4(_ host: String) -> Bool {
            var address = in_addr()
            return host.withCString { inet_pton(AF_INET, $0, &address) } == 1
        }

        private static func streamUrl(base: String, host: String, port: UInt16) -> URL? {
            guard var components = URLComponents(string: base) else {
                return nil
            }
            if isIPv4(host) {
                var items = components.queryItems ?? []
                items.append(URLQueryItem(name: "a", value: "\(host):\(port)"))
                components.queryItems = items
            }
            return components.url
        }

        func connect(host: String, port: UInt16, timeout: Double) {
            if self.connection != nil || self.h2 != nil || self.closed {
                Logger.shared.log("GwWs", "\(self.logId) connect to \(host):\(port) ignored: a connection already exists")
                return
            }
            self.host = host
            self.port = port
            if let logPrefix = self.getLogPrefix?(), !logPrefix.isEmpty {
                self.logId = "[GwWs#\(self.instanceId) \(logPrefix) \(host):\(port)]"
            } else {
                self.logId = "[GwWs#\(self.instanceId) \(host):\(port)]"
            }

            let gateway = TGeshkaGateway.shared
            let settings = gateway.settings
            let token = settings.token
            if token.isEmpty {
                gateway.reportError("Нет ключа доступа")
                self.cancelWithError(error: nil, reason: "no gateway key")
                return
            }
            guard let url = Impl.streamUrl(base: gateway.effectiveUrl, host: host, port: port) else {
                gateway.reportError("Неверный адрес шлюза")
                self.cancelWithError(error: nil, reason: "bad gateway url")
                return
            }

            let queue = self.queue
            self.registrationId = gateway.registerConnection(disconnect: { [weak self, queue] in
                queue.async {
                    self?.cancelWithError(error: nil, reason: "gateway settings changed")
                }
            })

            let cdnUrl = gateway.cdnUrl
            if let cdnUrl = cdnUrl, gateway.routeForNewConnection() == .cdn {
                self.startH2(cdnUrl: cdnUrl, token: token, reason: "the CDN worked last")
            } else {
                self.startWebSocket(url: url, token: token, timeout: timeout, cdnUrl: cdnUrl)
            }
        }

        // MARK: WebSocket (v1)

        private func startWebSocket(url: URL, token: String, timeout: Double, cdnUrl: String?) {
            self.fallbackCdnUrl = cdnUrl

            let webSocketOptions = NWProtocolWebSocket.Options()
            webSocketOptions.autoReplyPing = true
            webSocketOptions.maximumMessageSize = 4 * 1024 * 1024
            webSocketOptions.setAdditionalHeaders([
                (name: "Authorization", value: "Bearer \(token)"),
                (name: "X-TGeshka-Client", value: TGeshkaGateway.clientHeader)
            ])

            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            tcpOptions.enableKeepalive = true
            tcpOptions.keepaliveIdle = 15
            tcpOptions.keepaliveCount = 3
            tcpOptions.keepaliveInterval = 5

            let parameters = NWParameters(tls: NWProtocolTLS.Options(), tcp: tcpOptions)
            parameters.defaultProtocolStack.applicationProtocols.insert(webSocketOptions, at: 0)

            let connection = NWConnection(to: .url(url), using: parameters)
            let connectionId = ObjectIdentifier(connection)
            self.connection = connection

            let queue = self.queue
            connection.stateUpdateHandler = { [weak self] state in
                queue.async {
                    self?.stateUpdated(state: state, connectionId: connectionId)
                }
            }
            connection.pathUpdateHandler = { [weak self] path in
                queue.async {
                    self?.currentInterfaceIsWifi = !path.usesInterfaceType(.cellular)
                }
            }
            connection.viabilityUpdateHandler = { [weak self] isViable in
                queue.async {
                    guard let self = self, self.isCurrent(connectionId), !isViable else {
                        return
                    }
                    if self.canFallBack {
                        self.directFailed(reason: "not viable")
                    } else {
                        self.cancelWithError(error: nil, reason: "connection is no longer viable")
                    }
                }
            }

            let limit = cdnUrl != nil ? TGeshkaGateway.directFallbackTimeout : max(timeout, 15.0)
            self.connectTimeoutTimer = SwiftSignalKit.Timer(timeout: limit, repeat: false, completion: { [weak self] in
                guard let self = self else {
                    return
                }
                self.connectTimeoutTimer = nil
                if self.canFallBack {
                    self.directFailed(reason: "no answer in \(limit) s")
                } else {
                    TGeshkaGateway.shared.reportError("Шлюз не ответил вовремя")
                    self.cancelWithError(error: nil, reason: "connect timeout")
                }
            }, queue: self.queue)
            self.connectTimeoutTimer?.start()

            Logger.shared.log("GwWs", "\(self.logId) opening gateway WebSocket")
            self.connectStart = CFAbsoluteTimeGetCurrent()
            connection.start(queue: self.queue.queue)
        }

        private func isCurrent(_ connectionId: ObjectIdentifier) -> Bool {
            guard let connection = self.connection else {
                return false
            }
            return ObjectIdentifier(connection) == connectionId
        }

        /// The WebSocket has not opened yet and there is a CDN entry to try instead.
        private var canFallBack: Bool {
            return self.fallbackCdnUrl != nil && !self.didConnect && !self.closed
        }

        private func stateUpdated(state: NWConnection.State, connectionId: ObjectIdentifier) {
            guard self.isCurrent(connectionId) else {
                return
            }
            switch state {
            case .ready:
                if let connectTimeoutTimer = self.connectTimeoutTimer {
                    self.connectTimeoutTimer = nil
                    connectTimeoutTimer.invalidate()
                }
                if let path = self.connection?.currentPath {
                    self.currentInterfaceIsWifi = !path.usesInterfaceType(.cellular)
                }
                let handshakeMs = Int((CFAbsoluteTimeGetCurrent() - self.connectStart) * 1000.0)
                Logger.shared.log("GwWs", "\(self.logId) Gateway WebSocket opened in \(handshakeMs) ms")
                self.fallbackCdnUrl = nil
                self.didConnect = true
                self.countOpen(route: .direct, handshakeMs: handshakeMs)
                TGeshkaGateway.shared.directSucceeded()
                if !self.pendingWrites.isEmpty, let connection = self.connection {
                    let pending = self.pendingWrites
                    self.pendingWrites = Data()
                    self.sendWebSocket(connection, data: pending)
                }
                let delegate = self.delegate
                self.delegateQueue.async { [weak delegate] in
                    delegate?.connectionInterfaceDidConnect()
                }
                self.receiveNext()
            case let .waiting(error):
                // The handshake was refused (404 for a wrong key) or there is no route.
                if self.canFallBack {
                    self.directFailed(reason: Impl.describe(error))
                } else {
                    TGeshkaGateway.shared.reportError(Impl.describe(error))
                    self.cancelWithError(error: error, reason: "waiting")
                }
            case let .failed(error):
                if self.canFallBack {
                    self.directFailed(reason: Impl.describe(error))
                } else {
                    TGeshkaGateway.shared.reportError(Impl.describe(error))
                    self.cancelWithError(error: error, reason: "connection failed")
                }
            default:
                break
            }
        }

        private static func describe(_ error: NWError) -> String {
            if case let .posix(code) = error {
                if code == .ECONNREFUSED {
                    return "Шлюз отклонил соединение"
                }
                return "Сеть: \(code)"
            }
            if case let .tls(status) = error {
                return "TLS: \(status)"
            }
            if case let .dns(code) = error {
                return "DNS: \(code)"
            }
            return "\(error)"
        }

        /// Text of a v1 Close code or of the code of an END frame (the same codes).
        private static func describeCode(_ value: Int) -> (text: String, isError: Bool) {
            switch value {
            case 1000:
                return ("DC закрыл соединение", false)
            case 1001:
                return ("Шлюз перезапускается", false)
            case 4401:
                return ("Ключ доступа отозван", true)
            case 4429:
                return ("Превышен лимит соединений ключа", true)
            case 4502:
                return ("Заграничные узлы шлюза недоступны", true)
            case 4504:
                return ("Шлюз не смог подключиться к DC", true)
            case 4400:
                return ("Шлюз не разобрал начало потока", true)
            case 4408:
                return ("Шлюз закрыл простаивающее соединение", true)
            default:
                return ("Шлюз закрыл соединение (\(value))", true)
            }
        }

        private static func describeClose(_ code: NWProtocolWebSocket.CloseCode) -> (text: String, isError: Bool) {
            switch code {
            case .protocolCode(.normalClosure):
                return describeCode(1000)
            case .protocolCode(.goingAway):
                return describeCode(1001)
            case let .privateCode(value):
                return describeCode(Int(value))
            default:
                return ("Шлюз закрыл соединение (\(code))", true)
            }
        }

        private func receiveNext() {
            guard let connection = self.connection else {
                return
            }
            let connectionId = ObjectIdentifier(connection)
            connection.receiveMessage(completion: { [weak self] data, context, _, error in
                guard let self = self, self.isCurrent(connectionId) else {
                    return
                }
                if let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                    switch metadata.opcode {
                    case .close:
                        let close = Impl.describeClose(metadata.closeCode)
                        Logger.shared.log("GwWs", "\(self.logId) close from gateway: \(metadata.closeCode)")
                        if close.isError {
                            TGeshkaGateway.shared.reportError(close.text)
                        }
                        self.cancelWithError(error: nil, reason: "gateway close")
                        return
                    case .binary:
                        if let data = data, !data.isEmpty {
                            self.received(data)
                        }
                    case .text:
                        self.cancelWithError(error: nil, reason: "unexpected text message")
                        return
                    default:
                        break
                    }
                } else if let data = data, !data.isEmpty {
                    self.received(data)
                }
                if let error = error {
                    TGeshkaGateway.shared.reportError(Impl.describe(error))
                    self.cancelWithError(error: error, reason: "receive failed")
                    return
                }
                self.receiveNext()
            })
        }

        private func sendWebSocket(_ connection: NWConnection, data: Data) {
            let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
            let context = NWConnection.ContentContext(identifier: "binary", metadata: [metadata])
            let connectionId = ObjectIdentifier(connection)
            connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed({ [weak self] error in
                guard let self = self, let error = error, self.isCurrent(connectionId) else {
                    return
                }
                self.cancelWithError(error: error, reason: "send failed")
            }))
        }

        // MARK: HTTP transport through the CDN (h2)

        private func directFailed(reason: String) {
            guard let cdnUrl = self.fallbackCdnUrl, self.canFallBack else {
                return
            }
            Logger.shared.log("GwWs", "\(self.logId) WebSocket did not open (\(reason)), going through the CDN")
            if let connectTimeoutTimer = self.connectTimeoutTimer {
                self.connectTimeoutTimer = nil
                connectTimeoutTimer.invalidate()
            }
            if let connection = self.connection {
                self.connection = nil
                connection.cancel()
            }
            TGeshkaGateway.shared.directFailed()
            self.startH2(cdnUrl: cdnUrl, token: TGeshkaGateway.shared.settings.token, reason: reason)
        }

        private func startH2(cdnUrl: String, token: String, reason: String) {
            self.fallbackCdnUrl = nil
            if let registrationId = self.registrationId {
                TGeshkaGateway.shared.connectionUsesCdn(registrationId)
            }
            self.logId = self.logId.replacingOccurrences(of: "[GwWs#", with: "[GwH2#")
            let hint = Impl.isIPv4(self.host) ? "\(self.host):\(self.port)" : nil
            let config = TGeshkaH2Session.Config(token: token, client: TGeshkaGateway.clientHeader, hint: hint)
            let http = TGeshkaH2URLSessionHttp(baseUrl: cdnUrl, queue: self.queue.queue)
            let session = TGeshkaH2Session(config: config, http: http, scheduler: TGeshkaH2DispatchScheduler(queue: self.queue.queue))
            let logId = self.logId
            session.onLog = { text in
                Logger.shared.log("GwH2", "\(logId) \(text)")
            }
            session.onOpen = { [weak self] seconds in
                self?.h2Opened(seconds: seconds)
            }
            session.onData = { [weak self] data in
                self?.received(data)
            }
            session.onFailure = { [weak self] failure in
                self?.h2Failed(failure)
            }
            self.h2 = session
            self.connectStart = CFAbsoluteTimeGetCurrent()
            Logger.shared.log("GwH2", "\(self.logId) going through the CDN (\(reason))")

            // The session opens with the first bytes MtProtoKit writes (the init and the first packet), so the
            // connection is reported open now; a failed open closes it like a reset TCP connection.
            self.didConnect = true
            let delegate = self.delegate
            self.delegateQueue.async { [weak delegate] in
                delegate?.connectionInterfaceDidConnect()
            }
            if !self.pendingWrites.isEmpty {
                let pending = self.pendingWrites
                self.pendingWrites = Data()
                session.write(pending)
            }
        }

        private func h2Opened(seconds: Double) {
            let handshakeMs = Int(seconds * 1000.0)
            Logger.shared.log("GwH2", "\(self.logId) HTTP transport opened in \(handshakeMs) ms")
            self.countOpen(route: .cdn, handshakeMs: handshakeMs)
            TGeshkaGateway.shared.cdnSucceeded()
        }

        /// Text for the status screen, whether it is an error, and whether the CDN path itself failed (network,
        /// not an answer of the gateway).
        private static func describe(_ failure: TGeshkaH2Session.Failure) -> (text: String, isError: Bool, network: Bool) {
            switch failure {
            case let .end(code, _):
                let described = describeCode(code)
                return (described.text, described.isError, false)
            case let .refused(status, _, code):
                switch status {
                case 404:
                    return ("Шлюз не принял ключ", true, false)
                case 410:
                    return ("Сессия на шлюзе закончилась", false, false)
                case 429:
                    return ("Превышен лимит соединений ключа", true, false)
                default:
                    if let code = code {
                        let described = describeCode(code)
                        return (described.text, described.isError, false)
                    }
                    return ("CDN: ответ \(status)", true, status >= 500)
                }
            case let .network(description):
                return ("CDN: \(description)", true, true)
            case let .protocolError(description):
                return ("CDN: \(description)", true, true)
            }
        }

        private func h2Failed(_ failure: TGeshkaH2Session.Failure) {
            let opened = self.countedRoute != nil
            let described = Impl.describe(failure)
            if !opened && described.network {
                TGeshkaGateway.shared.cdnFailed()
            }
            if described.isError {
                TGeshkaGateway.shared.reportError(described.text)
            }
            self.h2 = nil
            let error: NSError? = described.network ? NSError(domain: "TGeshkaH2", code: 1, userInfo: [NSLocalizedDescriptionKey: described.text]) : nil
            self.cancelWithError(error: error, reason: "HTTP transport: \(failure)")
        }

        // MARK: Bytes

        private func countOpen(route: TGeshkaGatewayRoute, handshakeMs: Int) {
            if self.countedRoute == nil {
                self.countedRoute = route
                TGeshkaGateway.shared.connectionOpened(handshakeMs: handshakeMs, route: route)
            }
        }

        private func received(_ data: Data) {
            TGeshkaGateway.shared.addTraffic(incoming: data.count, outgoing: 0)
            self.networkUsageManager?.addIncomingBytes(UInt(data.count), interface: self.currentInterfaceIsWifi ? MTNetworkUsageManagerInterfaceOther : MTNetworkUsageManagerInterfaceWWAN)
            self.inbound.append(data)
            self.processReads()
        }

        func write(data: Data) {
            if self.closed || data.isEmpty {
                return
            }
            if let h2 = self.h2 {
                h2.write(data)
            } else if self.didConnect, let connection = self.connection {
                self.sendWebSocket(connection, data: data)
            } else {
                // Not open yet: the bytes go to the transport that opens (WebSocket or the CDN).
                self.pendingWrites.append(data)
            }
            TGeshkaGateway.shared.addTraffic(incoming: 0, outgoing: data.count)
            self.networkUsageManager?.addOutgoingBytes(UInt(data.count), interface: self.currentInterfaceIsWifi ? MTNetworkUsageManagerInterfaceOther : MTNetworkUsageManagerInterfaceWWAN)
        }

        func read(length: Int, tag: Int) {
            self.readRequests.append(ReadRequest(length: length, tag: tag))
            self.processReads()
        }

        // Serves MtProtoKit's exact-length reads from the bytes of the WebSocket
        // messages or DATA frames; message boundaries carry no meaning in the gateway stream.
        private func processReads() {
            while true {
                if self.currentReadRequest == nil {
                    if self.readRequests.isEmpty {
                        return
                    }
                    self.currentReadRequest = ExecutingReadRequest(request: self.readRequests.removeFirst())
                }
                guard let current = self.currentReadRequest else {
                    return
                }
                let needed = current.request.length - current.readyLength
                if needed > 0 {
                    if self.inbound.isEmpty {
                        return
                    }
                    let count = min(needed, self.inbound.count)
                    let chunk = self.inbound.prefix(count)
                    current.data.replaceSubrange(current.readyLength ..< current.readyLength + count, with: chunk)
                    current.readyLength += count
                    self.inbound.removeFirst(count)
                    let tag = current.request.tag
                    let delegate = self.delegate
                    self.delegateQueue.async { [weak delegate] in
                        delegate?.connectionInterfaceDidReadPartialData(ofLength: UInt(count), tag: tag)
                    }
                }
                if current.readyLength == current.request.length {
                    self.currentReadRequest = nil
                    let delegate = self.delegate
                    let networkType: Int32 = self.currentInterfaceIsWifi ? 0 : 1
                    self.delegateQueue.async { [weak delegate] in
                        delegate?.connectionInterfaceDidRead(current.data, withTag: current.request.tag, networkType: networkType)
                    }
                }
            }
        }

        private func cancelWithError(error: Error?, reason: String) {
            self.closed = true
            self.fallbackCdnUrl = nil
            if let connectTimeoutTimer = self.connectTimeoutTimer {
                self.connectTimeoutTimer = nil
                connectTimeoutTimer.invalidate()
            }
            if let registrationId = self.registrationId {
                self.registrationId = nil
                TGeshkaGateway.shared.unregisterConnection(registrationId)
            }
            if let route = self.countedRoute {
                self.countedRoute = nil
                TGeshkaGateway.shared.connectionClosed(route: route)
            }
            if !self.reportedDisconnection {
                self.reportedDisconnection = true
                Logger.shared.log("GwWs", "\(self.logId) disconnected: \(reason)")
                let delegate = self.delegate
                self.delegateQueue.async { [weak delegate] in
                    delegate?.connectionInterfaceDidDisconnectWithError(error)
                }
            }
            if let connection = self.connection {
                self.connection = nil
                connection.cancel()
            }
            if let h2 = self.h2 {
                self.h2 = nil
                h2.onOpen = nil
                h2.onData = nil
                h2.onFailure = nil
                h2.close()
            }
        }

        func disconnect() {
            self.cancelWithError(error: nil, reason: "disconnect requested")
        }

        func resetDelegate() {
            self.delegate = nil
        }
    }

    private static let sharedQueue = Queue(name: "GatewayTcpConnectionInterface")

    private let impl: QueueLocalObject<Impl>

    init(delegate: MTTcpConnectionInterfaceDelegate, delegateQueue: DispatchQueue) {
        let queue = GatewayTcpConnectionInterface.sharedQueue
        self.impl = QueueLocalObject(queue: queue, generate: {
            return Impl(queue: queue, delegate: delegate, delegateQueue: delegateQueue)
        })
    }

    func setGetLogPrefix(_ getLogPrefix: (() -> String)?) {
        self.impl.with { impl in
            impl.setGetLogPrefix(getLogPrefix)
        }
    }

    func setUsageCalculationInfo(_ usageCalculationInfo: MTNetworkUsageCalculationInfo?) {
        self.impl.with { impl in
            impl.setUsageCalculationInfo(usageCalculationInfo)
        }
    }

    func connect(toHost inHost: String, onPort port: UInt16, viaInterface inInterface: String?, withTimeout timeout: TimeInterval, error errPtr: NSErrorPointer) -> Bool {
        self.impl.with { impl in
            impl.connect(host: inHost, port: port, timeout: timeout)
        }
        return true
    }

    func write(_ data: Data) {
        self.impl.with { impl in
            impl.write(data: data)
        }
    }

    func readData(toLength length: UInt, withTimeout timeout: TimeInterval, tag: Int) {
        self.impl.with { impl in
            impl.read(length: Int(length), tag: tag)
        }
    }

    func disconnect() {
        self.impl.with { impl in
            impl.disconnect()
        }
    }

    func resetDelegate() {
        self.impl.with { impl in
            impl.resetDelegate()
        }
    }
}
