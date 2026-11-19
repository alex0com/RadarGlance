import Shared
import SwiftUI

@main
struct QuickRadarGlanceWatchApp: App {
    /// The watch's App Group isn't shared with the phone (only the Watch app's settings reach it,
    /// see `WatchSettings`), so the loop keeps its own settings in standard defaults.
    @State private var radarLoop = RadarLoopModel(store: SharedStore(defaults: .standard))

    var body: some Scene {
        WindowGroup {
            WatchRadarView()
                .environment(radarLoop)
        }
    }
}
