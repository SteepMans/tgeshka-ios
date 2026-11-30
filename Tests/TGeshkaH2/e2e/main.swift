import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// TGeshka: e2e of the HTTP transport against the real gateway (through the CDN or directly), with the app's own
// TGeshkaH2Session and URLSession layer: one session holds for a while, sends req_pq_multi to a DC every few
// seconds and checks that every resPQ comes back with its nonce, through rotations (and dropped streams with
// -drop). The Swift counterpart of `api-gateway tgcheck -transport h2 -hold`. Linux:
//   swiftc -swift-version 5 -warnings-as-errors $W/TGeshkaH2Wire.swift $W/TGeshkaH2Session.swift \
//     $W/TGeshkaH2URLSession.swift Tests/TGeshkaH2/e2e/*.swift -o h2e2e
//   ./h2e2e -url https://<cdn> -token-file <file> -client ios/0.0.0-e2e -dc 2 -hold 600 -every 2 [-drop 90] [-burst 500]

var arguments: [String: String] = [:]
var index = 1
while index < CommandLine.arguments.count {
    let name = CommandLine.arguments[index]
    if name.hasPrefix("-"), index + 1 < CommandLine.arguments.count {
        arguments[String(name.dropFirst())] = CommandLine.arguments[index + 1]
        index += 2
    } else {
        index += 1
    }
}

struct Options {
    var baseUrl: String
    var token: String
    var client: String
    var dc: Int16
    var hold: Double
    var every: Double
    var dropEvery: Double
    var burst: Int
    var rotate: Double
}

func parseOptions() -> Options? {
    guard let baseUrl = arguments["url"], let tokenFile = arguments["token-file"], let tokenData = FileManager.default.contents(atPath: tokenFile) else {
        return nil
    }
    return Options(
        baseUrl: baseUrl,
        token: String(decoding: tokenData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
        client: arguments["client"] ?? "ios/0.0.0-e2e",
        dc: Int16(arguments["dc"] ?? "2") ?? 2,
        hold: Double(arguments["hold"] ?? "300") ?? 300.0,
        every: Double(arguments["every"] ?? "2") ?? 2.0,
        dropEvery: Double(arguments["drop"] ?? "0") ?? 0.0,
        burst: Int(arguments["burst"] ?? "0") ?? 0,
        rotate: Double(arguments["rotate"] ?? "0") ?? 0.0
    )
}

final class Run {
    let queue = DispatchQueue(label: "h2e2e")
    let start = Date()
    var session: TGeshkaH2Session?
    let mtproto: MTProtoStream
    var outstanding: [(nonce: [UInt8], sent: Date)] = []
    var sent = 0
    var answered = 0
    var unexpected = 0
    var latencies: [Double] = []
    var failure: String?
    var finished = false
    var openMs: Double?

    let options: Options

    init(options: Options) {
        self.options = options
        self.mtproto = MTProtoStream(dc: options.dc)
    }

    func log(_ text: String) {
        let elapsed = Date().timeIntervalSince(self.start)
        print(String(format: "[%7.1f] ", elapsed) + text)
    }

    func begin() {
        var config = TGeshkaH2Session.Config(token: self.options.token, client: self.options.client, hint: nil)
        if self.options.rotate > 0 {
            config.rotateOverride = self.options.rotate
        }
        let http = TGeshkaH2URLSessionHttp(baseUrl: self.options.baseUrl, queue: self.queue)
        let session = TGeshkaH2Session(config: config, http: http, scheduler: TGeshkaH2DispatchScheduler(queue: self.queue))
        session.onLog = { [weak self] text in
            self?.log(text)
        }
        session.onOpen = { [weak self] seconds in
            self?.openMs = seconds * 1000.0
            self?.log(String(format: "opened in %.0f ms", seconds * 1000.0))
        }
        session.onData = { [weak self] data in
            self?.received(data)
        }
        session.onFailure = { [weak self] failure in
            self?.failure = "\(failure)"
            self?.finish()
        }
        self.session = session
        self.sendReqPQ(count: max(1, self.options.burst))
        self.tick()
        if self.options.dropEvery > 0 {
            self.scheduleDrop()
        }
        self.queue.asyncAfter(deadline: .now() + self.options.hold) { [weak self] in
            self?.drain(deadline: Date().addingTimeInterval(20.0))
        }
    }

    func sendReqPQ(count: Int) {
        var bytes: [UInt8] = []
        for _ in 0 ..< count {
            let request = self.mtproto.reqPQ()
            bytes += request.bytes
            self.outstanding.append((request.nonce, Date()))
            self.sent += 1
        }
        self.session?.write(Data(bytes))
    }

    func tick() {
        self.queue.asyncAfter(deadline: .now() + self.options.every) { [weak self] in
            guard let self = self, !self.finished, Date().timeIntervalSince(self.start) < self.options.hold else {
                return
            }
            self.sendReqPQ(count: 1)
            self.tick()
        }
    }

    func scheduleDrop() {
        self.queue.asyncAfter(deadline: .now() + self.options.dropEvery) { [weak self] in
            guard let self = self, !self.finished, Date().timeIntervalSince(self.start) < self.options.hold else {
                return
            }
            self.session?.dropCurrentStream()
            self.scheduleDrop()
        }
    }

    func received(_ data: Data) {
        for packet in self.mtproto.receive(data) {
            guard let nonce = MTProtoStream.resPQNonce(packet) else {
                self.unexpected += 1
                self.log("unexpected packet of \(packet.count) bytes")
                continue
            }
            if let position = self.outstanding.firstIndex(where: { $0.nonce == nonce }) {
                let item = self.outstanding.remove(at: position)
                if position != 0 {
                    self.log("resPQ out of order (position \(position))")
                }
                self.answered += 1
                self.latencies.append(Date().timeIntervalSince(item.sent) * 1000.0)
            } else {
                self.unexpected += 1
                self.log("resPQ with an unknown nonce")
            }
        }
    }

    func drain(deadline: Date) {
        if self.finished {
            return
        }
        if self.outstanding.isEmpty || Date() > deadline {
            self.session?.close()
            self.finish()
            return
        }
        self.queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.drain(deadline: deadline)
        }
    }

    func finish() {
        if self.finished {
            return
        }
        self.finished = true
        let counters = self.session?.counters ?? TGeshkaH2Session.Counters()
        let sorted = self.latencies.sorted()
        let median = sorted.isEmpty ? 0.0 : sorted[sorted.count / 2]
        let p90 = sorted.isEmpty ? 0.0 : sorted[min(sorted.count - 1, sorted.count * 9 / 10)]
        let seconds = Date().timeIntervalSince(self.start)
        print(String(format: "held %.0f s, open %.0f ms", seconds, self.openMs ?? -1.0))
        print("req_pq sent \(self.sent), answered \(self.answered), missing \(self.outstanding.count), unexpected \(self.unexpected)")
        print(String(format: "resPQ latency median %.0f ms, p90 %.0f ms", median, p90))
        print("opens \(counters.opens), rotations \(counters.rotations), resumes \(counters.resumes), byes \(counters.byes), ignored reopens \(counters.ignoredReopens), down retries \(counters.downRetries)")
        print("ups \(counters.ups), up retries \(counters.upRetries), duplicates \(counters.upDuplicates), acks \(counters.acks), gaps \(counters.gaps), overlap \(counters.overlapBytes) bytes")
        print("bytes up \(counters.bytesUp), down \(counters.bytesDown)")
        if let failure = self.failure {
            print("FAILURE: \(failure)")
        }
        let ok = self.failure == nil && self.outstanding.isEmpty && self.unexpected == 0 && counters.gaps == 0 && self.answered == self.sent
        print(ok ? "RESULT: OK" : "RESULT: FAIL")
        exit(ok ? 0 : 1)
    }
}

if !aesSelfTest() {
    print("FAIL: AES self test")
    exit(2)
}
guard let options = parseOptions() else {
    print("usage: h2e2e -url https://... -token-file FILE [-client ios/x] [-dc 2] [-hold 300] [-every 2] [-drop 0] [-burst 0] [-rotate 0]")
    exit(2)
}
let run = Run(options: options)
run.queue.async {
    run.begin()
}
dispatchMain()
