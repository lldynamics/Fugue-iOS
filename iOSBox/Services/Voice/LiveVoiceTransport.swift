import Foundation
import FugueCore
import FugueLLM

protocol LiveVoiceSocket: AnyObject, Sendable {
    func resume()
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
}

extension URLSessionWebSocketTask: LiveVoiceSocket {}

/// Manages the underlying WebSocket transport, per-frame consent/provider validation, and receive loop.
@MainActor
final class LiveVoiceTransport {
    typealias SocketFactory = (URLSession, URLRequest) -> any LiveVoiceSocket

    let makeSocket: SocketFactory
    private(set) var socket: (any LiveVoiceSocket)?
    private var session: URLSession?
    private var receiver: Task<Void, Never>?

    var validateProvider: (() throws -> Void)?
    var validateSocketConnection: (() throws -> Void)?

    init(
        makeSocket: @escaping SocketFactory = { session, request in
            let socket = session.webSocketTask(with: request)
            socket.maximumMessageSize = 4 * 1024 * 1024
            return socket
        }
    ) {
        self.makeSocket = makeSocket
    }

    func isCurrentSocket(_ candidate: any LiveVoiceSocket) -> Bool {
        socket === candidate
    }

    func validateOutbound() throws {
        try AppCompliance.requireConsent()
        try validateProvider?()
    }

    func send(_ json: [String: Any], to targetSocket: (any LiveVoiceSocket)? = nil) async throws {
        guard let activeSocket = targetSocket ?? socket else { return }
        let data = try JSONSerialization.data(withJSONObject: json)
        try await activeSocket.send(.string(String(decoding: data, as: UTF8.self)))
    }

    func sendValidatedFrames(
        _ frames: [[String: Any]],
        to targetSocket: (any LiveVoiceSocket)? = nil,
        shouldContinue: () -> Bool
    ) async throws {
        for frame in frames {
            guard shouldContinue() else { return }
            try validateOutbound()
            try await send(frame, to: targetSocket)
        }
    }

    func openAndReceive(
        adapter: any RealtimeVoiceProtocolAdapter,
        provider: ProviderConfig,
        config: RealtimeSessionConfiguration,
        generationID id: UUID,
        state: LiveVoiceCallState,
        onFrame: @escaping @MainActor (_ json: [String: Any], _ socket: any LiveVoiceSocket) async throws -> Void,
        onFailure: @escaping @MainActor (_ message: String, _ generationID: UUID) -> Void
    ) async throws {
        try validateProvider?()
        try validateSocketConnection?()
        let request = try adapter.makeWebSocketRequest(
            apiKey: provider.apiKey,
            customHeaders: provider.resolvedCustomHeaders,
            config: config
        )
        close()
        let urlSession = URLSession(configuration: .ephemeral, delegate: SameOriginRedirectDelegate.shared, delegateQueue: nil)
        session = urlSession
        let ws = makeSocket(urlSession, request)
        socket = ws
        ws.resume()

        try await sendValidatedFrames(adapter.connectFrames(for: config), to: ws) {
            state.phase == .connecting(generation: id) || state.phase == .active(generation: id)
        }
        guard isCurrentSocket(ws), state.phase.generation == id, state.isRunning else { return }
        if !state.isReadyForSpeech {
            state.status = String(localized: "正在连接语音模型…")
        }

        receiver?.cancel()
        receiver = Task { @MainActor [weak self, weak state] in
            do {
                while !Task.isCancelled {
                    let frame = try await ws.receive()
                    guard let self, let state, state.phase.generation == id, self.socket === ws else { return }
                    let data: Data
                    switch frame {
                    case .data(let d): data = d
                    case .string(let s): data = Data(s.utf8)
                    @unknown default: continue
                    }
                    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                    try await onFrame(json, ws)
                }
            } catch {
                if state?.phase.generation == id && self?.socket === ws && !Task.isCancelled {
                    onFailure(error.localizedDescription, id)
                }
            }
        }
    }

    deinit {
        receiver?.cancel()
        session?.invalidateAndCancel()
    }

    func close() {
        receiver?.cancel()
        receiver = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
    }

    func reset() {
        validateProvider = nil
        validateSocketConnection = nil
        close()
    }
}
