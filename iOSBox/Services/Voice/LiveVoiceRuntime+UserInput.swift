import UIKit
import FugueLLM

extension LiveVoiceRuntime {
    func beginManualTurn() async {
        await turns.beginManualTurn(
            state: state,
            transport: transport,
            adapter: activeAdapter,
            interruptPlayback: { [weak self] in
                self?.interruptPlayback()
            },
            cancelActiveResponse: { [weak self] in
                guard let self, let response = self.activeResponse, let socket = self.transport.socket else { return }
                try await self.cancelResponse(response, on: socket)
            },
            saveCheckpoint: { [weak self] in
                try self?.savePracticeCheckpoint()
            },
            onFail: { [weak self] error in self?.transportFailed(error) }
        )
    }

    func submitManualTurn() async {
        await turns.submitManualTurn(
            state: state,
            isInChat: inChat,
            transport: transport,
            adapter: activeAdapter,
            saveCheckpoint: { [weak self] in
                try self?.savePracticeCheckpoint()
            },
            onFail: { [weak self] error in self?.transportFailed(error) }
        )
    }

    @discardableResult
    func sendText(_ raw: String) async -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard turns.automaticUtterance == nil else {
            state.status = String(localized: "请等当前发言结束后再发送文字。", table: "VoiceMemory")
            return false
        }
        guard !text.isEmpty, text.count <= 4000,
              state.isReadyForSpeech, !state.changingTurnMode, !state.sendingText,
              state.manualTurn == .idle,
              let adapter = activeAdapter, let socket = transport.socket,
              let id = state.phase.generation else { return false }
        state.sendingText = true
        defer { if state.phase.generation == id { state.sendingText = false } }
        func current() -> Bool {
            state.phase.generation == id && state.isReadyForSpeech && transport.isCurrentSocket(socket)
        }
        do {
            try transport.validateOutbound()
            let truncate = interruptPlayback()
            if let activeResponse { try await cancelResponse(activeResponse, on: socket) }
            if let truncate, current() { try await transport.send(truncate, to: socket) }
            let key = UUID().uuidString
            guard current() else { return false }
            try transcript.rememberItem(key)
            if state.usesTapTurns { turns.expectReply(state: state) }
            turns.learnerTurnEndedAt = DispatchTime.now().uptimeNanoseconds
            try await transport.sendValidatedFrames(adapter.textInputFrames(text, manual: state.usesTapTurns), to: socket, shouldContinue: current)
            guard current() else { return false }
            try transcript.transcribe(item: key, role: .user, text: text, replaceIfExisting: false, final: true)
            try checkpoint?(transcript.lines)
            try savePracticeCheckpoint()
            return true
        } catch {
            if current() { transportFailed(error) }
            return false
        }
    }

    /// Encodes a captured camera photo or book page into a compact metadata-stripped JPEG and streams it into the live call.
    func sendImage(_ image: UIImage, caption: String? = nil, triggerResponse: Bool = true) async {
        await multimodal.sendImage(
            image,
            caption: caption,
            triggerResponse: triggerResponse,
            state: state,
            transport: transport,
            adapter: activeAdapter
        )
    }

    /// Sends a pre-encoded JPEG frame into the active realtime voice session.
    func sendImageFrame(jpegData: Data, caption: String? = nil, triggerResponse: Bool = true) async throws {
        try await multimodal.sendImageFrame(
            jpegData: jpegData,
            caption: caption,
            triggerResponse: triggerResponse,
            state: state,
            transport: transport,
            adapter: activeAdapter
        )
    }
}
