import AVFoundation
import SwiftUI

@main
struct AppleTVSouvenirsApp: App {
    @StateObject private var client = ServerClient()

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    var body: some Scene {
        WindowGroup {
            SlideshowView()
                .environmentObject(client)
                .onOpenURL { _ in
                    // Deep-link launch (e.g. souvenirs://open from Home Assistant)
                    if client.isPaused {
                        client.togglePause()
                    }
                    client.refreshLibraryNow()
                }
        }
    }
}
