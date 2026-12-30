import Foundation
import CryptoKit
import Accelerate
import Darwin

// MARK: - Discovered AirPlay 2 Speaker Model

struct AirPlaySpeaker: Identifiable, Equatable, Hashable {
    let id: String        // deviceID or service name
    let name: String      // e.g. "Main Bedroom"
    let host: String      // IPv4 address e.g. "192.168.0.17"
    let port: UInt16      // typically 7000
    let model: String     // e.g. "AudioAccessory5,1" (HomePod mini)

    var symbolName: String {
        let m = model.lowercased()
        if m.contains("audioaccessory5") { return "homepodmini.fill" }
        if m.contains("audioaccessory") { return "homepod.fill" }
        if m.contains("appletv") { return "appletv.fill" }
        return "hifispeaker.fill"
    }

    var subtitle: String {
        let m = model.lowercased()
        if m.contains("audioaccessory5") { return "HomePod mini · AirPlay 2" }
        if m.contains("audioaccessory") { return "HomePod · AirPlay 2" }
        if m.contains("appletv") { return "Apple TV · AirPlay 2" }
        return "AirPlay 2"
    }
}

// MARK: - Bonjour Discovery (_airplay._tcp)

final class AirPlay2Discovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var resolvingServices: Set<NetService> = []
    private var speakersByServiceName: [String: AirPlaySpeaker] = [:]
    private let localIPv4s: Set<String>

    var onSpeakersChanged: (([AirPlaySpeaker]) -> Void)?
    var onLog: ((String) -> Void)?

    override init() {
        self.localIPv4s = Self.getLocalIPv4Addresses()
        super.init()
        browser.delegate = self
    }

    func start() {
        browser.stop()
        resolvingServices.removeAll()
        speakersByServiceName.removeAll()
        browser.searchForServices(ofType: "_airplay._tcp.", inDomain: "local.")
    }

    func stop() {
        browser.stop()
        for svc in resolvingServices { svc.stop() }
        resolvingServices.removeAll()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        resolvingServices.insert(service)
        service.delegate = self
        service.resolve(withTimeout: 5.0)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        resolvingServices.remove(service)
        if speakersByServiceName.removeValue(forKey: service.name) != nil {
            notifyChanged()
        }
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let ipv4 = Self.extractIPv4(from: sender.addresses ?? []), sender.port > 0 else { return }

        var model = ""
        var deviceID = sender.name
        if let txtData = sender.txtRecordData() {
            let dict = NetService.dictionary(fromTXTRecord: txtData)
            if let md = dict["model"], let ms = String(data: md, encoding: .utf8) {
                model = ms
            }
            if let dd = dict["deviceid"], let ds = String(data: dd, encoding: .utf8), !ds.isEmpty {
                deviceID = ds
            }
        }

        // Skip this Mac's own AirPlay Receiver
        if localIPv4s.contains(ipv4) || model.lowercased().hasPrefix("mac") {
            return
        }

        let speaker = AirPlaySpeaker(
            id: deviceID,
            name: sender.name,
            host: ipv4,
            port: UInt16(sender.port),
            model: model
        )
        speakersByServiceName[sender.name] = speaker
        onLog?("Found AirPlay 2 speaker: \(speaker.name) (\(ipv4):\(sender.port), \(model))")
        notifyChanged()
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        resolvingServices.remove(sender)
    }

    private func notifyChanged() {
        let sorted = speakersByServiceName.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        DispatchQueue.main.async { [weak self] in
            self?.onSpeakersChanged?(sorted)
        }
    }

    private static func extractIPv4(from addresses: [Data]) -> String? {
        for addrData in addresses {
            let ip: String? = addrData.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return nil }
                let sa = base.assumingMemoryBound(to: sockaddr.self)
                guard sa.pointee.sa_family == sa_family_t(AF_INET) else { return nil }
                var sin = base.assumingMemoryBound(to: sockaddr_in.self).pointee
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
                return String(cString: buf)
            }
            if let ip, !ip.hasPrefix("127.") && !ip.hasPrefix("169.254.") {
                return ip
            }
        }
        return nil
    }

    static func getLocalIPv4Addresses() -> Set<String> {
        var result = Set<String>()
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            if let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) {
                var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    result.insert(String(cString: buf))
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return result
    }

    static func preferredLocalLANIPv4() -> String {
        for ip in getLocalIPv4Addresses() {
            if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") || ip.hasPrefix("172.") {
                return ip
            }
        }
        return "127.0.0.1"
    }
}

// MARK: - Zero-Allocation NEON-SIMD RFC 8439 ChaCha20-Poly1305 AEAD Sealer

/// In-place, zero-allocation ChaCha20-Poly1305 (RFC 8439) sealer optimized for the hot RTP audio loop.
/// Uses `SIMD4<UInt32>` vector instructions for ChaCha20 and 64-bit radix-2^44 arithmetic for Poly1305,
/// eliminating all per-packet `Data` allocations and Swift protocol-witness dynamic casts.
struct FastChaChaPolySealer {
    private let keyLo: SIMD4<UInt32>
    private let keyHi: SIMD4<UInt32>

    private static let constants = SIMD4<UInt32>(0x61707865, 0x3320646e, 0x79622d32, 0x6b206574)

    init(keyBytes: Data) {
        precondition(keyBytes.count == 32)
        var words = [UInt32](repeating: 0, count: 8)
        keyBytes.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            for i in 0..<8 {
                let o = i * 4
                words[i] = UInt32(p[o])
                    | (UInt32(p[o + 1]) << 8)
                    | (UInt32(p[o + 2]) << 16)
                    | (UInt32(p[o + 3]) << 24)
            }
        }
        self.keyLo = SIMD4(words[0], words[1], words[2], words[3])
        self.keyHi = SIMD4(words[4], words[5], words[6], words[7])
    }

    @inline(__always)
    private static func rotl(_ v: SIMD4<UInt32>, _ n: UInt32) -> SIMD4<UInt32> {
        (v &<< n) | (v &>> (32 &- n))
    }

    @inline(__always)
    private static func quarterRound(
        _ a: inout SIMD4<UInt32>,
        _ b: inout SIMD4<UInt32>,
        _ c: inout SIMD4<UInt32>,
        _ d: inout SIMD4<UInt32>
    ) {
        a &+= b; d ^= a; d = rotl(d, 16)
        c &+= d; b ^= c; b = rotl(b, 12)
        a &+= b; d ^= a; d = rotl(d, 8)
        c &+= d; b ^= c; b = rotl(b, 7)
    }

    @inline(__always)
    private func chachaBlock(counter: UInt32, n0: UInt32, n1: UInt32, n2: UInt32) -> (SIMD4<UInt32>, SIMD4<UInt32>, SIMD4<UInt32>, SIMD4<UInt32>) {
        let i0 = Self.constants
        let i1 = keyLo
        let i2 = keyHi
        let i3 = SIMD4<UInt32>(counter, n0, n1, n2)
        var r0 = i0
        var r1 = i1
        var r2 = i2
        var r3 = i3

        for _ in 0..<10 {
            // Column round
            Self.quarterRound(&r0, &r1, &r2, &r3)
            // Shift rows for diagonal round
            r1 = SIMD4(r1[1], r1[2], r1[3], r1[0])
            r2 = SIMD4(r2[2], r2[3], r2[0], r2[1])
            r3 = SIMD4(r3[3], r3[0], r3[1], r3[2])
            // Diagonal round
            Self.quarterRound(&r0, &r1, &r2, &r3)
            // Restore rows
            r1 = SIMD4(r1[3], r1[0], r1[1], r1[2])
            r2 = SIMD4(r2[2], r2[3], r2[0], r2[1])
            r3 = SIMD4(r3[1], r3[2], r3[3], r3[0])
        }

        return (r0 &+ i0, r1 &+ i1, r2 &+ i2, r3 &+ i3)
    }

    @inline(__always)
    private static func loadLE64(_ p: UnsafePointer<UInt8>) -> UInt64 {
        var v: UInt64 = 0
        memcpy(&v, p, 8)
        return UInt64(littleEndian: v)
    }

    @inline(__always)
    private static func storeLE64(_ v: UInt64, to p: UnsafeMutablePointer<UInt8>) {
        var le = v.littleEndian
        memcpy(p, &le, 8)
    }

    @inline(__always)
    private static func add128(_ lo: inout UInt64, _ hi: inout UInt64, prod: (high: UInt64, low: UInt64)) {
        let (s, c) = lo.addingReportingOverflow(prod.low)
        lo = s
        hi &+= prod.high &+ (c ? 1 : 0)
    }

    /// Encrypts `plaintextLen` bytes from `plaintext` into `dstCiphertext` and writes the 16-byte Poly1305 tag
    /// into `dstTag`, using 12-byte nonce `[0,0,0,0] || LE64(nonceCounter)` and `aad` (`aadLen` bytes).
    /// Zero heap allocations.
    func sealInPlace(
        plaintext: UnsafePointer<UInt8>,
        plaintextLen: Int,
        aad: UnsafePointer<UInt8>,
        aadLen: Int,
        nonceCounter: UInt64,
        dstCiphertext: UnsafeMutablePointer<UInt8>,
        dstTag: UnsafeMutablePointer<UInt8>
    ) {
        let n0: UInt32 = 0
        let n1 = UInt32(truncatingIfNeeded: nonceCounter)
        let n2 = UInt32(truncatingIfNeeded: nonceCounter >> 32)

        // 1. Poly1305 one-time key from block counter = 0 (first 32 bytes = r0 || r1)
        let (otk0, otk1, _, _) = chachaBlock(counter: 0, n0: n0, n1: n1, n2: n2)
        let t0 = (UInt64(otk0[0]) | (UInt64(otk0[1]) << 32)) & 0x0ffffffc_0fffffff
        let t1 = (UInt64(otk0[2]) | (UInt64(otk0[3]) << 32)) & 0x0ffffffc_0ffffffc
        let padLo = UInt64(otk1[0]) | (UInt64(otk1[1]) << 32)
        let padHi = UInt64(otk1[2]) | (UInt64(otk1[3]) << 32)

        let r0 = t0 & 0x0fff_ffff_ffff
        let r1 = ((t0 >> 44) | (t1 << 20)) & 0x0fff_ffff_ffff
        let r2 = (t1 >> 24) & 0x03ff_ffff_ffff
        let s1 = r1 &* 20
        let s2 = r2 &* 20

        // 2. ChaCha20 encryption (counter = 1, 2, ...)
        var offset = 0
        var counter: UInt32 = 1
        while offset + 64 <= plaintextLen {
            let (b0, b1, b2, b3) = chachaBlock(counter: counter, n0: n0, n1: n1, n2: n2)
            counter &+= 1

            let k0 = UInt64(b0[0]) | (UInt64(b0[1]) << 32)
            let k1 = UInt64(b0[2]) | (UInt64(b0[3]) << 32)
            let k2 = UInt64(b1[0]) | (UInt64(b1[1]) << 32)
            let k3 = UInt64(b1[2]) | (UInt64(b1[3]) << 32)
            let k4 = UInt64(b2[0]) | (UInt64(b2[1]) << 32)
            let k5 = UInt64(b2[2]) | (UInt64(b2[3]) << 32)
            let k6 = UInt64(b3[0]) | (UInt64(b3[1]) << 32)
            let k7 = UInt64(b3[2]) | (UInt64(b3[3]) << 32)

            let src = plaintext.advanced(by: offset)
            let dst = dstCiphertext.advanced(by: offset)
            Self.storeLE64(Self.loadLE64(src) ^ k0, to: dst)
            Self.storeLE64(Self.loadLE64(src.advanced(by: 8)) ^ k1, to: dst.advanced(by: 8))
            Self.storeLE64(Self.loadLE64(src.advanced(by: 16)) ^ k2, to: dst.advanced(by: 16))
            Self.storeLE64(Self.loadLE64(src.advanced(by: 24)) ^ k3, to: dst.advanced(by: 24))
            Self.storeLE64(Self.loadLE64(src.advanced(by: 32)) ^ k4, to: dst.advanced(by: 32))
            Self.storeLE64(Self.loadLE64(src.advanced(by: 40)) ^ k5, to: dst.advanced(by: 40))
            Self.storeLE64(Self.loadLE64(src.advanced(by: 48)) ^ k6, to: dst.advanced(by: 48))
            Self.storeLE64(Self.loadLE64(src.advanced(by: 56)) ^ k7, to: dst.advanced(by: 56))
            offset += 64
        }

        if offset < plaintextLen {
            let (b0, b1, b2, b3) = chachaBlock(counter: counter, n0: n0, n1: n1, n2: n2)
            var ks = (
                b0[0].littleEndian, b0[1].littleEndian, b0[2].littleEndian, b0[3].littleEndian,
                b1[0].littleEndian, b1[1].littleEndian, b1[2].littleEndian, b1[3].littleEndian,
                b2[0].littleEndian, b2[1].littleEndian, b2[2].littleEndian, b2[3].littleEndian,
                b3[0].littleEndian, b3[1].littleEndian, b3[2].littleEndian, b3[3].littleEndian
            )
            let rem = plaintextLen - offset
            withUnsafeBytes(of: &ks) { raw in
                let kp = raw.bindMemory(to: UInt8.self)
                for i in 0..<rem {
                    dstCiphertext[offset + i] = plaintext[offset + i] ^ kp[i]
                }
            }
        }

        // 3. Poly1305 MAC over AAD || pad16(AAD) || ciphertext || pad16(ciphertext) || LE64(aadLen) || LE64(ctLen)
        var h0: UInt64 = 0
        var h1: UInt64 = 0
        var h2: UInt64 = 0

        @inline(__always)
        func polyBlock(_ m0: UInt64, _ m1: UInt64) {
            h0 &+= m0 & 0x0fff_ffff_ffff
            h1 &+= ((m0 >> 44) | (m1 << 20)) & 0x0fff_ffff_ffff
            h2 &+= (m1 >> 24) | (1 << 40)

            var d0Lo: UInt64 = 0; var d0Hi: UInt64 = 0
            Self.add128(&d0Lo, &d0Hi, prod: h0.multipliedFullWidth(by: r0))
            Self.add128(&d0Lo, &d0Hi, prod: h1.multipliedFullWidth(by: s2))
            Self.add128(&d0Lo, &d0Hi, prod: h2.multipliedFullWidth(by: s1))

            var d1Lo: UInt64 = 0; var d1Hi: UInt64 = 0
            Self.add128(&d1Lo, &d1Hi, prod: h0.multipliedFullWidth(by: r1))
            Self.add128(&d1Lo, &d1Hi, prod: h1.multipliedFullWidth(by: r0))
            Self.add128(&d1Lo, &d1Hi, prod: h2.multipliedFullWidth(by: s2))

            var d2Lo: UInt64 = 0; var d2Hi: UInt64 = 0
            Self.add128(&d2Lo, &d2Hi, prod: h0.multipliedFullWidth(by: r2))
            Self.add128(&d2Lo, &d2Hi, prod: h1.multipliedFullWidth(by: r1))
            Self.add128(&d2Lo, &d2Hi, prod: h2.multipliedFullWidth(by: r0))

            // Carry propagation across 44 / 44 / 42-bit limbs
            let c0 = (d0Lo >> 44) | (d0Hi << 20)
            h0 = d0Lo & 0x0fff_ffff_ffff

            let (d1s, d1c) = d1Lo.addingReportingOverflow(c0)
            d1Lo = d1s
            d1Hi &+= (d1c ? 1 : 0)
            let c1 = (d1Lo >> 44) | (d1Hi << 20)
            h1 = d1Lo & 0x0fff_ffff_ffff

            let (d2s, d2c) = d2Lo.addingReportingOverflow(c1)
            d2Lo = d2s
            d2Hi &+= (d2c ? 1 : 0)
            let c2 = (d2Lo >> 42) | (d2Hi << 22)
            h2 = d2Lo & 0x03ff_ffff_ffff

            h0 &+= c2 &* 5
            let c3 = h0 >> 44
            h0 &= 0x0fff_ffff_ffff
            h1 &+= c3
        }

        // Feed AAD (padded to 16-byte boundary)
        var pos = 0
        while pos + 16 <= aadLen {
            polyBlock(Self.loadLE64(aad.advanced(by: pos)), Self.loadLE64(aad.advanced(by: pos + 8)))
            pos += 16
        }
        if pos < aadLen {
            var block = (UInt64(0), UInt64(0))
            withUnsafeMutableBytes(of: &block) { dst in
                _ = memcpy(dst.baseAddress!, aad.advanced(by: pos), aadLen - pos)
            }
            polyBlock(UInt64(littleEndian: block.0), UInt64(littleEndian: block.1))
        }

        // Feed Ciphertext (padded to 16-byte boundary)
        pos = 0
        while pos + 16 <= plaintextLen {
            polyBlock(Self.loadLE64(dstCiphertext.advanced(by: pos)), Self.loadLE64(dstCiphertext.advanced(by: pos + 8)))
            pos += 16
        }
        if pos < plaintextLen {
            var block = (UInt64(0), UInt64(0))
            withUnsafeMutableBytes(of: &block) { dst in
                _ = memcpy(dst.baseAddress!, dstCiphertext.advanced(by: pos), plaintextLen - pos)
            }
            polyBlock(UInt64(littleEndian: block.0), UInt64(littleEndian: block.1))
        }

        // Feed lengths block
        polyBlock(UInt64(aadLen), UInt64(plaintextLen))

        // Final carry & conditional reduction mod (2^130 - 5)
        var c = h1 >> 44; h1 &= 0x0fff_ffff_ffff
        h2 &+= c; c = h2 >> 42; h2 &= 0x03ff_ffff_ffff
        h0 &+= c &* 5; c = h0 >> 44; h0 &= 0x0fff_ffff_ffff
        h1 &+= c; c = h1 >> 44; h1 &= 0x0fff_ffff_ffff
        h2 &+= c; c = h2 >> 42; h2 &= 0x03ff_ffff_ffff
        h0 &+= c &* 5; c = h0 >> 44; h0 &= 0x0fff_ffff_ffff
        h1 &+= c

        var g0 = h0 &+ 5; c = g0 >> 44; g0 &= 0x0fff_ffff_ffff
        var g1 = h1 &+ c; c = g1 >> 44; g1 &= 0x0fff_ffff_ffff
        let g2 = h2 &+ c &- (UInt64(1) << 42)

        // If g2 did NOT underflow (bit 63 == 0), h + 5 >= 2^130 -> select g; else select h
        let mask = (g2 >> 63) &- 1
        h0 = (h0 & ~mask) | (g0 & mask)
        h1 = (h1 & ~mask) | (g1 & mask)
        h2 = (h2 & ~mask) | (g2 & mask)

        let f0 = h0 | (h1 << 44)
        let f1 = (h1 >> 20) | (h2 << 24)
        let (tagLo, carry) = f0.addingReportingOverflow(padLo)
        let tagHi = f1 &+ padHi &+ (carry ? 1 : 0)

        Self.storeLE64(tagLo, to: dstTag)
        Self.storeLE64(tagHi, to: dstTag.advanced(by: 8))
    }
}

// MARK: - Zero-Allocation Pre-Allocated RTP Packet Backlog Ring

/// Fixed 1024-slot circular slab storing encrypted 1444-byte AirPlay 2 RTP packets for 0x55 retransmits.
/// Reference-counted so pacer & retransmit threads stay memory-safe across disconnect.
private final class PacketBacklogRing: @unchecked Sendable {
    static let capacity = 1024
    static let mask = 1023
    static let packetSize = AirPlay2Streamer.packetByteSize

    private let lock = UnfairLock()
    private let slab: UnsafeMutablePointer<UInt8>
    private let seqs: UnsafeMutablePointer<UInt16>
    private let valid: UnsafeMutablePointer<Bool>

    init() {
        slab = .allocate(capacity: Self.capacity * Self.packetSize)
        seqs = .allocate(capacity: Self.capacity)
        valid = .allocate(capacity: Self.capacity)
        seqs.initialize(repeating: 0, count: Self.capacity)
        valid.initialize(repeating: false, count: Self.capacity)
    }

    deinit {
        slab.deallocate()
        seqs.deallocate()
        valid.deallocate()
    }

    /// Returns a writable pointer to the slot for `seq` (pacer thread is the sole writer).
    @inline(__always)
    func writableSlot(for seq: UInt16) -> UnsafeMutablePointer<UInt8> {
        slab.advanced(by: Int(seq & UInt16(Self.mask)) * Self.packetSize)
    }

    @inline(__always)
    func markCommitted(seq: UInt16) {
        let idx = Int(seq & UInt16(Self.mask))
        lock.lock()
        seqs[idx] = seq
        valid[idx] = true
        lock.unlock()
    }

    func copyPacket(seq: UInt16, into dst: UnsafeMutablePointer<UInt8>) -> Bool {
        let idx = Int(seq & UInt16(Self.mask))
        lock.lock()
        let ok = valid[idx] && seqs[idx] == seq
        if ok {
            memcpy(dst, slab.advanced(by: idx * Self.packetSize), Self.packetSize)
        }
        lock.unlock()
        return ok
    }
}

// MARK: - 3072-bit Montgomery Arithmetic for HAP SRP-6a (RFC 5054)

private struct SRPBigMod {
    static let rfc5054Hex =
        "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74" +
        "020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F1437" +
        "4FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED" +
        "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF05" +
        "98DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB" +
        "9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B" +
        "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF695581718" +
        "3995497CEA956AE515D2261898FA051015728E5A8AAAC42DAD33170D04507A33" +
        "A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7" +
        "ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864" +
        "D87602733EC86A64521F2B18177B200CBBE117577A615D6C770988C0BAD946E2" +
        "08E24FA074E5AB3143DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF"

    static let shared = SRPBigMod()
    static let L = 48 // 3072 bits

    let modBytes: Data
    let mod: [UInt64]
    let n0Inv: UInt64
    let r2: [UInt64]

    init() {
        let nb = Self.hexToData(Self.rfc5054Hex)
        self.modBytes = nb
        let m = Self.fromBE(nb, limbs: Self.L)
        self.mod = m
        var inv: UInt64 = 1
        for _ in 0..<6 { inv = inv &* (2 &- m[0] &* inv) }
        self.n0Inv = 0 &- inv
        var acc = [UInt64](repeating: 0, count: Self.L)
        acc[0] = 1
        for _ in 0..<(Self.L * 128) { Self.doubleMod(&acc, mod: m) }
        self.r2 = acc
    }

    static func hexToData(_ hex: String) -> Data {
        var d = Data(capacity: hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            d.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        return d
    }

    static func fromBE(_ data: Data, limbs: Int) -> [UInt64] {
        let b = Array(data)
        var o = [UInt64](repeating: 0, count: limbs)
        let n = b.count
        for i in 0..<limbs {
            let e = n - i * 8
            if e <= 0 { break }
            var v: UInt64 = 0
            for j in max(0, e - 8)..<e { v = (v << 8) | UInt64(b[j]) }
            o[i] = v
        }
        return o
    }

    static func toBE(_ a: [UInt64], trim: Bool) -> Data {
        var o = [UInt8]()
        o.reserveCapacity(a.count * 8)
        for w in a.reversed() {
            for s in stride(from: 56, through: 0, by: -8) {
                o.append(UInt8((w >> s) & 0xFF))
            }
        }
        if trim {
            var i = 0
            while i < o.count && o[i] == 0 { i += 1 }
            return Data(o[i...])
        }
        return Data(o)
    }

    static func ge(_ a: [UInt64], _ b: [UInt64]) -> Bool {
        for i in stride(from: L - 1, through: 0, by: -1) {
            if a[i] != b[i] { return a[i] > b[i] }
        }
        return true
    }

    static func subIP(_ a: inout [UInt64], _ b: [UInt64]) {
        var br: UInt64 = 0
        for i in 0..<L {
            let (d1, b1) = a[i].subtractingReportingOverflow(b[i])
            let (d2, b2) = d1.subtractingReportingOverflow(br)
            a[i] = d2
            br = (b1 ? 1 : 0) + (b2 ? 1 : 0)
        }
    }

    static func doubleMod(_ a: inout [UInt64], mod: [UInt64]) {
        var c: UInt64 = 0
        for i in 0..<L {
            let n = a[i] >> 63
            a[i] = (a[i] << 1) | c
            c = n
        }
        if c != 0 || ge(a, mod) { subIP(&a, mod) }
    }

    func subMod(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var r = a
        if !Self.ge(a, b) {
            var c: UInt64 = 0
            for i in 0..<Self.L {
                let (s1, c1) = r[i].addingReportingOverflow(mod[i])
                let (s2, c2) = s1.addingReportingOverflow(c)
                r[i] = s2
                c = (c1 ? 1 : 0) + (c2 ? 1 : 0)
            }
            var br: UInt64 = 0
            for i in 0..<Self.L {
                let (d1, b1) = r[i].subtractingReportingOverflow(b[i])
                let (d2, b2) = d1.subtractingReportingOverflow(br)
                r[i] = d2
                br = (b1 ? 1 : 0) + (b2 ? 1 : 0)
            }
            return r
        }
        Self.subIP(&r, b)
        return r
    }

    func montMul(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var t = [UInt64](repeating: 0, count: Self.L + 2)
        for i in 0..<Self.L {
            var c: UInt64 = 0
            let ai = a[i]
            for j in 0..<Self.L {
                let p = ai.multipliedFullWidth(by: b[j])
                let (s1, c1) = t[j].addingReportingOverflow(p.low)
                let (s2, c2) = s1.addingReportingOverflow(c)
                t[j] = s2
                c = p.high &+ (c1 ? 1 : 0) &+ (c2 ? 1 : 0)
            }
            let (s3, c3) = t[Self.L].addingReportingOverflow(c)
            t[Self.L] = s3
            t[Self.L + 1] = c3 ? 1 : 0

            let m = t[0] &* n0Inv
            let p0 = m.multipliedFullWidth(by: mod[0])
            let (_, c0) = t[0].addingReportingOverflow(p0.low)
            c = p0.high &+ (c0 ? 1 : 0)

            for j in 1..<Self.L {
                let p = m.multipliedFullWidth(by: mod[j])
                let (s1, c1) = t[j].addingReportingOverflow(p.low)
                let (s2, c2) = s1.addingReportingOverflow(c)
                t[j - 1] = s2
                c = p.high &+ (c1 ? 1 : 0) &+ (c2 ? 1 : 0)
            }
            let (s4, c4) = t[Self.L].addingReportingOverflow(c)
            t[Self.L - 1] = s4
            t[Self.L] = t[Self.L + 1] &+ (c4 ? 1 : 0)
            t[Self.L + 1] = 0
        }
        var res = Array(t[0..<Self.L])
        if t[Self.L] != 0 || Self.ge(res, mod) { Self.subIP(&res, mod) }
        return res
    }

    func mulMod(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var one = [UInt64](repeating: 0, count: Self.L)
        one[0] = 1
        return montMul(montMul(montMul(a, r2), montMul(b, r2)), one)
    }

    func modPow(_ base: [UInt64], expBE: Data) -> [UInt64] {
        var one = [UInt64](repeating: 0, count: Self.L)
        one[0] = 1
        var acc = montMul(one, r2)
        let bm = montMul(base, r2)
        for byte in expBE {
            for bit in stride(from: 7, through: 0, by: -1) {
                acc = montMul(acc, acc)
                if (byte >> bit) & 1 == 1 { acc = montMul(acc, bm) }
            }
        }
        return montMul(acc, one)
    }
}

// MARK: - Encrypted HAP RTSP / Event TCP Channel

private final class HAPTCPChannel {
    private var fd: Int32 = -1
    private let ioLock = NSLock()
    var writeKey: SymmetricKey?
    var readKey: SymmetricKey?
    private var writeNonce: UInt64 = 0
    private var readNonce: UInt64 = 0
    private var readBuf = Data()
    private var cseq: Int = 0
    let sessionID: String

    init(host: String, port: UInt16, timeoutSec: Int = 4, sessionID: String = UUID().uuidString.lowercased()) throws {
        self.sessionID = sessionID
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else {
            throw NSError(domain: "AirPlay2", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Socket creation failed"])
        }
        var noSigPipe: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var noDelay: Int32 = 1
        setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))
        if timeoutSec > 0 {
            var tv = timeval(tv_sec: timeoutSec, tv_usec: 0)
            setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            Darwin.close(s)
            throw NSError(domain: "AirPlay2", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid IPv4: \(host)"])
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            let e = errno
            Darwin.close(s)
            throw NSError(domain: "AirPlay2", code: Int(e), userInfo: [NSLocalizedDescriptionKey: "Connect to \(host):\(port) failed (errno \(e))"])
        }
        self.fd = s
    }

    deinit { close() }

    func close() {
        ioLock.lock()
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
            fd = -1
        }
        ioLock.unlock()
    }

    private func makeNonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var b = Data([0, 0, 0, 0])
        var le = counter.littleEndian
        withUnsafeBytes(of: &le) { b.append(contentsOf: $0) }
        return try! ChaChaPoly.Nonce(data: b)
    }

    private func sendRawLocked(_ data: Data) -> Bool {
        guard fd >= 0 else { return false }
        return data.withUnsafeBytes { ptr in
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, ptr.baseAddress!.advanced(by: sent), data.count - sent, 0)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    private func recvExactLocked(_ count: Int) -> Data {
        guard fd >= 0 else { return Data() }
        var out = Data(capacity: count)
        var buf = [UInt8](repeating: 0, count: 4096)
        while out.count < count {
            let n = Darwin.recv(fd, &buf, min(buf.count, count - out.count), 0)
            if n <= 0 { break }
            out.append(contentsOf: buf[0..<n])
        }
        return out
    }

    private func sendLocked(_ plain: Data) throws {
        guard let wk = writeKey else {
            if !sendRawLocked(plain) {
                throw NSError(domain: "AirPlay2", code: -2, userInfo: [NSLocalizedDescriptionKey: "Socket write failed"])
            }
            return
        }
        var off = 0
        while off < plain.count {
            let n = min(1024, plain.count - off)
            let chunk = plain[plain.index(plain.startIndex, offsetBy: off)..<plain.index(plain.startIndex, offsetBy: off + n)]
            let aad = Data([UInt8(n & 0xFF), UInt8((n >> 8) & 0xFF)])
            let sealed = try ChaChaPoly.seal(chunk, using: wk, nonce: makeNonce(writeNonce), authenticating: aad)
            writeNonce += 1
            var frame = Data(capacity: 2 + n + 16)
            frame.append(aad)
            frame.append(sealed.ciphertext)
            frame.append(sealed.tag)
            if !sendRawLocked(frame) {
                throw NSError(domain: "AirPlay2", code: -2, userInfo: [NSLocalizedDescriptionKey: "Encrypted socket write failed"])
            }
            off += n
        }
    }

    func sendPlain(_ data: Data) throws {
        ioLock.lock()
        defer { ioLock.unlock() }
        try sendLocked(data)
    }

    func readPlainChunk() -> Data {
        ioLock.lock()
        defer { ioLock.unlock() }
        return readPlainLocked()
    }

    private func readPlainLocked() -> Data {
        guard fd >= 0 else { return Data() }
        guard let rk = readKey else {
            var buf = [UInt8](repeating: 0, count: 8192)
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            return n > 0 ? Data(buf[0..<n]) : Data()
        }
        let lb = recvExactLocked(2)
        guard lb.count == 2 else { return Data() }
        let len = Int(lb[0]) | (Int(lb[1]) << 8)
        let body = recvExactLocked(len + 16)
        guard body.count == len + 16 else { return Data() }
        do {
            let box = try ChaChaPoly.SealedBox(nonce: makeNonce(readNonce), ciphertext: body.prefix(len), tag: body.suffix(16))
            readNonce += 1
            return try ChaChaPoly.open(box, using: rk, authenticating: lb)
        } catch {
            return Data()
        }
    }

    func request(
        _ method: String,
        _ uri: String,
        headers: [(String, String)] = [],
        body: Data = Data()
    ) throws -> (statusCode: Int, statusLine: String, body: Data) {
        ioLock.lock()
        defer { ioLock.unlock() }

        cseq += 1
        var s = "\(method) \(uri) RTSP/1.0\r\n"
        s += "CSeq: \(cseq)\r\n"
        s += "User-Agent: AirPlay/550.10\r\n"
        s += "X-Apple-ProtocolVersion: 1\r\n"
        s += "X-Apple-Session-ID: \(sessionID)\r\n"
        s += "X-Apple-Stream-ID: 1\r\n"
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        if !body.isEmpty { s += "Content-Length: \(body.count)\r\n" }
        s += "\r\n"

        var reqData = Data(s.utf8)
        reqData.append(body)
        try sendLocked(reqData)

        let sep = Data("\r\n\r\n".utf8)
        while readBuf.range(of: sep) == nil {
            let chunk = readPlainLocked()
            if chunk.isEmpty {
                throw NSError(domain: "AirPlay2", code: -3, userInfo: [NSLocalizedDescriptionKey: "Connection closed during \(method) \(uri)"])
            }
            readBuf.append(chunk)
        }

        guard let r = readBuf.range(of: sep) else {
            throw NSError(domain: "AirPlay2", code: -4, userInfo: [NSLocalizedDescriptionKey: "Malformed RTSP response"])
        }
        let head = String(data: readBuf[readBuf.startIndex..<r.lowerBound], encoding: .utf8) ?? ""
        readBuf = Data(readBuf[r.upperBound...])

        let lines = head.components(separatedBy: "\r\n")
        let statusLine = lines.first ?? ""
        let parts = statusLine.split(separator: " ")
        let statusCode = parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0

        var contentLen = 0
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("content-length:") {
                let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                contentLen = Int(val) ?? 0
            }
        }
        while readBuf.count < contentLen {
            let chunk = readPlainLocked()
            if chunk.isEmpty { break }
            readBuf.append(chunk)
        }
        let respBody = Data(readBuf.prefix(contentLen))
        readBuf = Data(readBuf.dropFirst(min(contentLen, readBuf.count)))
        return (statusCode, statusLine, respBody)
    }
}

// MARK: - Direct AirPlay 2 Realtime Audio Streamer (Zero-Alloc, Micro-Burst, E-Core Friendly)

final class AirPlay2Streamer: @unchecked Sendable {
    static let sampleRate: Double = 44100.0
    static let framesPerPacket: Int = 352 // 7.98186 ms per UDP packet
    static let pcmBytesPerPacket: Int = framesPerPacket * 4 // 1408 bytes S16BE stereo
    static let packetByteSize: Int = 12 + pcmBytesPerPacket + 16 + 8 // 1444 bytes
    /// Pacing 4 packets (~31.9 ms) per wakeup cuts wakeups 4x (125 Hz -> 31 Hz) while staying <4% of HomePod's 800 ms buffer.
    static let burstPackets: Int = 4

    private let stateLock = UnfairLock()
    private var isRunning = false
    private var currentSpeaker: AirPlaySpeaker?

    private var rtsp: HAPTCPChannel?
    private var eventChannel: HAPTCPChannel?
    private var timingFD: Int32 = -1
    private var controlFD: Int32 = -1
    private var audioFD: Int32 = -1

    private var remoteDataPort: UInt16 = 0
    private var remoteControlPort: UInt16 = 0
    private var remoteHost: String = ""
    private var rtspURI: String = ""
    private var sessionIDNum: UInt32 = 0
    private var audioCipher: FastChaChaPolySealer?
    private var audioNonceCounter: UInt64 = 0

    private var rtpSeq: UInt16 = 0
    private var startTS: UInt64 = 0
    private var headTS: UInt64 = 0
    private var latencySamples: UInt64 = 35280 // ~0.80s (safely within 11025..88200)

    private var backlogRing: PacketBacklogRing?

    // Pending volume updates (coalesced on low-priority utility queue)
    private let volumeQueue = DispatchQueue(label: "com.fastspot.ap2.volume", qos: .utility)
    private var pendingVolumeDB: Float?
    private var volumeDispatchScheduled = false

    /// Called on the E-core pacer thread to pull `frameCount` (1408 = 4x352) stereo Float32 interleaved samples at 44100 Hz.
    /// Returns `true` if any non-silent audio (or EQ ring-out) was written to `outPtr`.
    var onPullAudio: ((UnsafeMutablePointer<Float>, Int) -> Bool)?
    var onStateChange: ((Bool, String) -> Void)?
    var onUnexpectedDisconnect: ((AirPlaySpeaker, String) -> Void)?
    var onLog: ((String) -> Void)?

    var connectedSpeaker: AirPlaySpeaker? {
        stateLock.lock()
        let sp = isRunning ? currentSpeaker : nil
        stateLock.unlock()
        return sp
    }

    func setLatencySeconds(_ seconds: Double) {
        let clamped = max(0.35, min(1.8, seconds))
        stateLock.lock()
        latencySamples = UInt64(clamped * Self.sampleRate)
        stateLock.unlock()
    }

    /// Connects, performs HAP transient pairing, sets up Stream Type 96 (PCM 44.1 kHz), and starts realtime streaming.
    func connect(to speaker: AirPlaySpeaker, initialVolumePercent: Float) throws {
        disconnect()

        onLog?("Connecting to \(speaker.name) (\(speaker.host):\(speaker.port))…")

        let (tFD, tPort) = try Self.bindUDP()
        let (cFD, cPort) = try Self.bindUDP()
        let (aFD, _) = try Self.bindUDP()
        let ring = PacketBacklogRing()

        stateLock.lock()
        timingFD = tFD
        controlFD = cFD
        audioFD = aFD
        backlogRing = ring
        remoteHost = speaker.host
        currentSpeaker = speaker
        isRunning = true
        stateLock.unlock()

        // Start NTP timing responder BEFORE Phase 1 SETUP (HomePod probes NTP immediately during Phase 2!)
        startTimingResponder(fd: tFD)

        do {
            let chan = try HAPTCPChannel(host: speaker.host, port: speaker.port, timeoutSec: 5)
            let sharedSecret = try performTransientPairing(on: chan)

            // Upgrade RTSP channel to ChaCha20-Poly1305
            let ikm = SymmetricKey(data: sharedSecret)
            let ctrlSalt = Data("Control-Salt".utf8)
            chan.writeKey = HKDF<SHA512>.deriveKey(
                inputKeyMaterial: ikm,
                salt: ctrlSalt,
                info: Data("Control-Write-Encryption-Key".utf8),
                outputByteCount: 32
            )
            chan.readKey = HKDF<SHA512>.deriveKey(
                inputKeyMaterial: ikm,
                salt: ctrlSalt,
                info: Data("Control-Read-Encryption-Key".utf8),
                outputByteCount: 32
            )

            let localIP = AirPlay2Discovery.preferredLocalLANIPv4()
            let sid = UInt32.random(in: 100_000...999_999_999)
            let uri = "rtsp://\(localIP)/\(sid)"
            let commonHeaders = [
                ("Content-Type", "application/x-apple-binary-plist"),
                ("DACP-ID", "1234567890ABCDEF"),
                ("Active-Remote", "1234567890")
            ]

            // 2. Phase 1 SETUP (Session + NTP Timing)
            let p1Dict: [String: Any] = [
                "deviceID": "AA:BB:CC:DD:EE:FF",
                "sessionUUID": UUID().uuidString.uppercased(),
                "timingPort": Int(tPort),
                "timingProtocol": "NTP",
                "isMultiSelectAirPlay": true,
                "groupContainsGroupLeader": false,
                "macAddress": "AA:BB:CC:DD:EE:FF",
                "model": "Mac15,12",
                "name": "FastSpot",
                "osBuildVersion": "24A335",
                "osName": "Mac OS X",
                "osVersion": "15.0",
                "senderSupportsRelay": false,
                "sourceVersion": "690.7.1",
                "statsCollectionEnabled": false
            ]
            let p1Body = try PropertyListSerialization.data(fromPropertyList: p1Dict, format: .binary, options: 0)
            let p1Resp = try chan.request("SETUP", uri, headers: commonHeaders, body: p1Body)
            guard p1Resp.statusCode == 200 else {
                throw NSError(domain: "AirPlay2", code: p1Resp.statusCode, userInfo: [NSLocalizedDescriptionKey: "SETUP Phase 1 failed: \(p1Resp.statusLine)"])
            }
            let p1Plist = (try? PropertyListSerialization.propertyList(from: p1Resp.body, format: nil)) as? [String: Any] ?? [:]

            // 3. Connect encrypted Event TCP channel (required before Phase 2)
            let eventsSalt = Data("Events-Salt".utf8)
            let evWriteKey = HKDF<SHA512>.deriveKey(
                inputKeyMaterial: ikm,
                salt: eventsSalt,
                info: Data("Events-Write-Encryption-Key".utf8),
                outputByteCount: 32
            )
            let evReadKey = HKDF<SHA512>.deriveKey(
                inputKeyMaterial: ikm,
                salt: eventsSalt,
                info: Data("Events-Read-Encryption-Key".utf8),
                outputByteCount: 32
            )

            if let evPort = p1Plist["eventPort"] as? Int, evPort > 0 {
                let evChan = try HAPTCPChannel(host: speaker.host, port: UInt16(evPort), timeoutSec: 0, sessionID: chan.sessionID)
                // Event channel direction is reversed relative to Control
                evChan.writeKey = evReadKey
                evChan.readKey = evWriteKey
                stateLock.lock()
                eventChannel = evChan
                stateLock.unlock()
                startEventDrain(evChan)
            }

            // 4. Phase 2 SETUP (Realtime Audio Type 96, Raw 16-bit 44.1 kHz Stereo PCM)
            let shkData = evWriteKey.withUnsafeBytes { Data($0) }
            let p2Dict: [String: Any] = [
                "streams": [[
                    "audioFormat": 0x800,
                    "audioMode": "default",
                    "controlPort": Int(cPort),
                    "ct": 1, // Uncompressed PCM (S16BE)
                    "isMedia": true,
                    "latencyMax": 88200,
                    "latencyMin": 11025,
                    "shk": shkData,
                    "spf": Self.framesPerPacket,
                    "sr": Int(Self.sampleRate),
                    "type": 0x60,
                    "supportsDynamicStreamID": false,
                    "streamConnectionID": Int(sid)
                ]]
            ]
            let p2Body = try PropertyListSerialization.data(fromPropertyList: p2Dict, format: .binary, options: 0)
            let p2Resp = try chan.request("SETUP", uri, headers: commonHeaders, body: p2Body)
            guard p2Resp.statusCode == 200 else {
                throw NSError(domain: "AirPlay2", code: p2Resp.statusCode, userInfo: [NSLocalizedDescriptionKey: "SETUP Phase 2 failed: \(p2Resp.statusLine)"])
            }
            guard
                let p2Plist = (try? PropertyListSerialization.propertyList(from: p2Resp.body, format: nil)) as? [String: Any],
                let streams = p2Plist["streams"] as? [[String: Any]],
                let firstStream = streams.first,
                let dPort = firstStream["dataPort"] as? Int,
                let rCPort = firstStream["controlPort"] as? Int
            else {
                throw NSError(domain: "AirPlay2", code: -5, userInfo: [NSLocalizedDescriptionKey: "Missing dataPort/controlPort in SETUP Phase 2"])
            }

            // Connect audio UDP socket ONCE so the kernel caches the route & skips per-packet route lookups
            var audioDest = Self.makeSockaddr(host: speaker.host, port: UInt16(dPort))
            let connRC = withUnsafePointer(to: &audioDest) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(aFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connRC == 0 else {
                throw NSError(domain: "AirPlay2", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "UDP connect to audio port failed (\(errno))"])
            }

            // 5. Initialize RTP timeline
            let initSeq = UInt16.random(in: 1...65000)
            let initStartTS = Self.ntpToTS(Self.ntpNow(), rate: Self.sampleRate)
            let cipher = FastChaChaPolySealer(keyBytes: shkData)

            stateLock.lock()
            rtsp = chan
            rtspURI = uri
            sessionIDNum = sid
            remoteDataPort = UInt16(dPort)
            remoteControlPort = UInt16(rCPort)
            audioCipher = cipher
            audioNonceCounter = 0
            rtpSeq = initSeq
            startTS = initStartTS
            headTS = initStartTS
            let initRtpTime = UInt32(truncatingIfNeeded: latencySamples)
            stateLock.unlock()

            // 6. RECORD + FLUSH + initial volume
            let recResp = try chan.request("RECORD", uri)
            guard recResp.statusCode == 200 else {
                throw NSError(domain: "AirPlay2", code: recResp.statusCode, userInfo: [NSLocalizedDescriptionKey: "RECORD failed: \(recResp.statusLine)"])
            }
            _ = try? chan.request("FLUSH", uri, headers: [
                ("Range", "npt=0-"),
                ("RTP-Info", "seq=\(initSeq);rtptime=\(initRtpTime)")
            ])

            let initDB = Self.percentToDB(initialVolumePercent)
            let volStr = String(format: "volume: %.6f\r\n", locale: Locale(identifier: "en_US_POSIX"), initDB)
            _ = try? chan.request(
                "SET_PARAMETER",
                uri,
                headers: [("Content-Type", "text/parameters")],
                body: Data(volStr.utf8)
            )

            onLog?("AirPlay 2 connected to \(speaker.name) (dataPort=\(dPort), ctrlPort=\(rCPort))")
            onStateChange?(true, speaker.name)

            // 7. Start E-core-friendly background loops
            startControlLoops(fd: cFD, remoteHost: speaker.host, remotePort: UInt16(rCPort), backlog: ring)
            startFeedbackLoop()
            startAudioPacer(fd: aFD, cipher: cipher, backlog: ring)
        } catch {
            disconnect()
            throw error
        }
    }

    func disconnect() {
        stateLock.lock()
        let wasRunning = isRunning
        isRunning = false
        let chan = rtsp
        let ev = eventChannel
        let uri = rtspURI
        let tFD = timingFD
        let cFD = controlFD
        let aFD = audioFD
        rtsp = nil
        eventChannel = nil
        timingFD = -1
        controlFD = -1
        audioFD = -1
        audioCipher = nil
        backlogRing = nil
        currentSpeaker = nil
        stateLock.unlock()

        if let chan, !uri.isEmpty {
            _ = try? chan.request("TEARDOWN", uri)
        }
        chan?.close()
        ev?.close()
        if tFD >= 0 { Darwin.close(tFD) }
        if cFD >= 0 { Darwin.close(cFD) }
        if aFD >= 0 { Darwin.close(aFD) }

        if wasRunning {
            onStateChange?(false, "")
            onLog?("AirPlay 2 disconnected")
        }
    }

    /// Smoothly updates HomePod output volume (0.0 ... 1.0).
    func setVolume(percent: Float) {
        let db = Self.percentToDB(percent)
        volumeQueue.async { [weak self] in
            guard let self else { return }
            self.pendingVolumeDB = db
            guard !self.volumeDispatchScheduled else { return }
            self.volumeDispatchScheduled = true
            self.volumeQueue.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                guard let self else { return }
                self.volumeDispatchScheduled = false
                guard let targetDB = self.pendingVolumeDB else { return }
                self.pendingVolumeDB = nil

                self.stateLock.lock()
                let chan = self.rtsp
                let uri = self.rtspURI
                let running = self.isRunning
                self.stateLock.unlock()
                guard running, let chan, !uri.isEmpty else { return }

                let body = Data(String(format: "volume: %.6f\r\n", locale: Locale(identifier: "en_US_POSIX"), targetDB).utf8)
                _ = try? chan.request("SET_PARAMETER", uri, headers: [("Content-Type", "text/parameters")], body: body)
            }
        }
    }

    static func percentToDB(_ percent: Float) -> Float {
        let p = max(0.0, min(1.0, percent))
        if p <= 0.005 { return -144.0 }
        return -30.0 + p * 30.0
    }

    // MARK: - HAP Transient Pairing (PIN 3939, X-Apple-HKP: 4)

    private func performTransientPairing(on chan: HAPTCPChannel) throws -> Data {
        let m1 = Self.tlvEncode([
            (0x00, Data([0x00])),
            (0x06, Data([0x01])),
            (0x13, Data([0x10, 0x00, 0x00, 0x00]))
        ])
        let r1 = try chan.request(
            "POST",
            "/pair-setup",
            headers: [("X-Apple-HKP", "4"), ("Content-Type", "application/octet-stream")],
            body: m1
        )
        guard r1.statusCode == 200 else {
            throw NSError(domain: "AirPlay2", code: r1.statusCode, userInfo: [NSLocalizedDescriptionKey: "Pair-Setup M1 failed: \(r1.statusLine)"])
        }
        let m2 = Self.tlvDecode(r1.body)
        if let err = m2[0x07] {
            throw NSError(domain: "AirPlay2", code: -10, userInfo: [NSLocalizedDescriptionKey: "HomePod rejected transient pairing (error \(err.map { String(format: "%02x", $0) }.joined())). Check Apple Home app → Home Settings → Speakers & TV → Allow Access: Everyone on the Same Network."])
        }
        guard let salt = m2[0x02], let bBytes = m2[0x03], !salt.isEmpty, !bBytes.isEmpty else {
            throw NSError(domain: "AirPlay2", code: -11, userInfo: [NSLocalizedDescriptionKey: "Incomplete Pair-Setup M2 response"])
        }

        let bm = SRPBigMod.shared
        var gLimbs = [UInt64](repeating: 0, count: SRPBigMod.L)
        gLimbs[0] = 5
        let gPadded = Data(repeating: 0, count: 383) + Data([5])
        let kLimbs = SRPBigMod.fromBE(Self.sha512(bm.modBytes, gPadded), limbs: SRPBigMod.L)

        var aBytes = Data(count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, 32, aBytes.withUnsafeMutableBytes { $0.baseAddress! })

        let aLimbs = bm.modPow(gLimbs, expBE: aBytes)
        let aPadded = SRPBigMod.toBE(aLimbs, trim: false)
        let bPadded = bBytes.count < 384 ? (Data(repeating: 0, count: 384 - bBytes.count) + bBytes) : bBytes
        let bLimbs = SRPBigMod.fromBE(bPadded, limbs: SRPBigMod.L)

        let uBytes = Self.sha512(aPadded, bPadded)
        let xBytes = Self.sha512(salt, Self.sha512(Data("Pair-Setup:3939".utf8)))

        let gx = bm.modPow(gLimbs, expBE: xBytes)
        let kgx = bm.mulMod(kLimbs, gx)
        let baseS = bm.subMod(bLimbs, kgx)

        let s1 = bm.modPow(baseS, expBE: aBytes)
        let bx = bm.modPow(baseS, expBE: xBytes)
        let s2 = bm.modPow(bx, expBE: uBytes)
        let sLimbs = bm.mulMod(s1, s2)
        let K = Self.sha512(SRPBigMod.toBE(sLimbs, trim: true))

        let hN = Self.sha512(bm.modBytes)
        let hg = Self.sha512(Data([5]))
        var hNxorHg = Data(count: 64)
        for i in 0..<64 { hNxorHg[i] = hN[i] ^ hg[i] }
        let aUnpad = SRPBigMod.toBE(aLimbs, trim: true)
        let bUnpad = SRPBigMod.toBE(bLimbs, trim: true)
        let m1Proof = Self.sha512(hNxorHg, Self.sha512(Data("Pair-Setup".utf8)), salt, aUnpad, bUnpad, K)

        let m3 = Self.tlvEncode([
            (0x06, Data([0x03])),
            (0x03, aUnpad),
            (0x04, m1Proof)
        ])
        let r2 = try chan.request(
            "POST",
            "/pair-setup",
            headers: [("X-Apple-HKP", "4"), ("Content-Type", "application/octet-stream")],
            body: m3
        )
        guard r2.statusCode == 200 else {
            throw NSError(domain: "AirPlay2", code: r2.statusCode, userInfo: [NSLocalizedDescriptionKey: "Pair-Setup M3 failed: \(r2.statusLine)"])
        }
        let m4 = Self.tlvDecode(r2.body)
        if let err = m4[0x07] {
            throw NSError(domain: "AirPlay2", code: -12, userInfo: [NSLocalizedDescriptionKey: "Pair-Setup M4 error: \(err.map { String(format: "%02x", $0) }.joined())"])
        }
        return K
    }

    // MARK: - E-Core-Friendly Background Loops

    private func startTimingResponder(fd: Int32) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var buf = [UInt8](repeating: 0, count: 128)
            var resp = [UInt8](repeating: 0, count: 32)
            var src = sockaddr_in()
            while true {
                guard let self, self.isActive() else { break }
                var slen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &src) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(fd, &buf, buf.count, 0, $0, &slen)
                    }
                }
                if n < 32 {
                    if n < 0 && errno == EINTR { continue }
                    break
                }
                let ntp = Self.ntpNow()
                let sec = UInt32(ntp >> 32)
                let frac = UInt32(ntp & 0xFFFFFFFF)

                resp[0] = buf[0]
                resp[1] = 0xD3
                resp[2] = 0
                resp[3] = 7
                resp[4] = 0; resp[5] = 0; resp[6] = 0; resp[7] = 0
                for i in 0..<8 { resp[8 + i] = buf[24 + i] }
                Self.writeBE32(sec, into: &resp, at: 16)
                Self.writeBE32(frac, into: &resp, at: 20)
                Self.writeBE32(sec, into: &resp, at: 24)
                Self.writeBE32(frac, into: &resp, at: 28)

                _ = withUnsafePointer(to: &src) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, &resp, 32, 0, $0, slen)
                    }
                }
            }
        }
    }

    private func startEventDrain(_ evChan: HAPTCPChannel) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var evBuf = Data()
            let sep = Data("\r\n\r\n".utf8)
            while let self, self.isActive() {
                let d = evChan.readPlainChunk()
                if d.isEmpty { break }
                evBuf.append(d)

                while let r = evBuf.range(of: sep) {
                    let headStr = String(data: evBuf[evBuf.startIndex..<r.lowerBound], encoding: .utf8) ?? ""
                    let lines = headStr.components(separatedBy: "\r\n")
                    let reqLine = lines.first ?? ""
                    let protoParts = reqLine.split(separator: " ")
                    let proto = protoParts.count >= 3 ? String(protoParts[2]) : "RTSP/1.0"

                    var contentLen = 0
                    var reqCSeq: String? = nil
                    var reqServer: String? = nil
                    for line in lines.dropFirst() {
                        let lower = line.lowercased()
                        if lower.hasPrefix("content-length:") {
                            contentLen = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
                        } else if lower.hasPrefix("cseq:") {
                            reqCSeq = line.dropFirst("cseq:".count).trimmingCharacters(in: .whitespaces)
                        } else if lower.hasPrefix("server:") {
                            reqServer = line.dropFirst("server:".count).trimmingCharacters(in: .whitespaces)
                        }
                    }

                    let bodyStart = r.upperBound
                    if evBuf.distance(from: bodyStart, to: evBuf.endIndex) < contentLen {
                        break
                    }
                    let nextStart = evBuf.index(bodyStart, offsetBy: contentLen)
                    evBuf = Data(evBuf[nextStart...])

                    var resp = "\(proto) 200 OK\r\nContent-Length: 0\r\nAudio-Latency: 0\r\n"
                    if let s = reqServer { resp += "Server: \(s)\r\n" }
                    if let c = reqCSeq { resp += "CSeq: \(c)\r\n" }
                    resp += "\r\n"
                    do {
                        try evChan.sendPlain(Data(resp.utf8))
                    } catch {
                        self.onLog?("Event channel reply error: \(error.localizedDescription)")
                        return
                    }
                }
            }
        }
    }

    private func startControlLoops(fd: Int32, remoteHost: String, remotePort: UInt16, backlog: PacketBacklogRing) {
        var dest = Self.makeSockaddr(host: remoteHost, port: remotePort)

        // 1) Retransmit listener (incoming 0x55 packets -> zero-alloc 0xD6 reply)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var buf = [UInt8](repeating: 0, count: 128)
            var resp = [UInt8](repeating: 0, count: 4 + Self.packetByteSize)
            var src = sockaddr_in()
            while let self, self.isActive() {
                var slen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &src) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(fd, &buf, buf.count, 0, $0, &slen)
                    }
                }
                if n < 8 {
                    if n < 0 && errno == EINTR { continue }
                    break
                }
                let pType = buf[1] & 0x7F
                if pType == 0x55 {
                    let lostSeq = (UInt16(buf[4]) << 8) | UInt16(buf[5])
                    let lostCount = Int((UInt16(buf[6]) << 8) | UInt16(buf[7]))
                    for i in 0..<min(lostCount, 64) {
                        let seq = lostSeq &+ UInt16(i)
                        let copied = resp.withUnsafeMutableBufferPointer { dst in
                            backlog.copyPacket(seq: seq, into: dst.baseAddress!.advanced(by: 4))
                        }
                        if copied {
                            resp[0] = 0x80
                            resp[1] = 0xD6
                            resp[2] = resp[6]
                            resp[3] = resp[7]
                            _ = withUnsafePointer(to: &src) {
                                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                    sendto(fd, &resp, resp.count, 0, $0, slen)
                                }
                            }
                        }
                    }
                }
            }
        }

        // 2) Periodic 1.0s Sync packet sender (0x90 first, then 0x80, type 0xD4)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var first = true
            var pkt = [UInt8](repeating: 0, count: 20)
            while let self, self.isActive() {
                self.stateLock.lock()
                let hTS = self.headTS
                let sTS = self.startTS
                let lat = self.latencySamples
                self.stateLock.unlock()

                let rtpTime = UInt32(truncatingIfNeeded: (hTS &- sTS) &+ lat)
                let nowWithoutLat = UInt32(truncatingIfNeeded: hTS &- sTS)
                let ntp = Self.tsToNTP(hTS, rate: Self.sampleRate)
                let sec = UInt32(ntp >> 32)
                let frac = UInt32(ntp & 0xFFFFFFFF)

                pkt[0] = first ? 0x90 : 0x80
                pkt[1] = 0xD4
                pkt[2] = 0x00
                pkt[3] = 0x07
                Self.writeBE32(nowWithoutLat, into: &pkt, at: 4)
                Self.writeBE32(sec, into: &pkt, at: 8)
                Self.writeBE32(frac, into: &pkt, at: 12)
                Self.writeBE32(rtpTime, into: &pkt, at: 16)

                _ = withUnsafePointer(to: &dest) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, &pkt, 20, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                first = false
                Thread.sleep(forTimeInterval: 1.0)
            }
        }
    }

    private func startFeedbackLoop() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var consecutiveErrors = 0
            while let self, self.isActive() {
                Thread.sleep(forTimeInterval: 2.0)
                guard self.isActive() else { break }
                self.stateLock.lock()
                let chan = self.rtsp
                let sp = self.currentSpeaker
                self.stateLock.unlock()
                guard let chan else { break }
                do {
                    let resp = try chan.request("POST", "/feedback")
                    if resp.statusCode == 200 {
                        consecutiveErrors = 0
                    } else {
                        self.onLog?("AirPlay 2 feedback status \(resp.statusCode)")
                        consecutiveErrors += 1
                    }
                } catch {
                    consecutiveErrors += 1
                    self.onLog?("AirPlay 2 feedback error (\(consecutiveErrors)): \(error.localizedDescription)")
                    if consecutiveErrors >= 2 && self.isActive() {
                        self.disconnect()
                        if let sp {
                            self.onUnexpectedDisconnect?(sp, error.localizedDescription)
                        }
                        break
                    }
                }
            }
        }
    }

    private func startAudioPacer(fd: Int32, cipher: FastChaChaPolySealer, backlog: PacketBacklogRing) {
        let thread = Thread { [weak self] in
            guard let self else { return }
            // Schedule on Apple Silicon Efficiency cores (E-cores) so Performance cores stay 100% free for games/WoW.
            pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0)

            let spf = Self.framesPerPacket
            let burst = Self.burstPackets
            let burstFrames = spf * burst
            let burstSamples = burstFrames * 2
            let pcmBytesPerPkt = Self.pcmBytesPerPacket
            let pktTotalBytes = Self.packetByteSize

            // One-time heap buffers — zero allocations inside the audio loop
            let floatBuf = UnsafeMutablePointer<Float>.allocate(capacity: burstSamples)
            let s16Buf = UnsafeMutablePointer<Int16>.allocate(capacity: burstSamples)
            let pcmBEBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: burstFrames * 4)
            let zeroPCMBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: pcmBytesPerPkt)
            zeroPCMBuf.initialize(repeating: 0, count: pcmBytesPerPkt)
            defer {
                floatBuf.deallocate()
                s16Buf.deallocate()
                pcmBEBuf.deallocate()
                zeroPCMBuf.deallocate()
            }

            var tb = mach_timebase_info_data_t()
            mach_timebase_info(&tb)
            let ticksPerSecond = 1_000_000_000.0 * Double(tb.denom) / Double(tb.numer)
            let burstIntervalTicks = (Double(burstFrames) / Self.sampleRate) * ticksPerSecond
            let maxLagTicks = UInt64(0.25 * ticksPerSecond)

            var anchorTicks = mach_absolute_time()
            var burstsSent: UInt64 = 0
            var firstPacket = true
            var silentBursts: Int = 0
            var clipMin: Float = -1.0
            var clipMax: Float = 1.0
            var scale32767: Float = 32767.0

            while self.isActive() {
                // 1. Pull 4 packets (1408 frames = 31.9 ms) in a single vectorized DSP pass
                memset(floatBuf, 0, burstSamples * MemoryLayout<Float>.stride)
                let hadAudio = self.onPullAudio?(floatBuf, burstFrames) ?? false

                let useZeroFastPath: Bool
                if hadAudio {
                    silentBursts = 0
                    useZeroFastPath = false
                } else {
                    silentBursts = min(silentBursts + 1, 100)
                    useZeroFastPath = (silentBursts > 4)
                }

                if !useZeroFastPath {
                    // Vectorized Float32 [-1, 1] -> S16BE conversion (vDSP NEON + byte swap)
                    vDSP_vclip(floatBuf, 1, &clipMin, &clipMax, floatBuf, 1, vDSP_Length(burstSamples))
                    vDSP_vsmul(floatBuf, 1, &scale32767, floatBuf, 1, vDSP_Length(burstSamples))
                    vDSP_vfix16(floatBuf, 1, s16Buf, 1, vDSP_Length(burstSamples))
                    let dstU16 = UnsafeMutableRawPointer(pcmBEBuf).assumingMemoryBound(to: UInt16.self)
                    for i in 0..<burstSamples {
                        dstU16[i] = UInt16(bitPattern: s16Buf[i]).bigEndian
                    }
                }

                // 2. Claim sequence numbers, timestamps, and nonces for all 4 packets under ONE lock acquire
                self.stateLock.lock()
                guard self.isRunning else {
                    self.stateLock.unlock()
                    break
                }
                let baseSeq = self.rtpSeq
                let baseHTS = self.headTS
                let sTS = self.startTS
                let lat = self.latencySamples
                let sid = self.sessionIDNum
                let baseNonce = self.audioNonceCounter
                self.rtpSeq = baseSeq &+ UInt16(burst)
                self.headTS = baseHTS &+ UInt64(burstFrames)
                self.audioNonceCounter = baseNonce &+ UInt64(burst)
                self.stateLock.unlock()

                // 3. Encrypt in-place directly into the pre-allocated backlog slab & send on connected UDP socket
                for p in 0..<burst {
                    let seq = baseSeq &+ UInt16(p)
                    let hTS = baseHTS &+ UInt64(p * spf)
                    let nonceVal = baseNonce &+ UInt64(p)
                    let rtpTime = UInt32(truncatingIfNeeded: (hTS &- sTS) &+ lat)

                    let slotPtr = backlog.writableSlot(for: seq)

                    // 12-byte RTP header
                    slotPtr[0] = 0x80
                    slotPtr[1] = firstPacket ? 0xE0 : 0x60
                    slotPtr[2] = UInt8((seq >> 8) & 0xFF)
                    slotPtr[3] = UInt8(seq & 0xFF)
                    Self.writeBE32(rtpTime, to: slotPtr.advanced(by: 4))
                    Self.writeBE32(sid, to: slotPtr.advanced(by: 8))
                    firstPacket = false

                    let srcPCM: UnsafePointer<UInt8> = useZeroFastPath
                        ? UnsafePointer(zeroPCMBuf)
                        : UnsafePointer(pcmBEBuf.advanced(by: p * pcmBytesPerPkt))

                    cipher.sealInPlace(
                        plaintext: srcPCM,
                        plaintextLen: pcmBytesPerPkt,
                        aad: UnsafePointer(slotPtr.advanced(by: 4)),
                        aadLen: 8,
                        nonceCounter: nonceVal,
                        dstCiphertext: slotPtr.advanced(by: 12),
                        dstTag: slotPtr.advanced(by: 12 + pcmBytesPerPkt)
                    )

                    // Trailing 8-byte little-endian nonce
                    var leNonce = nonceVal.littleEndian
                    memcpy(slotPtr.advanced(by: 12 + pcmBytesPerPkt + 16), &leNonce, 8)

                    backlog.markCommitted(seq: seq)
                    _ = Darwin.send(fd, slotPtr, pktTotalBytes, 0)
                }

                // 4. Exact low-overhead Mach sleep until next 31.9 ms burst
                burstsSent &+= 1
                let targetTicks = anchorTicks &+ UInt64(Double(burstsSent) * burstIntervalTicks)
                let nowTicks = mach_absolute_time()
                if targetTicks > nowTicks {
                    mach_wait_until(targetTicks)
                } else if nowTicks - targetTicks > maxLagTicks {
                    anchorTicks = nowTicks
                    burstsSent = 0
                }
            }
        }
        thread.name = "FastSpot-AirPlay2-AudioPacer"
        thread.qualityOfService = .utility
        thread.start()
    }

    private func isActive() -> Bool {
        stateLock.lock()
        let v = isRunning
        stateLock.unlock()
        return v
    }

    // MARK: - Helpers

    private static func bindUDP() throws -> (Int32, UInt16) {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "AirPlay2", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "UDP socket failed"])
        }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = INADDR_ANY
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "AirPlay2", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "UDP bind failed"])
        }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        return (fd, UInt16(bigEndian: addr.sin_port))
    }

    private static func makeSockaddr(host: String, port: UInt16) -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)
        return addr
    }

    private static func ntpNow() -> UInt64 {
        var tv = timeval()
        gettimeofday(&tv, nil)
        let sec = UInt64(tv.tv_sec) &+ 0x83AA7E80
        let frac = (UInt64(tv.tv_usec) << 32) / 1_000_000
        return (sec << 32) | (frac & 0xFFFFFFFF)
    }

    private static func ntpToTS(_ ntp: UInt64, rate: Double) -> UInt64 {
        let r = UInt64(rate)
        let sec = ntp >> 32
        let frac = ntp & 0xFFFFFFFF
        return sec &* r &+ ((frac &* r) >> 32)
    }

    private static func tsToNTP(_ ts: UInt64, rate: Double) -> UInt64 {
        let r = UInt64(rate)
        let sec = ts / r
        let rem = ts % r
        let frac = (rem << 32) / r
        return (sec << 32) | (frac & 0xFFFFFFFF)
    }

    @inline(__always)
    private static func writeBE32(_ v: UInt32, into buf: inout [UInt8], at offset: Int) {
        buf[offset] = UInt8((v >> 24) & 0xFF)
        buf[offset + 1] = UInt8((v >> 16) & 0xFF)
        buf[offset + 2] = UInt8((v >> 8) & 0xFF)
        buf[offset + 3] = UInt8(v & 0xFF)
    }

    @inline(__always)
    private static func writeBE32(_ v: UInt32, to ptr: UnsafeMutablePointer<UInt8>) {
        ptr[0] = UInt8((v >> 24) & 0xFF)
        ptr[1] = UInt8((v >> 16) & 0xFF)
        ptr[2] = UInt8((v >> 8) & 0xFF)
        ptr[3] = UInt8(v & 0xFF)
    }

    private static func sha512(_ parts: Data...) -> Data {
        var h = SHA512()
        for p in parts { h.update(data: p) }
        return Data(h.finalize())
    }

    private static func tlvEncode(_ items: [(UInt8, Data)]) -> Data {
        var out = Data()
        for (tag, val) in items {
            if val.isEmpty {
                out.append(tag)
                out.append(0)
            } else {
                var off = 0
                while off < val.count {
                    let n = min(255, val.count - off)
                    out.append(tag)
                    out.append(UInt8(n))
                    out.append(val[val.index(val.startIndex, offsetBy: off)..<val.index(val.startIndex, offsetBy: off + n)])
                    off += n
                }
            }
        }
        return out
    }

    private static func tlvDecode(_ data: Data) -> [UInt8: Data] {
        var out: [UInt8: Data] = [:]
        var i = data.startIndex
        while i + 2 <= data.endIndex {
            let t = data[i]
            let l = Int(data[i + 1])
            let start = i + 2
            let end = min(data.endIndex, start + l)
            out[t, default: Data()].append(data[start..<end])
            i = end
        }
        return out
    }
}
