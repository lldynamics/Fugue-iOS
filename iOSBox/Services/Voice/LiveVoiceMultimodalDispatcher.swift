import Foundation
import FugueCore
import FugueLLM
import UIKit

/// Coordinates camera/book-page JPEG encoding + streaming and concurrent in-call tool execution.
@MainActor
final class LiveVoiceMultimodalDispatcher {
    static let maximumToolCallsPerSession = 24
    static let maximumImageFrameBytes = 2 * 1024 * 1024

    var toolHandler: (@MainActor (_ callID: String, _ name: String, _ argumentsJSON: String) async -> (label: String, outputJSON: String))?
    var isToolResultAuthorized: (@MainActor (_ name: String) -> Bool)?

    private var activeToolTasks: [String: Task<Void, Never>] = [:]
    private var executions: [String: UUID] = [:]
    private var activeToolLabels: [String: String] = [:]

    func reset(state: LiveVoiceCallState) {
        for task in activeToolTasks.values {
            task.cancel()
        }
        executions.removeAll()
        activeToolTasks.removeAll()
        activeToolLabels.removeAll()
        state.activeToolCallLabel = nil
    }

    func sendImage(
        _ image: UIImage,
        caption: String? = nil,
        triggerResponse: Bool = true,
        state: LiveVoiceCallState,
        transport: LiveVoiceTransport,
        adapter: (any RealtimeVoiceProtocolAdapter)?
    ) async {
        guard state.isRunning, !state.isFinishing else { return }
        guard let jpegData = Self.encodeLiveJPEG(image) else {
            state.status = String(localized: "画面编码失败，请重试。")
            return
        }
        do {
            try await sendImageFrame(
                jpegData: jpegData,
                caption: caption,
                triggerResponse: triggerResponse,
                state: state,
                transport: transport,
                adapter: adapter
            )
        } catch {
            state.status = error.localizedDescription
        }
    }

    func sendImageFrame(
        jpegData: Data,
        caption: String? = nil,
        triggerResponse: Bool = true,
        state: LiveVoiceCallState,
        transport: LiveVoiceTransport,
        adapter: (any RealtimeVoiceProtocolAdapter)?
    ) async throws {
        guard state.isReadyForSpeech,
              !state.changingTurnMode, !state.isFinishing,
              let socket = transport.socket,
              let adapter,
              let id = state.phase.generation else {
            return
        }
        guard !jpegData.isEmpty, jpegData.count <= Self.maximumImageFrameBytes else {
            throw ModelTaskError.invalid(String(localized: "画面体积过大，请缩小后重试。"))
        }
        try transport.validateOutbound()
        let frames = adapter.imageInputFrames(jpegData: jpegData, caption: caption, triggerResponse: triggerResponse)
        guard !frames.isEmpty else { return }
        try await transport.sendValidatedFrames(frames, to: socket) {
            state.phase.generation == id && !state.changingTurnMode && state.isReadyForSpeech && transport.isCurrentSocket(socket)
        }
        guard state.phase.generation == id, transport.isCurrentSocket(socket), !state.changingTurnMode else { return }
        state.sentImageFrameCount += 1
        state.lastSharedImageThumbnail = jpegData
        state.status = String(localized: "已发送画面（第 \(state.sentImageFrameCount) 张）")
    }

    func scheduleToolCall(
        callID: String,
        name: String,
        argumentsJSON: String,
        socket: any LiveVoiceSocket,
        generationID id: UUID,
        state: LiveVoiceCallState,
        transport: LiveVoiceTransport,
        adapterProvider: @escaping @MainActor () -> (any RealtimeVoiceProtocolAdapter)?,
        onFail: @escaping @MainActor (String) -> Void
    ) {
        guard state.phase.generation == id, state.isRunning, !state.isFinishing,
              activeToolTasks[callID] == nil else { return }
        guard activeToolTasks.count < Self.maximumToolCallsPerSession else {
            onFail(String(localized: "本轮工具调用已达上限。"))
            return
        }
        let permitted = state.executedToolCallCount < Self.maximumToolCallsPerSession
        if permitted { state.executedToolCallCount += 1 }
        let fallbackLabel = Self.defaultToolDisplayLabel(for: name)
        activeToolLabels[callID] = fallbackLabel
        state.activeToolCallLabel = fallbackLabel

        let execution = UUID()
        executions[callID] = execution
        activeToolTasks[callID] = Task { @MainActor [weak self, weak state] in
            guard let self, let state else { return }
            defer {
                if self.executions[callID] == execution {
                    self.executions.removeValue(forKey: callID)
                    self.activeToolTasks.removeValue(forKey: callID)
                    self.activeToolLabels.removeValue(forKey: callID)
                    if state.phase.generation == id { state.activeToolCallLabel = self.activeToolLabels.values.first }
                }
            }

            guard !Task.isCancelled, self.executions[callID] == execution, state.phase.generation == id else { return }
            let outputJSON: String
            if !permitted {
                outputJSON = #"{"error":"Tool call limit reached for this voice session."}"#
            } else if let handler = self.toolHandler {
                let result = await handler(callID, name, argumentsJSON)
                guard !Task.isCancelled, self.executions[callID] == execution, state.phase.generation == id else { return }
                if !result.label.isEmpty {
                    self.activeToolLabels[callID] = result.label
                    state.activeToolCallLabel = result.label
                }
                outputJSON = result.outputJSON
            } else {
                outputJSON = #"{"error":"Tool execution is not enabled for this voice session."}"#
            }

            guard !Task.isCancelled,
                  state.phase.generation == id,
                  state.isRunning,
                  !state.isFinishing,
                  transport.isCurrentSocket(socket),
                  let adapter = adapterProvider() else {
                return
            }

            do {
                try transport.validateOutbound()
                let replyFrames = adapter.toolResultFrames(callID: callID, name: name, outputJSON: outputJSON)
                try await transport.sendValidatedFrames(replyFrames, to: socket) {
                    !Task.isCancelled && state.phase.generation == id && state.isRunning && !state.isFinishing
                        && (self.isToolResultAuthorized?(name) ?? true)
                }
                guard !Task.isCancelled, state.phase.generation == id else { return }
            } catch {
                if state.phase.generation == id && !Task.isCancelled {
                    onFail(error.localizedDescription)
                }
            }
        }
    }

    func cancelToolCalls(_ callIDs: [String], state: LiveVoiceCallState) {
        for callID in callIDs {
            executions.removeValue(forKey: callID)
            activeToolTasks.removeValue(forKey: callID)?.cancel()
            activeToolLabels.removeValue(forKey: callID)
        }
        state.activeToolCallLabel = activeToolLabels.values.first
    }

    static func defaultToolDisplayLabel(for toolName: String) -> String {
        switch toolName {
        case "search_documents":
            return String(localized: "检索绑定书籍")
        case "propose_memory":
            return String(localized: "记录个人备忘")
        default:
            return toolName
        }
    }

    static func encodeLiveJPEG(_ image: UIImage, maxDimension: CGFloat = 1024, quality: CGFloat = 0.74) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let longest = max(size.width, size.height)
        let scale = longest > maxDimension ? (maxDimension / longest) : 1.0
        let targetSize = CGSize(
            width: max(16, (size.width * scale).rounded()),
            height: max(16, (size.height * scale).rounded())
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let rendered = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: targetSize))
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return rendered.jpegData(compressionQuality: quality)
    }
}
