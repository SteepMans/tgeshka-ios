import Foundation

// TGeshka: wire format of the gateway's HTTP transport (SteepMans/api-gateway docs/tg-protocol-h2.md) and the
// parts of the client state that need no network: frames of the down stream, assembly of the down stream by
// offset, data in request headers, the queue of up pieces and the rule which down stream may ask for a reopen.
// Foundation only: Tests/TGeshkaH2 builds this file on Linux.

enum TGeshkaH2Wire {
    static let downPath = "/v2/h/down"
    static let upPath = "/v2/h/up"
    static let dataHeaderPrefix = "X-T-D"
    static let ackHeader = "X-T-Ack"
    static let dupHeader = "X-T-Dup"
    static let clientHeader = "X-TGeshka-Client"

    /// Data bytes in one request and characters in one data header, as the reference client sends them: 32 KiB in
    /// headers of 16384 characters stay well under the 64 KB request header limit of the CDN.
    static let clientData = 32 * 1024
    static let headerChars = 16384
    static let maxDataHeaders = 16

    /// The obfuscated2 init that must start the up stream.
    static let initSize = 64

    static let frameHeaderSize = 4

    /// base64url without padding (RFC 4648 section 5).
    static func base64url(_ data: Data) -> String {
        var result = data.base64EncodedString()
        while result.hasSuffix("=") {
            result.removeLast()
        }
        return String(result.map { character -> Character in
            switch character {
            case "+":
                return "-"
            case "/":
                return "_"
            default:
                return character
            }
        })
    }

    /// X-T-D0, X-T-D1, ...: one base64url string cut into pieces of at most `chunk` characters.
    static func dataHeaders(_ data: Data, chunk: Int = TGeshkaH2Wire.headerChars) -> [(name: String, value: String)] {
        let encoded = Array(base64url(data))
        var result: [(name: String, value: String)] = []
        var start = 0
        while start < encoded.count {
            let end = min(start + chunk, encoded.count)
            result.append((name: "\(dataHeaderPrefix)\(result.count)", value: String(encoded[start ..< end])))
            start = end
        }
        return result
    }

    /// Next pause of a retry loop: 0.2 s, then doubled up to `cap`.
    static func nextDelay(_ previous: Double, cap: Double) -> Double {
        return min(max(previous * 2.0, 0.2), cap)
    }
}

struct TGeshkaH2Hello: Equatable {
    var version: Int
    var sid: String
    var off: Int64
    var window: Int
    var ping: Int
    var rotate: Int
    var maxAge: Int
    var idle: Int

    private struct Raw: Decodable {
        var v: Int?
        var sid: String?
        var off: Int64?
        var win: Int?
        var ping: Int?
        var rotate: Int?
        var max: Int?
        var idle: Int?
    }

    static func parse(_ data: Data) -> TGeshkaH2Hello? {
        guard let raw = try? JSONDecoder().decode(Raw.self, from: data), let sid = raw.sid, !sid.isEmpty else {
            return nil
        }
        return TGeshkaH2Hello(version: raw.v ?? 0, sid: sid, off: raw.off ?? 0, window: raw.win ?? 0, ping: raw.ping ?? 0, rotate: raw.rotate ?? 0, maxAge: raw.max ?? 0, idle: raw.idle ?? 0)
    }
}

enum TGeshkaH2Frame: Equatable {
    case hello(TGeshkaH2Hello)
    case data(offset: Int64, bytes: Data)
    case ping(serverMs: Int64)
    case pad
    case rotate
    case bye(reason: String)
    case end(code: Int, reason: String)
    case unknown(type: UInt8)
}

enum TGeshkaH2WireError: Error, Equatable {
    case badHello
    case shortData
}

/// Cuts the body of a down stream into frames: type (1 byte), payload length (3 bytes, big endian), payload.
/// A frame that is not complete yet stays in the buffer.
struct TGeshkaH2FrameParser {
    private var buffer: [UInt8] = []
    private var start = 0

    var bufferedBytes: Int {
        return self.buffer.count - self.start
    }

    mutating func append(_ data: Data) {
        if self.start > 0 && self.start == self.buffer.count {
            self.buffer.removeAll(keepingCapacity: true)
            self.start = 0
        }
        self.buffer.append(contentsOf: data)
    }

    /// The next complete frame, nil when more bytes are needed.
    mutating func next() throws -> TGeshkaH2Frame? {
        let available = self.buffer.count - self.start
        if available < TGeshkaH2Wire.frameHeaderSize {
            self.compact()
            return nil
        }
        let type = self.buffer[self.start]
        let length = Int(self.buffer[self.start + 1]) << 16 | Int(self.buffer[self.start + 2]) << 8 | Int(self.buffer[self.start + 3])
        if available - TGeshkaH2Wire.frameHeaderSize < length {
            self.compact()
            return nil
        }
        let payloadStart = self.start + TGeshkaH2Wire.frameHeaderSize
        let payload = Data(self.buffer[payloadStart ..< payloadStart + length])
        self.start = payloadStart + length
        return try TGeshkaH2FrameParser.decode(type: type, payload: payload)
    }

    private mutating func compact() {
        if self.start > 64 * 1024 {
            self.buffer.removeFirst(self.start)
            self.start = 0
        }
    }

    static func decode(type: UInt8, payload: Data) throws -> TGeshkaH2Frame {
        let bytes = [UInt8](payload)
        switch type {
        case 1:
            guard let hello = TGeshkaH2Hello.parse(payload) else {
                throw TGeshkaH2WireError.badHello
            }
            return .hello(hello)
        case 2:
            guard bytes.count >= 8 else {
                throw TGeshkaH2WireError.shortData
            }
            return .data(offset: Int64(bitPattern: bigEndian(bytes, count: 8)), bytes: Data(bytes[8...]))
        case 3:
            return .ping(serverMs: bytes.count >= 8 ? Int64(bitPattern: bigEndian(bytes, count: 8)) : 0)
        case 4:
            return .pad
        case 5:
            return .rotate
        case 6:
            return .bye(reason: String(decoding: bytes, as: UTF8.self))
        case 7:
            guard bytes.count >= 2 else {
                return .end(code: 0, reason: "")
            }
            return .end(code: Int(bigEndian(bytes, count: 2)), reason: String(decoding: bytes[2...], as: UTF8.self))
        default:
            return .unknown(type: type)
        }
    }

    private static func bigEndian(_ bytes: [UInt8], count: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0 ..< count {
            value = value << 8 | UInt64(bytes[i])
        }
        return value
    }
}

/// The down stream as MTProto sees it: bytes in order from offset 0. Two streams of a session may overlap during
/// a rotation, so repeated bytes are dropped by offset.
struct TGeshkaH2Receiver {
    enum Outcome: Equatable {
        case fresh(Data)
        case duplicate
        case gap
    }

    /// Down bytes already handed to MTProto: the `off` of a resume and the value of X-T-Ack.
    private(set) var received: Int64 = 0

    mutating func accept(offset: Int64, bytes: Data) -> Outcome {
        if offset > self.received {
            return .gap
        }
        let end = offset + Int64(bytes.count)
        if end <= self.received {
            return .duplicate
        }
        let skip = Int(self.received - offset)
        let fresh = Data(bytes.dropFirst(skip))
        self.received = end
        return .fresh(fresh)
    }
}

/// Acknowledgements of the down stream: X-T-Ack in every up, and an ack without data when win/4 bytes are not
/// acknowledged or every 5 seconds while something is.
struct TGeshkaH2Acks {
    private(set) var acked: Int64 = 0
    var inFlight = false

    mutating func confirmed(_ value: Int64) {
        self.acked = max(self.acked, value)
    }

    func isDue(received: Int64, window: Int) -> Bool {
        return !self.inFlight && received - self.acked >= Int64(max(window / 4, 1))
    }

    func isIdleDue(received: Int64) -> Bool {
        return !self.inFlight && received > self.acked
    }
}

/// Bytes waiting to go up and the pieces in flight. A piece gets the next number `n` when it is sent and keeps
/// it (and its bytes) for every repeat; writes that come while the window is full are joined into one piece.
struct TGeshkaH2UpQueue {
    let maxInFlight: Int
    let pieceSize: Int

    private var pending: [UInt8] = []
    private var pendingStart = 0
    private(set) var nextSeq: UInt64 = 0
    private(set) var inFlight: [UInt64: Data] = [:]

    init(maxInFlight: Int, pieceSize: Int = TGeshkaH2Wire.clientData) {
        self.maxInFlight = max(1, maxInFlight)
        self.pieceSize = max(1, pieceSize)
    }

    var pendingBytes: Int {
        return self.pending.count - self.pendingStart
    }

    var isEmpty: Bool {
        return self.pendingBytes == 0 && self.inFlight.isEmpty
    }

    mutating func enqueue(_ data: Data) {
        if data.isEmpty {
            return
        }
        if self.pendingStart > 0 && self.pendingStart == self.pending.count {
            self.pending.removeAll(keepingCapacity: true)
            self.pendingStart = 0
        }
        self.pending.append(contentsOf: data)
    }

    /// The next piece to send, if the window has room.
    mutating func take() -> (seq: UInt64, data: Data)? {
        if self.inFlight.count >= self.maxInFlight || self.pendingBytes == 0 {
            return nil
        }
        let count = min(self.pieceSize, self.pendingBytes)
        let piece = Data(self.pending[self.pendingStart ..< self.pendingStart + count])
        self.pendingStart += count
        if self.pendingStart == self.pending.count {
            self.pending.removeAll(keepingCapacity: true)
            self.pendingStart = 0
        } else if self.pendingStart > 256 * 1024 {
            self.pending.removeFirst(self.pendingStart)
            self.pendingStart = 0
        }
        let seq = self.nextSeq
        self.nextSeq += 1
        self.inFlight[seq] = piece
        return (seq, piece)
    }

    mutating func accepted(_ seq: UInt64) {
        self.inFlight.removeValue(forKey: seq)
    }
}

/// Which down stream is current and whether a new one is being opened. While a new stream is being opened (the
/// request is in flight or waits for a retry), BYE, a break and ROTATE of the old stream start nothing: through
/// the CDN `BYE replaced` of the old stream comes before HELLO of the new one, and a reopen on it would replace
/// the stream that has just been opened, and so on in a circle. After HELLO the new stream is current and
/// requests of older streams are ignored.
struct TGeshkaH2DownState {
    private(set) var current: Int?
    private(set) var attempt: Int?
    private(set) var reopening = false
    private var lastId = 0

    /// Starts an open request; nil when one is already in flight.
    mutating func beginAttempt() -> Int? {
        if self.attempt != nil {
            return nil
        }
        self.lastId += 1
        self.attempt = self.lastId
        self.reopening = true
        return self.lastId
    }

    /// HELLO of a stream: it becomes current if it is the one being opened.
    mutating func helloReceived(_ id: Int) -> Bool {
        guard self.attempt == id else {
            return false
        }
        self.attempt = nil
        self.reopening = false
        self.current = id
        return true
    }

    /// The open request failed: the reopen goes on with a retry, older streams still may not start another.
    mutating func attemptFailed(_ id: Int) {
        if self.attempt == id {
            self.attempt = nil
        }
    }

    /// Whether a stream may ask for a new down stream (ROTATE, BYE, a break, the rotation timer).
    func mayReopen(from id: Int) -> Bool {
        return !self.reopening && self.current == id
    }
}
