import CoreLocation
import MapKit
import Observation
import Shared
import UIKit
import WidgetKit

@MainActor
@Observable
final class AppModel {
    private(set) var authorization: CLAuthorizationStatus
    private(set) var snapshot: RadarSnapshot?
    private(set) var image: UIImage?
    private(set) var debug: DebugRecord?
    private(set) var isRefreshing = false
    var onboardingDone: Bool {
        didSet { store.onboardingDone = onboardingDone }
    }
    /// The widget preview in Settings, where the map opens, and medium/large widgets set to
    /// Automatic. Changing a zoom cuts it from the last radar download; no NOAA request.
    var phoneZoom: WidgetArea {
        didSet {
            guard phoneZoom != oldValue else { return }
            store.phoneZoom = phoneZoom
            Task { await recompose() }
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    /// Temperature and humidity on the widget (fetched by the widget from NWS).
    var showsWidgetWeather: Bool {
        didSet {
            guard showsWidgetWeather != oldValue else { return }
            store.showsWidgetWeather = showsWidgetWeather
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    /// The conditions the widget last fetched, for the debug panel.
    var widgetWeather: WeatherConditions? { store.weatherConditions }

    /// Small widgets set to Automatic (CarPlay shows only the small size).
    var carZoom: WidgetArea {
        didSet {
            guard carZoom != oldValue else { return }
            store.carZoom = carZoom
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    /// Same image size as the small (CarPlay) widget.
    static let resolution = TileResolution.standard

    /// Set with `-testLocation lat,lon`; replaces GPS for Simulator testing.
    let testLocation = FixedLocationProvider.fromLaunchArguments()

    private let store = SharedStore()
    private let cache = RadarCache.appGroup()
    private let locationService: LocationService
    private let pipeline: RadarPipeline

    init() {
        let locationService = LocationService(store: store)
        self.locationService = locationService
        authorization = locationService.authorizationStatus
        phoneZoom = store.phoneZoom
        carZoom = store.carZoom
        showsWidgetWeather = store.showsWidgetWeather
        onboardingDone = store.onboardingDone
        pinnedViewport = store.pinnedViewport
        pipeline = RadarPipeline.live(location: testLocation ?? locationService, processName: "app")
        locationService.onAuthorizationChange = { [weak self] status in
            guard let self else { return }
            let changed = status != self.authorization
            self.authorization = status
            if changed, self.isLocationAuthorized {
                Task { await self.refresh(force: true) }
            }
        }
        loadCached()
    }

    var needsOnboarding: Bool {
        testLocation == nil && !onboardingDone && authorization == .notDetermined
    }

    var isLocationAuthorized: Bool {
        authorization == .authorizedWhenInUse || authorization == .authorizedAlways
    }

    var locationDenied: Bool {
        testLocation == nil && (authorization == .denied || authorization == .restricted)
    }

    func requestLocationPermission() {
        onboardingDone = true
        locationService.requestWhenInUseAuthorization()
    }

    func refresh(force: Bool) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let result = await pipeline.refresh(force: force, zoom: phoneZoom, resolution: Self.resolution)
        apply(result)
        // The widgets' own refresh is throttled right after this, so they cut their zoom
        // from this download without another request.
        WidgetCenter.shared.reloadAllTimelines()
    }

    private func recompose() async {
        apply(await pipeline.recompose(zoom: phoneZoom, resolution: Self.resolution))
    }

    /// Seconds until another network request is allowed, if throttled.
    var throttleRemaining: Int? {
        guard snapshot?.throttled == true, let last = store.lastNetworkAttempt else { return nil }
        let remaining = Int(RadarPipeline.minimumInterval - Date().timeIntervalSince(last))
        return remaining > 0 ? remaining : nil
    }

    /// Where to center the radar map: the test location, else the last fix the radar used.
    var lastKnownCoordinate: CLLocationCoordinate2D? {
        if let fix = testLocation?.fix ?? store.cachedLocation {
            return CLLocationCoordinate2D(latitude: fix.latitude, longitude: fix.longitude)
        }
        guard let metadata = snapshot?.metadata else { return nil }
        return CLLocationCoordinate2D(latitude: metadata.latitude, longitude: metadata.longitude)
    }

    // MARK: Widget style

    /// The widgets' look last drawn; they follow the map's settings.
    private var widgetStyle = SharedStore().mapSettings.widgetStyle

    /// The map's look changed: redraws the Settings preview and the widgets from the last
    /// download (no NOAA request).
    func widgetStyleChanged(_ style: WidgetStyle) async {
        guard style != widgetStyle else { return }
        widgetStyle = style
        await recompose()
        WidgetCenter.shared.reloadAllTimelines()
    }

    // MARK: Map position and pin

    /// Where the map was left; it reopens there when the iPhone zoom is Pinned view.
    var mapViewport: MapViewport? { store.mapViewport }
    /// The area shown by widgets set to Pinned view.
    private(set) var pinnedViewport: MapViewport?

    /// The map stopped moving: remembers where it is. Widgets don't follow it.
    func mapSettled(visible: MKMapRect) {
        let center = MKMapPoint(x: visible.midX, y: visible.midY).coordinate
        let miles = visible.width / MKMapPointsPerMeterAtLatitude(center.latitude) / MercatorBox.metersPerMile
        store.mapViewport = MapViewport(latitude: center.latitude, longitude: center.longitude, widthMiles: miles)
    }

    /// Pins the map's current area for widgets set to Pinned view, until it's pinned again.
    func pinCurrentView() async {
        guard let viewport = store.mapViewport else { return }
        store.pinnedViewport = viewport
        pinnedViewport = viewport
        if phoneZoom == .pinned {
            // Redraws the preview, then reloads the widgets.
            await refresh(force: false)
        } else {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    var lastNetworkAttempt: Date? { store.lastNetworkAttempt }
    var lastSuccessfulRefresh: Date? { store.lastSuccessfulRefresh }
    var cacheDirectory: URL { cache.directory }

    private func loadCached() {
        apply(pipeline.cachedSnapshot(zoom: phoneZoom, resolution: Self.resolution))
    }

    private func apply(_ result: RadarSnapshot) {
        snapshot = result
        image = result.imageURL.flatMap { UIImage(contentsOfFile: $0.path) }
        debug = cache.readDebug()
    }
}
