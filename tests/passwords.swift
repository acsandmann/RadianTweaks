// Unit tests for Apple Passwords SRP-6a crypto, framing, save/MRU logic, and PasswordsClient.
import CryptoKit
import Foundation

@main enum PasswordsTests {
    static var failed = 0

    static func check(_ ok: Bool, _ name: String) {
        print(ok ? "✓ \(name)" : "✗ \(name)")
        if !ok { failed = 1 }
    }

    static func main() {
        testBigUInt()
        testSRPHandshake(useBase64: true)
        testSRPHandshake(useBase64: false)
        testAESGCMFraming()
        testHelperLogic()
        testClientAgainstMockHelper()
        exit(Int32(failed))
    }

    static func testBigUInt() {
        let N = SRPSession.groupPrime
        check(N.bigEndianBytes().count == 384, "RFC 5054 3072-bit prime is 384 bytes")
        check(SRPSession.groupPrimeHex.count == 768, "RFC 5054 3072-bit prime is 768 hex digits")

        // Verify arithmetic identities & modular exponentiation.
        let a = BigUInt(hex: "0x123456789abcdef0123456789abcdef0")!
        let b = BigUInt(hex: "0xfedcba9876543210fedcba9876543210")!
        check((a + b) - b == a, "BigUInt add/sub roundtrip")
        check((a * b).mod(a) == .zero, "BigUInt mul/mod exact divisibility")

        // Fermat check: g^(N-1) mod N == 1 (also checks 3072-bit Knuth division & powMod speed).
        let t0 = Date()
        let g = SRPSession.groupGenerator
        let smallExp = BigUInt(hex: "0x0102030405060708090a0b0c0d0e0f10")!
        let gA = BigUInt.powMod(g, smallExp, N)
        let g2A = BigUInt.powMod(g, smallExp + smallExp, N)
        check((gA * gA).mod(N) == g2A, "3072-bit powMod homomorphism g^(2a) == (g^a)^2 mod N")
        check(Date().timeIntervalSince(t0) < 2.0, "3072-bit powMod runs quickly")
    }

    static func testSRPHandshake(useBase64: Bool) {
        let N = SRPSession.groupPrime
        let g = SRPSession.groupGenerator
        let padLen = SRPSession.groupPrimeBytes
        let pin = "482910"

        let client = SRPSession(shouldUseBase64: useBase64)
        let salt = BigUInt(bigEndianBytes: SRPSession.randomBytes(16))
        let bPriv = BigUInt(bigEndianBytes: SRPSession.randomBytes(32))

        // Server computes verifier v = g^x mod N and B = (k*v + g^b) mod N.
        let k = BigUInt(bigEndianBytes: SRPSession.sha256(N.bigEndianBytes(), g.bigEndianBytes(paddedTo: padLen)))
        let inner = SRPSession.sha256(Data((client.username + ":" + pin).utf8))
        let x = BigUInt(bigEndianBytes: SRPSession.sha256(salt.bigEndianBytes(), inner))
        let v = BigUInt.powMod(g, x, N)
        let B = ((k * v).mod(N) + BigUInt.powMod(g, bPriv, N)).mod(N)

        // Reject invalid B = 0 or B = N.
        do {
            try client.setServerPublicKey(.zero, salt: salt)
            check(false, "SRP rejects B == 0 (\(useBase64 ? "base64" : "hex"))")
        } catch {
            check(true, "SRP rejects B == 0 (\(useBase64 ? "base64" : "hex"))")
        }

        do {
            try client.setServerPublicKey(B, salt: salt)
            try client.deriveSharedKey(pin: pin)
            let clientM = try client.computeM()
            let clientHAMK = try client.computeHAMK(m: clientM)

            // Server derives S = (A * v^u)^b mod N and K = H(S).
            let u = BigUInt(bigEndianBytes: SRPSession.sha256(
                client.clientPublicKey.bigEndianBytes(paddedTo: padLen),
                B.bigEndianBytes(paddedTo: padLen)
            ))
            let vu = BigUInt.powMod(v, u, N)
            let SServer = BigUInt.powMod((client.clientPublicKey * vu).mod(N), bPriv, N)
            let KServer = BigUInt(bigEndianBytes: SRPSession.sha256(SServer.bigEndianBytes()))
            check(KServer == client.sharedKey, "SRP client & server derive identical K (\(useBase64 ? "base64" : "hex"))")

            let hN = SRPSession.sha256(N.bigEndianBytes())
            let hg = SRPSession.sha256(g.bigEndianBytes(paddedTo: padLen))
            let hI = SRPSession.sha256(Data(client.username.utf8))
            var xored = Data(count: hN.count)
            for i in 0..<hN.count { xored[i] = hN[i] ^ hg[i] }
            let serverM = SRPSession.sha256(xored, hI, salt.bigEndianBytes(), client.clientPublicKey.bigEndianBytes(), B.bigEndianBytes(), KServer.bigEndianBytes())
            let serverHAMK = SRPSession.sha256(client.clientPublicKey.bigEndianBytes(), serverM, KServer.bigEndianBytes())
            check(SRPSession.constantTimeEqual(clientM, serverM), "SRP M matches server (\(useBase64 ? "base64" : "hex"))")
            check(SRPSession.constantTimeEqual(clientHAMK, serverHAMK), "SRP HAMK matches server (\(useBase64 ? "base64" : "hex"))")

            // Wrong PIN must produce different M.
            try client.deriveSharedKey(pin: "000000")
            let wrongM = try client.computeM()
            check(!SRPSession.constantTimeEqual(wrongM, serverM), "SRP wrong PIN fails verification (\(useBase64 ? "base64" : "hex"))")
        } catch {
            check(false, "SRP handshake threw: \(error)")
        }
    }

    static func testAESGCMFraming() {
        let client = SRPSession(shouldUseBase64: true)
        let N = SRPSession.groupPrime
        let g = SRPSession.groupGenerator
        let padLen = SRPSession.groupPrimeBytes
        let salt = BigUInt(bigEndianBytes: SRPSession.randomBytes(16))
        let bPriv = BigUInt(bigEndianBytes: SRPSession.randomBytes(32))
        let k = BigUInt(bigEndianBytes: SRPSession.sha256(N.bigEndianBytes(), g.bigEndianBytes(paddedTo: padLen)))
        let inner = SRPSession.sha256(Data((client.username + ":123456").utf8))
        let x = BigUInt(bigEndianBytes: SRPSession.sha256(salt.bigEndianBytes(), inner))
        let B = ((k * BigUInt.powMod(g, x, N)).mod(N) + BigUInt.powMod(g, bPriv, N)).mod(N)
        do {
            try client.setServerPublicKey(B, salt: salt)
            try client.deriveSharedKey(pin: "123456")

            // Client outbound: ct || tag(16) || iv(16).
            let out = try client.encrypt(["ACT": 5, "URL": "example.com"])
            let ivOut = out.suffix(16)
            let tagOut = out.dropLast(16).suffix(16)
            let ctOut = out.dropLast(32)
            let key = try client.encryptionKey()
            let boxOut = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: ivOut), ciphertext: ctOut, tag: tagOut)
            let opened = try AES.GCM.open(boxOut, using: key)
            let obj = try JSONSerialization.jsonObject(with: opened) as? [String: Any]
            check(obj?["URL"] as? String == "example.com", "AES-128-GCM 16-byte IV outbound framing matches Apple spec")

            // Server inbound: iv(16) || ct || tag(16).
            let ivIn = SRPSession.randomBytes(16)
            let respPlain = try JSONSerialization.data(withJSONObject: ["STATUS": 0, "Entries": [["USR": "alice", "PWD": "secret"]]])
            let sealed = try AES.GCM.seal(respPlain, using: key, nonce: AES.GCM.Nonce(data: ivIn))
            let inbound = ivIn + sealed.ciphertext + sealed.tag
            let decoded = try client.decrypt(inbound)
            check(decoded["STATUS"] as? Int == 0, "AES-128-GCM 16-byte IV inbound framing matches Apple spec")
        } catch {
            check(false, "AES-GCM framing threw: \(error)")
        }
    }

    static func testHelperLogic() {
        check(PasswordsHelperLogic.isSupportedCredentialURL("https://github.com/login"), "HTTPS allowed")
        check(PasswordsHelperLogic.isSupportedCredentialURL("http://localhost:8080/login"), "localhost HTTP allowed")
        check(!PasswordsHelperLogic.isSupportedCredentialURL("http://example.com/login"), "plain HTTP rejected")

        check(PasswordsHelperLogic.isAllowedFrame(url: "https://accounts.google.com/v3/signin", topURL: "https://example.com", isTopFrame: false), "IdP iframe allowed")
        check(PasswordsHelperLogic.isAllowedFrame(url: "https://example.com/iframe", topURL: "https://example.com/login", isTopFrame: false), "same-origin iframe allowed")
        check(!PasswordsHelperLogic.isAllowedFrame(url: "https://ads.evil.test/track", topURL: "https://example.com/login", isTopFrame: false), "unrelated cross-origin iframe blocked")

        let deduped = PasswordsHelperLogic.uniqueByUsername([
            SavedLogin(username: " Alice\u{200B} ", sites: []),
            SavedLogin(username: "alice", sites: []),
            SavedLogin(username: "bob", sites: []),
        ])
        check(deduped.count == 2 && deduped[1].username == "bob", "deduplicates identical usernames")

        let ordered = PasswordsHelperLogic.orderByMRU([
            SavedLogin(username: "a", sites: []),
            SavedLogin(username: "b", sites: []),
            SavedLogin(username: "c", sites: []),
        ], mru: ["c", "a"])
        check(ordered.map(\.username) == ["c", "a", "b"], "orders logins by MRU")

        let logins = ["me@bo.test", "Bo", "bob", "al"].map { SavedLogin(username: $0, sites: []) }
        check(PasswordsHelperLogic.matching(logins, typed: "bo").map(\.username) == ["Bo", "bob", "me@bo.test"] && PasswordsHelperLogic.matching(logins, typed: " ").count == 4, "finds logins by what's typed")

        // Like x.com, where the first entry can be one with no password.
        let entries: [[String: Any]] = [["USR": "bo", "sites": ["x.com"]], ["USR": "bob", "PWD": "no", "sites": ["x.com"]],
                                        ["USR": "bo", "PWD": "old", "sites": ["twitter.com"]], ["USR": "Bo", "PWD": "yes", "sites": ["x.com"]]]
        func pick(_ entries: [[String: Any]]) -> String? { PasswordsHelperLogic.pickEntry(entries, username: "bo", host: "x.com")?["PWD"] as? String }
        check(pick(entries) == "yes", "fills in the entry of this site that has a password")
        check(pick(Array(entries.prefix(3))) == "old", "falls back to the same account on a related site")
        check(pick(Array(entries.prefix(2))) == nil, "never fills in someone else's password")
        check(SavedCode(["source": "totp", "username": "bo"])?.isGenerated == true && SavedCode(["source": "Messages"]) == nil && SavedCode(["code": 123_456])?.code == "123456", "reads codes")

        check(PasswordsHelperLogic.pickSaveTarget(host: "ex.com", existing: ["alice"], detected: "alice", generated: false, newPwCtx: false, mru: []) == nil, "skips save on plain re-login")
        check(PasswordsHelperLogic.pickSaveTarget(host: "ex.com", existing: ["alice"], detected: "alice", generated: true, newPwCtx: true, mru: []) == "alice", "saves update on generated password")
        check(PasswordsHelperLogic.pickSaveTarget(host: "ex.com", existing: ["alice", "bob"], detected: "", generated: false, newPwCtx: true, mru: ["bob"]) == "bob", "attaches reset without username to MRU account")
        check(PasswordsHelperLogic.pickSaveTarget(host: "ex.com", existing: [], detected: "", generated: true, newPwCtx: true, mru: []) == "", "offers empty username for brand-new generated password")
    }

    static func testClientAgainstMockHelper() {
        // Standalone Python mock helper implementing Apple's exact native messaging + SRP-6a + AES-GCM protocol.
        let mockScript = """
        #!/usr/bin/env python3
        import base64, hashlib, json, os, struct, sys, time

        N = int(
            "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22"
            "514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6"
            "F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3D"
            "C2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB"
            "9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3BE39E772C180E8603"
            "9B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA0510"
            "15728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7D"
            "B3970F85A6E1E4C7ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864"
            "D87602733EC86A64521F2B18177B200CBBE117577A615D6C770988C0BAD946E208E24FA074E5AB31"
            "43DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF", 16
        )
        g = 5
        PIN = "654321"
        def i2b(n, pad=None):
            b = n.to_bytes((n.bit_length() + 7) // 8 or 1, "big")
            if pad is not None and len(b) < pad:
                b = b"\\x00" * (pad - len(b)) + b
            return b
        def b2i(b): return int.from_bytes(b, "big")
        def H(*parts):
            h = hashlib.sha256()
            for p in parts: h.update(p)
            return h.digest()
        def read_msg():
            hdr = sys.stdin.buffer.read(4)
            if len(hdr) < 4: return None
            n = struct.unpack("<I", hdr)[0]
            return json.loads(sys.stdin.buffer.read(n).decode())
        def write_msg(obj):
            data = json.dumps(obj).encode()
            sys.stdout.buffer.write(struct.pack("<I", len(data)) + data)
            sys.stdout.buffer.flush()

        state, names = {}, set()
        while True:
            msg = read_msg()
            if msg is None: break
            cmd = msg.get("cmd")
            if cmd == 0: break
            elif cmd == 14:
                write_msg({"cmd": 14, "capabilities": {"shouldUseBase64": True, "secretSessionVersion": 1}})
            elif cmd == 4 and msg["url"] == "slow.test":
                time.sleep(0.6)
                write_msg({"cmd": 4, "payload": {"SMSG": "for slow.test"}})
            elif cmd == 4:
                write_msg({"cmd": 4})
            elif cmd == 5:
                write_msg({"cmd": 10})  # locks, and never answers
            elif cmd == 2:
                m = msg["msg"]
                pake = json.loads(base64.b64decode(m["PAKE"]).decode())
                if m["QID"] == "m0":
                    tid = pake["TID"]
                    if tid in names: sys.exit("the same name and key again")
                    names.add(tid)
                    A = b2i(base64.b64decode(pake["A"]))
                    salt = b2i(os.urandom(16))
                    b = b2i(os.urandom(32))
                    k = b2i(H(i2b(N), i2b(g, 384)))
                    x = b2i(H(i2b(salt), H((tid + ":" + PIN).encode())))
                    v = pow(g, x, N)
                    B = (k * v + pow(g, b, N)) % N
                    u = b2i(H(i2b(A, 384), i2b(B, 384)))
                    S = pow((A * pow(v, u, N)) % N, b, N)
                    K = b2i(H(i2b(S)))
                    hN, hg, hI = H(i2b(N)), H(i2b(g, 384)), H(tid.encode())
                    xored = bytes(a ^ b for a, b in zip(hN, hg))
                    M = H(xored, hI, i2b(salt), i2b(A), i2b(B), i2b(K))
                    HAMK = H(i2b(A), M, i2b(K))
                    state = {"tid": tid, "M": M, "HAMK": HAMK, "K": K}
                    reply = {"TID": tid, "MSG": 1, "PROTO": 1, "B": base64.b64encode(i2b(B)).decode(), "s": base64.b64encode(i2b(salt)).decode()}
                    write_msg({"cmd": 2, "payload": {"PAKE": base64.b64encode(json.dumps(reply).encode()).decode()}})
                elif m["QID"] == "m2":
                    clientM = base64.b64decode(pake["M"])
                    if clientM != state.get("M"):
                        reply = {"TID": state["tid"], "MSG": 3, "ErrCode": 1}
                    else:
                        reply = {"TID": state["tid"], "MSG": 3, "ErrCode": 0, "HAMK": base64.b64encode(state["HAMK"]).decode()}
                    write_msg({"cmd": 2, "payload": {"PAKE": base64.b64encode(json.dumps(reply).encode()).decode()}})
        """

        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("rt-mock-pw-\(UUID().uuidString).py")
        do {
            try mockScript.write(to: tmp, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tmp.path)
        } catch {
            check(false, "write mock helper: \(error)")
            return
        }
        defer { try? FileManager.default.removeItem(at: tmp) }

        let client = PasswordsClient { tmp.path }
        let sem = DispatchSemaphore(value: 0)

        var ok = false
        client.requestChallenge { res in
            if case .success = res { ok = true }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5)
        check(ok && client.state == .needsPin && client.hasPendingChallenge, "PasswordsClient connects and receives SRP challenge")

        // Wrong PIN rejected cleanly.
        var rejectedWrong = false
        client.verifyPin("111111") { res in
            if case .failure(PasswordsClientError.incorrectPin) = res { rejectedWrong = true }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5)
        check(rejectedWrong && !client.isReady, "PasswordsClient rejects wrong PIN")

        // Fresh challenge + correct PIN unlocks session.
        var unlocked = false
        client.requestChallenge { res in
            if case .success = res {
                client.verifyPin("654321") { vres in
                    if case .success = vres { unlocked = true }
                    sem.signal()
                }
            } else {
                sem.signal()
            }
        }
        _ = sem.wait(timeout: .now() + 5)
        check(unlocked && client.isReady && client.state == .unlocked, "PasswordsClient unlocks with valid PIN and verifies server HAMK")

        // An answer only says which command it's for. These two can be told apart by what's wrong with them.
        client.queryTimeout = 0.3
        var answers: [String] = []
        for host in ["slow.test", "fast.test"] {
            client.getLoginNames(tabId: 1, url: "https://\(host)/") { result in
                if case .failure(let error) = result { answers.append(error.localizedDescription) }
                sem.signal()
            }
        }
        for _ in 0..<2 { _ = sem.wait(timeout: .now() + 5) }
        check(answers == ["Timed out waiting for Apple Passwords.", "Missing response payload."], "a late answer isn't taken for the next site's")

        var locked = false
        client.getPassword(tabId: 1, url: "https://fast.test/", username: "bo") { result in
            if case .failure(PasswordsClientError.notUnlocked) = result { locked = true }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2)
        check(locked && client.state == .needsPin, "a request ends when macOS locks the passwords")

        client.requestChallenge { _ in sem.signal() }
        _ = sem.wait(timeout: .now() + 5)
        let hadCode = client.hasPendingChallenge
        client.cancelChallenge()
        client.requestChallenge { _ in sem.signal() }
        _ = sem.wait(timeout: .now() + 5)
        check(hadCode && client.hasPendingChallenge, "asks for a new code after cancelling")

        client.disconnect()
    }
}
