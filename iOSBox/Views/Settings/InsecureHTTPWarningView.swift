import SwiftUI
import FugueCore

/// Inline warning for `http://` Base URLs that point at a public host. iOS App Transport
/// Security blocks those loads (only local / LAN HTTP is allowed), and keys would be sent
/// in clear text anyway.
struct InsecureHTTPWarningView: View {
    let baseURL: String

    var body: some View {
        if NetworkLocation.isInsecureServiceURL(baseURL) {
            Label {
                Text("请使用 HTTPS 保护密钥和对话内容。仅本机回环地址可使用 HTTP。")
            } icon: {
                Image(systemName: "exclamationmark.shield.fill")
            }
            .font(.caption2)
            .foregroundStyle(DS.StatusText.error)
        }
    }
}
