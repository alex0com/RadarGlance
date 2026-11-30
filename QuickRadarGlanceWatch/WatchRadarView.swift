import MapKit
import Shared
import SwiftUI

/// The radar loop over a map. The Digital Crown zooms and dragging pans (the Map handles both);
/// touching and holding refreshes, unless turned off in Settings.
/// watchOS maps can't draw overlays, so the radar and highways are layers over the map, moved with it.
struct WatchRadarView: View {
    static let settleDelay: Duration = .milliseconds(400)
    static let minimumRefreshSpinner: Duration = .seconds(1)

    @Environment(RadarLoopModel.self) private var loop
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @State private var location = LocationService(store: SharedStore(defaults: .standard))
    @State private var position = MapCameraPosition.rect(RadarRegion.conus.mapRect)
    /// Where map points are on screen right now.
    @State private var transform: MapTransform?
    @State private var highways: HighwayGeometry?
    @State private var mapSize: CGSize = .zero
    @State private var visible: MKMapRect?
    @State private var settleTask: Task<Void, Never>?
    @State private var showsSettings = false
    /// Bumped by each hold-to-refresh, for its haptic and spinner.
    @State private var refreshCount = 0
    /// A hold-to-refresh is loading; the status shows a spinner.
    @State private var isRefreshing = false
    @AppStorage(WatchSettings.radarOpacityKey, store: WatchSettings.defaults)
    private var radarOpacity = WatchSettings.defaultRadarOpacity
    @AppStorage(WatchSettings.holdToRefreshKey, store: WatchSettings.defaults)
    private var holdToRefresh = true

    var body: some View {
        NavigationStack {
            MapReader { proxy in
                // Same zoom range as the phone's map; zoomed out, all of the coverage area fits.
                Map(position: $position,
                    bounds: MapCameraBounds(minimumDistance: 5_000, maximumDistance: 20_000_000),
                    interactionModes: [.pan, .zoom]) {
                    UserAnnotation()
                }
                .mapStyle(.standard(elevation: .flat, emphasis: .muted, pointsOfInterest: .excludingAll))
                .overlay(alignment: .topLeading) {
                    if let transform {
                        radarImage(transform)
                        // Above the rain, as on the phone. Equatable: not redrawn for each loop frame.
                        if let highways {
                            HighwayLayer(geometry: highways, transform: transform).equatable()
                        }
                    }
                }
                .onGeometryChange(for: CGSize.self) { $0.size } action: { mapSize = $0 }
                .onMapCameraChange(frequency: .continuous) { context in
                    transform = MapTransform(proxy: proxy, visible: context.rect)
                }
                .onMapCameraChange(frequency: .onEnd) { context in settle(visible: context.rect) }
            }
            .ignoresSafeArea()
            .toolbar {
                // Top left: the clock is top right.
                ToolbarItem(placement: .topBarLeading) {
                    Button("Center on my location", systemImage: "location.fill") {
                        Task { await centerOnUser(force: true) }
                    }
                }
                // Below the clock.
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape.fill") { showsSettings = true }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button(loop.isPlaying ? "Pause" : "Play",
                           systemImage: loop.isPlaying ? "pause.fill" : "play.fill") {
                        loop.togglePlaying()
                    }
                    .disabled(loop.loadedTimes.count < 2)
                    Spacer()
                    // On a dark backing, so it reads over the map's labels and the rain.
                    status
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.55), in: .capsule)
                }
            }
            .sheet(isPresented: $showsSettings) { WatchSettingsView() }
        }
        // On the whole screen: the Map swallows gestures attached to it. Simultaneous, so the Map
        // still pans; moving the finger cancels the hold.
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.6).onEnded { _ in
            guard holdToRefresh else { return }
            refreshCount += 1
            loop.refresh(force: true)
        })
        .sensoryFeedback(.start, trigger: refreshCount)
        .task {
            #if DEBUG
            // `-showSettings YES` opens Settings on launch.
            showsSettings = UserDefaults.standard.bool(forKey: "showSettings")
            #endif
            location.onAuthorizationChange = { _ in Task { await centerOnUser(force: false) } }
            if location.authorizationStatus == .notDetermined {
                location.requestWhenInUseAuthorization()
            }
            await centerOnUser(force: false)
        }
        .task {
            highways = await Task.detached(priority: .userInitiated) { HighwayGeometry.loadBundled() }.value
        }
        .task(id: refreshCount) {
            // Shown at least briefly, so a refresh that finds nothing new still registers.
            guard refreshCount > 0 else { return }
            isRefreshing = true
            try? await Task.sleep(for: Self.minimumRefreshSpinner)
            while loop.isLoading, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
            }
            isRefreshing = false
        }
        .task(id: scenePhase) {
            // While the app is open, pick up each new NOAA frame.
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                loop.refresh()
                try? await Task.sleep(for: RadarLoopModel.refreshInterval)
            }
        }
    }

    @ViewBuilder
    private func radarImage(_ transform: MapTransform) -> some View {
        if let time = loop.currentTime {
            let images = loop.drawnLayers.compactMap { layer in
                layer.frames[time.date].map { (rect: transform.rect(layer.rect), image: $0.image) }
            }
            Canvas { context, _ in
                // Each image replaces what's under it (coarser radar of the same time), rain and
                // clear alike, so overlapping areas don't draw the rain twice.
                context.blendMode = .copy
                for item in images {
                    // No smoothing, like the phone's default: radar cells stay crisp.
                    context.draw(Image(decorative: item.image, scale: 1).interpolation(.none), in: item.rect)
                }
            }
            .opacity(radarOpacity)
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var status: some View {
        if let visible, RadarLoop.coveredRect(visible: visible, region: .conus) == nil {
            Text(RadarFailure.noCoverage.message).font(.footnote).foregroundStyle(.secondary)
        } else if isRefreshing {
            ProgressView()
        } else if let failure = loop.failure {
            Text(failure.message).font(.footnote).foregroundStyle(.orange)
        } else if let time = loop.currentTime, let index = loop.currentIndex {
            FrameTime(time: time.date, isNewest: index == loop.loadedTimes.count - 1)
        } else if loop.isLoading {
            ProgressView()
        }
    }

    /// Loads frames for the new area once the map has stopped moving; each crown turn ends a move.
    private func settle(visible rect: MKMapRect) {
        visible = rect
        settleTask?.cancel()
        settleTask = Task {
            try? await Task.sleep(for: Self.settleDelay)
            guard !Task.isCancelled, mapSize.width > 0 else { return }
            loop.mapSettled(visible: rect, viewPixels: CGSize(width: mapSize.width * displayScale,
                                                              height: mapSize.height * displayScale))
        }
    }

    /// Width of the map when centered on the user. `-mapWidthMiles 600` overrides it in Debug builds.
    private static var startWidthMiles: Double {
        #if DEBUG
        let miles = UserDefaults.standard.double(forKey: "mapWidthMiles")
        if miles > 0 { return miles }
        #endif
        return ZoomLevel.phoneDefault.miles
    }

    /// Centers on the watch's position. Unless `force`, only while the user hasn't moved the map.
    private func centerOnUser(force: Bool) async {
        guard case .fix(let fix, _) = await location.currentLocation(), force || !position.positionedByUser
        else { return }
        let meters = Self.startWidthMiles * MercatorBox.metersPerMile
        position = .region(MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: fix.latitude, longitude: fix.longitude),
            latitudinalMeters: meters, longitudinalMeters: meters))
    }
}

/// The shown frame's time, tinted by age when it's the newest.
private struct FrameTime: View {
    let time: Date
    let isNewest: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let age = RadarAge(dataTime: time, now: context.date)
            Text(time, format: .dateTime.hour().minute())
                .font(.footnote.weight(isNewest ? .bold : .regular).monospacedDigit())
                .foregroundStyle(isNewest ? color(for: age) : .secondary)
        }
    }

    private func color(for age: RadarAge) -> Color {
        switch age {
        case .fresh: .primary
        case .aging: .orange
        case .old: .red
        }
    }
}
