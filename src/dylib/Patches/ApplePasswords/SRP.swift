// RFC 5054 3072-bit SRP-6a and AES-128-GCM framing for macOS PasswordManagerBrowserExtensionHelper.
// Self-contained (Foundation + CryptoKit only) so unit tests can verify every step directly.
import CryptoKit
import Foundation
import Security

/// Minimal unsigned big integer in base 2^32 (little-endian limbs), sized for 3072-bit SRP-6a.
struct BigUInt: Equatable {
    var limbs: [UInt32]  // least significant limb first; normalized (no trailing zeros)

    static let zero = BigUInt(limbs: [])
    static let one = BigUInt(limbs: [1])

    init(limbs: [UInt32]) {
        var trimmed = limbs
        while trimmed.last == 0 { trimmed.removeLast() }
        self.limbs = trimmed
    }

    init(_ value: UInt64) {
        if value == 0 {
            self.limbs = []
        } else if value <= UInt32.max {
            self.limbs = [UInt32(value)]
        } else {
            self.limbs = [UInt32(truncatingIfNeeded: value), UInt32(value >> 32)]
        }
    }

    init(bigEndianBytes data: Data) {
        let bytes = Array(data)
        var i = 0
        while i < bytes.count && bytes[i] == 0 { i += 1 }
        let slice = bytes[i...]
        if slice.isEmpty {
            self.init(limbs: [])
            return
        }
        var out: [UInt32] = []
        out.reserveCapacity((slice.count + 3) / 4)
        var end = bytes.count
        while end > i {
            let start = max(i, end - 4)
            var word: UInt32 = 0
            for idx in start..<end {
                word = (word << 8) | UInt32(bytes[idx])
            }
            out.append(word)
            end = start
        }
        self.init(limbs: out)
    }

    init?(hex: String) {
        var clean = hex
        if clean.hasPrefix("0x") || clean.hasPrefix("0X") { clean.removeFirst(2) }
        if clean.count % 2 == 1 { clean = "0" + clean }
        var data = Data()
        data.reserveCapacity(clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let byte = UInt8(clean[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        self.init(bigEndianBytes: data)
    }

    var isZero: Bool { limbs.isEmpty }

    var bitLength: Int {
        guard let top = limbs.last else { return 0 }
        return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
    }

    func bit(at index: Int) -> Bool {
        let limb = index / 32
        guard limb < limbs.count else { return false }
        return ((limbs[limb] >> (index % 32)) & 1) != 0
    }

    /// Minimal big-endian representation (single 0x00 byte when zero), matching Apple's SRP serialization.
    func bigEndianBytes() -> Data {
        if limbs.isEmpty { return Data([0]) }
        var out = Data()
        out.reserveCapacity(limbs.count * 4)
        var started = false
        for limb in limbs.reversed() {
            for shift in stride(from: 24, through: 0, by: -8) {
                let b = UInt8((limb >> shift) & 0xff)
                if !started && b == 0 { continue }
                started = true
                out.append(b)
            }
        }
        return out.isEmpty ? Data([0]) : out
    }

    func bigEndianBytes(paddedTo length: Int) -> Data {
        let raw = bigEndianBytes()
        if raw.count >= length {
            return raw.suffix(length)
        }
        return Data(repeating: 0, count: length - raw.count) + raw
    }

    static func compare(_ a: BigUInt, _ b: BigUInt) -> Int {
        if a.limbs.count != b.limbs.count { return a.limbs.count < b.limbs.count ? -1 : 1 }
        for i in stride(from: a.limbs.count - 1, through: 0, by: -1) {
            if a.limbs[i] != b.limbs[i] { return a.limbs[i] < b.limbs[i] ? -1 : 1 }
        }
        return 0
    }

    static func < (lhs: BigUInt, rhs: BigUInt) -> Bool { compare(lhs, rhs) < 0 }
    static func >= (lhs: BigUInt, rhs: BigUInt) -> Bool { compare(lhs, rhs) >= 0 }

    static func + (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        let n = max(lhs.limbs.count, rhs.limbs.count)
        var out = [UInt32](repeating: 0, count: n + 1)
        var carry: UInt64 = 0
        for i in 0..<n {
            let a = i < lhs.limbs.count ? UInt64(lhs.limbs[i]) : 0
            let b = i < rhs.limbs.count ? UInt64(rhs.limbs[i]) : 0
            let sum = a + b + carry
            out[i] = UInt32(truncatingIfNeeded: sum)
            carry = sum >> 32
        }
        out[n] = UInt32(carry)
        return BigUInt(limbs: out)
    }

    /// Assumes lhs >= rhs.
    static func - (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        precondition(lhs >= rhs)
        var out = [UInt32](repeating: 0, count: lhs.limbs.count)
        var borrow: Int64 = 0
        for i in 0..<lhs.limbs.count {
            let a = Int64(lhs.limbs[i])
            let b = i < rhs.limbs.count ? Int64(rhs.limbs[i]) : 0
            var diff = a - b - borrow
            if diff < 0 {
                diff += Int64(1) << 32
                borrow = 1
            } else {
                borrow = 0
            }
            out[i] = UInt32(diff)
        }
        return BigUInt(limbs: out)
    }

    static func * (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        if lhs.isZero || rhs.isZero { return .zero }
        var out = [UInt32](repeating: 0, count: lhs.limbs.count + rhs.limbs.count)
        for i in 0..<lhs.limbs.count {
            let a = UInt64(lhs.limbs[i])
            var carry: UInt64 = 0
            for j in 0..<rhs.limbs.count {
                let prod = a * UInt64(rhs.limbs[j]) + UInt64(out[i + j]) + carry
                out[i + j] = UInt32(truncatingIfNeeded: prod)
                carry = prod >> 32
            }
            out[i + rhs.limbs.count] = UInt32(truncatingIfNeeded: UInt64(out[i + rhs.limbs.count]) + carry)
        }
        return BigUInt(limbs: out)
    }

    private func shiftedLeft(byBits shift: Int) -> BigUInt {
        if isZero || shift == 0 { return self }
        let wordShift = shift / 32
        let bitShift = shift % 32
        var out = [UInt32](repeating: 0, count: limbs.count + wordShift + 1)
        if bitShift == 0 {
            for i in 0..<limbs.count { out[i + wordShift] = limbs[i] }
        } else {
            var carry: UInt32 = 0
            for i in 0..<limbs.count {
                out[i + wordShift] = (limbs[i] << bitShift) | carry
                carry = limbs[i] >> (32 - bitShift)
            }
            out[limbs.count + wordShift] = carry
        }
        return BigUInt(limbs: out)
    }

    /// Knuth-free fast normalized limb division for remainder `self % modulus`.
    func mod(_ modulus: BigUInt) -> BigUInt {
        precondition(!modulus.isZero)
        if self < modulus { return self }
        // Fast path for single-limb modulus.
        if modulus.limbs.count == 1 {
            let d = UInt64(modulus.limbs[0])
            var rem: UInt64 = 0
            for limb in limbs.reversed() {
                rem = ((rem << 32) | UInt64(limb)) % d
            }
            return BigUInt(rem)
        }

        // Knuth Algorithm D (base 2^32) for fast 3072-bit modular reduction.
        let n = modulus.limbs.count
        let m = limbs.count - n
        let shift = modulus.limbs[n - 1].leadingZeroBitCount

        let v = modulus.shiftedLeft(byBits: shift).limbs
        var u = shiftedLeft(byBits: shift).limbs
        while u.count <= m + n { u.append(0) }

        let vn1 = UInt64(v[n - 1])
        let vn2 = UInt64(v[n - 2])
        let base: UInt64 = 1 << 32

        for j in stride(from: m, through: 0, by: -1) {
            let top = (UInt64(u[j + n]) << 32) | UInt64(u[j + n - 1])
            var qhat = top / vn1
            var rhat = top % vn1
            if qhat >= base {
                qhat = base - 1
                rhat += vn1
            }
            while rhat < base && qhat * vn2 > (rhat << 32) | UInt64(u[j + n - 2]) {
                qhat -= 1
                rhat += vn1
            }
            if qhat == 0 { continue }

            // Subtract qhat * v from u[j ... j+n].
            var borrow: Int64 = 0
            for i in 0..<n {
                let p = qhat * UInt64(v[i])
                let low = Int64(p & 0xffff_ffff)
                let high = Int64(p >> 32)
                let diff = Int64(u[j + i]) - low - borrow
                u[j + i] = UInt32(truncatingIfNeeded: diff)
                borrow = high - (diff >> 32)
            }
            let finalDiff = Int64(u[j + n]) - borrow
            u[j + n] = UInt32(truncatingIfNeeded: finalDiff)

            if finalDiff < 0 {
                // Add v back once.
                var carry: UInt64 = 0
                for i in 0..<n {
                    let sum = UInt64(u[j + i]) + UInt64(v[i]) + carry
                    u[j + i] = UInt32(truncatingIfNeeded: sum)
                    carry = sum >> 32
                }
                u[j + n] = UInt32(truncatingIfNeeded: UInt64(u[j + n]) + carry)
            }
        }

        // Un-normalize remainder in u[0..<n].
        var rem = Array(u[0..<n])
        if shift > 0 {
            var carry: UInt32 = 0
            for i in stride(from: n - 1, through: 0, by: -1) {
                let nextCarry = rem[i] << (32 - shift)
                rem[i] = (rem[i] >> shift) | carry
                carry = nextCarry
            }
        }
        return BigUInt(limbs: rem)
    }

    static func powMod(_ base: BigUInt, _ exp: BigUInt, _ modulus: BigUInt) -> BigUInt {
        var result = BigUInt.one
        var b = base.mod(modulus)
        let bits = exp.bitLength
        for i in 0..<bits {
            if exp.bit(at: i) {
                result = (result * b).mod(modulus)
            }
            if i + 1 < bits {
                b = (b * b).mod(modulus)
            }
        }
        return result
    }
}

enum SRPError: Error, LocalizedError {
    case invalidServerPublicKey
    case invalidParameter
    case missingHandshakeState
    case invalidCiphertext
    case cryptoFailure

    var errorDescription: String? {
        switch self {
        case .invalidServerPublicKey: return "Invalid server public key"
        case .invalidParameter: return "Invalid SRP parameter"
        case .missingHandshakeState: return "Missing SRP handshake state"
        case .invalidCiphertext: return "Invalid encrypted payload"
        case .cryptoFailure: return "Encryption error"
        }
    }
}

final class SRPSession {
    // RFC 5054 Appendix A, 3072-bit safe prime.
    static let groupPrimeHex =
        "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22" +
        "514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6" +
        "F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3D" +
        "C2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB" +
        "9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3BE39E772C180E8603" +
        "9B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA0510" +
        "15728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7D" +
        "B3970F85A6E1E4C7ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864" +
        "D87602733EC86A64521F2B18177B200CBBE117577A615D6C770988C0BAD946E208E24FA074E5AB31" +
        "43DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF"

    static let groupPrime = BigUInt(hex: groupPrimeHex)!
    static let groupPrimeBytes = 384
    static let groupGenerator = BigUInt(5)

    let shouldUseBase64: Bool
    let username: String
    let clientPrivateKey: BigUInt
    let clientPublicKey: BigUInt

    private(set) var serverPublicKey: BigUInt?
    private(set) var salt: BigUInt?
    private(set) var sharedKey: BigUInt?

    init(shouldUseBase64: Bool) {
        self.shouldUseBase64 = shouldUseBase64
        let userBytes = SRPSession.randomBytes(16)
        self.username = SRPSession.serialize(userBytes, base64: shouldUseBase64, prefix: true)
        self.clientPrivateKey = BigUInt(bigEndianBytes: SRPSession.randomBytes(32))
        self.clientPublicKey = BigUInt.powMod(SRPSession.groupGenerator, self.clientPrivateKey, SRPSession.groupPrime)
    }

    /// Deterministic initializer for unit tests.
    init(shouldUseBase64: Bool, usernameBytes: Data, clientPrivateKey: BigUInt) {
        self.shouldUseBase64 = shouldUseBase64
        self.username = SRPSession.serialize(usernameBytes, base64: shouldUseBase64, prefix: true)
        self.clientPrivateKey = clientPrivateKey
        self.clientPublicKey = BigUInt.powMod(SRPSession.groupGenerator, clientPrivateKey, SRPSession.groupPrime)
    }

    func resetHandshake() {
        serverPublicKey = nil
        salt = nil
        sharedKey = nil
    }

    var hasChallenge: Bool { serverPublicKey != nil && salt != nil }
    var isUnlocked: Bool { sharedKey != nil }

    static func randomBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { buf in
            SecRandomCopyBytes(kSecRandomDefault, count, buf.baseAddress!)
        }
        precondition(status == errSecSuccess)
        return data
    }

    static func sha256(_ parts: Data...) -> Data {
        var hasher = SHA256()
        for part in parts { hasher.update(data: part) }
        return Data(hasher.finalize())
    }

    static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    static func serialize(_ bytes: Data, base64: Bool, prefix: Bool = true) -> String {
        if base64 { return bytes.base64EncodedString() }
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return (prefix ? "0x" : "") + hex
    }

    func serialize(_ bytes: Data, prefix: Bool = true) -> String {
        SRPSession.serialize(bytes, base64: shouldUseBase64, prefix: prefix)
    }

    func deserialize(_ text: String) -> Data? {
        if shouldUseBase64 { return Data(base64Encoded: text) }
        var hex = text
        if hex.hasPrefix("0x") || hex.hasPrefix("0X") { hex.removeFirst(2) }
        if hex.count % 2 == 1 { hex = "0" + hex }
        var out = Data()
        out.reserveCapacity(hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex {
            let next = hex.index(i, offsetBy: 2)
            guard let byte = UInt8(hex[i..<next], radix: 16) else { return nil }
            out.append(byte)
            i = next
        }
        return out
    }

    func setServerPublicKey(_ B: BigUInt, salt s: BigUInt) throws {
        // RFC 5054: reject B <= 0, B >= N, or B % N == 0.
        guard !B.isZero && B < SRPSession.groupPrime && !B.mod(SRPSession.groupPrime).isZero else {
            throw SRPError.invalidServerPublicKey
        }
        self.serverPublicKey = B
        self.salt = s
    }

    func deriveSharedKey(pin: String) throws {
        guard let B = serverPublicKey, let s = salt else { throw SRPError.missingHandshakeState }
        let N = SRPSession.groupPrime
        let g = SRPSession.groupGenerator
        let padLen = SRPSession.groupPrimeBytes

        // u = H(PAD(A) | PAD(B))
        let u = BigUInt(bigEndianBytes: SRPSession.sha256(
            clientPublicKey.bigEndianBytes(paddedTo: padLen),
            B.bigEndianBytes(paddedTo: padLen)
        ))
        guard !u.isZero else { throw SRPError.invalidParameter }

        // k = H(N | PAD(g))
        let k = BigUInt(bigEndianBytes: SRPSession.sha256(
            N.bigEndianBytes(),
            g.bigEndianBytes(paddedTo: padLen)
        ))

        // x = H(s | H(I ":" P))
        let inner = SRPSession.sha256(Data((username + ":" + pin).utf8))
        let x = BigUInt(bigEndianBytes: SRPSession.sha256(s.bigEndianBytes(), inner))

        // S = (B - k * g^x) ^ (a + u * x) mod N
        let kgx = (k * BigUInt.powMod(g, x, N)).mod(N)
        let base = B >= kgx ? (B - kgx) : ((B + N) - kgx)
        let exp = clientPrivateKey + (u * x)
        let S = BigUInt.powMod(base, exp, N)

        sharedKey = BigUInt(bigEndianBytes: SRPSession.sha256(S.bigEndianBytes()))
    }

    /// M = H( (H(N) XOR H(g)) | H(I) | s | A | B | K )
    func computeM() throws -> Data {
        guard let K = sharedKey, let B = serverPublicKey, let s = salt else {
            throw SRPError.missingHandshakeState
        }
        let hN = SRPSession.sha256(SRPSession.groupPrime.bigEndianBytes())
        let hg = SRPSession.sha256(SRPSession.groupGenerator.bigEndianBytes(paddedTo: SRPSession.groupPrimeBytes))
        let hI = SRPSession.sha256(Data(username.utf8))
        var xored = Data(count: hN.count)
        for i in 0..<hN.count { xored[i] = hN[i] ^ hg[i] }

        return SRPSession.sha256(
            xored,
            hI,
            s.bigEndianBytes(),
            clientPublicKey.bigEndianBytes(),
            B.bigEndianBytes(),
            K.bigEndianBytes()
        )
    }

    /// HAMK = H( A | M | K )
    func computeHAMK(m: Data) throws -> Data {
        guard let K = sharedKey else { throw SRPError.missingHandshakeState }
        return SRPSession.sha256(clientPublicKey.bigEndianBytes(), m, K.bigEndianBytes())
    }

    func encryptionKey() throws -> SymmetricKey {
        guard let K = sharedKey else { throw SRPError.missingHandshakeState }
        // First 16 bytes of the 32-byte SHA-256 shared key (left-padded to 32 bytes).
        let raw = K.bigEndianBytes(paddedTo: 32).prefix(16)
        return SymmetricKey(data: raw)
    }

    /// Outbound framing: ciphertext || tag(16) || iv(16), matching Apple's SecretSession.encrypt.
    func encrypt(_ object: [String: Any], iv customIV: Data? = nil) throws -> Data {
        let key = try encryptionKey()
        let plaintext = try JSONSerialization.data(withJSONObject: object, options: [])
        let iv = customIV ?? SRPSession.randomBytes(16)
        let nonce = try AES.GCM.Nonce(data: iv)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce)
        var out = Data()
        out.reserveCapacity(sealed.ciphertext.count + sealed.tag.count + iv.count)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        out.append(iv)
        return out
    }

    /// Inbound framing: iv(16) || ciphertext || tag(16), matching Apple's SecretSession.decrypt.
    func decrypt(_ data: Data) throws -> [String: Any] {
        guard data.count >= 32 else { throw SRPError.invalidCiphertext }
        let key = try encryptionKey()
        let iv = data.prefix(16)
        let body = data.dropFirst(16)
        let ct = body.dropLast(16)
        let tag = body.suffix(16)
        let nonce = try AES.GCM.Nonce(data: iv)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
        let plaintext = try AES.GCM.open(box, using: key)
        guard let obj = try JSONSerialization.jsonObject(with: plaintext) as? [String: Any] else {
            throw SRPError.invalidCiphertext
        }
        return obj
    }
}
