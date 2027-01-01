import SwiftUI

@main
struct StoreCaptionsApp: App {
    @NSApplicationDelegateAdaptor(StoreAppDelegate.self) private var delegate
    @StateObject private var session = StoreCaptionSession()

    var body: some Scene {
        Window("LCT for macOS", id: "captions") {
            StoreCaptionView(session: session)
        }
        .defaultSize(width: 640, height: 360)

        MenuBarExtra("LCT is captioning", systemImage: "waveform", isInserted: .constant(session.isCapturing)) {
            Button("Stop captions") { session.stop() }
        }
    }
}

private final class StoreAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct StoreCaptionView: View {
    @ObservedObject var session: StoreCaptionSession

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Picker("Audio", selection: $session.source) {
                    Text("Mac audio").tag(AudioSource.system)
                    Text("Microphone").tag(AudioSource.microphone)
                }
                Picker("Language", selection: $session.language) {
                    ForEach(SourceLanguage.allCases) { Text($0.displayName).tag($0) }
                }
            }
            .disabled(session.state != .idle)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(session.lines) { line in
                            Text(line.text).font(.title3).textSelection(.enabled)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: session.lines.last) { proxy.scrollTo("end", anchor: .bottom) }
            }
            .overlay {
                if session.lines.isEmpty {
                    ContentUnavailableView {
                        Label("Live captions", systemImage: "captions.bubble")
                    } description: {
                        Text(session.state == .idle
                             ? "Choose an audio source and start captions. Speech is transcribed on this Mac."
                             : "Captions appear here when speech is recognized.")
                    }
                }
            }
            if let message = session.message {
                Text(message).foregroundStyle(.secondary)
            }
            HStack {
                Text(session.state.label).accessibilityAddTraits(.updatesFrequently)
                Spacer()
                Button(session.state == .idle ? "Start captions" : "Stop captions") {
                    if session.state == .idle { session.start() } else { session.stop() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(session.state == .stopping)
            }
        }
        .padding(20)
        .frame(minWidth: 480, minHeight: 220)
    }
}
