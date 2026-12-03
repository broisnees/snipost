import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import QuartzCore

enum ClickEffectColor: String, CaseIterable, Identifiable {
    case blue, yellow, pink, white

    var id: String { rawValue }
    var label: String { rawValue.capitalized }

    var rgb: (r: CGFloat, g: CGFloat, b: CGFloat) {
        switch self {
        case .blue: return (0.24, 0.56, 1.0)
        case .yellow: return (1.0, 0.80, 0.16)
        case .pink: return (1.0, 0.33, 0.62)
        case .white: return (1.0, 1.0, 1.0)
        }
    }
}

/// Click ripples, a pressed-button dot and an optional cursor halo, burned
/// into recorded frames. Mouse events arrive on the main thread from a global
/// monitor; frames are composed on the recorder's queue, so all state sits
/// behind a lock. Times are host-clock seconds (same base as NSEvent
/// timestamps and ScreenCaptureKit presentation times).
final class CursorEffects: @unchecked Sendable {
    struct Options {
        var clicks: Bool
        var halo: Bool
        var color: ClickEffectColor
    }

    private struct Sample {
        let time: Double
        let point: CGPoint
    }

    private struct Click {
        let time: Double
        let point: CGPoint
        let secondary: Bool
        var releasedAt: Double?
    }

    private static let rippleDuration = 0.55
    private static let secondRingDelay = 0.09
    private static let releaseFade = 0.18

    private let options: Options
    private let origin: CGPoint // region's bottom-left, global Cocoa coordinates
    private let scale: CGFloat // pixels per point
    private let lock = NSLock()
    private var samples: [Sample] = []
    private var clicks: [Click] = []
    private var monitor: Any?

    init(region: NSRect, scale: CGFloat, options: Options) {
        self.origin = region.origin
        self.scale = scale
        self.options = options
    }

    var isEnabled: Bool { options.clicks || options.halo }

    // MARK: Input (main thread)

    @MainActor
    func startMonitoring() {
        guard monitor == nil else { return }
        let start = Sample(time: CACurrentMediaTime(), point: pixel(NSEvent.mouseLocation))
        lock.withLock { samples = [start] }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
        ]) { [weak self] event in
            self?.handle(event)
        }
    }

    @MainActor
    func stopMonitoring() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func handle(_ event: NSEvent) {
        // Global-monitor events have no window: locationInWindow is screen space.
        let time = event.timestamp
        let point = pixel(event.locationInWindow)
        lock.withLock {
            samples.append(Sample(time: time, point: point))
            if samples.count > 240 { samples.removeFirst(samples.count - 240) }

            switch event.type {
            case .leftMouseDown, .rightMouseDown:
                clicks.append(Click(time: time, point: point, secondary: event.type == .rightMouseDown))
            case .leftMouseUp, .rightMouseUp:
                let secondary = event.type == .rightMouseUp
                if let i = clicks.lastIndex(where: { $0.releasedAt == nil && $0.secondary == secondary }) {
                    clicks[i].releasedAt = time
                }
            default:
                break
            }
            let cutoff = time - 2
            clicks.removeAll { click in
                guard let up = click.releasedAt else { return false }
                return up < cutoff && click.time < cutoff
            }
        }
    }

    /// Global Cocoa point → output pixel (bottom-up, Core Image space).
    private func pixel(_ point: NSPoint) -> CGPoint {
        CGPoint(x: (point.x - origin.x) * scale, y: (point.y - origin.y) * scale)
    }

    // MARK: Rendering (recorder queue)

    /// True while something is animating, so the recorder keeps producing
    /// frames even when the screen itself is idle.
    func needsFrames(at t: Double) -> Bool {
        guard options.clicks else { return false }
        return lock.withLock {
            clicks.contains { click in
                if t - click.time < Self.rippleDuration + Self.secondRingDelay { return true }
                guard let up = click.releasedAt else { return false }
                return t - up < Self.releaseFade
            }
        }
    }

    /// Everything to draw over the frame at host time `t`, or nil if nothing.
    func overlay(at t: Double) -> CIImage? {
        lock.withLock {
            let tint = options.color.rgb
            func color(_ alpha: CGFloat) -> CIColor {
                CIColor(red: tint.r, green: tint.g, blue: tint.b, alpha: alpha)
            }
            let cursor = position(at: t)
            var layers: [CIImage] = []

            if options.halo, let cursor {
                layers.append(Self.disc(center: cursor, radius: 26 * scale, color: color(0.26), softness: 0.45))
            }

            if options.clicks {
                for i in clicks.indices {
                    // A release over Snipost's own HUD never reaches the global
                    // monitor; trust the hardware state instead of a stuck dot.
                    if clicks[i].releasedAt == nil, t - clicks[i].time > 0.25,
                       !CGEventSource.buttonState(.combinedSessionState,
                                                  button: clicks[i].secondary ? .right : .left) {
                        clicks[i].releasedAt = t
                    }
                    let click = clicks[i]
                    let age = t - click.time
                    guard age >= 0 else { continue }

                    // Pressed dot: pops in a touch large, settles, follows drags,
                    // fades on release.
                    var pressAlpha: CGFloat = 1
                    if let up = click.releasedAt, t > up {
                        pressAlpha = max(0, 1 - CGFloat((t - up) / Self.releaseFade))
                    }
                    if pressAlpha > 0 {
                        let settle = Self.easeOut(min(age / 0.12, 1))
                        let radius = (12 + 5 * (1 - settle)) * scale
                        layers.append(Self.disc(center: cursor ?? click.point, radius: radius,
                                                color: color(0.38 * pressAlpha)))
                    }

                    // Ripple at the click point; right-click gets a second ring.
                    let delays = click.secondary ? [0, Self.secondRingDelay] : [0]
                    for delay in delays {
                        let ringAge = age - delay
                        guard ringAge >= 0, ringAge < Self.rippleDuration else { continue }
                        let p = CGFloat(ringAge / Self.rippleDuration)
                        let e = Self.easeOut(Double(p))
                        layers.append(Self.ring(
                            center: click.point,
                            radius: (8 + 30 * e) * scale,
                            width: (3.5 - 2 * e) * scale,
                            color: color(0.95 * pow(1 - p, 1.5))
                        ))
                    }
                }
            }

            guard var result = layers.first else { return nil }
            for layer in layers.dropFirst() { result = layer.composited(over: result) }
            return result
        }
    }

    /// Cursor position interpolated to `t` (caller holds the lock).
    private func position(at t: Double) -> CGPoint? {
        guard let first = samples.first else { return nil }
        guard let i = samples.lastIndex(where: { $0.time <= t }) else { return first.point }
        guard i + 1 < samples.count else { return samples[i].point }
        let a = samples[i], b = samples[i + 1]
        let f = CGFloat((t - a.time) / max(b.time - a.time, 1e-6))
        return CGPoint(x: a.point.x + (b.point.x - a.point.x) * f,
                       y: a.point.y + (b.point.y - a.point.y) * f)
    }

    private static func easeOut(_ x: Double) -> CGFloat {
        CGFloat(1 - pow(1 - x, 3))
    }

    /// Filled circle. `softness` is the fraction of the radius that fades out;
    /// 0 gives a crisp, anti-aliased edge.
    private static func disc(center: CGPoint, radius: CGFloat, color: CIColor, softness: CGFloat = 0) -> CIImage {
        let gradient = CIFilter.radialGradient()
        gradient.center = center
        gradient.radius0 = Float(softness > 0 ? radius * (1 - softness) : max(radius - 0.75, 0))
        gradient.radius1 = Float(softness > 0 ? radius : radius + 0.75)
        gradient.color0 = color
        gradient.color1 = .clear
        let bounds = CGRect(x: center.x - radius - 2, y: center.y - radius - 2,
                            width: (radius + 2) * 2, height: (radius + 2) * 2)
        return gradient.outputImage?.cropped(to: bounds) ?? .empty()
    }

    private static func ring(center: CGPoint, radius: CGFloat, width: CGFloat, color: CIColor) -> CIImage {
        let outer = disc(center: center, radius: radius, color: color)
        let inner = disc(center: center, radius: max(radius - width, 0), color: .white)
        return outer.applyingFilter("CISourceOutCompositing", parameters: [kCIInputBackgroundImageKey: inner])
    }
}
