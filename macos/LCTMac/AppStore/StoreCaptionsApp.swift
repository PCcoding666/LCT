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

        MenuBarExtra("LCT microphone on", systemImage: "mic.fill", isInserted: .constant(session.state == .listening)) {
            Button("Stop captions") { session.stop() }
        }
    }
}

private final class StoreAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

private struct StoreCaptionView: View {
    @ObservedObject var session: StoreCaptionSession

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Picker("Caption language", selection: $session.language) {
                ForEach(SourceLanguage.allCases) { Text($0.displayName).tag($0) }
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

            if let language = session.downloadingLanguage {
                ProgressView("Downloading the on-device speech model for \(language.displayName)…")
            }
            if let message = session.message {
                Text(message).foregroundStyle(.secondary)
            }

            HStack {
                Label(session.state.label, systemImage: session.state == .listening ? "mic.fill" : "mic")
                    .accessibilityAddTraits(.updatesFrequently)
                Spacer()
                Button(session.state == .idle ? "Start microphone captions" : "Stop captions") {
                    if session.state == .idle { session.start() } else { session.stop() }
                }
                .disabled(session.state == .stopping)
            }
        }
        .padding(20)
        .frame(minWidth: 480, minHeight: 220)
    }
}
