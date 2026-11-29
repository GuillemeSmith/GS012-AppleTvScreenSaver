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
                .onOpenURL { url in
                    // Optional deep-link override: souvenirs://set-server?url=http://192.168.1.50:8090
                    if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                       let serverParam = components.queryItems?.first(where: { $0.name == "url" })?.value,
                       !serverParam.isEmpty {
                        client.serverURL = serverParam
                        client.reconnect()
                    }
                }
        }
    }
}
