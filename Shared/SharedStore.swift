import CoreLocation
import Foundation

public enum AppGroup {
    /// `group.$(BUNDLE_ID_PREFIX).quickradarglance`, from the app's or widget's Info.plist (see
    /// Config/Signing.xcconfig).
    public static let identifier = Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String
        ?? "group.com.example.quickradarglance"

    public static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
    }

    public static var defaults: UserDefaults {
        UserDefaults(suiteName: identifier) ?? .standard
    }
}

/// Tile width options. The tile is square, so this is also its height.
public enum ZoomLevel: Int, CaseIterable, Codable, Sendable, Identifiable {
    case miles40 = 40
    case miles80 = 80
    case miles160 = 160

    /// Defaults: zoomed in for checking on foot, wide for driving.
    public static let phoneDefault = ZoomLevel.miles40
    public static let carDefault = ZoomLevel.miles160
    /// The radar image always covers this width; every zoom is cut from it.
    public static let largest = ZoomLevel.miles160

    public var id: Int { rawValue }
    public var miles: Double { Double(rawValue) }
    public var label: String { "\(rawValue) mi" }
}

/// What a widget shows: a square around the user, or an area pinned in the app.
public enum WidgetArea: Hashable, Sendable, Identifiable {
    case around(ZoomLevel)
    case pinned

    public static let miles40 = WidgetArea.around(.miles40)
    public static let miles80 = WidgetArea.around(.miles80)
    public static let miles160 = WidgetArea.around(.miles160)
    public static let allCases: [WidgetArea] = ZoomLevel.allCases.map(around) + [.pinned]

    public var id: Int { rawValue }

    public var label: String {
        switch self {
        case .around(let zoom): zoom.label
        case .pinned: "Pinned view"
        }
    }

    /// Width for a zoom; nil for the pinned view, whose width comes from `MapViewport`.
    public var miles: Double? {
        switch self {
        case .around(let zoom): zoom.miles
        case .pinned: nil
        }
    }

    /// Part of cached file names: the miles, or "pinned".
    public var cacheKey: String {
        switch self {
        case .around(let zoom): String(zoom.rawValue)
        case .pinned: "pinned"
        }
    }
}

extension WidgetArea: RawRepresentable, Codable {
    /// The miles for a zoom, -1 for the pinned view. How settings and cached metadata store it, so
    /// values saved as a `ZoomLevel` still read.
    public init?(rawValue: Int) {
        if rawValue == -1 {
            self = .pinned
        } else if let zoom = ZoomLevel(rawValue: rawValue) {
            self = .around(zoom)
        } else {
            return nil
        }
    }

    public var rawValue: Int {
        switch self {
        case .around(let zoom): zoom.rawValue
        case .pinned: -1
        }
    }
}

/// An area of the app's radar map: where it was left (to reopen there), or the area pinned for
/// widgets.
public struct MapViewport: Codable, Sendable, Equatable {
    public var latitude: Double
    public var longitude: Double
    /// Visible width of the map, at its center.
    public var widthMiles: Double

    public init(latitude: Double, longitude: Double, widthMiles: Double) {
        self.latitude = latitude
        self.longitude = longitude
        self.widthMiles = widthMiles
    }

    public var center: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    /// The widget's square: the map's width, centered where the map is.
    public var box: MercatorBox { MercatorBox(center: center, widthMiles: widthMiles) }
}

/// Pixel size of the square composite. The small (CarPlay) widget uses `.standard` to stay
/// well inside the widget memory limit; medium and large widgets use `.high`.
public enum TileResolution: Int, CaseIterable, Codable, Sendable {
    case standard = 512
    case high = 1024

    public var pixels: Int { rawValue }
}

/// A position fix, as stored in the App Group and drawn by the compositor.
public struct LocationFix: Codable, Sendable, Equatable {
    public var latitude: Double
    public var longitude: Double
    /// Degrees clockwise from north. Only set when moving faster than 2 m/s.
    public var course: Double?
    public var timestamp: Date

    public init(latitude: Double, longitude: Double, course: Double? = nil, timestamp: Date) {
        self.latitude = latitude
        self.longitude = longitude
        self.course = course
        self.timestamp = timestamp
    }
}

public struct NetworkSlot: Sendable {
    fileprivate let previous: Date?
    fileprivate let key: String
}

/// Settings and cross-process state shared by the app and the widget through the App Group.
public final class SharedStore: @unchecked Sendable {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = AppGroup.defaults) {
        self.defaults = defaults
    }

    private enum Key {
        static let phoneZoom = "phoneZoomMiles"
        static let carZoom = "carZoomMiles"
        static let lastNetworkAttempt = "lastNetworkAttempt"
        static let lastPinnedNetworkAttempt = "lastPinnedNetworkAttempt"
        static let mapViewport = "mapViewport"
        static let pinnedViewport = "pinnedViewport"
        static let lastSuccessfulRefresh = "lastSuccessfulRefresh"
        static let forceRefreshRequestedAt = "forceRefreshRequestedAt"
        static let forceRefreshHandledAt = "forceRefreshHandledAt"
        static let cachedLocation = "cachedLocation"
        static let onboardingDone = "onboardingDone"
        static let loopLength = "loopLengthMinutes"
        static let mapSettings = "mapSettings"
        static let showsWidgetWeather = "showsWidgetWeather"
        static let weatherConditions = "weatherConditions"
        static let weatherPoint = "weatherPoint"
    }

    /// Used by the app and by medium/large widgets set to Automatic.
    public var phoneZoom: WidgetArea {
        get { WidgetArea(rawValue: defaults.integer(forKey: Key.phoneZoom)) ?? .around(.phoneDefault) }
        set { defaults.set(newValue.rawValue, forKey: Key.phoneZoom) }
    }

    /// Used by small widgets set to Automatic. Small is the only size CarPlay shows, and
    /// WidgetKit doesn't tell a widget whether it's in CarPlay.
    public var carZoom: WidgetArea {
        get { WidgetArea(rawValue: defaults.integer(forKey: Key.carZoom)) ?? .around(.carDefault) }
        set { defaults.set(newValue.rawValue, forKey: Key.carZoom) }
    }

    /// Saved by the app as its map settles, to reopen there.
    public var mapViewport: MapViewport? {
        get { decoded(MapViewport.self, forKey: Key.mapViewport) }
        set { encode(newValue, forKey: Key.mapViewport) }
    }

    /// Pinned in the app's Settings; shown by widgets set to Pinned view until pinned again.
    public var pinnedViewport: MapViewport? {
        get { decoded(MapViewport.self, forKey: Key.pinnedViewport) }
        set { encode(newValue, forKey: Key.pinnedViewport) }
    }

    /// How far back the app's radar animation goes.
    public var loopLength: LoopLength {
        get { LoopLength(rawValue: defaults.integer(forKey: Key.loopLength)) ?? .defaultValue }
        set { defaults.set(newValue.rawValue, forKey: Key.loopLength) }
    }

    /// The app's radar map appearance.
    public var mapSettings: MapSettings {
        get {
            guard let data = defaults.data(forKey: Key.mapSettings),
                  let settings = try? JSONDecoder().decode(MapSettings.self, from: data)
            else { return MapSettings() }
            return settings
        }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Key.mapSettings) }
    }

    /// Show temperature and humidity on the widget.
    public var showsWidgetWeather: Bool {
        get { defaults.bool(forKey: Key.showsWidgetWeather) }
        set { defaults.set(newValue, forKey: Key.showsWidgetWeather) }
    }

    /// The last conditions `WeatherService` fetched.
    public var weatherConditions: WeatherConditions? {
        get { decoded(WeatherConditions.self, forKey: Key.weatherConditions) }
        set { encode(newValue, forKey: Key.weatherConditions) }
    }

    var weatherPoint: WeatherPoint? {
        get { decoded(WeatherPoint.self, forKey: Key.weatherPoint) }
        set { encode(newValue, forKey: Key.weatherPoint) }
    }

    private func decoded<T: Decodable>(_ type: T.Type, forKey key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private func encode<T: Encodable>(_ value: T?, forKey key: String) {
        defaults.set(value.flatMap { try? JSONEncoder().encode($0) }, forKey: key)
    }

    public var lastNetworkAttempt: Date? {
        get { defaults.object(forKey: Key.lastNetworkAttempt) as? Date }
        set { defaults.set(newValue, forKey: Key.lastNetworkAttempt) }
    }

    public var lastSuccessfulRefresh: Date? {
        get { defaults.object(forKey: Key.lastSuccessfulRefresh) as? Date }
        set { defaults.set(newValue, forKey: Key.lastSuccessfulRefresh) }
    }

    /// Set by the widget's refresh button; read by the timeline provider.
    public var forceRefreshRequestedAt: Date? {
        get { defaults.object(forKey: Key.forceRefreshRequestedAt) as? Date }
        set { defaults.set(newValue, forKey: Key.forceRefreshRequestedAt) }
    }

    public var forceRefreshHandledAt: Date? {
        get { defaults.object(forKey: Key.forceRefreshHandledAt) as? Date }
        set { defaults.set(newValue, forKey: Key.forceRefreshHandledAt) }
    }

    public var cachedLocation: LocationFix? {
        get {
            guard let data = defaults.data(forKey: Key.cachedLocation) else { return nil }
            return try? JSONDecoder().decode(LocationFix.self, from: data)
        }
        set {
            defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Key.cachedLocation)
        }
    }

    public var onboardingDone: Bool {
        get { defaults.bool(forKey: Key.onboardingDone) }
        set { defaults.set(newValue, forKey: Key.onboardingDone) }
    }

    /// Serializes claims within a process: several widgets can refresh at the same time.
    private static let networkSlotLock = NSLock()

    /// Atomically records a network attempt at `now` unless the last one was under `interval`
    /// ago. Returns nil when throttled; otherwise a token for `releaseNetworkSlot` in case
    /// the attempt turns out not to need the network.
    ///
    /// The pinned view has its own slot: it's a separate download, and sharing the slot would
    /// leave whichever widget refreshes second cut from the other's area.
    public func claimNetworkSlot(now: Date, interval: TimeInterval, for area: WidgetArea = .around(.phoneDefault)) -> NetworkSlot? {
        let key = area == .pinned ? Key.lastPinnedNetworkAttempt : Key.lastNetworkAttempt
        return Self.networkSlotLock.withLock {
            let previous = defaults.object(forKey: key) as? Date
            if let previous, previous <= now, now.timeIntervalSince(previous) < interval {
                return nil
            }
            defaults.set(now, forKey: key)
            return NetworkSlot(previous: previous, key: key)
        }
    }

    public func releaseNetworkSlot(_ slot: NetworkSlot) {
        Self.networkSlotLock.withLock { defaults.set(slot.previous, forKey: slot.key) }
    }

    /// True if the refresh button was tapped after the last time a forced refresh was handled.
    /// Marks the request as handled.
    public func consumeForceRefreshRequest(now: Date) -> Bool {
        guard let requested = forceRefreshRequestedAt else { return false }
        if let handled = forceRefreshHandledAt, handled >= requested { return false }
        forceRefreshHandledAt = now
        return true
    }
}
