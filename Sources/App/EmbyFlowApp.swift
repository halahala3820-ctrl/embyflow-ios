import SwiftUI
import AVFoundation

@main
struct EmbyFlowApp: App {
    @State private var appState = AppState()

    init() {
        configureAudioSession()
    }

    var body: some Scene {
        WindowGroup {
            RootShellView()
                .environment(appState)
                .tint(AppTheme.accent)
        }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        try? session.setActive(true)
    }
}
