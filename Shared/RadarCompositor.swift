import MapKit
import UIKit

/// Draws base map + radar + user marker into one square PNG (512 or 1024 px).
///
/// The scale bar is drawn by SwiftUI (`ScaleBar`) so it stays correct when a widget crops the square.
///
/// Memory: everything goes into a single scale-1 bitmap that is encoded to PNG
/// immediately; no intermediate UIImages outlive the draw call.
public enum RadarCompositor {
    public static let backgroundColor = UIColor(red: 0.07, green: 0.08, blue: 0.10, alpha: 1)

    public struct Input: Sendable {
        public var baseMapPNG: Data?
        public var radarPNG: Data
        /// Area the radar image covers; usually larger than `box`.
        public var radarBox: MercatorBox
        /// Area of the composite.
        public var box: MercatorBox
        public var user: LocationFix?
        public var userIsStale: Bool
        public var size: Int
        /// Radar colors, opacity and smoothing.
        public var style: WidgetStyle
        /// Whose colors `radarPNG` has.
        public var radarSource: RadarSource

        public init(baseMapPNG: Data?, radarPNG: Data, radarBox: MercatorBox, box: MercatorBox, user: LocationFix?,
                    userIsStale: Bool, size: Int = TileResolution.standard.pixels,
                    style: WidgetStyle = MapSettings().widgetStyle, radarSource: RadarSource = .opengeo) {
            self.baseMapPNG = baseMapPNG
            self.radarPNG = radarPNG
            self.radarBox = radarBox
            self.box = box
            self.user = user
            self.userIsStale = userIsStale
            self.size = size
            self.style = style
            self.radarSource = radarSource
        }
    }

    public static func compose(_ input: Input) -> Data {
        let side = CGFloat(input.size)
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: rect.size, format: format)

        return renderer.pngData { context in
            backgroundColor.setFill()
            context.fill(rect)

            autoreleasepool {
                if let data = input.baseMapPNG, let base = UIImage(data: data) {
                    base.draw(in: rect)
                }
            }
            autoreleasepool {
                if let image = UIImage(data: input.radarPNG)?.cgImage,
                   let (part, target) = visiblePart(of: image, at: radarRect(radarBox: input.radarBox,
                                                                              tileBox: input.box, size: side), in: rect) {
                    let radar = RadarPalette.recolor(part, source: input.radarSource, scheme: input.style.colorScheme,
                                                     hidesLightReturns: input.style.hidesLightReturns)
                    let cg = context.cgContext
                    cg.saveGState()
                    // Enlarging: keep NOAA's 1 km cells crisp unless the map smooths them. Shrinking: smooth.
                    cg.interpolationQuality = !input.style.smoothRadar && target.width > CGFloat(radar.width) ? .none : .high
                    cg.setAlpha(input.style.radarOpacity)
                    // UIKit's context is flipped; draw the CGImage upright.
                    cg.translateBy(x: 0, y: side)
                    cg.scaleBy(x: 1, y: -1)
                    cg.draw(radar, in: CGRect(x: target.minX, y: side - target.maxY,
                                              width: target.width, height: target.height))
                    cg.restoreGState()
                }
            }

            if let user = input.user {
                let point = input.box.pixel(
                    for: MKMapPoint(CLLocationCoordinate2D(latitude: user.latitude, longitude: user.longitude)),
                    size: side)
                if rect.contains(point) {
                    drawMarker(at: point, course: user.course, stale: input.userIsStale,
                               scale: side / 512, in: context.cgContext)
                }
            }
        }
    }

    /// The pixels of `image` (drawn at `full`) that fall on `tile`, and where they go. Only those
    /// are recolored, which keeps the widget's memory down: the 40 mi tile uses a fifth of the
    /// 200 mi download across.
    static func visiblePart(of image: CGImage, at full: CGRect, in tile: CGRect) -> (CGImage, CGRect)? {
        let visible = full.intersection(tile)
        guard !visible.isNull, !visible.isEmpty else { return nil }
        let scaleX = CGFloat(image.width) / full.width, scaleY = CGFloat(image.height) / full.height
        let pixels = CGRect(x: (visible.minX - full.minX) * scaleX, y: (visible.minY - full.minY) * scaleY,
                            width: visible.width * scaleX, height: visible.height * scaleY)
            .integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let part = image.cropping(to: pixels) else { return nil }
        return (part, CGRect(x: full.minX + pixels.minX / scaleX, y: full.minY + pixels.minY / scaleY,
                             width: pixels.width / scaleX, height: pixels.height / scaleY))
    }

    /// Where the radar image goes in a `size`×`size` composite of `tileBox` (origin top-left).
    public static func radarRect(radarBox: MercatorBox, tileBox: MercatorBox, size: CGFloat) -> CGRect {
        let scale = size / tileBox.width
        return CGRect(x: (radarBox.minX - tileBox.minX) * scale, y: (radarBox.minY - tileBox.minY) * scale,
                      width: radarBox.width * scale, height: radarBox.width * scale)
    }

    /// Sizes are in pixels of a 512 px tile, which the small widget shows at roughly 160 pt
    /// (1 pt ≈ 3.2 px); `scale` keeps the same on-screen size at 1024 px in larger widgets.
    private static func drawMarker(at point: CGPoint, course: Double?, stale: Bool, scale: CGFloat, in cg: CGContext) {
        let fill = stale ? UIColor.systemGray : UIColor.systemBlue
        cg.saveGState()
        cg.setShadow(offset: .zero, blur: 6 * scale, color: UIColor.black.withAlphaComponent(0.8).cgColor)

        if let course {
            cg.translateBy(x: point.x, y: point.y)
            cg.rotate(by: course * .pi / 180)
            cg.scaleBy(x: scale, y: scale)
            let arrow = UIBezierPath()
            arrow.move(to: CGPoint(x: 0, y: -26))
            arrow.addLine(to: CGPoint(x: 17, y: 18))
            arrow.addLine(to: CGPoint(x: 0, y: 9))
            arrow.addLine(to: CGPoint(x: -17, y: 18))
            arrow.close()
            arrow.lineJoinStyle = .round
            arrow.lineWidth = 5
            UIColor.white.setStroke()
            fill.setFill()
            arrow.stroke()
            arrow.fill()
        } else {
            let dot = UIBezierPath(arcCenter: point, radius: 15 * scale, startAngle: 0, endAngle: .pi * 2, clockwise: true)
            UIColor.white.setFill()
            dot.fill()
            let inner = UIBezierPath(arcCenter: point, radius: 10 * scale, startAngle: 0, endAngle: .pi * 2, clockwise: true)
            fill.setFill()
            inner.fill()
        }
        cg.restoreGState()
    }
}
