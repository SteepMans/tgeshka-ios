import Foundation

// TGeshka: one session of the gateway's HTTP transport (docs/tg-protocol-h2.md in SteepMans/api-gateway) - the
// byte stream of one MTProto connection over a long GET down and short GETs up, through a CDN that has neither
// WebSocket nor request bodies. The reference is the Go client internal/tgclient/h2.go of the gateway.
//
// The session knows nothing of URLSession or timers: the HTTP layer and the clock come from outside
// (TGeshkaH2URLSession.swift in the app, a simulated server in Tests/TGeshkaH2). Every method and every callback
// runs on one serial queue, the one the HTTP layer and the scheduler deliver on.

protocol TGeshkaH2Cancellable: AnyObject {
    func cancel()
}

protocol TGeshkaH2Scheduler: AnyObject {
    /// Monotonic time in seconds.
    var now: Double { get }
    func schedule(after delay: Double, _ block: @escaping () -> Void) -> TGeshkaH2Cancellable
}

struct TGeshkaH2Request {
    var path: String
    var query: [(name: String, value: String)]
    var headers: [(name: String, value: String)]
    var timeout: Double
}

struct TGeshkaH2Response {
    var status: Int
    var duplicate: Bool
    var body: Data
}

/// Events of one down stream.
protocol TGeshkaH2DownSink: AnyObject {
    func downData(stream: Int, status: Int, data: Data)
    func downEnded(stream: Int, status: Int, error: String?)
}

protocol TGeshkaH2Http: AnyObject {
    /// Starts a down stream; its events go to the sink under the given stream id.
    func openDown(_ request: TGeshkaH2Request, stream: Int, sink: TGeshkaH2DownSink) -> TGeshkaH2Cancellable
    /// Sends an up request: the completion gets the answer or the text of a network error.
    func sendUp(_ request: TGeshkaH2Request, completion: @escaping (TGeshkaH2Response?, String?) -> Void)
    /// The connection of the up requests looks dead: the next requests go on a new one.
    func resetUp()
    /// Drops everything; requests already sent may still finish (the fin=1 of close).
    func invalidate()
}

final class TGeshkaH2Session: TGeshkaH2DownSink {
    struct Config {
        var token: String
        var client: String
        /// DC address hint `a` of the open request.
        var hint: String?
        /// Open request to HELLO, the 503 retries included.
        var openTimeout: Double = 15.0
        /// Resume or rotation request to HELLO.
        var resumeHelloTimeout: Double = 20.0
        /// Reopen attempts of a broken stream go on this long.
        var resumeWindow: Double = 60.0
        var upTimeout: Double = 30.0
        /// Repeats of one up piece go on this long.
        var upRetryWindow: Double = 45.0
        var maxUpsInFlight: Int = 4
        var ackInterval: Double = 5.0
        /// Tests: open a new down stream after this long instead of `rotate` of HELLO.
        var rotateOverride: Double?
        /// Tests: ask the server for PING frames this often (ms).
        var pingMs: Int?

        init(token: String, client: String, hint: String?) {
            self.token = token
            self.client = client
            self.hint = hint
        }
    }

    enum Failure: Equatable {
        /// END frame: the gateway closed the session (codes of the v1 Close).
        case end(code: Int, reason: String)
        /// An error answer of the gateway: HTTP status, `error` and `code` of its JSON.
        case refused(status: Int, error: String, code: Int?)
        case network(String)
        case protocolError(String)
    }

    struct Counters: Equatable {
        var opens = 0
        var rotations = 0
        var resumes = 0
        var byes = 0
        var ignoredReopens = 0
        var downRetries = 0
        var upRetries = 0
        var upDuplicates = 0
        var acks = 0
        var gaps = 0
        var overlapBytes: Int64 = 0
        var bytesUp: Int64 = 0
        var bytesDown: Int64 = 0
        var ups = 0
    }

    private final class Stream {
        let id: Int
        let resume: Bool
        let off: Int64
        let started: Double
        var handle: TGeshkaH2Cancellable?
        var parser = TGeshkaH2FrameParser()
        var errorBody = Data()
        var gotHello = false
        var finished = false
        var watchdog: TGeshkaH2Cancellable?
        var helloTimer: TGeshkaH2Cancellable?

        init(id: Int, resume: Bool, off: Int64, started: Double) {
            self.id = id
            self.resume = resume
            self.off = off
            self.started = started
        }
    }

    var onOpen: ((Double) -> Void)?
    var onData: ((Data) -> Void)?
    var onFailure: ((Failure) -> Void)?
    var onLog: ((String) -> Void)?

    private let config: Config
    private let http: TGeshkaH2Http
    private let scheduler: TGeshkaH2Scheduler

    private(set) var counters = Counters()
    private(set) var sid: String?
    private(set) var hello: TGeshkaH2Hello?
    private(set) var closed = false

    private var initial = Data()
    private var openScheduled = false
    private var openStarted = false
    private var openFirst = Data()
    private var openStart: Double = 0.0

    private var receiver = TGeshkaH2Receiver()
    private var acks = TGeshkaH2Acks()
    private var up: TGeshkaH2UpQueue
    private var down = TGeshkaH2DownState()
    private var streams: [Int: Stream] = [:]
    private var reopenIsRotation = false
    private var resumeDeadline: Double?
    private var resumeDelay: Double = 0.0
    private var retryTimer: TGeshkaH2Cancellable?
    private var rotateTimer: TGeshkaH2Cancellable?
    private var ackTimer: TGeshkaH2Cancellable?
    private var upEpoch = 0
    private var requestCounter: UInt64

    init(config: Config, http: TGeshkaH2Http, scheduler: TGeshkaH2Scheduler) {
        self.config = config
        self.http = http
        self.scheduler = scheduler
        self.up = TGeshkaH2UpQueue(maxInFlight: config.maxUpsInFlight)
        // `r` only has to differ between requests: a random start keeps the addresses of different sessions and
        // launches apart too, so no cache on the way can join two requests.
        self.requestCounter = UInt64.random(in: 1 ... (1 << 50))
    }

    var received: Int64 {
        return self.receiver.received
    }

    /// The value of X-T-Ack. While a stream from `off` is opening, acks stay at `off`: the gateway drops the bytes
    /// it has acknowledged and ends the session on a stream from below them (409 bad offset), and through the CDN
    /// an ack sent after the open request can reach it first.
    private var ackValue: Int64 {
        var value = self.receiver.received
        for (_, stream) in self.streams where stream.resume && !stream.gotHello {
            value = min(value, stream.off)
        }
        return value
    }

    // MARK: Writes

    /// Bytes of the up stream in order. The first bytes (the 64-byte init and the first packet) open the session.
    func write(_ data: Data) {
        if self.closed || data.isEmpty {
            return
        }
        if !self.openStarted {
            self.initial.append(data)
            if !self.openScheduled {
                // MtProtoKit writes the init and the first packet together; whatever else it writes right away
                // goes into the same open request.
                self.openScheduled = true
                _ = self.scheduler.schedule(after: 0.0, { [weak self] in
                    self?.openIfReady()
                })
            }
            return
        }
        self.up.enqueue(data)
        self.pumpUps()
    }

    private func openIfReady() {
        self.openScheduled = false
        if self.closed || self.openStarted || self.initial.count < TGeshkaH2Wire.initSize {
            return
        }
        self.openStarted = true
        let count = min(self.initial.count, TGeshkaH2Wire.clientData)
        self.openFirst = Data(self.initial.prefix(count))
        self.up.enqueue(Data(self.initial.dropFirst(count)))
        self.initial = Data()
        self.openStart = self.scheduler.now
        self.counters.bytesUp += Int64(count)
        self.startStream(resume: false)
    }

    /// Ends the session; `fin` tells the gateway at once (otherwise it closes the session after `idle`).
    func close(fin: Bool = true) {
        if self.closed {
            return
        }
        if fin, let sid = self.sid {
            let request = self.request(path: TGeshkaH2Wire.upPath, query: [(name: "s", value: sid), (name: "fin", value: "1")], extraHeaders: [], timeout: 3.0)
            self.http.sendUp(request, completion: { _, _ in })
        }
        self.closed = true
        self.teardown()
    }

    private func fail(_ failure: Failure) {
        if self.closed {
            return
        }
        self.log("failed: \(failure)")
        self.closed = true
        self.teardown()
        self.onFailure?(failure)
    }

    private func teardown() {
        for (_, stream) in self.streams {
            self.finish(stream)
        }
        self.streams.removeAll()
        self.retryTimer?.cancel()
        self.retryTimer = nil
        self.rotateTimer?.cancel()
        self.rotateTimer = nil
        self.ackTimer?.cancel()
        self.ackTimer = nil
        self.http.invalidate()
    }

    // MARK: Requests

    private func nextR() -> String {
        self.requestCounter += 1
        return String(self.requestCounter)
    }

    private func request(path: String, query: [(name: String, value: String)], extraHeaders: [(name: String, value: String)], timeout: Double) -> TGeshkaH2Request {
        var query = query
        query.append((name: "r", value: self.nextR()))
        var headers: [(name: String, value: String)] = [(name: "Authorization", value: "Bearer \(self.config.token)")]
        if !self.config.client.isEmpty {
            headers.append((name: TGeshkaH2Wire.clientHeader, value: self.config.client))
        }
        headers.append(contentsOf: extraHeaders)
        return TGeshkaH2Request(path: path, query: query, headers: headers, timeout: timeout)
    }

    private static func describe(status: Int, body: Data) -> Failure {
        struct Answer: Decodable {
            var error: String?
            var code: Int?
        }
        let answer = try? JSONDecoder().decode(Answer.self, from: body)
        return .refused(status: status, error: answer?.error ?? "", code: answer?.code)
    }

    private func log(_ text: String) {
        self.onLog?(text)
    }

    // MARK: Down streams

    private func startStream(resume: Bool) {
        if self.closed {
            return
        }
        guard let id = self.down.beginAttempt() else {
            return
        }
        var query: [(name: String, value: String)] = []
        var extra: [(name: String, value: String)] = []
        let off = self.receiver.received
        if resume {
            guard let sid = self.sid else {
                return
            }
            query.append((name: "s", value: sid))
            query.append((name: "off", value: String(off)))
        } else {
            if let hint = self.config.hint, !hint.isEmpty {
                query.append((name: "a", value: hint))
            }
            extra = TGeshkaH2Wire.dataHeaders(self.openFirst)
        }
        if let pingMs = self.config.pingMs {
            query.append((name: "ping", value: String(pingMs)))
        }
        let now = self.scheduler.now
        let stream = Stream(id: id, resume: resume, off: resume ? off : 0, started: now)
        self.streams[id] = stream
        let helloTimeout = resume ? self.config.resumeHelloTimeout : max(1.0, self.openStart + self.config.openTimeout - now)
        stream.helloTimer = self.scheduler.schedule(after: helloTimeout, { [weak self, weak stream] in
            guard let self = self, let stream = stream, !stream.finished else {
                return
            }
            self.log("stream \(stream.id): no HELLO in \(Int(helloTimeout)) s")
            self.finish(stream)
            self.attemptFailed(stream, status: 0, body: Data(), error: "no HELLO")
        })
        self.log(resume ? "stream \(id): resume from \(off)" : "stream \(id): open")
        let request = self.request(path: TGeshkaH2Wire.downPath, query: query, extraHeaders: extra, timeout: 120.0)
        stream.handle = self.http.openDown(request, stream: id, sink: self)
    }

    /// Stops a stream: no more events of it are processed.
    private func finish(_ stream: Stream) {
        stream.finished = true
        stream.watchdog?.cancel()
        stream.watchdog = nil
        stream.helloTimer?.cancel()
        stream.helloTimer = nil
        stream.handle?.cancel()
        stream.handle = nil
        self.streams.removeValue(forKey: stream.id)
    }

    func downData(stream id: Int, status: Int, data: Data) {
        guard !self.closed, let stream = self.streams[id], !stream.finished else {
            return
        }
        if status != 200 {
            if stream.errorBody.count < 4096 {
                stream.errorBody.append(data.prefix(4096 - stream.errorBody.count))
            }
            return
        }
        stream.parser.append(data)
        while !self.closed && !stream.finished {
            let frame: TGeshkaH2Frame?
            do {
                frame = try stream.parser.next()
            } catch {
                self.log("stream \(id): bad frame \(error)")
                self.finish(stream)
                if stream.gotHello {
                    self.requestReopen(from: id, rotation: false)
                } else {
                    self.attemptFailed(stream, status: 0, body: Data(), error: "bad frame")
                }
                return
            }
            guard let frame = frame else {
                return
            }
            self.handle(frame, stream: stream)
        }
    }

    func downEnded(stream id: Int, status: Int, error: String?) {
        guard !self.closed, let stream = self.streams[id], !stream.finished else {
            return
        }
        self.finish(stream)
        if stream.gotHello {
            self.log("stream \(id): ended (\(error ?? "no error"))")
            self.requestReopen(from: id, rotation: false)
        } else {
            self.attemptFailed(stream, status: status, body: stream.errorBody, error: error)
        }
    }

    private func armWatchdog(_ stream: Stream) {
        stream.watchdog?.cancel()
        let ping = Double(max(self.hello?.ping ?? 20, 1))
        let limit = 3.0 * ping + 5.0
        // Nothing for three PING intervals: the stream is dead even if TCP is not.
        stream.watchdog = self.scheduler.schedule(after: limit, { [weak self, weak stream] in
            guard let self = self, let stream = stream, !stream.finished else {
                return
            }
            self.log("stream \(stream.id): silent for \(Int(limit)) s")
            self.finish(stream)
            self.requestReopen(from: stream.id, rotation: false)
        })
    }

    private func handle(_ frame: TGeshkaH2Frame, stream: Stream) {
        if case let .hello(hello) = frame {
            self.handleHello(hello, stream: stream)
            return
        }
        if !stream.gotHello {
            self.log("stream \(stream.id): first frame is not HELLO")
            self.finish(stream)
            self.attemptFailed(stream, status: 0, body: Data(), error: "first frame is not HELLO")
            return
        }
        self.armWatchdog(stream)
        switch frame {
        case let .data(offset, bytes):
            switch self.receiver.accept(offset: offset, bytes: bytes) {
            case let .fresh(fresh):
                self.counters.bytesDown += Int64(fresh.count)
                self.counters.overlapBytes += Int64(bytes.count - fresh.count)
                self.onData?(fresh)
                if self.closed {
                    return
                }
                if self.acks.isDue(received: self.ackValue, window: self.hello?.window ?? 0) {
                    self.sendAck()
                }
            case .duplicate:
                self.counters.overlapBytes += Int64(bytes.count)
            case .gap:
                self.counters.gaps += 1
                self.log("stream \(stream.id): gap at \(offset), have \(self.receiver.received)")
                self.finish(stream)
                self.requestReopen(from: stream.id, rotation: false)
            }
        case .rotate:
            self.requestReopen(from: stream.id, rotation: true)
        case let .bye(reason):
            self.counters.byes += 1
            self.log("stream \(stream.id): BYE \(reason)")
            self.finish(stream)
            self.requestReopen(from: stream.id, rotation: false)
        case let .end(code, reason):
            self.fail(.end(code: code, reason: reason))
        case .hello, .ping, .pad, .unknown:
            break
        }
    }

    private func handleHello(_ hello: TGeshkaH2Hello, stream: Stream) {
        if stream.gotHello {
            self.log("stream \(stream.id): second HELLO")
            self.finish(stream)
            self.requestReopen(from: stream.id, rotation: false)
            return
        }
        let valid: Bool
        if stream.resume {
            valid = hello.sid == self.sid && hello.off == stream.off
        } else {
            valid = hello.off == 0
        }
        guard valid, self.down.helloReceived(stream.id) else {
            self.log("stream \(stream.id): HELLO does not match the request")
            self.finish(stream)
            self.attemptFailed(stream, status: 0, body: Data(), error: "HELLO does not match the request")
            return
        }
        stream.gotHello = true
        stream.helloTimer?.cancel()
        stream.helloTimer = nil
        let first = self.sid == nil
        self.sid = hello.sid
        self.hello = hello
        self.counters.opens += 1
        if !first {
            if self.reopenIsRotation {
                self.counters.rotations += 1
            } else {
                self.counters.resumes += 1
            }
        }
        self.reopenIsRotation = false
        self.resumeDeadline = nil
        self.resumeDelay = 0.0
        self.retryTimer?.cancel()
        self.retryTimer = nil

        let rotate = self.config.rotateOverride ?? Double(max(hello.rotate, 10))
        self.rotateTimer?.cancel()
        let id = stream.id
        self.rotateTimer = self.scheduler.schedule(after: rotate, { [weak self] in
            self?.requestReopen(from: id, rotation: true)
        })
        self.armWatchdog(stream)
        self.log("stream \(id): HELLO off=\(hello.off) in \(Int((self.scheduler.now - stream.started) * 1000.0)) ms")

        if first {
            self.scheduleAckTimer()
            self.onOpen?(self.scheduler.now - self.openStart)
            if self.closed {
                return
            }
            self.pumpUps()
        }
    }

    /// Tests: breaks the current down stream as a lost connection would; the session resumes it from `received`.
    func dropCurrentStream() {
        guard let id = self.down.current, let stream = self.streams[id], !stream.finished else {
            return
        }
        self.log("stream \(id): dropped")
        self.finish(stream)
        self.requestReopen(from: id, rotation: false)
    }

    /// A stream asks for a new down stream: only the current one, and only when no new stream is being opened.
    private func requestReopen(from id: Int, rotation: Bool) {
        if self.closed || self.sid == nil {
            return
        }
        guard self.down.mayReopen(from: id) else {
            self.counters.ignoredReopens += 1
            return
        }
        self.reopenIsRotation = rotation
        self.rotateTimer?.cancel()
        self.rotateTimer = nil
        self.startStream(resume: true)
    }

    private func attemptFailed(_ stream: Stream, status: Int, body: Data, error: String?) {
        self.down.attemptFailed(stream.id)
        if self.closed {
            return
        }
        let now = self.scheduler.now
        if !stream.resume {
            // The open request carries the first bytes: it is repeated only when the gateway refused it before
            // making a session (503 going away or busy).
            if status == 503 && now + 1.0 < self.openStart + self.config.openTimeout {
                self.log("open refused with 503, again in 1 s")
                self.retryTimer = self.scheduler.schedule(after: 1.0, { [weak self] in
                    self?.retryTimer = nil
                    self?.startStream(resume: false)
                })
                return
            }
            if status != 0 && status != 200 {
                self.fail(TGeshkaH2Session.describe(status: status, body: body))
            } else {
                self.fail(.network(error ?? "open failed"))
            }
            return
        }
        if status >= 400 && status < 500 {
            self.fail(TGeshkaH2Session.describe(status: status, body: body))
            return
        }
        if self.resumeDeadline == nil {
            self.resumeDeadline = now + self.config.resumeWindow
        }
        if let deadline = self.resumeDeadline, now >= deadline {
            self.fail(.network("resume: \(status != 0 ? "status \(status)" : (error ?? "failed"))"))
            return
        }
        self.reopenIsRotation = false
        self.counters.downRetries += 1
        self.resumeDelay = TGeshkaH2Wire.nextDelay(self.resumeDelay, cap: 5.0)
        self.retryTimer = self.scheduler.schedule(after: self.resumeDelay, { [weak self] in
            self?.retryTimer = nil
            self?.startStream(resume: true)
        })
    }

    // MARK: Acknowledgements

    private func scheduleAckTimer() {
        self.ackTimer = self.scheduler.schedule(after: self.config.ackInterval, { [weak self] in
            guard let self = self, !self.closed else {
                return
            }
            if self.acks.isIdleDue(received: self.ackValue) {
                self.sendAck()
            }
            self.scheduleAckTimer()
        })
    }

    private func sendAck() {
        guard let sid = self.sid, !self.acks.inFlight else {
            return
        }
        self.acks.inFlight = true
        let value = self.ackValue
        let request = self.request(path: TGeshkaH2Wire.upPath, query: [(name: "s", value: sid)], extraHeaders: [(name: TGeshkaH2Wire.ackHeader, value: String(value))], timeout: self.config.upTimeout)
        self.http.sendUp(request, completion: { [weak self] response, _ in
            guard let self = self, !self.closed else {
                return
            }
            self.acks.inFlight = false
            if let response = response, response.status / 100 == 2 {
                self.acks.confirmed(value)
                self.counters.acks += 1
            }
            if self.acks.isDue(received: self.ackValue, window: self.hello?.window ?? 0) {
                self.sendAck()
            }
        })
    }

    // MARK: Up

    private func pumpUps() {
        if self.closed || self.sid == nil {
            return
        }
        while let piece = self.up.take() {
            self.sendUp(seq: piece.seq, data: piece.data, deadline: self.scheduler.now + self.config.upRetryWindow, delay: 0.0, first: true)
        }
    }

    /// Sends one piece; after a network error or a 5xx the same `n` with the same bytes goes again (the gateway
    /// drops repeats it has already taken).
    private func sendUp(seq: UInt64, data: Data, deadline: Double, delay: Double, first: Bool) {
        guard let sid = self.sid, !self.closed else {
            return
        }
        let ack = self.ackValue
        var extra: [(name: String, value: String)] = [(name: TGeshkaH2Wire.ackHeader, value: String(ack))]
        extra.append(contentsOf: TGeshkaH2Wire.dataHeaders(data))
        let request = self.request(path: TGeshkaH2Wire.upPath, query: [(name: "s", value: sid), (name: "n", value: String(seq))], extraHeaders: extra, timeout: self.config.upTimeout)
        let epoch = self.upEpoch
        self.counters.ups += 1
        self.http.sendUp(request, completion: { [weak self] response, error in
            guard let self = self, !self.closed else {
                return
            }
            var problem = error ?? "no answer"
            if let response = response {
                if response.status / 100 == 2 {
                    self.up.accepted(seq)
                    self.acks.confirmed(ack)
                    if response.duplicate {
                        self.counters.upDuplicates += 1
                    }
                    if first {
                        self.counters.bytesUp += Int64(data.count)
                    }
                    self.pumpUps()
                    return
                }
                if response.status < 500 {
                    self.fail(TGeshkaH2Session.describe(status: response.status, body: response.body))
                    return
                }
                problem = "status \(response.status)"
            } else if epoch == self.upEpoch {
                // A network error: the connection of the ups may be dead, the next requests go on a new one.
                self.upEpoch += 1
                self.http.resetUp()
            }
            let now = self.scheduler.now
            if now >= deadline {
                self.fail(.network("up \(seq): \(problem)"))
                return
            }
            self.counters.upRetries += 1
            let next = TGeshkaH2Wire.nextDelay(delay, cap: 3.0)
            _ = self.scheduler.schedule(after: next, { [weak self] in
                self?.sendUp(seq: seq, data: data, deadline: deadline, delay: next, first: false)
            })
        })
    }
}
