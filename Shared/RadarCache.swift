import Foundation

/// What the widget needs to draw a cached image. Saved as `metadata-<zoom>.json`.
public struct RadarMetadata: Codable, Sendable, Equatable {
    /// NOAA's valid time for the frame. Nil if GetCapabilities failed and the image was
    /// requested without TIME; the label then falls back to `fetchTime`.
    public var radarTime: Date?
    public var fetchTime: Date
    public var latitude: Double
    public var longitude: Double
    public var locationStale: Bool
    public var zoom: WidgetArea
    /// Width of the image, for the scale bar.
    public var widthMiles: Double
    public var resolution: TileResolution

    /// `widthMiles` defaults to the zoom's; the pinned view must pass its own.
    public init(radarTime: Date?, fetchTime: Date, latitude: Double, longitude: Double,
                locationStale: Bool, zoom: WidgetArea, widthMiles: Double? = nil, resolution: TileResolution) {
        self.radarTime = radarTime
        self.fetchTime = fetchTime
        self.latitude = latitude
        self.longitude = longitude
        self.locationStale = locationStale
        self.zoom = zoom
        self.widthMiles = widthMiles ?? zoom.miles ?? 0
        self.resolution = resolution
    }

    private enum CodingKeys: String, CodingKey {
        case radarTime, fetchTime, latitude, longitude, locationStale, zoom, widthMiles, resolution
    }

    // Metadata cached before the pinned view option has no width; it's the zoom's.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        radarTime = try container.decodeIfPresent(Date.self, forKey: .radarTime)
        fetchTime = try container.decode(Date.self, forKey: .fetchTime)
        latitude = try container.decode(Double.self, forKey: .latitude)
        longitude = try container.decode(Double.self, forKey: .longitude)
        locationStale = try container.decode(Bool.self, forKey: .locationStale)
        zoom = try container.decode(WidgetArea.self, forKey: .zoom)
        widthMiles = try container.decodeIfPresent(Double.self, forKey: .widthMiles) ?? zoom.miles ?? 0
        resolution = try container.decode(TileResolution.self, forKey: .resolution)
    }

    /// The time shown on the widget and used for stale tinting.
    public var displayTime: Date { radarTime ?? fetchTime }
}

/// The last radar image downloaded from NOAA. Around the user it covers `ZoomLevel.largest`
/// around where it was fetched, so every zoom can be cut from it without another request.
/// Saved as `radar.png` + `radar.json`; the pinned view's as `radar-pinned.png` + `.json`.
public struct RadarFrame: Codable, Sendable, Equatable {
    public var box: MercatorBox
    public var radarTime: Date?
    public var radarTimeRaw: String?
    public var fetchTime: Date
    /// Whose colors the image has, for recoloring. Nil in frames saved before it was recorded
    /// (always opengeo's then, unless the backup was in use).
    public var source: RadarSource?

    public init(box: MercatorBox, radarTime: RadarTime?, fetchTime: Date, source: RadarSource? = nil) {
        self.box = box
        self.radarTime = radarTime?.date
        self.radarTimeRaw = radarTime?.raw
        self.fetchTime = fetchTime
        self.source = source
    }
}

/// The cached base map's coverage. Saved as `basemap-<zoom>-<pixels>.json`.
public struct BaseMapInfo: Codable, Sendable, Equatable {
    public var box: MercatorBox
    public var createdAt: Date
    public var alignmentErrorPixels: Double
    /// `WidgetStyle.baseMapKey` it was drawn with. Nil before the widget followed the map style
    /// (then always dark Muted), so those base maps are redrawn once.
    public var style: String?

    public init(box: MercatorBox, createdAt: Date, alignmentErrorPixels: Double, style: String? = nil) {
        self.box = box
        self.createdAt = createdAt
        self.alignmentErrorPixels = alignmentErrorPixels
        self.style = style
    }
}

public struct MemoryReading: Codable, Sendable, Equatable {
    public var step: String
    /// From `os_proc_available_memory()`. Zero where the OS doesn't report it (Simulator).
    public var availableMB: Double
}

/// The last pipeline run, for the app's debug panel. Saved as `debug.json`.
public struct DebugRecord: Codable, Sendable, Equatable {
    public var process: String
    public var attemptTime: Date
    public var forced: Bool
    public var outcome: String
    /// The WMS request's BBOX (the largest zoom, or the pinned view).
    public var bbox: String?
    /// The composite's BBOX for the requested zoom.
    public var tileBBox: String?
    /// True when the composite was cut from an earlier radar download (no request made).
    public var radarReused: Bool?
    public var zoom: Int?
    public var wmsURL: String?
    public var httpStatus: Int?
    public var radarTimeRaw: String?
    public var resolution: Int?
    public var baseMapReused: Bool?
    public var alignmentErrorPixels: Double?
    /// The radar source of the last download attempt (`RadarSource.rawValue`).
    public var source: String?
    public var memory: [MemoryReading] = []

    public init(process: String, attemptTime: Date, forced: Bool, outcome: String) {
        self.process = process
        self.attemptTime = attemptTime
        self.forced = forced
        self.outcome = outcome
    }
}

/// Files in the App Group container, readable while the iPhone is locked after first unlock.
///
/// Never use `.complete` protection: CarPlay usually runs with the phone locked, and the
/// widget couldn't read the files.
public struct RadarCache: Sendable {
    public static let protection = FileProtectionType.completeUntilFirstUserAuthentication
    public static let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: Self.protection])
    }

    /// The shared cache. Falls back to the process's own caches directory if the App Group
    /// is missing (misconfigured signing), so the app still works on its own.
    public static func appGroup() -> RadarCache {
        let base = AppGroup.containerURL
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return RadarCache(directory: base.appending(path: "RadarCache", directoryHint: .isDirectory))
    }

    public func compositeURL(zoom: WidgetArea, resolution: TileResolution) -> URL {
        file("composite-\(zoom.cacheKey)-\(resolution.pixels).png")
    }
    private func metadataURL(zoom: WidgetArea, resolution: TileResolution) -> URL {
        file("metadata-\(zoom.cacheKey)-\(resolution.pixels).json")
    }
    private func baseMapURL(zoom: WidgetArea, resolution: TileResolution) -> URL {
        file("basemap-\(zoom.cacheKey)-\(resolution.pixels).png")
    }
    private func baseMapInfoURL(zoom: WidgetArea, resolution: TileResolution) -> URL {
        file("basemap-\(zoom.cacheKey)-\(resolution.pixels).json")
    }
    private var debugURL: URL { file("debug.json") }
    private func radarURL(for area: WidgetArea) -> URL { file(area == .pinned ? "radar-pinned.png" : "radar.png") }
    private func radarFrameURL(for area: WidgetArea) -> URL { file(area == .pinned ? "radar-pinned.json" : "radar.json") }

    private func file(_ name: String) -> URL {
        directory.appending(path: name, directoryHint: .notDirectory)
    }

    // MARK: Composite

    /// Writes the image first so the metadata never points at a missing image.
    public func writeComposite(_ png: Data, metadata: RadarMetadata) throws {
        try png.write(to: compositeURL(zoom: metadata.zoom, resolution: metadata.resolution), options: Self.writeOptions)
        try write(metadata, to: metadataURL(zoom: metadata.zoom, resolution: metadata.resolution))
    }

    public func readMetadata(zoom: WidgetArea, resolution: TileResolution) -> RadarMetadata? {
        guard FileManager.default.fileExists(atPath: compositeURL(zoom: zoom, resolution: resolution).path)
        else { return nil }
        return read(RadarMetadata.self, from: metadataURL(zoom: zoom, resolution: resolution))
    }

    /// The best cached composite for a widget: same zoom and resolution, else the newest at
    /// the same zoom, else the newest of all.
    public func bestMetadata(zoom: WidgetArea, resolution: TileResolution) -> RadarMetadata? {
        if let exact = readMetadata(zoom: zoom, resolution: resolution) { return exact }
        let all = WidgetArea.allCases.flatMap { z in
            TileResolution.allCases.compactMap { readMetadata(zoom: z, resolution: $0) }
        }
        let newest = { (list: [RadarMetadata]) in list.max { $0.fetchTime < $1.fetchTime } }
        return newest(all.filter { $0.zoom == zoom }) ?? newest(all)
    }

    // MARK: Radar frame

    /// Zooms around the user share one download; the pinned view has its own.
    public func writeRadar(_ png: Data, frame: RadarFrame, for area: WidgetArea = .around(.phoneDefault)) throws {
        try png.write(to: radarURL(for: area), options: Self.writeOptions)
        try write(frame, to: radarFrameURL(for: area))
    }

    public func readRadar(for area: WidgetArea = .around(.phoneDefault)) -> (png: Data, frame: RadarFrame)? {
        guard let frame = read(RadarFrame.self, from: radarFrameURL(for: area)),
              let png = try? Data(contentsOf: radarURL(for: area))
        else { return nil }
        return (png, frame)
    }

    // MARK: Base map

    public func writeBaseMap(_ png: Data, info: BaseMapInfo, zoom: WidgetArea, resolution: TileResolution) throws {
        try png.write(to: baseMapURL(zoom: zoom, resolution: resolution), options: Self.writeOptions)
        try write(info, to: baseMapInfoURL(zoom: zoom, resolution: resolution))
    }

    public func readBaseMap(zoom: WidgetArea, resolution: TileResolution) -> (png: Data, info: BaseMapInfo)? {
        guard let info = read(BaseMapInfo.self, from: baseMapInfoURL(zoom: zoom, resolution: resolution)),
              let png = try? Data(contentsOf: baseMapURL(zoom: zoom, resolution: resolution))
        else { return nil }
        return (png, info)
    }

    // MARK: Debug

    public func writeDebug(_ record: DebugRecord) {
        try? write(record, to: debugURL)
    }

    public func readDebug() -> DebugRecord? {
        read(DebugRecord.self, from: debugURL)
    }

    // MARK: JSON

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: url, options: Self.writeOptions)
    }

    private func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }
}
