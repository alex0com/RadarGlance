import Foundation

/// How the app's radar map looks, and which radar source to use. Stored in the App Group; the
/// widget uses `radarSource` and keeps NOAA's colors.
public struct MapSettings: Codable, Sendable, Equatable {
    public enum Appearance: String, Codable, Sendable, CaseIterable, Identifiable {
        case system, light, dark
        public var id: Self { self }
        public var label: String {
            switch self {
            case .system: "System"
            case .light: "Light"
            case .dark: "Dark"
            }
        }
    }

    public enum Style: String, Codable, Sendable, CaseIterable, Identifiable {
        /// Faded map so the radar stands out.
        case muted
        /// Apple's normal map, with more prominent roads and places.
        case standard
        /// Satellite imagery with roads and labels.
        case satellite
        /// Like Apple Weather: the muted map washed flat gray under its labels, so little but
        /// place names and the radar stand out.
        case minimal
        public var id: Self { self }
        public var label: String {
            switch self {
            case .muted: "Muted"
            case .standard: "Standard"
            case .satellite: "Satellite"
            case .minimal: "Minimal"
            }
        }

        /// Minimal's flat gray over the map, under its labels: Apple Weather's map gray
        /// (#4C4E52), or a light counterpart. Opaque at `mapStrength` 0, gone at 1
        /// (`minimalMapStrength`). Components 0–1.
        public static func minimalWash(dark: Bool, mapStrength: Double) -> (red: Double, green: Double, blue: Double, alpha: Double) {
            let gray: (Double, Double, Double) = dark ? (76, 78, 82) : (222, 223, 226)
            return (gray.0 / 255, gray.1 / 255, gray.2 / 255, 1 - min(max(mapStrength, 0), 1))
        }
    }

    public enum AnimationSpeed: String, Codable, Sendable, CaseIterable, Identifiable {
        case slow, normal, fast
        public var id: Self { self }
        public var label: String {
            switch self {
            case .slow: "Slow"
            case .normal: "Normal"
            case .fast: "Fast"
            }
        }
        /// Time each frame is shown; the newest frame is held longer.
        public var frameInterval: Duration {
            switch self {
            case .slow: .milliseconds(800)
            case .normal: .milliseconds(500)
            case .fast: .milliseconds(300)
            }
        }
    }

    public static let opacityRange: ClosedRange<Double> = 0.3...1.0
    public static let minimalMapStrengthRange: ClosedRange<Double> = 0...1

    public var appearance: Appearance = .dark
    public var style: Style = .muted
    /// Draws interstates and freeways above the radar.
    public var showsHighways = true
    public var colorScheme: RadarColorScheme = .noaa
    /// Drops echoes below `RadarPalette.lightReturnThreshold` (drizzle, clutter).
    public var hidesLightReturns = false
    public var radarOpacity = 0.75
    public var animationSpeed: AnimationSpeed = .normal
    /// Smooths the 1 km radar cells instead of drawing them as crisp blocks.
    public var smoothRadar = false
    /// Also used by the widget: opengeo with nowCOAST as backup, or one of them only.
    public var radarSource: RadarSourcePreference = .automatic
    /// A "Precipitation" key to the radar colors on the map.
    public var showsLegend = false
    /// How much of the map Minimal shows under its labels: 1 is the whole map, 0 only place
    /// names on flat gray.
    public var minimalMapStrength = 0.4

    public init() {}

    /// The widget's look, which follows these settings.
    public var widgetStyle: WidgetStyle { WidgetStyle(self) }

    // Missing keys fall back to defaults, so settings saved by an older version still load.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = MapSettings()
        appearance = try container.decodeIfPresent(Appearance.self, forKey: .appearance) ?? defaults.appearance
        style = try container.decodeIfPresent(Style.self, forKey: .style) ?? defaults.style
        showsHighways = try container.decodeIfPresent(Bool.self, forKey: .showsHighways) ?? defaults.showsHighways
        colorScheme = try container.decodeIfPresent(RadarColorScheme.self, forKey: .colorScheme) ?? defaults.colorScheme
        hidesLightReturns = try container.decodeIfPresent(Bool.self, forKey: .hidesLightReturns) ?? defaults.hidesLightReturns
        radarOpacity = try container.decodeIfPresent(Double.self, forKey: .radarOpacity) ?? defaults.radarOpacity
        animationSpeed = try container.decodeIfPresent(AnimationSpeed.self, forKey: .animationSpeed) ?? defaults.animationSpeed
        smoothRadar = try container.decodeIfPresent(Bool.self, forKey: .smoothRadar) ?? defaults.smoothRadar
        radarSource = try container.decodeIfPresent(RadarSourcePreference.self, forKey: .radarSource) ?? defaults.radarSource
        showsLegend = try container.decodeIfPresent(Bool.self, forKey: .showsLegend) ?? defaults.showsLegend
        minimalMapStrength = try container.decodeIfPresent(Double.self, forKey: .minimalMapStrength)
            ?? decoder.container(keyedBy: LegacyKeys.self).decodeIfPresent(Double.self, forKey: .minimalStrength).map { 1 - $0 }
            ?? defaults.minimalMapStrength
    }

    private enum LegacyKeys: String, CodingKey {
        /// The gray's opacity, saved before it became `minimalMapStrength` (its inverse).
        case minimalStrength
    }
}

/// How the widget draws its image, taken from the app's map settings. Changing it redraws the
/// widget from the last radar download.
public struct WidgetStyle: Sendable, Equatable {
    public var mapStyle: MapSettings.Style
    /// System draws dark, like the widget always did: its tile and labels are dark.
    public var dark: Bool
    public var colorScheme: RadarColorScheme
    public var hidesLightReturns: Bool
    public var radarOpacity: Double
    public var smoothRadar: Bool
    public var minimalMapStrength: Double

    public init(_ settings: MapSettings) {
        mapStyle = settings.style
        dark = settings.appearance != .light
        colorScheme = settings.colorScheme
        hidesLightReturns = settings.hidesLightReturns
        radarOpacity = settings.radarOpacity
        smoothRadar = settings.smoothRadar
        minimalMapStrength = settings.minimalMapStrength
    }

    /// Saved with the cached base map; a different key means the base map is redrawn.
    public var baseMapKey: String {
        let key = "\(mapStyle.rawValue)-\(dark ? "dark" : "light")"
        return mapStyle == .minimal ? key + "-\(Int((minimalMapStrength * 100).rounded()))" : key
    }
}
