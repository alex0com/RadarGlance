import MapKit
import UIKit

public struct BaseMap: Sendable {
    public let png: Data
    /// Largest distance, in pixels, between where the box corners should be and where the
    /// snapshot actually put them. Should be well under 1 px.
    public let alignmentErrorPixels: Double
}

public protocol BaseMapRendering: Sendable {
    func render(box: MercatorBox, size: Int, style: WidgetStyle) async throws -> BaseMap
}

public enum BaseMapError: Error {
    case encodingFailed
}

/// Apple Maps snapshot covering exactly `box`, in the map's style and appearance.
public struct BaseMapRenderer: BaseMapRendering {
    public init() {}

    @MainActor
    public func render(box: MercatorBox, size: Int, style widgetStyle: WidgetStyle) async throws -> BaseMap {
        let style = widgetStyle.mapStyle, dark = widgetStyle.dark
        let options = MKMapSnapshotter.Options()
        options.mapRect = box.mapRect
        options.size = CGSize(width: size, height: size)
        options.traitCollection = UITraitCollection { traits in
            traits.userInterfaceStyle = dark ? .dark : .light
            traits.displayScale = 1
        }
        options.preferredConfiguration = Self.configuration(for: style)

        let snapshot = try await MKMapSnapshotter(options: options).start()

        let corners = [
            (MKMapPoint(x: box.minX, y: box.minY), CGPoint(x: 0, y: 0)),
            (MKMapPoint(x: box.maxX, y: box.maxY), CGPoint(x: size, y: size)),
        ]
        let error = corners.map { point, expected in
            let actual = snapshot.point(for: point.coordinate)
            return max(abs(actual.x - expected.x), abs(actual.y - expected.y))
        }.max() ?? 0

        var image = snapshot.image
        // At full map strength there's no gray to draw.
        if style == .minimal, widgetStyle.minimalMapStrength < 1,
           let washed = Self.washUnderLabels(image, dark: dark, mapStrength: widgetStyle.minimalMapStrength) {
            image = washed
        }
        guard let png = image.pngData() else { throw BaseMapError.encodingFailed }
        return BaseMap(png: png, alignmentErrorPixels: error)
    }

    /// Same as the app's map for each style.
    private static func configuration(for style: MapSettings.Style) -> MKMapConfiguration {
        switch style {
        case .muted, .standard, .minimal:
            let configuration = MKStandardMapConfiguration(elevationStyle: .flat,
                                                           emphasisStyle: style == .standard ? .default : .muted)
            configuration.pointOfInterestFilter = .excludingAll
            configuration.showsTraffic = false
            return configuration
        case .satellite:
            let configuration = MKHybridMapConfiguration(elevationStyle: .flat)
            configuration.pointOfInterestFilter = .excludingAll
            configuration.showsTraffic = false
            return configuration
        }
    }

    /// Minimal's gray for a snapshot. The app draws it as an overlay under the map's labels; a
    /// snapshot has no such layer, so pixels near the map's own tones (land, water, roads,
    /// borders) are washed toward the gray and pixels far from it (label text) are kept.
    static func washUnderLabels(_ image: UIImage, dark: Bool, mapStrength: Double) -> UIImage? {
        guard let source = image.cgImage else { return nil }
        let width = source.width, height = source.height
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = context.data?.bindMemory(to: UInt8.self, capacity: width * height * 4)
        else { return nil }
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))

        let wash = MapSettings.Style.minimalWash(dark: dark, mapStrength: mapStrength)
        let washRGB = (wash.red * 255, wash.green * 255, wash.blue * 255)
        let washLuminance = 0.299 * washRGB.0 + 0.587 * washRGB.1 + 0.114 * washRGB.2
        // Luminance distance from the gray: fully washed up to `low`, untouched from `high`.
        let low = 45.0, high = 85.0
        for offset in stride(from: 0, to: width * height * 4, by: 4) {
            let r = Double(pixels[offset]), g = Double(pixels[offset + 1]), b = Double(pixels[offset + 2])
            let distance = abs(0.299 * r + 0.587 * g + 0.114 * b - washLuminance)
            guard distance < high else { continue }
            let amount = wash.alpha * min(1, (high - distance) / (high - low))
            pixels[offset] = UInt8(r + (washRGB.0 - r) * amount)
            pixels[offset + 1] = UInt8(g + (washRGB.1 - g) * amount)
            pixels[offset + 2] = UInt8(b + (washRGB.2 - b) * amount)
        }
        return context.makeImage().map { UIImage(cgImage: $0) }
    }
}
