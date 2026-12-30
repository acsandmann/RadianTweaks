// Stands in for macOS's Passwords helper, in tests/passwords-list.sh. It speaks the same protocol, with logins of its own.
// The code is always 123456.
import CryptoKit
import Foundation

@main enum Helper {
    static let logins = ["alice@example.com", "bob", "bobby@example.com", "slow"]

    static func write(_ message: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: message)
        var length = UInt32(data.count).littleEndian
        FileHandle.standardOutput.write(Data(bytes: &length, count: 4) + data)
    }

    static func read() -> [String: Any]? {
        guard let head = try? FileHandle.standardInput.read(upToCount: 4), head.count == 4 else { return nil }
        let length = head.reversed().reduce(0) { $0 << 8 | Int($1) }
        return (try? FileHandle.standardInput.read(upToCount: length)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    static func json(_ data: Data) -> [String: Any] { try! JSONSerialization.jsonObject(with: data) as! [String: Any] }

    static func main() {
        let N = SRPSession.groupPrime, g = SRPSession.groupGenerator, pad = SRPSession.groupPrimeBytes
        func hash(_ parts: Data...) -> Data { parts.reduce(into: SHA256()) { $0.update(data: $1) }.finalize().withUnsafeBytes { Data($0) } }
        func number(_ data: Data) -> BigUInt { BigUInt(bigEndianBytes: data) }
        var name = "", proof = Data(), answer = Data(), key = SymmetricKey(size: .bits128)

        func pake(_ reply: [String: Any]) {
            write(["cmd": 2, "payload": ["PAKE": try! JSONSerialization.data(withJSONObject: reply.merging(["TID": name]) { $1 }).base64EncodedString()]])
        }
        func secret(_ cmd: Int, _ reply: [String: Any]) {
            let iv = SRPSession.randomBytes(16), box = try! AES.GCM.seal(JSONSerialization.data(withJSONObject: reply), using: key, nonce: .init(data: iv))
            write(["cmd": cmd, "payload": ["SMSG": ["TID": name, "SDATA": (iv + box.ciphertext + box.tag).base64EncodedString()]]])
        }

        while let message = read(), let cmd = message["cmd"] as? Int, cmd != 0 {
            var asked: [String: Any] = [:]
            if let text = (message["payload"] as? [String: Any])?["SMSG"] as? String, let data = Data(base64Encoded: json(Data(text.utf8))["SDATA"] as! String) {
                let box = try! AES.GCM.SealedBox(nonce: .init(data: data.suffix(16)), ciphertext: data.dropLast(32), tag: data.dropLast(16).suffix(16))
                asked = json(try! AES.GCM.open(box, using: key))
            }
            switch cmd {
            case 14: write(["cmd": 14, "capabilities": ["shouldUseBase64": true, "secretSessionVersion": 1, "canFillOneTimeCodes": true]])
            case 2:
                let body = message["msg"] as! [String: Any], hello = json(Data(base64Encoded: body["PAKE"] as! String)!)
                if body["QID"] as? String == "m0" {
                    name = hello["TID"] as! String
                    let A = number(Data(base64Encoded: hello["A"] as! String)!), salt = number(SRPSession.randomBytes(16)), b = number(SRPSession.randomBytes(32))
                    let k = number(hash(N.bigEndianBytes(), g.bigEndianBytes(paddedTo: pad)))
                    let v = BigUInt.powMod(g, number(hash(salt.bigEndianBytes(), hash(Data("\(name):123456".utf8)))), N)
                    let B = ((k * v).mod(N) + BigUInt.powMod(g, b, N)).mod(N)
                    let u = number(hash(A.bigEndianBytes(paddedTo: pad), B.bigEndianBytes(paddedTo: pad)))
                    let K = number(hash(BigUInt.powMod((A * BigUInt.powMod(v, u, N)).mod(N), b, N).bigEndianBytes()))
                    let both = Data(zip(hash(N.bigEndianBytes()), hash(g.bigEndianBytes(paddedTo: pad))).map { $0 ^ $1 })
                    proof = hash(both, hash(Data(name.utf8)), salt.bigEndianBytes(), A.bigEndianBytes(), B.bigEndianBytes(), K.bigEndianBytes())
                    answer = hash(A.bigEndianBytes(), proof, K.bigEndianBytes())
                    key = SymmetricKey(data: K.bigEndianBytes(paddedTo: 32).prefix(16))
                    pake(["MSG": 1, "PROTO": 1, "B": B.bigEndianBytes().base64EncodedString(), "s": salt.bigEndianBytes().base64EncodedString()])
                } else if Data(base64Encoded: hello["M"] as! String) == proof {
                    pake(["MSG": 3, "ErrCode": 0, "HAMK": answer.base64EncodedString()])
                } else {
                    pake(["MSG": 3, "ErrCode": 1])
                }
            case 4: secret(4, ["STATUS": 0, "Entries": logins.map { ["USR": $0, "sites": ["localhost"]] }])
            case 5:
                let user = asked["USR"] as! String
                if user == "slow" { sleep(3) }  // like Touch ID
                secret(5, ["STATUS": 0, "Entries": [["USR": user, "PWD": "password of \(user)", "sites": ["localhost"]]]])
            case 16, 17: secret(cmd, ["STATUS": 0, "Entries": [["source": "totp", "username": "bob", "domain": "localhost", "code": cmd == 17 ? "246810" : ""]]])
            default: break
            }
        }
    }
}
