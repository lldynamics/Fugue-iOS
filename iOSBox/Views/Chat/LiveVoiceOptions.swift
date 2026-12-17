import SwiftUI
import FugueLLM

struct LiveVoiceOptions: View {
    let backend: RealtimeVoiceBackend
    @AppStorage private var pace: String
    @AppStorage private var voice: String
    @AppStorage private var speed: Double
    @AppStorage private var style: String

    init(key: String, backend: RealtimeVoiceBackend) {
        self.backend = backend
        _pace = AppStorage(wrappedValue: "natural", key + ".pace")
        _voice = AppStorage(wrappedValue: "", key + ".voice")
        _speed = AppStorage(wrappedValue: 1.0, key + ".speed")
        _style = AppStorage(wrappedValue: "default", key + ".style")
    }

    var body: some View {
        DisclosureGroup {
            LabeledContent {
                Picker(selection: $pace) {
                    Text("快速", tableName: "VoiceMemory").tag("quick")
                    Text("自然", tableName: "VoiceMemory").tag("natural")
                    Text("耐心", tableName: "VoiceMemory").tag("patient")
                } label: { Text("接话节奏", tableName: "VoiceMemory") }
                .pickerStyle(.segmented)
                .frame(maxWidth: 245)
            } label: { Text("接话节奏", tableName: "VoiceMemory") }
            LabeledContent {
                Picker(selection: $voice) {
                    Text("默认", tableName: "VoiceMemory").tag("")
                    ForEach(LiveVoicePreferences.voices(backend), id: \.self) { name in Text(verbatim: name).tag(name) }
                } label: { Text("音色", tableName: "VoiceMemory") }
            } label: { Text("音色", tableName: "VoiceMemory") }
            LabeledContent {
                Picker(selection: $speed) {
                    Text("舒缓", tableName: "VoiceMemory").tag(0.85)
                    Text("默认", tableName: "VoiceMemory").tag(1.0)
                    Text("轻快", tableName: "VoiceMemory").tag(1.15)
                } label: { Text("语速", tableName: "VoiceMemory") }
            } label: { Text("语速", tableName: "VoiceMemory") }
            LabeledContent {
                Picker(selection: $style) {
                    Text("默认", tableName: "VoiceMemory").tag("default")
                    Text("自然", tableName: "VoiceMemory").tag("conversational")
                    Text("温暖", tableName: "VoiceMemory").tag("warm")
                    Text("简洁", tableName: "VoiceMemory").tag("concise")
                } label: { Text("表达风格", tableName: "VoiceMemory") }
            } label: { Text("表达风格", tableName: "VoiceMemory") }
        } label: {
            Text("声音与对话节奏", tableName: "VoiceMemory")
        }
        .font(.subheadline)
    }
}
