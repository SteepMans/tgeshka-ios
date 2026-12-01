import Foundation

// TGeshka: unit test of the HTTP transport (TGeshkaH2Wire.swift, TGeshkaH2Session.swift): frames, assembly by
// offset, data in headers, the up queue, and whole sessions against a simulated gateway in virtual time -
// rotations with BYE before HELLO (the CDN ordering), broken and silent down streams, lost and refused ups, END,
// refusals. Runs on Linux without Xcode, see .github/workflows/h2-transport.yml:
//   swiftc -swift-version 6 -warnings-as-errors submodules/TelegramCore/Sources/TGeshka/TGeshkaH2Wire.swift \
//     submodules/TelegramCore/Sources/TGeshka/TGeshkaH2Session.swift Tests/TGeshkaH2/main.swift -o h2_tests

// MARK: Helpers

final class Checker {
    var passed = 0
    var failed = 0
    var section = ""

    func check(_ condition: Bool, _ message: @autoclosure () -> String) {
        if condition {
            self.passed += 1
        } else {
            self.failed += 1
            print("FAIL [\(self.section)]: \(message())")
        }
    }
}

struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        self.state &+= 0x9E3779B97F4A7C15
        var z = self.state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

func frameBytes(_ type: UInt8, _ payload: [UInt8]) -> [UInt8] {
    let n = payload.count
    return [type, UInt8((n >> 16) & 0xff), UInt8((n >> 8) & 0xff), UInt8(n & 0xff)] + payload
}

func bigEndian64(_ value: Int64) -> [UInt8] {
    let bits = UInt64(bitPattern: value)
    return (0 ..< 8).map { UInt8((bits >> (56 - 8 * UInt64($0))) & 0xff) }
}

func dataFrame(_ offset: Int64, _ bytes: [UInt8]) -> [UInt8] {
    return frameBytes(2, bigEndian64(offset) + bytes)
}

func helloFrame(sid: String, off: Int64, window: Int, ping: Int, rotate: Int, maxAge: Int, idle: Int) -> [UInt8] {
    let json = "{\"v\":1,\"sid\":\"\(sid)\",\"off\":\(off),\"win\":\(window),\"ping\":\(ping),\"rotate\":\(rotate),\"max\":\(maxAge),\"idle\":\(idle)}"
    return frameBytes(1, Array(json.utf8))
}

func endFrame(_ code: Int, _ reason: String) -> [UInt8] {
    return frameBytes(7, [UInt8((code >> 8) & 0xff), UInt8(code & 0xff)] + Array(reason.utf8))
}

func decodeBase64url(_ value: String) -> Data? {
    var text = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while text.count % 4 != 0 {
        text += "="
    }
    return Data(base64Encoded: text)
}

func headerValue(_ headers: [(name: String, value: String)], _ name: String) -> String? {
    return headers.first(where: { $0.name.lowercased() == name.lowercased() })?.value
}

func dataFromHeaders(_ headers: [(name: String, value: String)]) -> [UInt8]? {
    var joined = ""
    var index = 0
    while let value = headerValue(headers, "X-T-D\(index)") {
        joined += value
        index += 1
    }
    if index == 0 {
        return []
    }
    return decodeBase64url(joined).map { [UInt8]($0) }
}

// MARK: Virtual clock

final class VirtualClock: TGeshkaH2Scheduler {
    final class Item: TGeshkaH2Cancellable {
        let time: Double
        let order: Int
        var block: (() -> Void)?

        init(time: Double, order: Int, block: @escaping () -> Void) {
            self.time = time
            self.order = order
            self.block = block
        }

        func cancel() {
            self.block = nil
        }
    }

    private(set) var now: Double = 1000.0
    private var items: [Item] = []
    private var order = 0

    func schedule(after delay: Double, _ block: @escaping () -> Void) -> TGeshkaH2Cancellable {
        self.order += 1
        let item = Item(time: self.now + max(0.0, delay), order: self.order, block: block)
        self.items.append(item)
        return item
    }

    func run(until end: Double) {
        while true {
            self.items.removeAll(where: { $0.block == nil })
            guard let index = self.items.indices.min(by: { (self.items[$0].time, self.items[$0].order) < (self.items[$1].time, self.items[$1].order) }) else {
                break
            }
            let item = self.items[index]
            if item.time > end {
                break
            }
            self.items.remove(at: index)
            self.now = max(self.now, item.time)
            if let block = item.block {
                item.block = nil
                block()
            }
        }
        self.now = max(self.now, end)
    }

    func advance(_ seconds: Double) {
        self.run(until: self.now + seconds)
    }
}

// MARK: Simulated gateway

final class FakeGateway: TGeshkaH2Http {
    struct Options {
        var latency = 0.05
        /// Through the CDN the BYE of the replaced stream comes before HELLO of the new one.
        var byeBeforeHello = true
        var helloDelay = 0.4
        var upFailRate = 0.0
        var upLostRate = 0.0
        var openRefusals: [Int] = []
        var resumeStatus: Int?
        var silentOpen = false
        /// A down request reaches the gateway this much later than it was made; ups made after it can come first.
        var downDelay = 0.0
        var rotate = 210
        var maxAge = 285
        var ping = 20
        var window = 1 << 20
        var idle = 45
    }

    final class ServerStream {
        let id: Int
        weak var sink: TGeshkaH2DownSink?
        let started: Double
        var cancelled = false
        var serverDone = false
        var silent = false
        var helloSent = false
        var pos: Int64 = 0
        var lastDelivery: Double = 0.0

        init(id: Int, sink: TGeshkaH2DownSink, started: Double) {
            self.id = id
            self.sink = sink
            self.started = started
            self.lastDelivery = started
        }
    }

    final class Handle: TGeshkaH2Cancellable {
        let stream: ServerStream

        init(stream: ServerStream) {
            self.stream = stream
        }

        func cancel() {
            self.stream.cancelled = true
        }
    }

    let clock: VirtualClock
    var options: Options
    var rng: SplitMix64

    var sid: String?
    var sessionClosed = false
    var sent: [UInt8] = []
    var upstream: [UInt8] = []
    var expected: UInt64 = 0
    var held: [UInt64: [UInt8]] = [:]
    var acked: Int64 = 0
    var current: ServerStream?

    var downRequests = 0
    var resumeRequests = 0
    var upRequests = 0
    var ackOnly = 0
    var duplicates = 0
    var fins = 0
    var upsInFlight = 0
    var maxUpsInFlight = 0
    var resets = 0
    var invalidated = false
    var maxPiece = 0
    var maxHeaderChars = 0
    var maxDataHeaders = 0
    var openDataBytes = 0
    var rSeen = Set<String>()
    var problems: [String] = []

    init(clock: VirtualClock, options: Options, seed: UInt64) {
        self.clock = clock
        self.options = options
        self.rng = SplitMix64(seed: seed)
    }

    private func random() -> Double {
        return Double(self.rng.next() % 1_000_000) / 1_000_000.0
    }

    private func checkCommon(_ request: TGeshkaH2Request) {
        guard let r = request.query.first(where: { $0.name == "r" })?.value else {
            self.problems.append("request without r")
            return
        }
        if self.rSeen.contains(r) {
            self.problems.append("r=\(r) repeated")
        }
        self.rSeen.insert(r)
        if headerValue(request.headers, "Authorization") != "Bearer tc_test_token_0123456789" {
            self.problems.append("no Authorization")
        }
        if headerValue(request.headers, "X-TGeshka-Client") != "ios/0.1.9" {
            self.problems.append("no X-TGeshka-Client")
        }
        if headerValue(request.headers, "Range") != nil {
            self.problems.append("Range sent")
        }
        var count = 0
        for header in request.headers where header.name.hasPrefix("X-T-D") {
            count += 1
            self.maxHeaderChars = max(self.maxHeaderChars, header.value.count)
            if header.value.isEmpty || header.value.contains("=") || header.value.contains("+") || header.value.contains("/") {
                self.problems.append("bad data header")
            }
        }
        self.maxDataHeaders = max(self.maxDataHeaders, count)
    }

    // Delivery to a stream keeps the order of its events.
    private func deliver(_ stream: ServerStream, _ bytes: [UInt8], after delay: Double? = nil) {
        var offset = 0
        while offset < bytes.count {
            let size = min(bytes.count - offset, 1 + Int(self.rng.next() % 3000))
            let chunk = Data(bytes[offset ..< offset + size])
            offset += size
            let time = max(self.clock.now + (delay ?? self.options.latency), stream.lastDelivery)
            stream.lastDelivery = time
            _ = self.clock.schedule(after: time - self.clock.now, { [weak stream] in
                guard let stream = stream, !stream.cancelled, let sink = stream.sink else {
                    return
                }
                sink.downData(stream: stream.id, status: 200, data: chunk)
            })
        }
    }

    private func endStream(_ stream: ServerStream, error: String?, status: Int = 200, after delay: Double? = nil) {
        stream.serverDone = true
        if self.current === stream {
            self.current = nil
        }
        let time = max(self.clock.now + (delay ?? self.options.latency), stream.lastDelivery)
        stream.lastDelivery = time
        _ = self.clock.schedule(after: time - self.clock.now, { [weak stream] in
            guard let stream = stream, !stream.cancelled, let sink = stream.sink else {
                return
            }
            sink.downEnded(stream: stream.id, status: status, error: error)
        })
    }

    private func refuse(_ stream: ServerStream, status: Int, error: String, code: Int? = nil) {
        stream.serverDone = true
        let body = code.map { "{\"error\":\"\(error)\",\"code\":\($0)}" } ?? "{\"error\":\"\(error)\"}"
        let data = Data(body.utf8)
        let time = self.clock.now + self.options.latency
        stream.lastDelivery = time
        _ = self.clock.schedule(after: self.options.latency, { [weak stream] in
            guard let stream = stream, !stream.cancelled, let sink = stream.sink else {
                return
            }
            sink.downData(stream: stream.id, status: status, data: data)
            if !stream.cancelled {
                sink.downEnded(stream: stream.id, status: status, error: nil)
            }
        })
    }

    private func pump(_ stream: ServerStream?) {
        guard let stream = stream, stream === self.current, stream.helloSent, !stream.serverDone, !stream.cancelled, !stream.silent else {
            return
        }
        var wrote = false
        while stream.pos < Int64(self.sent.count) {
            let start = Int(stream.pos)
            let end = min(self.sent.count, start + 16384)
            self.deliver(stream, dataFrame(stream.pos, Array(self.sent[start ..< end])))
            stream.pos = Int64(end)
            wrote = true
        }
        if wrote {
            self.deliver(stream, frameBytes(4, [UInt8](repeating: 0, count: 44)))
        }
    }

    private func startTimers(_ stream: ServerStream) {
        let ping = Double(self.options.ping)
        func schedulePing() {
            _ = self.clock.schedule(after: ping, { [weak self, weak stream] in
                guard let self = self, let stream = stream, !stream.cancelled, !stream.serverDone else {
                    return
                }
                if !stream.silent {
                    self.deliver(stream, frameBytes(3, bigEndian64(Int64(self.clock.now * 1000.0))))
                }
                schedulePing()
            })
        }
        schedulePing()
        _ = self.clock.schedule(after: Double(self.options.rotate), { [weak self, weak stream] in
            guard let self = self, let stream = stream, !stream.cancelled, !stream.serverDone, !stream.silent else {
                return
            }
            self.deliver(stream, frameBytes(5, []))
        })
        _ = self.clock.schedule(after: Double(self.options.maxAge), { [weak self, weak stream] in
            guard let self = self, let stream = stream, !stream.cancelled, !stream.serverDone else {
                return
            }
            self.deliver(stream, frameBytes(6, Array("max age".utf8)))
            self.endStream(stream, error: nil)
        })
    }

    private func appendUpstream(_ bytes: [UInt8], skippingInit: Bool) {
        self.upstream.append(contentsOf: bytes)
        let echo = skippingInit ? Array(bytes.dropFirst(64)) : bytes
        if !echo.isEmpty {
            self.sent.append(contentsOf: echo)
            self.pump(self.current)
        }
    }

    func openDown(_ request: TGeshkaH2Request, stream id: Int, sink: TGeshkaH2DownSink) -> TGeshkaH2Cancellable {
        self.downRequests += 1
        self.checkCommon(request)
        let stream = ServerStream(id: id, sink: sink, started: self.clock.now)
        if self.options.downDelay > 0.0 {
            _ = self.clock.schedule(after: self.options.downDelay, { [weak self] in
                self?.serveDown(request, stream: stream)
            })
        } else {
            self.serveDown(request, stream: stream)
        }
        return Handle(stream: stream)
    }

    private func serveDown(_ request: TGeshkaH2Request, stream: ServerStream) {
        let query = Dictionary(request.query.map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a })
        if let s = query["s"] {
            self.resumeRequests += 1
            if let status = self.options.resumeStatus {
                self.refuse(stream, status: status, error: "no session")
                return
            }
            guard s == self.sid, !self.sessionClosed, let off = query["off"].flatMap({ Int64($0) }) else {
                self.refuse(stream, status: 410, error: "no session")
                return
            }
            guard off <= Int64(self.sent.count), off >= self.acked else {
                self.problems.append("bad offset \(off) (sent \(self.sent.count), acked \(self.acked))")
                self.refuse(stream, status: 409, error: "bad offset")
                return
            }
            self.acked = max(self.acked, off)
            let old = self.current
            self.current = stream
            stream.pos = off
            let hello = helloFrame(sid: s, off: off, window: self.options.window, ping: self.options.ping, rotate: self.options.rotate, maxAge: self.options.maxAge, idle: self.options.idle)
            if let old = old, !old.serverDone {
                if self.options.byeBeforeHello {
                    self.deliver(old, frameBytes(6, Array("replaced".utf8)), after: self.options.latency)
                    self.endStream(old, error: nil, after: self.options.latency)
                    self.deliver(stream, hello, after: self.options.helloDelay)
                } else {
                    self.deliver(stream, hello, after: self.options.latency)
                    self.deliver(old, frameBytes(6, Array("replaced".utf8)), after: self.options.helloDelay)
                    self.endStream(old, error: nil, after: self.options.helloDelay)
                }
            } else {
                self.deliver(stream, hello, after: self.options.latency)
            }
            stream.helloSent = true
            self.pump(stream)
            self.startTimers(stream)
            return
        }
        if !self.options.openRefusals.isEmpty {
            let status = self.options.openRefusals.removeFirst()
            self.refuse(stream, status: status, error: status == 503 ? "busy" : "not found", code: status == 503 ? 1013 : nil)
            return
        }
        if self.options.silentOpen {
            return
        }
        guard let data = dataFromHeaders(request.headers), data.count >= 64 else {
            self.problems.append("open without 64 bytes")
            self.refuse(stream, status: 400, error: "bad request")
            return
        }
        if self.sid != nil {
            self.problems.append("second session opened")
        }
        self.openDataBytes = data.count
        self.sid = "sid\(self.rng.next() % 1_000_000)"
        self.current = stream
        self.deliver(stream, helloFrame(sid: self.sid!, off: 0, window: self.options.window, ping: self.options.ping, rotate: self.options.rotate, maxAge: self.options.maxAge, idle: self.options.idle))
        stream.helloSent = true
        self.appendUpstream(data, skippingInit: true)
        self.startTimers(stream)
    }

    func sendUp(_ request: TGeshkaH2Request, completion: @escaping (TGeshkaH2Response?, String?) -> Void) {
        self.upRequests += 1
        self.checkCommon(request)
        self.upsInFlight += 1
        self.maxUpsInFlight = max(self.maxUpsInFlight, self.upsInFlight)
        let query = Dictionary(request.query.map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a })
        let roll = self.random()
        _ = self.clock.schedule(after: self.options.latency, { [weak self] in
            guard let self = self else {
                return
            }
            self.upsInFlight -= 1
            if query["fin"] == "1" {
                self.fins += 1
                self.sessionClosed = true
                completion(TGeshkaH2Response(status: 204, duplicate: false, body: Data()), nil)
                return
            }
            if roll < self.options.upFailRate {
                completion(TGeshkaH2Response(status: 503, duplicate: false, body: Data("{\"error\":\"busy\"}".utf8)), nil)
                return
            }
            guard query["s"] == self.sid, !self.sessionClosed else {
                completion(TGeshkaH2Response(status: 410, duplicate: false, body: Data("{\"error\":\"no session\"}".utf8)), nil)
                return
            }
            if let ack = headerValue(request.headers, "X-T-Ack").flatMap({ Int64($0) }) {
                if ack > Int64(self.sent.count) {
                    self.problems.append("ack beyond sent")
                }
                self.acked = max(self.acked, ack)
            }
            var duplicate = false
            if let n = query["n"].flatMap({ UInt64($0) }) {
                guard let data = dataFromHeaders(request.headers), !data.isEmpty else {
                    self.problems.append("up without data")
                    completion(TGeshkaH2Response(status: 400, duplicate: false, body: Data()), nil)
                    return
                }
                self.maxPiece = max(self.maxPiece, data.count)
                if n < self.expected || self.held[n] != nil {
                    duplicate = true
                    self.duplicates += 1
                } else if n == self.expected {
                    self.appendUpstream(data, skippingInit: false)
                    self.expected += 1
                    while let next = self.held.removeValue(forKey: self.expected) {
                        self.appendUpstream(next, skippingInit: false)
                        self.expected += 1
                    }
                } else {
                    self.held[n] = data
                }
            } else {
                self.ackOnly += 1
            }
            if roll < self.options.upFailRate + self.options.upLostRate {
                // Taken, but the answer is lost on the way: the client sees a timeout.
                _ = self.clock.schedule(after: 1.0, {
                    completion(nil, "timed out")
                })
                return
            }
            completion(TGeshkaH2Response(status: 204, duplicate: duplicate, body: Data()), nil)
        })
    }

    func resetUp() {
        self.resets += 1
    }

    func invalidate() {
        self.invalidated = true
    }

    // Faults.

    /// Breaks the current stream in the middle of a frame.
    func breakCurrent() {
        guard let stream = self.current else {
            return
        }
        let partial = frameBytes(3, bigEndian64(1))
        self.deliver(stream, Array(partial.prefix(5)))
        self.endStream(stream, error: "connection lost")
    }

    /// The current stream stops sending anything but stays open.
    func silenceCurrent() {
        self.current?.silent = true
    }

    func endSession(code: Int, reason: String) {
        guard let stream = self.current else {
            return
        }
        self.deliver(stream, endFrame(code, reason))
        self.endStream(stream, error: nil)
        self.sessionClosed = true
    }
}

// MARK: Client harness

final class Harness {
    let clock: VirtualClock
    let server: FakeGateway
    let session: TGeshkaH2Session
    var rng: SplitMix64
    var written: [UInt8] = []
    var received: [UInt8] = []
    var failure: TGeshkaH2Session.Failure?
    var openSeconds: Double?

    init(options: FakeGateway.Options = FakeGateway.Options(), seed: UInt64 = 1, configure: (inout TGeshkaH2Session.Config) -> Void = { _ in }) {
        let clock = VirtualClock()
        self.clock = clock
        self.server = FakeGateway(clock: clock, options: options, seed: seed)
        self.rng = SplitMix64(seed: seed &+ 77)
        var config = TGeshkaH2Session.Config(token: "tc_test_token_0123456789", client: "ios/0.1.9", hint: "149.154.167.51:443")
        configure(&config)
        self.session = TGeshkaH2Session(config: config, http: self.server, scheduler: self.clock)
        self.session.onData = { [unowned self] data in
            self.received.append(contentsOf: data)
        }
        self.session.onFailure = { [unowned self] failure in
            self.failure = failure
        }
        self.session.onOpen = { [unowned self] seconds in
            self.openSeconds = seconds
        }
    }

    func randomBytes(_ count: Int) -> [UInt8] {
        return (0 ..< count).map { _ in UInt8(truncatingIfNeeded: self.rng.next()) }
    }

    /// The 64-byte init and a first packet, as MtProtoKit writes them.
    func start(firstPacket: Int = 40) {
        let initBytes = self.randomBytes(64)
        let packet = self.randomBytes(firstPacket)
        self.written.append(contentsOf: packet)
        self.session.write(Data(initBytes + packet))
    }

    func write(_ count: Int) {
        let bytes = self.randomBytes(count)
        self.written.append(contentsOf: bytes)
        self.session.write(Data(bytes))
    }

    /// Writes a random piece every `every` seconds for `duration` seconds.
    func traffic(duration: Double, every: Double, maxSize: Int) {
        let end = self.clock.now + duration
        while self.clock.now < end && self.failure == nil {
            self.write(1 + Int(self.rng.next() % UInt64(maxSize)))
            self.clock.advance(every)
        }
    }

    var echoMatches: Bool {
        return self.received == self.written
    }
}

// MARK: Tests

let checker = Checker()

func testParser(_ c: Checker) {
    c.section = "parser"
    var stream: [UInt8] = []
    stream += helloFrame(sid: "abc", off: 5, window: 1024, ping: 20, rotate: 210, maxAge: 285, idle: 45)
    stream += dataFrame(5, [1, 2, 3])
    stream += frameBytes(3, bigEndian64(123456))
    stream += frameBytes(4, [UInt8](repeating: 0, count: 44))
    stream += frameBytes(9, [7, 7])
    stream += frameBytes(5, [])
    stream += frameBytes(6, Array("replaced".utf8))
    stream += endFrame(4401, "revoked")
    let expected: [TGeshkaH2Frame] = [
        .hello(TGeshkaH2Hello(version: 1, sid: "abc", off: 5, window: 1024, ping: 20, rotate: 210, maxAge: 285, idle: 45)),
        .data(offset: 5, bytes: Data([1, 2, 3])),
        .ping(serverMs: 123456),
        .pad,
        .unknown(type: 9),
        .rotate,
        .bye(reason: "replaced"),
        .end(code: 4401, reason: "revoked")
    ]
    for split in [1, 2, 3, 7, 1000] {
        var parser = TGeshkaH2FrameParser()
        var frames: [TGeshkaH2Frame] = []
        var offset = 0
        var threw = false
        while offset < stream.count {
            let end = min(stream.count, offset + split)
            parser.append(Data(stream[offset ..< end]))
            offset = end
            do {
                while let frame = try parser.next() {
                    frames.append(frame)
                }
            } catch {
                threw = true
            }
        }
        c.check(!threw && frames == expected, "split \(split): \(frames)")
        c.check(parser.bufferedBytes == 0, "split \(split): \(parser.bufferedBytes) bytes left")
    }
    func parseOne(_ bytes: [UInt8]) -> (frame: TGeshkaH2Frame?, threw: Bool) {
        var parser = TGeshkaH2FrameParser()
        parser.append(Data(bytes))
        do {
            return (try parser.next(), false)
        } catch {
            return (nil, true)
        }
    }
    c.check(parseOne(frameBytes(2, [0, 0, 0])).threw, "short DATA must throw")
    c.check(parseOne(frameBytes(1, Array("{\"v\":1}".utf8))).threw, "HELLO without sid must throw")
    let partial = parseOne(Array(dataFrame(0, [1, 2, 3, 4]).prefix(10)))
    c.check(!partial.threw && partial.frame == nil, "a partial frame waits for more bytes")
}

func testReceiver(_ c: Checker) {
    c.section = "receiver"
    var receiver = TGeshkaH2Receiver()
    c.check(receiver.accept(offset: 0, bytes: Data([1, 2, 3, 4])) == .fresh(Data([1, 2, 3, 4])), "first bytes")
    c.check(receiver.accept(offset: 2, bytes: Data([3, 4, 5, 6])) == .fresh(Data([5, 6])), "overlap gives the new tail")
    c.check(receiver.accept(offset: 0, bytes: Data([1, 2, 3])) == .duplicate, "repeat is dropped")
    c.check(receiver.accept(offset: 6, bytes: Data()) == .duplicate, "empty DATA at the end")
    c.check(receiver.accept(offset: 9, bytes: Data([9])) == .gap, "gap")
    c.check(receiver.received == 6, "received \(receiver.received)")
}

func testDataHeaders(_ c: Checker) {
    c.section = "data headers"
    let small = Data((0 ..< 70).map { UInt8($0) })
    let headers = TGeshkaH2Wire.dataHeaders(small)
    c.check(headers.count == 1 && headers[0].name == "X-T-D0" && headers[0].value.count == 94, "70 bytes -> one header of 94 characters")
    var rng = SplitMix64(seed: 5)
    let big = Data((0 ..< 32768).map { _ in UInt8(truncatingIfNeeded: rng.next()) })
    let pieces = TGeshkaH2Wire.dataHeaders(big)
    c.check(pieces.map { $0.value.count } == [16384, 16384, 10923], "32 KiB -> \(pieces.map { $0.value.count })")
    c.check(pieces.map { $0.name } == ["X-T-D0", "X-T-D1", "X-T-D2"], "names")
    c.check(pieces.allSatisfy { !$0.value.contains("=") && !$0.value.contains("+") && !$0.value.contains("/") }, "base64url alphabet without padding")
    c.check(dataFromHeaders(pieces) == [UInt8](big), "round trip")
    for n in [1, 2, 3, 64, 65, 100] {
        let data = Data((0 ..< n).map { UInt8(truncatingIfNeeded: $0 &* 37) })
        c.check(dataFromHeaders(TGeshkaH2Wire.dataHeaders(data)) == [UInt8](data), "round trip \(n)")
    }
    c.check(TGeshkaH2Wire.dataHeaders(Data()).isEmpty, "no data, no headers")
    c.check(TGeshkaH2Wire.nextDelay(0.0, cap: 5.0) == 0.2 && TGeshkaH2Wire.nextDelay(3.2, cap: 5.0) == 5.0, "backoff")
}

func testUpQueue(_ c: Checker) {
    c.section = "up queue"
    var queue = TGeshkaH2UpQueue(maxInFlight: 4)
    queue.enqueue(Data(count: 100_000))
    var sizes: [Int] = []
    while let piece = queue.take() {
        sizes.append(piece.data.count)
        c.check(piece.seq == UInt64(sizes.count - 1), "seq \(piece.seq)")
    }
    c.check(sizes == [32768, 32768, 32768, 1696], "pieces \(sizes)")
    c.check(queue.take() == nil, "nothing more")
    for _ in 0 ..< 10 {
        queue.enqueue(Data(count: 10))
    }
    c.check(queue.take() == nil, "window of 4 is full")
    queue.accepted(1)
    let joined = queue.take()
    c.check(joined?.data.count == 100 && joined?.seq == 4, "small writes join into one piece")
    c.check(queue.inFlight.count == 4, "in flight \(queue.inFlight.count)")
    queue.accepted(0)
    queue.accepted(2)
    queue.accepted(3)
    queue.accepted(4)
    c.check(queue.isEmpty, "empty after all accepted")
}

func testDownState(_ c: Checker) {
    c.section = "down state"
    var state = TGeshkaH2DownState()
    guard let first = state.beginAttempt() else {
        c.check(false, "first attempt")
        return
    }
    c.check(state.beginAttempt() == nil, "one attempt at a time")
    c.check(state.helloReceived(first), "first HELLO")
    c.check(state.mayReopen(from: first), "current may reopen")
    // Rotation: the new stream is being opened, BYE "replaced" of the old one comes first (CDN).
    guard let second = state.beginAttempt() else {
        c.check(false, "second attempt")
        return
    }
    c.check(!state.mayReopen(from: first), "BYE of the old stream while the new one opens is ignored")
    c.check(state.helloReceived(second), "HELLO of the new stream")
    c.check(!state.mayReopen(from: first), "the old stream may not reopen after HELLO of the new one")
    c.check(state.mayReopen(from: second), "the new stream is current")
    // A failed attempt keeps the reopen going: the old stream still may not start another.
    guard let third = state.beginAttempt() else {
        c.check(false, "third attempt")
        return
    }
    state.attemptFailed(third)
    c.check(!state.mayReopen(from: second), "retry pending: no reopen from the old stream")
    c.check(state.beginAttempt() != nil, "retry may start")
}

func testRotationsThroughCdn(_ c: Checker) {
    c.section = "rotations, BYE before HELLO"
    let h = Harness(seed: 11)
    h.start()
    h.clock.advance(1.0)
    c.check(h.openSeconds != nil, "opened")
    h.traffic(duration: 30.0 * 60.0, every: 0.7, maxSize: 3000)
    h.clock.advance(5.0)
    let counters = h.session.counters
    c.check(h.failure == nil, "failure \(String(describing: h.failure))")
    c.check(h.echoMatches, "echo: wrote \(h.written.count), got \(h.received.count)")
    c.check(counters.rotations >= 8 && counters.rotations <= 9, "rotations \(counters.rotations)")
    c.check(counters.resumes == 0, "resumes \(counters.resumes)")
    c.check(h.server.downRequests == counters.opens, "down requests \(h.server.downRequests), opens \(counters.opens)")
    c.check(counters.ignoredReopens >= counters.rotations, "ignored BYE/ROTATE \(counters.ignoredReopens)")
    c.check(counters.gaps == 0, "gaps \(counters.gaps)")
    c.check(h.server.problems.isEmpty, "server: \(h.server.problems.prefix(3))")
    c.check(h.server.openDataBytes == 104, "open carried init and first packet: \(h.server.openDataBytes)")
    print("  rotations \(counters.rotations), opens \(counters.opens), ups \(counters.ups), acks \(counters.acks), ignored reopens \(counters.ignoredReopens), bytes up \(counters.bytesUp), down \(counters.bytesDown)")
}

func testAckOvertakesReopen(_ c: Checker) {
    c.section = "ack overtakes the reopen"
    // Through the CDN a down request can reach the gateway after ups made later. Their X-T-Ack must not pass
    // the `off` of that request: the gateway has dropped acknowledged bytes and ends the session (bad offset).
    var options = FakeGateway.Options()
    options.downDelay = 0.6
    let h = Harness(options: options, seed: 17)
    h.start()
    h.clock.advance(1.0)
    h.traffic(duration: 12.0 * 60.0, every: 0.2, maxSize: 800)
    h.clock.advance(5.0)
    let counters = h.session.counters
    c.check(h.failure == nil, "failure \(String(describing: h.failure))")
    c.check(h.echoMatches, "echo: wrote \(h.written.count), got \(h.received.count)")
    c.check(counters.rotations >= 3 && counters.resumes == 0, "rotations \(counters.rotations), resumes \(counters.resumes)")
    c.check(h.server.problems.isEmpty, "server: \(h.server.problems.prefix(3))")
    c.check(h.server.acked == Int64(h.received.count), "everything acknowledged in the end: \(h.server.acked) of \(h.received.count)")
    print("  rotations \(counters.rotations), ups \(counters.ups), acks \(counters.acks), bytes down \(counters.bytesDown)")
}

func testRotationsDirectOrder(_ c: Checker) {
    c.section = "rotations, HELLO before BYE"
    var options = FakeGateway.Options()
    options.byeBeforeHello = false
    let h = Harness(options: options, seed: 12)
    h.start()
    h.traffic(duration: 15.0 * 60.0, every: 1.0, maxSize: 500)
    h.clock.advance(5.0)
    let counters = h.session.counters
    c.check(h.failure == nil && h.echoMatches, "echo intact")
    c.check(counters.rotations >= 4 && counters.resumes == 0, "rotations \(counters.rotations), resumes \(counters.resumes)")
    c.check(h.server.downRequests == counters.opens, "no extra reopens")
}

func testServerRotateFrameOnly(_ c: Checker) {
    c.section = "ROTATE frame before the timer"
    var options = FakeGateway.Options()
    options.rotate = 60
    let h = Harness(options: options, seed: 13, configure: { $0.rotateOverride = 1000.0 })
    h.start()
    h.traffic(duration: 5.0 * 60.0, every: 1.0, maxSize: 500)
    h.clock.advance(2.0)
    c.check(h.failure == nil && h.echoMatches, "echo intact")
    c.check(h.session.counters.rotations >= 4, "rotations by ROTATE \(h.session.counters.rotations)")
}

func testBrokenStreams(_ c: Checker) {
    c.section = "broken down streams"
    let h = Harness(seed: 21)
    h.start()
    h.clock.advance(1.0)
    for round in 0 ..< 12 {
        h.traffic(duration: 40.0, every: 0.5, maxSize: 4000)
        if round % 2 == 0 {
            h.server.breakCurrent()
        } else {
            // Break while data is in flight.
            h.write(20000)
            h.clock.advance(0.01)
            h.server.breakCurrent()
        }
    }
    h.traffic(duration: 10.0, every: 0.5, maxSize: 100)
    h.clock.advance(5.0)
    let counters = h.session.counters
    c.check(h.failure == nil, "failure \(String(describing: h.failure))")
    c.check(h.echoMatches, "echo: wrote \(h.written.count), got \(h.received.count)")
    c.check(counters.resumes >= 10, "resumes \(counters.resumes)")
    c.check(counters.gaps == 0, "gaps \(counters.gaps)")
    c.check(h.server.problems.isEmpty, "server: \(h.server.problems.prefix(3))")
    print("  resumes \(counters.resumes), rotations \(counters.rotations), overlap \(counters.overlapBytes) bytes")
}

func testSilentStream(_ c: Checker) {
    c.section = "silent down stream"
    let h = Harness(seed: 31)
    h.start()
    h.clock.advance(1.0)
    h.server.silenceCurrent()
    h.write(100)
    h.clock.advance(60.0)
    c.check(h.session.counters.resumes == 0, "no reopen before 3 x ping + 5 s")
    h.clock.advance(10.0)
    c.check(h.session.counters.resumes == 1, "reopened after the watchdog: \(h.session.counters.resumes)")
    h.traffic(duration: 20.0, every: 1.0, maxSize: 100)
    h.clock.advance(2.0)
    c.check(h.failure == nil && h.echoMatches, "echo intact after the silent stream")
}

func testLostUps(_ c: Checker) {
    c.section = "refused and lost ups"
    var options = FakeGateway.Options()
    options.upFailRate = 0.2
    options.upLostRate = 0.1
    let h = Harness(options: options, seed: 41)
    h.start()
    h.clock.advance(1.0)
    h.traffic(duration: 10.0 * 60.0, every: 0.3, maxSize: 6000)
    for _ in 0 ..< 5 {
        h.write(150_000)
        h.clock.advance(0.5)
    }
    h.clock.advance(60.0)
    let counters = h.session.counters
    c.check(h.failure == nil, "failure \(String(describing: h.failure))")
    c.check(h.echoMatches, "echo: wrote \(h.written.count), got \(h.received.count)")
    c.check(counters.upRetries > 100, "retries \(counters.upRetries)")
    c.check(counters.upDuplicates > 0 && counters.upDuplicates <= h.server.duplicates, "duplicates (an answer may be lost) \(h.server.duplicates)/\(counters.upDuplicates)")
    c.check(h.server.maxUpsInFlight <= 4 + 1, "ups in flight \(h.server.maxUpsInFlight)")
    c.check(h.server.maxPiece <= 32768 && h.server.maxPiece == 32768, "largest piece \(h.server.maxPiece)")
    c.check(h.server.maxDataHeaders <= 3 && h.server.maxHeaderChars <= 16384, "headers \(h.server.maxDataHeaders) x \(h.server.maxHeaderChars)")
    c.check(h.server.resets > 0, "up connection reset after network errors")
    c.check(h.server.problems.isEmpty, "server: \(h.server.problems.prefix(3))")
    print("  ups \(counters.ups), retries \(counters.upRetries), duplicates \(counters.upDuplicates), resets \(h.server.resets)")
}

func testAcks(_ c: Checker) {
    c.section = "acknowledgements"
    var options = FakeGateway.Options()
    options.window = 64 * 1024
    let h = Harness(options: options, seed: 51)
    h.start()
    h.clock.advance(1.0)
    h.write(1000)
    h.clock.advance(6.0)
    c.check(h.server.acked == Int64(h.received.count), "idle ack within 5 s: acked \(h.server.acked) of \(h.received.count)")
    let before = h.server.ackOnly
    // The client only receives: the server answers big ups with big downs, acks go by win/4.
    for _ in 0 ..< 8 {
        h.write(20000)
        h.clock.advance(0.2)
    }
    h.clock.advance(1.0)
    c.check(h.server.ackOnly > before, "acks without data")
    c.check(Int64(h.received.count) - h.server.acked < Int64(options.window), "unacknowledged stays under the window")
    h.clock.advance(6.0)
    c.check(h.server.acked == Int64(h.received.count), "everything acknowledged")
}

func testEnd(_ c: Checker) {
    c.section = "END"
    let h = Harness(seed: 61)
    h.start()
    h.clock.advance(1.0)
    h.server.endSession(code: 4401, reason: "revoked")
    h.clock.advance(1.0)
    c.check(h.failure == .end(code: 4401, reason: "revoked"), "failure \(String(describing: h.failure))")
    c.check(h.server.invalidated, "HTTP layer dropped")
    let requests = h.server.downRequests
    h.clock.advance(120.0)
    c.check(h.server.downRequests == requests, "no reopen after END")
}

func testOpenRefusals(_ c: Checker) {
    c.section = "open refusals"
    var options = FakeGateway.Options()
    options.openRefusals = [404]
    let refused = Harness(options: options, seed: 71)
    refused.start()
    refused.clock.advance(2.0)
    c.check(refused.failure == .refused(status: 404, error: "not found", code: nil), "404: \(String(describing: refused.failure))")

    options.openRefusals = [503, 503]
    let busy = Harness(options: options, seed: 72)
    busy.start()
    busy.clock.advance(5.0)
    c.check(busy.failure == nil && busy.openSeconds != nil, "503 twice, then open: \(String(describing: busy.failure))")
    busy.traffic(duration: 10.0, every: 1.0, maxSize: 100)
    busy.clock.advance(1.0)
    c.check(busy.echoMatches, "echo after 503")

    options.openRefusals = []
    options.silentOpen = true
    let silent = Harness(options: options, seed: 73)
    silent.start()
    silent.clock.advance(14.0)
    c.check(silent.failure == nil, "still waiting for HELLO")
    silent.clock.advance(2.0)
    c.check(silent.failure == .network("no HELLO"), "no HELLO in 15 s: \(String(describing: silent.failure))")
}

func testResumeGone(_ c: Checker) {
    c.section = "resume refused"
    let h = Harness(seed: 81)
    h.start()
    h.clock.advance(1.0)
    h.server.options.resumeStatus = 410
    h.server.breakCurrent()
    h.clock.advance(2.0)
    c.check(h.failure == .refused(status: 410, error: "no session", code: nil), "410: \(String(describing: h.failure))")
}

func testResumeRetries(_ c: Checker) {
    c.section = "resume retries"
    let h = Harness(seed: 82)
    h.start()
    h.clock.advance(1.0)
    h.server.options.resumeStatus = 503
    h.server.breakCurrent()
    h.clock.advance(10.0)
    c.check(h.failure == nil && h.session.counters.downRetries >= 3, "retrying: \(h.session.counters.downRetries)")
    h.server.options.resumeStatus = nil
    h.clock.advance(6.0)
    c.check(h.failure == nil && h.session.counters.resumes == 1, "resumed after 503s")
    h.server.options.resumeStatus = 503
    h.server.breakCurrent()
    h.clock.advance(70.0)
    c.check(h.failure == .network("resume: status 503"), "gives up after a minute: \(String(describing: h.failure))")
}

func testClose(_ c: Checker) {
    c.section = "close"
    let h = Harness(seed: 91)
    h.start()
    h.clock.advance(1.0)
    h.session.close()
    h.clock.advance(1.0)
    c.check(h.server.fins == 1, "fin=1 sent")
    c.check(h.failure == nil, "close is not a failure")
    let requests = h.server.downRequests + h.server.upRequests
    h.session.write(Data([1, 2, 3]))
    h.clock.advance(30.0)
    c.check(h.server.downRequests + h.server.upRequests == requests, "nothing after close")
}

func testWritesBeforeHello(_ c: Checker) {
    c.section = "writes before HELLO"
    var options = FakeGateway.Options()
    options.latency = 0.5
    let h = Harness(options: options, seed: 101)
    h.start(firstPacket: 40000)
    h.write(500)
    h.write(70000)
    h.clock.advance(0.1)
    c.check(h.server.upRequests == 0, "ups wait for the session id")
    h.clock.advance(10.0)
    c.check(h.failure == nil && h.echoMatches, "echo: wrote \(h.written.count), got \(h.received.count)")
    c.check(h.server.openDataBytes == 32768, "open carried 32 KiB: \(h.server.openDataBytes)")
}

testParser(checker)
testReceiver(checker)
testDataHeaders(checker)
testUpQueue(checker)
testDownState(checker)
testRotationsThroughCdn(checker)
testAckOvertakesReopen(checker)
testRotationsDirectOrder(checker)
testServerRotateFrameOnly(checker)
testBrokenStreams(checker)
testSilentStream(checker)
testLostUps(checker)
testAcks(checker)
testEnd(checker)
testOpenRefusals(checker)
testResumeGone(checker)
testResumeRetries(checker)
testClose(checker)
testWritesBeforeHello(checker)

print("\(checker.passed) of \(checker.passed + checker.failed) checks passed")
exit(checker.failed == 0 ? 0 : 1)
