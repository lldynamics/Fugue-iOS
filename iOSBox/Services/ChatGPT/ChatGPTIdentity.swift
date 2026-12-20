import Foundation
import Security
import FugueCore

enum ChatGPTIdentity {
    struct Identity: Decodable {
        let sub: String
        let email: String?
    }

    static func verify(_ token: String, clientID: String, nonce: String) async throws -> Identity {
        let request = URLRequest(url: URL(string: "https://auth.openai.com/.well-known/jwks.json")!)
        let (keys, response) = try await BoundedHTTPDataReader.data(for: request, session: ChatGPTPlan.http, maxBytes: 256 * 1024)
        guard response.statusCode == 200 else { throw ChatGPTPlanError.service(response.statusCode) }
        return try verify(token, clientID: clientID, nonce: nonce, keys: keys)
    }

    static func verify(_ token: String, clientID: String, nonce: String, keys: Data, now: Date = Date()) throws -> Identity {
        let latestValidStartTime = now.timeIntervalSince1970 + 60
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard token.utf8.count <= 65536, parts.count == 3,
              let headerData = decode(String(parts[0])), let payload = decode(String(parts[1])), let signature = decode(String(parts[2])),
              let header = try JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              header["alg"] as? String == "RS256", let kid = header["kid"] as? String, !kid.isEmpty,
              let jwks = try JSONSerialization.jsonObject(with: keys) as? [String: Any],
              let items = jwks["keys"] as? [[String: Any]],
              let jwk = items.first(where: { $0["kid"] as? String == kid && $0["kty"] as? String == "RSA" }),
              (jwk["alg"] as? String ?? "RS256") == "RS256", (jwk["use"] as? String ?? "sig") == "sig",
              let n = jwk["n"] as? String, let rawModulus = decode(n),
              let e = jwk["e"] as? String, let rawExponent = decode(e) else { throw ChatGPTPlanError.authorization }
        let modulus = stripLeadingZeros(rawModulus)
        let exponent = stripLeadingZeros(rawExponent)
        guard modulus.count >= 256, !exponent.isEmpty else { throw ChatGPTPlanError.authorization }
        let keyBytes = der(0x30, integer(modulus) + integer(exponent))
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        guard let key = SecKeyCreateWithData(keyBytes as CFData, attributes, nil),
              SecKeyGetBlockSize(key) >= 256,
              SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                                    Data(parts.prefix(2).joined(separator: ".").utf8) as CFData, signature as CFData, nil),
              let claims = try JSONSerialization.jsonObject(with: payload) as? [String: Any],
              claims["iss"] as? String == "https://auth.openai.com", claims["nonce"] as? String == nonce,
              let exp = numericClaim(claims["exp"]), exp > now.timeIntervalSince1970,
              let issued = numericClaim(claims["iat"]), issued <= latestValidStartTime else { throw ChatGPTPlanError.authorization }
        if let rawNbf = claims["nbf"] {
            guard let nbf = numericClaim(rawNbf), nbf <= latestValidStartTime else { throw ChatGPTPlanError.authorization }
        }
        let audiences = claims["aud"] as? [String] ?? [claims["aud"] as? String ?? ""]
        guard audiences.contains(clientID), (audiences.count == 1 || claims["azp"] as? String == clientID),
              (claims["azp"] as? String ?? clientID) == clientID else { throw ChatGPTPlanError.authorization }
        let identity = try JSONDecoder().decode(Identity.self, from: payload)
        guard !identity.sub.isEmpty else { throw ChatGPTPlanError.authorization }
        return identity
    }

    private static func decode(_ text: String) -> Data? {
        let value = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: value + String(repeating: "=", count: (4 - value.count % 4) % 4))
    }

    private static func numericClaim(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let result = number.doubleValue
        return result.isFinite ? result : nil
    }

    private static func stripLeadingZeros(_ data: Data) -> Data {
        Data(data.drop(while: { $0 == 0 }))
    }

    // Security imports RSA public keys in PKCS#1 DER form.
    private static func integer(_ bytes: Data) -> Data {
        let stripped = stripLeadingZeros(bytes)
        guard !stripped.isEmpty else { return der(0x02, Data([0])) }
        return der(0x02, stripped.first.map { $0 >= 128 } == true ? Data([0]) + stripped : stripped)
    }

    private static func der(_ tag: UInt8, _ value: Data) -> Data {
        var count = value.count
        var length: [UInt8] = []
        while count > 0 { length.insert(UInt8(count & 255), at: 0); count >>= 8 }
        let prefix = value.count < 128 ? [UInt8(value.count)] : [0x80 | UInt8(length.count)] + length
        return Data([tag] + prefix) + value
    }
}
