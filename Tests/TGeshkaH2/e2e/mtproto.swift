import Foundation

// TGeshka e2e of the HTTP transport: the bytes MtProtoKit would write for req_pq_multi (obfuscated2 init,
// abridged), with AES-256-CTR in plain Swift (no CommonCrypto on Linux). Mirrors internal/mtp of the gateway.

struct AES256 {
    static let sbox: [UInt8] = {
        func rotl(_ x: UInt8, _ shift: UInt8) -> UInt8 {
            return (x << shift) | (x >> (8 - shift))
        }
        var sbox = [UInt8](repeating: 0, count: 256)
        var p: UInt8 = 1
        var q: UInt8 = 1
        repeat {
            p = p ^ (p << 1) ^ ((p & 0x80) != 0 ? 0x1B : 0)
            q ^= q << 1
            q ^= q << 2
            q ^= q << 4
            if (q & 0x80) != 0 {
                q ^= 0x09
            }
            let x = q ^ rotl(q, 1) ^ rotl(q, 2) ^ rotl(q, 3) ^ rotl(q, 4)
            sbox[Int(p)] = x ^ 0x63
        } while p != 1
        sbox[0] = 0x63
        return sbox
    }()

    private var roundKeys: [UInt8]

    init(key: [UInt8]) {
        precondition(key.count == 32)
        var w = key
        var rcon: UInt8 = 1
        var i = 8
        while i < 60 {
            var temp = Array(w[(i - 1) * 4 ..< i * 4])
            if i % 8 == 0 {
                temp = [temp[1], temp[2], temp[3], temp[0]].map { AES256.sbox[Int($0)] }
                temp[0] ^= rcon
                rcon = (rcon << 1) ^ ((rcon & 0x80) != 0 ? 0x1B : 0)
            } else if i % 8 == 4 {
                temp = temp.map { AES256.sbox[Int($0)] }
            }
            for j in 0 ..< 4 {
                w.append(w[(i - 8) * 4 + j] ^ temp[j])
            }
            i += 1
        }
        self.roundKeys = w
    }

    private static func xtime(_ x: UInt8) -> UInt8 {
        return (x << 1) ^ ((x & 0x80) != 0 ? 0x1B : 0)
    }

    func encryptBlock(_ input: [UInt8]) -> [UInt8] {
        var s = input
        for i in 0 ..< 16 {
            s[i] ^= self.roundKeys[i]
        }
        for round in 1 ... 14 {
            for i in 0 ..< 16 {
                s[i] = AES256.sbox[Int(s[i])]
            }
            // ShiftRows (state is column-major: s[row + 4 * column]).
            var t = s
            for row in 1 ..< 4 {
                for column in 0 ..< 4 {
                    t[row + 4 * column] = s[row + 4 * ((column + row) % 4)]
                }
            }
            s = t
            if round != 14 {
                for column in 0 ..< 4 {
                    let a0 = s[4 * column], a1 = s[4 * column + 1], a2 = s[4 * column + 2], a3 = s[4 * column + 3]
                    let all = a0 ^ a1 ^ a2 ^ a3
                    s[4 * column] = a0 ^ all ^ AES256.xtime(a0 ^ a1)
                    s[4 * column + 1] = a1 ^ all ^ AES256.xtime(a1 ^ a2)
                    s[4 * column + 2] = a2 ^ all ^ AES256.xtime(a2 ^ a3)
                    s[4 * column + 3] = a3 ^ all ^ AES256.xtime(a3 ^ a0)
                }
            }
            for i in 0 ..< 16 {
                s[i] ^= self.roundKeys[round * 16 + i]
            }
        }
        return s
    }
}

/// AES-256-CTR with a 128-bit big-endian counter, as Go's cipher.NewCTR.
struct AESCTR {
    private let aes: AES256
    private var counter: [UInt8]
    private var stream: [UInt8] = []
    private var used = 16

    init(key: [UInt8], iv: [UInt8]) {
        self.aes = AES256(key: key)
        self.counter = iv
    }

    mutating func process(_ input: [UInt8]) -> [UInt8] {
        var output = input
        for i in 0 ..< output.count {
            if self.used == 16 {
                self.stream = self.aes.encryptBlock(self.counter)
                self.used = 0
                var k = 15
                while k >= 0 {
                    self.counter[k] &+= 1
                    if self.counter[k] != 0 {
                        break
                    }
                    k -= 1
                }
            }
            output[i] ^= self.stream[self.used]
            self.used += 1
        }
        return output
    }
}

func aesSelfTest() -> Bool {
    let key = (0 ..< 32).map { UInt8($0) }
    let plain: [UInt8] = [0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff]
    let expected: [UInt8] = [0x8e, 0xa2, 0xb7, 0xca, 0x51, 0x67, 0x45, 0xbf, 0xea, 0xfc, 0x49, 0x90, 0x4b, 0x49, 0x60, 0x89]
    return AES256(key: key).encryptBlock(plain) == expected && AES256.sbox[0x53] == 0xed
}

final class MTProtoStream {
    private var enc: AESCTR
    private var dec: AESCTR
    private(set) var initBytes: [UInt8]?
    private var plain: [UInt8] = []

    init(dc: Int16) {
        var nonce = [UInt8](repeating: 0, count: 64)
        while true {
            for i in 0 ..< 64 {
                nonce[i] = UInt8.random(in: 0 ... 255)
            }
            let first = UInt32(nonce[0]) | UInt32(nonce[1]) << 8 | UInt32(nonce[2]) << 16 | UInt32(nonce[3]) << 24
            let second = UInt32(nonce[4]) | UInt32(nonce[5]) << 8 | UInt32(nonce[6]) << 16 | UInt32(nonce[7]) << 24
            if nonce[0] != 0xef && ![0x44414548, 0x54534f50, 0x20544547, 0xeeeeeeee, 0xdddddddd, 0x02010316].contains(first) && second != 0 {
                break
            }
        }
        nonce[56] = 0xef
        nonce[57] = 0xef
        nonce[58] = 0xef
        nonce[59] = 0xef
        let raw = UInt16(bitPattern: dc)
        nonce[60] = UInt8(raw & 0xff)
        nonce[61] = UInt8(raw >> 8)
        self.enc = AESCTR(key: Array(nonce[8 ..< 40]), iv: Array(nonce[40 ..< 56]))
        let reversed = Array(nonce[8 ..< 56].reversed())
        self.dec = AESCTR(key: Array(reversed[0 ..< 32]), iv: Array(reversed[32 ..< 48]))
        let encrypted = self.enc.process(nonce)
        self.initBytes = Array(nonce[0 ..< 56]) + Array(encrypted[56 ..< 64])
    }

    /// An abridged packet, encrypted; the first one carries the init.
    func packet(_ payload: [UInt8]) -> [UInt8] {
        let n = payload.count / 4
        let header: [UInt8] = n < 0x7f ? [UInt8(n)] : [0x7f, UInt8(n & 0xff), UInt8((n >> 8) & 0xff), UInt8((n >> 16) & 0xff)]
        var out = self.enc.process(header + payload)
        if let initBytes = self.initBytes {
            out = initBytes + out
            self.initBytes = nil
        }
        return out
    }

    func reqPQ() -> (bytes: [UInt8], nonce: [UInt8]) {
        let nonce = (0 ..< 16).map { _ in UInt8.random(in: 0 ... 255) }
        var msg = [UInt8](repeating: 0, count: 40)
        let now = Date().timeIntervalSince1970
        let seconds = UInt64(now)
        let fraction = UInt64((now - Double(seconds)) * 1_000_000_000.0) & ~3
        let msgId = seconds << 32 | fraction
        for i in 0 ..< 8 {
            msg[8 + i] = UInt8((msgId >> (8 * UInt64(i))) & 0xff)
        }
        msg[16] = 20
        let constructor: UInt32 = 0xbe7e8ef1
        for i in 0 ..< 4 {
            msg[20 + i] = UInt8((constructor >> (8 * UInt32(i))) & 0xff)
        }
        for i in 0 ..< 16 {
            msg[24 + i] = nonce[i]
        }
        return (self.packet(msg), nonce)
    }

    /// Decrypts incoming bytes and returns the complete packets.
    func receive(_ data: Data) -> [[UInt8]] {
        self.plain.append(contentsOf: self.dec.process([UInt8](data)))
        var packets: [[UInt8]] = []
        while !self.plain.isEmpty {
            var n = Int(self.plain[0])
            var headerSize = 1
            if n == 0x7f {
                if self.plain.count < 4 {
                    break
                }
                n = Int(self.plain[1]) | Int(self.plain[2]) << 8 | Int(self.plain[3]) << 16
                headerSize = 4
            }
            if self.plain.count < headerSize + n * 4 {
                break
            }
            packets.append(Array(self.plain[headerSize ..< headerSize + n * 4]))
            self.plain.removeFirst(headerSize + n * 4)
        }
        return packets
    }

    /// The nonce of a resPQ, nil for anything else.
    static func resPQNonce(_ packet: [UInt8]) -> [UInt8]? {
        if packet.count < 40 || packet[0 ..< 8].contains(where: { $0 != 0 }) {
            return nil
        }
        let constructor = UInt32(packet[20]) | UInt32(packet[21]) << 8 | UInt32(packet[22]) << 16 | UInt32(packet[23]) << 24
        if constructor != 0x05162463 {
            return nil
        }
        return Array(packet[24 ..< 40])
    }
}
