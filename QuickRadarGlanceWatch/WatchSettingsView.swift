import Shared
import SwiftUI

/// Set here or in the iPhone's Watch app (My Watch → QuickRadarGlance, from the iPhone app's
/// Settings-Watch.bundle). The Watch app writes to the App Group on the watch, so these live there;
/// changes made on the watch don't show up in the Watch app.
enum WatchSettings {
    static let radarOpacityKey = "watchRadarOpacity"
    static let holdToRefreshKey = "watchHoldToRefresh"
    static let defaultRadarOpacity = MapSettings().radarOpacity
    nonisolated(unsafe) static let defaults = AppGroup.defaults
}

struct WatchSettingsView: View {
    @AppStorage(WatchSettings.radarOpacityKey, store: WatchSettings.defaults)
    private var radarOpacity = WatchSettings.defaultRadarOpacity
    @AppStorage(WatchSettings.holdToRefreshKey, store: WatchSettings.defaults)
    private var holdToRefresh = true

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    // The Digital Crown moves the slider too.
                    Slider(value: $radarOpacity, in: MapSettings.opacityRange, step: 0.05) {
                        Text("Opacity")
                    } minimumValueLabel: {
                        Image(systemName: "circle.dotted")
                    } maximumValueLabel: {
                        Image(systemName: "circle.fill")
                    }
                } header: {
                    HStack {
                        Text("Radar opacity")
                        Spacer()
                        Text(radarOpacity, format: .percent.precision(.fractionLength(0)))
                            .monospacedDigit()
                    }
                }

                Section {
                    Toggle("Hold to refresh", isOn: $holdToRefresh)
                } footer: {
                    Text("Touch and hold the map to load the newest radar.")
                }
            }
            .navigationTitle("Settings")
        }
    }
}
