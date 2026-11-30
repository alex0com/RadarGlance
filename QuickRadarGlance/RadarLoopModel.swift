import CoreGraphics
import Foundation
import ImageIO
import MapKit
import Observation
import Shared

/// How frames are colored; changing it re-renders the loaded frames without downloading.
struct RadarRendering: Equatable, Sendable {
    var colorScheme: RadarColorScheme = .noaa
    var hidesLightReturns = false
}

/// One radar image of the loop: NOAA's PNG, and the image drawn from it.
struct RadarFrame: Identifiable, @unchecked Sendable {
    let time: RadarTime
    let png: Data
    let image: CGImage
    let rendering: RadarRendering
    var id: Date { time.date }
}

/// Radar frames that cover one area, keyed by frame time. The loop keeps a few: the overview
/// (the whole coverage area at low resolution), the area on screen, and areas seen recently.
struct RadarLayer: Identifiable {
    let id = UUID()
    let rect: MKMapRect
    let size: (width: Int, height: Int)
    /// Width of the visible map when the area was requested, to tell how far the zoom has
    /// moved. Nil for the overview.
    let visibleWidth: Double?
    let source: RadarSource
    var frames: [Date: RadarFrame] = [:]
    var lastUsed = Date()

    var isOverview: Bool { visibleWidth == nil }
    /// Map points per pixel; smaller is sharper.
    var pointsPerPixel: Double { rect.width / Double(size.width) }
}

/// Loads recent radar frames for the area the map shows and plays them as a loop.
/// Separate from `RadarPipeline`: the widget pipeline keeps its 30 s throttle, while this
/// fetches when the user moves the map (debounced by the map view, cancelled when they move again).
///
/// Frames for the whole coverage area (the overview) load alongside the area on screen and are
/// drawn under it, so a pan or zoom shows coarse radar right away instead of nothing. Areas seen
/// recently are kept, so moving back to one only downloads frames published since.
@MainActor
@Observable
final class RadarLoopModel {
    static let newestHold: Duration = .milliseconds(1500)
    static let maxConcurrentRequests = 4
    /// NOAA publishes about every 2 min; check for a new frame this often while the app is open.
    static let refreshInterval: Duration = .seconds(120)
    #if os(watchOS)
    /// Areas kept besides the overview, the one on screen included.
    static let maxAreas = 2
    /// Longest side of the overview frames; enough for the watch's screen, at a quarter of the memory.
    static let overviewPixels = 768
    #else
    /// Areas kept besides the overview, the one on screen included. Each is up to ~60 MB decoded.
    static let maxAreas = 4
    static let overviewPixels = RadarLoop.maxPixels
    #endif

    /// Every area loaded, for every source.
    private(set) var layers: [RadarLayer] = []
    /// The active source's loop times, oldest first; not all are loaded yet.
    private(set) var times: [RadarTime] = []
    private(set) var currentTime: RadarTime?
    private(set) var isPlaying = true
    private(set) var isLoading = false
    private(set) var loadProgress = 0.0
    private(set) var failure: RadarFailure?
    /// The source of the frames on screen.
    private(set) var activeSource: RadarSource?
    /// The layer for the area on screen: an area layer, or the overview when zoomed far out.
    private var currentLayerID: UUID?

    /// opengeo, nowCOAST, or opengeo with nowCOAST as backup.
    var sourcePreference: RadarSourcePreference = .automatic {
        didSet {
            guard sourcePreference != oldValue else { return }
            reload(force: false)
        }
    }

    var loopLength: LoopLength {
        didSet {
            guard loopLength != oldValue else { return }
            store.loopLength = loopLength
            reload(force: false)
        }
    }

    /// Time each frame is shown.
    var animationSpeed: MapSettings.AnimationSpeed = .normal

    /// Applied to loaded frames right away, from their saved PNGs.
    var rendering = RadarRendering() {
        didSet {
            guard rendering != oldValue else { return }
            reload(force: false)
        }
    }

    /// The active source's layers, bottom to top: the overview, areas seen earlier from coarse
    /// to sharp, and the area on screen.
    var drawnLayers: [RadarLayer] {
        func order(_ layer: RadarLayer) -> (Int, Double) {
            if layer.isOverview { return (0, 0) }
            if layer.id == currentLayerID { return (2, 0) }
            return (1, -layer.pointsPerPixel)
        }
        return layers.filter { $0.source == activeSource }.sorted { order($0) < order($1) }
    }

    /// The times the loop can show: those loaded for the overview or the area on screen.
    var loadedTimes: [RadarTime] {
        let shown = layers.filter { $0.source == activeSource && ($0.isOverview || $0.id == currentLayerID) }
        return times.filter { time in shown.contains { $0.frames[time.date] != nil } }
    }

    var currentIndex: Int? {
        currentTime.flatMap { loadedTimes.firstIndex(of: $0) }
    }

    private let region = RadarRegion.conus
    private let client = RadarClient()
    private let store: SharedStore
    private var viewport: (visible: MKMapRect, viewPixels: CGSize)?
    private var loadTask: Task<Void, Never>?
    private var playTask: Task<Void, Never>?

    init(store: SharedStore = SharedStore()) {
        self.store = store
        loopLength = store.loopLength
    }

    /// The map stopped moving. Loads frames unless the loaded ones still cover it.
    func mapSettled(visible: MKMapRect, viewPixels: CGSize) {
        viewport = (visible, viewPixels)
        if let area = area(), let current = layers.first(where: { $0.id == currentLayerID }),
           current.source == activeSource, serves(current, area), loadTask != nil || isComplete(current) {
            return
        }
        reload(force: false)
    }

    /// Picks up newly published frames for the same area. Frames already loaded are reused.
    /// `force` (the refresh button) skips the 2-minute capabilities cache and restarts any load.
    func refresh(force: Bool = false) {
        guard force || loadTask == nil else { return }
        reload(force: force)
    }

    func togglePlaying() {
        isPlaying.toggle()
        updatePlayback()
    }

    /// Shows one frame and stops the animation.
    func select(index: Int) {
        let times = loadedTimes
        guard times.indices.contains(index) else { return }
        isPlaying = false
        updatePlayback()
        currentTime = times[index]
    }

    // MARK: Areas

    /// What to request for the map on screen.
    private struct AreaRequest {
        let visible: MKMapRect
        let rect: MKMapRect
        let size: (width: Int, height: Int)
    }

    /// Nil if nothing with radar coverage is on screen.
    private func area() -> AreaRequest? {
        guard let viewport, let rect = RadarLoop.requestRect(visible: viewport.visible, region: region) else { return nil }
        return AreaRequest(visible: viewport.visible, rect: rect,
                           size: RadarLoop.pixelSize(for: rect, visible: viewport.visible, viewPixels: viewport.viewPixels))
    }

    /// Whether `layer`'s frames are sharp enough for and cover `area`.
    private func serves(_ layer: RadarLayer, _ area: AreaRequest) -> Bool {
        let overviewSuffices = RadarLoop.overviewSuffices(rect: area.rect, size: area.size, region: region,
                                                          overviewPixels: Self.overviewPixels)
        guard let visibleWidth = layer.visibleWidth else { return overviewSuffices }
        return !overviewSuffices && !RadarLoop.needsReload(loaded: layer.rect, loadedVisibleWidth: visibleWidth,
                                                          visible: area.visible, region: region)
    }

    /// Whether `layer` has every loop frame, drawn with the current colors.
    private func isComplete(_ layer: RadarLayer) -> Bool {
        times.allSatisfy { layer.frames[$0.date]?.rendering == rendering }
    }

    /// The overview of `source`, added if missing.
    private func overviewID(source: RadarSource, region: RadarRegion) -> UUID {
        if let overview = layers.first(where: { $0.source == source && $0.isOverview }) { return overview.id }
        let overview = RadarLayer(rect: region.mapRect, size: RadarLoop.overviewSize(for: region, longest: Self.overviewPixels),
                                  visibleWidth: nil, source: source)
        layers.append(overview)
        return overview.id
    }

    /// The layer of `source` for `area`: the overview when zoomed far out, else a kept area that
    /// covers it at about this zoom, else a new area (dropping the least recently used beyond
    /// `maxAreas`).
    private func layerID(for area: AreaRequest, source: RadarSource, region: RadarRegion) -> UUID {
        // Added first, so it's found below when the map is zoomed far out.
        _ = overviewID(source: source, region: region)
        if let index = layers.indices.filter({ layers[$0].source == source && serves(layers[$0], area) })
            .max(by: { layers[$0].lastUsed < layers[$1].lastUsed }) {
            layers[index].lastUsed = Date()
            return layers[index].id
        }
        let layer = RadarLayer(rect: area.rect, size: area.size, visibleWidth: area.visible.width, source: source)
        layers.append(layer)
        let areas = layers.filter { !$0.isOverview }.sorted { $0.lastUsed > $1.lastUsed }
        let dropped = Set(areas.dropFirst(Self.maxAreas).map(\.id))
        layers.removeAll { dropped.contains($0.id) }
        return layer.id
    }

    // MARK: Loading

    private func reload(force: Bool) {
        loadTask?.cancel()
        guard let area = area() else {
            // Nothing with radar coverage is on screen; keep what's loaded.
            loadTask = nil
            isLoading = false
            return
        }
        let rendering = rendering
        let sources = sourcePreference.sources
        loadTask = Task {
            await load(area: area, rendering: rendering, sources: sources, force: force)
        }
    }

    /// Tries each source in order; a failure moves on to the next (the backup) unless offline.
    private func load(area: AreaRequest, rendering: RadarRendering, sources: [RadarSource], force: Bool) async {
        isLoading = true
        defer {
            if !Task.isCancelled {
                isLoading = false
                loadTask = nil
            }
        }
        var lastError: Error?
        for source in sources {
            loadProgress = 0
            do {
                try await load(from: source, area: area, rendering: rendering, force: force)
                guard !Task.isCancelled else { return }
                failure = nil
                return
            } catch {
                guard !Task.isCancelled else { return }
                lastError = error
                if RadarFailure.isOffline(error) { break }
            }
        }
        // Keep showing the frames already loaded rather than nothing.
        if let lastError { failure = Self.failure(for: lastError) }
    }

    /// Loads the loop from `source` for `area` and the overview, newest frames first, skipping
    /// frames already loaded. Throws if the frame list or the area's newest frame can't be
    /// loaded; a missing older frame just shortens the loop.
    private func load(from source: RadarSource, area: AreaRequest, rendering: RadarRendering,
                      force: Bool) async throws {
        let region = source.region(for: region)
        let times = RadarLoop.selectFrames(from: try await client.recentTimes(region: region, force: force),
                                           length: loopLength)
        guard let newest = times.last else { throw RadarClientError.noTimeInCapabilities }
        try Task.checkCancellation()

        let current = layerID(for: area, source: source, region: region)
        let overview = overviewID(source: source, region: region)
        currentLayerID = current
        if source == activeSource { apply(times) }

        enum Work {
            case download(layer: UUID, time: RadarTime, rect: MKMapRect, size: (width: Int, height: Int))
            case restyle(layer: UUID, frame: RadarFrame)
        }
        func work(layer id: UUID, time: RadarTime) -> Work? {
            guard let layer = layers.first(where: { $0.id == id }) else { return nil }
            guard let frame = layer.frames[time.date] else {
                return .download(layer: id, time: time, rect: layer.rect, size: layer.size)
            }
            // Loaded with other colors: redraw from the saved PNG, no download.
            return frame.rendering == rendering ? nil : .restyle(layer: id, frame: frame)
        }
        // The area on screen before the overview, newest first.
        var items = times.reversed().flatMap { time in
            [current, overview].uniqued().compactMap { work(layer: $0, time: time) }
        }
        // Areas seen earlier are only recolored; their frames are downloaded when they're back on screen.
        for layer in layers where layer.source == source && layer.id != current && layer.id != overview {
            items += layer.frames.values.filter { $0.rendering != rendering }.map { .restyle(layer: layer.id, frame: $0) }
        }
        if items.isEmpty {
            if source != activeSource { activate(source, times: times) }
            return
        }

        var newestError: Error?
        let total = items.count
        await withTaskGroup(of: (UUID, RadarTime, Result<RadarFrame, Error>).self) { group in
            var pending = items[...]
            func addNext() {
                guard let item = pending.popFirst() else { return }
                group.addTask { [client] in
                    switch item {
                    case .restyle(let layer, let frame):
                        return (layer, frame.time, Result {
                            try Self.decode(frame.png, time: frame.time, source: source, rendering: rendering)
                        })
                    case .download(let layer, let time, let rect, let size):
                        do {
                            let image = try await client.fetchImage(region: region, mapRect: rect, width: size.width,
                                                                    height: size.height, time: time)
                            return (layer, time, Result {
                                try Self.decode(image.png, time: time, source: source, rendering: rendering)
                            })
                        } catch {
                            return (layer, time, .failure(error))
                        }
                    }
                }
            }
            for _ in 0..<Self.maxConcurrentRequests { addNext() }
            var done = 0
            for await (layer, time, result) in group {
                done += 1
                switch result {
                // Kept even after a cancel: the area stays cached.
                case .success(let frame): insert(frame, into: layer, source: source, times: times)
                case .failure(let error) where layer == current && time == newest: newestError = error
                case .failure: break
                }
                if !Task.isCancelled {
                    loadProgress = Double(done) / Double(total)
                    addNext()
                }
            }
        }
        try Task.checkCancellation()
        if let newestError { throw newestError }
    }

    private func insert(_ frame: RadarFrame, into id: UUID, source: RadarSource, times: [RadarTime]) {
        guard let index = layers.firstIndex(where: { $0.id == id }) else { return }
        if source != activeSource { activate(source, times: times) }
        let showedNewest = currentTime == loadedTimes.last
        layers[index].frames[frame.time.date] = frame
        // Follow the newest frame when it was on screen (or nothing was).
        if showedNewest { currentTime = loadedTimes.last }
    }

    /// Shows `source`'s frames from now on and drops the other source's.
    private func activate(_ source: RadarSource, times: [RadarTime]) {
        activeSource = source
        layers.removeAll { $0.source != source }
        apply(times)
        updatePlayback()
    }

    /// Makes `times` the loop and drops frames that are no longer in it.
    private func apply(_ times: [RadarTime]) {
        self.times = times
        let kept = Set(times.map(\.date))
        for index in layers.indices where layers[index].source == activeSource {
            layers[index].frames = layers[index].frames.filter { kept.contains($0.key) }
        }
        layers.removeAll { !$0.isOverview && $0.id != currentLayerID && $0.frames.isEmpty }
        if let currentTime, loadedTimes.contains(currentTime) { return }
        currentTime = loadedTimes.last
    }

    private nonisolated static func decode(_ png: Data, time: RadarTime, source: RadarSource,
                                           rendering: RadarRendering) throws -> RadarFrame {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let imageSource = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(imageSource, 0, options)
        else { throw RadarClientError.notPNG(httpStatus: 200, serviceMessage: nil) }
        let recolored = RadarPalette.recolor(image, source: source, scheme: rendering.colorScheme,
                                             hidesLightReturns: rendering.hidesLightReturns)
        return RadarFrame(time: time, png: png, image: recolored, rendering: rendering)
    }

    private static func failure(for error: Error) -> RadarFailure {
        RadarFailure.isOffline(error) ? .network : .service
    }

    // MARK: Playback

    private func updatePlayback() {
        playTask?.cancel()
        playTask = nil
        guard isPlaying else { return }
        // Runs while frames are still loading; each step moves to the next loaded frame.
        playTask = Task {
            while !Task.isCancelled {
                let times = loadedTimes
                let hold = currentTime == times.last ? Self.newestHold : animationSpeed.frameInterval
                try? await Task.sleep(for: hold)
                guard !Task.isCancelled else { return }
                let now = loadedTimes
                guard !now.isEmpty else { continue }
                currentTime = currentIndex.map { now[($0 + 1) % now.count] } ?? now.last
            }
        }
    }
}

private extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
