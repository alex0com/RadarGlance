import MapKit
import Shared
import SwiftUI

/// Asks the map to move to `coordinate` (or the live user location, when shown). A new `id`
/// triggers a move; the same request applied twice does nothing.
struct CenterRequest: Equatable {
    let id = UUID()
    let coordinate: CLLocationCoordinate2D
    let widthMiles: Double
    var animated = true
    /// Centers on the live location instead of `coordinate` when the map shows it. Off for
    /// restoring where the map was left.
    var followsUser = true

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

/// A pannable, zoomable map with the current radar frame, and optionally highways, drawn over it.
struct RadarMapView: UIViewRepresentable {
    /// Bottom to top; each draws its frame for `time`, if loaded, over the ones below.
    let layers: [RadarLayer]
    let time: RadarTime?
    let settings: MapSettings
    /// Shows the live location dot. Off with `-testLocation`, which uses `pin` instead.
    let showsUserLocation: Bool
    let pin: CLLocationCoordinate2D?
    let center: CenterRequest?
    /// Height of controls over the bottom of the map; MapKit keeps its attribution above it.
    var bottomInset: CGFloat = 0
    /// Called when the map has stopped moving, with the visible area and its size in pixels.
    let onSettle: (MKMapRect, CGSize) -> Void

    static let settleDelay: Duration = .milliseconds(400)

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.isRotateEnabled = false
        map.isPitchEnabled = false
        map.showsScale = true
        map.showsUserLocation = showsUserLocation
        // Far enough out to fit the whole coverage area on a portrait screen.
        map.cameraZoomRange = MKMapView.CameraZoomRange(minCenterCoordinateDistance: 5_000,
                                                        maxCenterCoordinateDistance: 20_000_000)
        if center == nil {
            map.setVisibleMapRect(RadarRegion.conus.mapRect, animated: false)
        }
        context.coordinator.onSettle = onSettle
        // Covers the app's appearance setting too, which overrides the map's style.
        map.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak coordinator = context.coordinator] (map: MKMapView, _) in
            coordinator?.updateWashColor(on: map)
        }
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onSettle = onSettle
        map.showsUserLocation = showsUserLocation
        if coordinator.appliedBottomInset != bottomInset {
            coordinator.appliedBottomInset = bottomInset
            // Assign the whole value: reading `layoutMargins` includes the safe area, so writing
            // back a modified copy would add the safe area again on every update.
            map.layoutMargins = UIEdgeInsets(top: 0, left: 0, bottom: bottomInset, right: 0)
        }
        coordinator.apply(settings, to: map)
        coordinator.updatePin(pin, on: map)
        if let center, center != coordinator.appliedCenter {
            coordinator.appliedCenter = center
            coordinator.move(map, to: center, useUserLocation: showsUserLocation)
        }
        coordinator.show(layers, time: time, on: map)
    }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate {
        var onSettle: ((MKMapRect, CGSize) -> Void)?
        var appliedCenter: CenterRequest?
        var appliedBottomInset: CGFloat?
        private var appliedSettings: MapSettings?
        private var overlay: RadarOverlay?
        /// The Minimal style's gray wash; nil in other styles.
        private var wash: WashOverlay?
        /// Loaded from the bundle the first time highways are shown.
        private var highwayOverlays: [HighwayOverlay] = []
        private var highwayLoad: Task<Void, Never>?
        private var wantsHighways = false
        private var highwayDetail = HighwayDetail.full
        private var pinAnnotation: MKPointAnnotation?
        private var settleTask: Task<Void, Never>?

        func move(_ map: MKMapView, to request: CenterRequest, useUserLocation: Bool) {
            let live = useUserLocation && request.followsUser ? map.userLocation.location?.coordinate : nil
            let meters = request.widthMiles * MercatorBox.metersPerMile
            let region = MKCoordinateRegion(center: live ?? request.coordinate,
                                            latitudinalMeters: meters, longitudinalMeters: meters)
            map.setRegion(region, animated: request.animated)
        }

        /// Everything on screen, including under the controls. `visibleMapRect` leaves out the
        /// layout margins, but the radar should reach the screen edges.
        static func visibleArea(of map: MKMapView) -> MKMapRect {
            let bounds = map.bounds
            let topLeft = MKMapPoint(map.convert(CGPoint(x: bounds.minX, y: bounds.minY), toCoordinateFrom: map))
            let bottomRight = MKMapPoint(map.convert(CGPoint(x: bounds.maxX, y: bounds.maxY), toCoordinateFrom: map))
            return MKMapRect(x: topLeft.x, y: topLeft.y,
                             width: bottomRight.x - topLeft.x, height: bottomRight.y - topLeft.y)
        }

        func apply(_ settings: MapSettings, to map: MKMapView) {
            let old = appliedSettings
            appliedSettings = settings
            if old?.appearance != settings.appearance {
                map.overrideUserInterfaceStyle = switch settings.appearance {
                case .system: .unspecified
                case .light: .light
                case .dark: .dark
                }
            }
            if old?.style != settings.style {
                map.preferredConfiguration = Self.configuration(for: settings.style)
                showWash(settings.style == .minimal, on: map)
            } else if old?.minimalMapStrength != settings.minimalMapStrength {
                updateWashColor(on: map)
            }
            if old?.showsHighways != settings.showsHighways {
                showHighways(settings.showsHighways, on: map)
            }
            if old?.radarOpacity != settings.radarOpacity || old?.smoothRadar != settings.smoothRadar,
               let overlay {
                overlay.smooth = settings.smoothRadar
                if let renderer = map.renderer(for: overlay) {
                    renderer.alpha = settings.radarOpacity
                    renderer.setNeedsDisplay()
                }
            }
        }

        private static func configuration(for style: MapSettings.Style) -> MKMapConfiguration {
            switch style {
            case .muted, .standard, .minimal:
                let configuration = MKStandardMapConfiguration(elevationStyle: .flat,
                                                               emphasisStyle: style == .standard ? .default : .muted)
                configuration.pointOfInterestFilter = .excludingAll
                return configuration
            case .satellite:
                let configuration = MKHybridMapConfiguration(elevationStyle: .flat)
                configuration.pointOfInterestFilter = .excludingAll
                return configuration
            }
        }

        /// A flat gray over the map, under its labels (MapKit draws `.aboveRoads` overlays below
        /// labels), so roads, terrain and coastlines fade and place names stay crisp.
        private func showWash(_ show: Bool, on map: MKMapView) {
            guard show else {
                if let wash { map.removeOverlay(wash) }
                wash = nil
                return
            }
            guard wash == nil else { return }
            let wash = WashOverlay()
            // Index 0: below the radar and highways.
            map.insertOverlay(wash, at: 0, level: .aboveRoads)
            self.wash = wash
            updateWashColor(on: map)
        }

        func updateWashColor(on map: MKMapView) {
            guard let wash else { return }
            wash.color = WashOverlay.color(dark: map.traitCollection.userInterfaceStyle == .dark,
                                           mapStrength: appliedSettings?.minimalMapStrength ?? MapSettings().minimalMapStrength)
            map.renderer(for: wash)?.setNeedsDisplay()
        }

        private func showHighways(_ show: Bool, on map: MKMapView) {
            wantsHighways = show
            guard show else {
                map.removeOverlays(highwayOverlays)
                return
            }
            if !highwayOverlays.isEmpty {
                map.addOverlays(highwayOverlays, level: .aboveRoads)
                return
            }
            guard highwayLoad == nil else { return }
            highwayLoad = Task { [weak self, weak map] in
                let overlays = await Task.detached(priority: .userInitiated) { HighwayOverlay.loadBundled() }.value
                guard let self, let map else { return }
                self.highwayOverlays = overlays
                // Added after any radar, so they draw above it.
                if self.wantsHighways { map.addOverlays(overlays, level: .aboveRoads) }
            }
        }

        /// Thinner highway lines as the map zooms out, so they don't bury the radar.
        private func updateHighwayDetail(on map: MKMapView) {
            let area = Self.visibleArea(of: map)
            let miles = area.width * MKMetersPerMapPointAtLatitude(MKMapPoint(x: area.midX, y: area.midY).coordinate.latitude)
                / MercatorBox.metersPerMile
            let detail = HighwayDetail(visibleMiles: miles)
            guard detail != highwayDetail else { return }
            highwayDetail = detail
            for overlay in highwayOverlays {
                guard let renderer = map.renderer(for: overlay) as? MKMultiPolylineRenderer else { continue }
                overlay.style(renderer, detail: detail)
                renderer.setNeedsDisplay()
            }
        }

        func updatePin(_ coordinate: CLLocationCoordinate2D?, on map: MKMapView) {
            guard let coordinate else {
                if let pinAnnotation { map.removeAnnotation(pinAnnotation) }
                pinAnnotation = nil
                return
            }
            if pinAnnotation == nil {
                let annotation = MKPointAnnotation()
                map.addAnnotation(annotation)
                pinAnnotation = annotation
            }
            pinAnnotation?.coordinate = coordinate
        }

        func show(_ layers: [RadarLayer], time: RadarTime?, on map: MKMapView) {
            guard let time else { return }
            let images = layers.compactMap { layer in
                layer.frames[time.date].map { RadarOverlay.Image(rect: layer.rect, image: $0.image) }
            }
            guard !images.isEmpty else { return }
            guard let overlay else {
                // One overlay for the whole coverage area, kept for the app's lifetime; new frames
                // replace its images, so the radar never blanks while the user pans.
                let overlay = RadarOverlay(boundingMapRect: RadarRegion.conus.mapRect, images: images)
                overlay.smooth = appliedSettings?.smoothRadar ?? false
                // Keep highway lines above the rain.
                if let highway = highwayOverlays.first, map.overlays.contains(where: { $0 === highway }) {
                    map.insertOverlay(overlay, below: highway)
                } else {
                    map.addOverlay(overlay, level: .aboveRoads)
                }
                self.overlay = overlay
                return
            }
            if overlay.replaceImages(images) {
                map.renderer(for: overlay)?.setNeedsDisplay()
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let highway = overlay as? HighwayOverlay {
                return highway.makeRenderer(detail: highwayDetail)
            }
            if let wash = overlay as? WashOverlay {
                return WashRenderer(overlay: wash)
            }
            guard let overlay = overlay as? RadarOverlay else { return MKOverlayRenderer(overlay: overlay) }
            let renderer = RadarOverlayRenderer(overlay: overlay)
            renderer.alpha = appliedSettings?.radarOpacity ?? MapSettings().radarOpacity
            return renderer
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard annotation === pinAnnotation else { return nil }
            let view = MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: "pin")
            view.markerTintColor = .systemBlue
            view.glyphImage = UIImage(systemName: "location.fill")
            return view
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            updateHighwayDetail(on: mapView)
            settleTask?.cancel()
            settleTask = Task { [weak self, weak mapView] in
                try? await Task.sleep(for: RadarMapView.settleDelay)
                guard !Task.isCancelled, let self, let mapView, mapView.bounds.width > 0 else { return }
                let scale = mapView.traitCollection.displayScale
                let pixels = CGSize(width: mapView.bounds.width * scale, height: mapView.bounds.height * scale)
                self.onSettle?(Self.visibleArea(of: mapView), pixels)
            }
        }
    }
}

/// The radar over the whole coverage area: one image per loaded area for the frame on screen,
/// bottom to top.
final class RadarOverlay: NSObject, MKOverlay, @unchecked Sendable {
    struct Image {
        let rect: MKMapRect
        let image: CGImage
    }

    let boundingMapRect: MKMapRect
    let coordinate: CLLocationCoordinate2D
    private let lock = NSLock()
    private var _images: [Image]
    private var _smooth = false

    init(boundingMapRect: MKMapRect, images: [Image]) {
        self.boundingMapRect = boundingMapRect
        coordinate = MKMapPoint(x: boundingMapRect.midX, y: boundingMapRect.midY).coordinate
        _images = images
    }

    /// Set on the main thread; read by the renderer on MapKit's drawing threads.
    var images: [Image] { lock.withLock { _images } }

    /// Returns whether anything changed.
    func replaceImages(_ images: [Image]) -> Bool {
        lock.withLock {
            let same = images.count == _images.count && zip(images, _images).allSatisfy {
                $0.image === $1.image && MKMapRectEqualToRect($0.rect, $1.rect)
            }
            if !same { _images = images }
            return !same
        }
    }

    /// Smooth the radar cells instead of drawing them as blocks.
    var smooth: Bool {
        get { lock.withLock { _smooth } }
        set { lock.withLock { _smooth = newValue } }
    }
}

final class RadarOverlayRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let overlay = overlay as? RadarOverlay else { return }
        let images = overlay.images.filter { $0.rect.intersects(mapRect) }
        guard !images.isEmpty else { return }
        // Composited as one layer, so the renderer's alpha applies once.
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        // By default no smoothing, like the widget: radar cells stay crisp.
        context.interpolationQuality = overlay.smooth ? .high : .none
        // Each image replaces what's under it (coarser radar of the same time), rain and clear
        // alike, so overlapping areas don't draw the rain twice.
        context.setBlendMode(.copy)
        for item in images {
            let rect = rect(for: item.rect)
            context.saveGState()
            // CGContext draws images bottom-up; the renderer's coordinates run top-down.
            context.translateBy(x: rect.minX, y: rect.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(item.image, in: CGRect(origin: .zero, size: rect.size))
            context.restoreGState()
        }
        context.endTransparencyLayer()
    }
}

/// The Minimal style's flat gray, over the whole world.
final class WashOverlay: NSObject, MKOverlay, @unchecked Sendable {
    let boundingMapRect = MKMapRect.world
    let coordinate = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    private let lock = NSLock()
    private var _color = WashOverlay.color(dark: true, mapStrength: MapSettings().minimalMapStrength)

    /// The same gray the widget's Minimal base map is washed with.
    static func color(dark: Bool, mapStrength: Double) -> CGColor {
        let wash = MapSettings.Style.minimalWash(dark: dark, mapStrength: mapStrength)
        return CGColor(srgbRed: wash.red, green: wash.green, blue: wash.blue, alpha: wash.alpha)
    }

    /// Set on the main thread; read by the renderer on MapKit's drawing threads.
    var color: CGColor {
        get { lock.withLock { _color } }
        set { lock.withLock { _color = newValue } }
    }
}

final class WashRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let overlay = overlay as? WashOverlay else { return }
        context.setFillColor(overlay.color)
        context.fill(rect(for: mapRect))
    }
}

/// One layer of the bundled highway lines: a dark casing or the light line on top of it, so they
/// read on light, dark and satellite maps.
final class HighwayOverlay: MKMultiPolyline, @unchecked Sendable {
    enum Layer { case casing, line }

    let highwayClass: HighwayClass
    let layer: Layer

    init(_ polylines: [MKPolyline], highwayClass: HighwayClass, layer: Layer) {
        self.highwayClass = highwayClass
        self.layer = layer
        super.init(polylines)
    }

    func makeRenderer(detail: HighwayDetail) -> MKMultiPolylineRenderer {
        let renderer = MKMultiPolylineRenderer(multiPolyline: self)
        renderer.lineCap = .round
        renderer.lineJoin = .round
        style(renderer, detail: detail)
        return renderer
    }

    func style(_ renderer: MKMultiPolylineRenderer, detail: HighwayDetail) {
        let width = detail.lineWidth(for: highwayClass)
        switch layer {
        case .casing:
            renderer.strokeColor = UIColor.black.withAlphaComponent(0.5)
            renderer.lineWidth = width + HighwayDetail.casingExtraWidth
            renderer.alpha = width > 0 && detail.showsCasing ? 1 : 0
        case .line:
            renderer.strokeColor = highwayClass == .interstate
                ? UIColor.white.withAlphaComponent(0.95) : UIColor(white: 0.88, alpha: 0.85)
            renderer.lineWidth = width
            renderer.alpha = width == 0 ? 0 : detail.lineOpacity
        }
    }

    /// Casings under lines, interstates over freeways. Empty if the resource is missing.
    nonisolated static func loadBundled() -> [HighwayOverlay] {
        guard let url = Bundle.main.url(forResource: "highways", withExtension: "bin"),
              let data = try? Data(contentsOf: url),
              let lines = try? HighwayData.parse(data)
        else { return [] }
        var polylines: [HighwayClass: [MKPolyline]] = [:]
        for line in lines {
            polylines[line.highwayClass, default: []].append(MKPolyline(coordinates: line.coordinates,
                                                                         count: line.coordinates.count))
        }
        let freeways = polylines[.freeway] ?? [], interstates = polylines[.interstate] ?? []
        return [
            HighwayOverlay(freeways, highwayClass: .freeway, layer: .casing),
            HighwayOverlay(interstates, highwayClass: .interstate, layer: .casing),
            HighwayOverlay(freeways, highwayClass: .freeway, layer: .line),
            HighwayOverlay(interstates, highwayClass: .interstate, layer: .line),
        ]
    }
}
