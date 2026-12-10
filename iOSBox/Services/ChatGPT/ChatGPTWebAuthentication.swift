import AuthenticationServices
import CryptoKit
import Foundation
import Security
import UIKit

@MainActor
final class ChatGPTWebAuthentication: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = ChatGPTWebAuthentication()

    struct PKCEPair: Sendable, Equatable {
        let verifier: String
        let challenge: String
    }

    private nonisolated static func secureRandomData(byteCount: Int, fallback: () -> String) -> Data {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        return SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess
            ? Data(bytes) : Data(fallback().utf8)
    }

    nonisolated static func generatePKCEPair() -> PKCEPair {
        let verifier = base64URLEncode(secureRandomData(byteCount: 32) { UUID().uuidString + UUID().uuidString })
        let challenge = base64URLEncode(Data(SHA256.hash(data: Data(verifier.utf8))))
        return PKCEPair(verifier: verifier, challenge: challenge)
    }

    nonisolated static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    nonisolated static func generateStateNonce() -> String {
        base64URLEncode(secureRandomData(byteCount: 16) { UUID().uuidString })
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive }?.windows.first { $0.isKeyWindow }
            ?? scenes.flatMap(\.windows).first ?? ASPresentationAnchor()
    }
}
