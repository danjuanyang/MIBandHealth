import CryptoKit
import Foundation
import Security

/// Xiaomi Mi Fitness protocol cryptography.
/// Ported from miband-pulse `packages/core/src/miclient/crypto.ts`
/// (CC BY-NC-SA 4.0, see NOTICE.md). Hashes use CryptoKit; RC4 is the
/// Xiaomi "skipped" variant that discards the first 1024 keystream bytes.
enum MiCrypto {

    static func md5HexUpper(_ input: String) -> String {
        Insecure.MD5.hash(data: Data(input.utf8))
            .map { String(format: "%02X", $0) }.joined()
    }

    static func sha1Base64(_ input: String) -> String {
        Data(Insecure.SHA1.hash(data: Data(input.utf8))).base64EncodedString()
    }

    static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    static func generateDeviceId() -> String {
        "wb_" + randomBytes(12).map { String(format: "%02x", $0) }.joined()
    }

    /// base64(SHA-1("nonce=" + nonce + "&" + ssecurity))
    /// `nonce` MUST be the raw 64-bit string from the response text —
    /// round-tripping it through a JSON number loses precision.
    static func clientSign(nonce: String, ssecurity: String) -> String {
        sha1Base64("nonce=\(nonce)&\(ssecurity)")
    }

    static func generateNonce(now: Date = Date()) -> String {
        var buf = randomBytes(8)
        let minutes = UInt32(truncatingIfNeeded: Int64(now.timeIntervalSince1970) / 60)
        buf.append(UInt8((minutes >> 24) & 0xff))
        buf.append(UInt8((minutes >> 16) & 0xff))
        buf.append(UInt8((minutes >> 8) & 0xff))
        buf.append(UInt8(minutes & 0xff))
        return buf.base64EncodedString()
    }

    static func signedNonce(ssecurityBase64: String, nonceBase64: String) throws -> String {
        guard let ssec = Data(base64Encoded: ssecurityBase64),
              let nonce = Data(base64Encoded: nonceBase64) else {
            throw MiAuthError.message("无效的 ssecurity / nonce 编码")
        }
        return sha256(ssec + nonce).base64EncodedString()
    }

    static func rc4Transform(signedNonceBase64: String, payload: Data) throws -> Data {
        guard let key = Data(base64Encoded: signedNonceBase64) else {
            throw MiAuthError.message("无效的 signedNonce 编码")
        }
        var rc4 = SkippedRC4(key: key)
        return rc4.process(payload)
    }

    struct EncryptedRequest: Sendable {
        var nonce: String
        var data: String
        var rc4Hash: String
        var signature: String
        var signedNonce: String

        var formFields: [(String, String)] {
            [("_nonce", nonce), ("data", data),
             ("rc4_hash__", rc4Hash), ("signature", signature)]
        }
    }

    static func buildEncryptedRequest(path: String, ssecurity: String,
                                      plaintext: String) throws -> EncryptedRequest {
        let nonce = generateNonce()
        let signed = try signedNonce(ssecurityBase64: ssecurity, nonceBase64: nonce)

        let rc4HashPlain = sha1Base64("POST&\(path)&data=\(plaintext)&\(signed)")
        let rc4Hash = try rc4Transform(signedNonceBase64: signed,
                                       payload: Data(rc4HashPlain.utf8)).base64EncodedString()
        let data = try rc4Transform(signedNonceBase64: signed,
                                    payload: Data(plaintext.utf8)).base64EncodedString()
        let signature = sha1Base64("POST&\(path)&data=\(data)&rc4_hash__=\(rc4Hash)&\(signed)")

        return EncryptedRequest(nonce: nonce, data: data, rc4Hash: rc4Hash,
                                signature: signature, signedNonce: signed)
    }

    static func decryptResponseText(signedNonce: String, responseBase64: String) throws -> String {
        let cleaned = responseBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let cipher = Data(base64Encoded: cleaned) else {
            throw MiAuthError.message("响应不是有效的 Base64")
        }
        let plain = try rc4Transform(signedNonceBase64: signedNonce, payload: cipher)
        guard let text = String(data: plain, encoding: .utf8) else {
            throw MiAuthError.sessionExpired("解密后的响应不是有效文本，会话可能已过期")
        }
        return text
    }
}

/// RC4 with the first 1024 keystream bytes discarded (Xiaomi variant).
struct SkippedRC4 {
    private var s: [UInt8]
    private var i = 0
    private var j = 0

    init(key: Data) {
        precondition(!key.isEmpty, "RC4 key must not be empty")
        s = (0...255).map { UInt8($0) }
        var j = 0
        let keyBytes = [UInt8](key)
        for idx in 0...255 {
            j = (j + Int(s[idx]) + Int(keyBytes[idx % keyBytes.count])) & 0xff
            s.swapAt(idx, j)
        }
        for _ in 0..<1024 { _ = nextKeystreamByte() }
    }

    private mutating func nextKeystreamByte() -> UInt8 {
        i = (i + 1) & 0xff
        j = (j + Int(s[i])) & 0xff
        s.swapAt(i, j)
        return s[(Int(s[i]) + Int(s[j])) & 0xff]
    }

    mutating func process(_ input: Data) -> Data {
        var out = Data(capacity: input.count)
        for byte in input {
            out.append(byte ^ nextKeystreamByte())
        }
        return out
    }
}
