import SwiftUI
import FugueCore

/// Inline warning for `http://` Base URLs. Public plain HTTP is blocked (only HTTPS,
/// loopback HTTP, and private LAN/mDNS HTTP are allowed for model endpoints). LAN HTTP
/// displays an explicit non-blocking plaintext risk notice.
struct InsecureHTTPWarningView: View {
    let baseURL: String

    var body: some View {
        if NetworkLocation.isInsecureModelServiceURL(baseURL) {
            Label {
                Text("公网地址请使用 HTTPS 保护密钥和对话内容。仅本机或局域网可使用 HTTP。")
            } icon: {
                Image(systemName: "exclamationmark.shield.fill")
            }
            .font(.caption2)
            .foregroundStyle(DS.StatusText.error)
        } else if NetworkLocation.isPlainHTTPToLocalNetwork(baseURL) {
            Label {
                Text("当前使用局域网明文 HTTP，数据与密钥不会加密传输，请仅在可信私有网络中使用。")
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .font(.caption2)
            .foregroundStyle(.orange)
        }
    }
}
