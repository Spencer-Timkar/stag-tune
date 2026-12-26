import SwiftUI
import TunerCore

struct BottomStagGuide: View {
    @Environment(\.stagAppearance) private var appearance
    let tuned: Bool
    @State private var photos: BeetlePhotos?

    var body: some View {
        Color.clear
            .overlay {
                // Each prepared set is internally coherent; keep the last one until the next
                // is ready. The first set loads synchronously so the beetle is never missing.
                if let shown = photos ?? PhotoCache.shared.prepare(appearance) {
                    StagArtwork(photos: shown, tuned: tuned)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: appearance) { [appearance] in
                if photos == nil {
                    photos = PhotoCache.shared.prepare(appearance)
                    return
                }
                let result = await Task.detached(priority: .userInitiated) {
                    PhotoCache.shared.prepare(appearance)
                }.value
                guard !Task.isCancelled else { return }
                photos = result
            }
    }
}

private struct StagArtwork: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let photos: BeetlePhotos
    let tuned: Bool

    private var jawAngle: Double { 20 - clasp * (20 - photos.appearance.tunedJawAngle) }

    private var clasp: Double {
        // Keep the mandibles completely still until the pitch enters the
        // accepted tuning window, then close them in one locking motion.
        tuned ? 1 : 0
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottom) {
                glow(size: geometry.size)
                    .opacity(tuned ? 1 : 0)

                ZStack {
                    photographicMandible(mirrored: false, size: geometry.size)
                        .rotationEffect(
                            .degrees(-jawAngle),
                            anchor: UnitPoint(x: 0.49, y: 0.91)
                        )

                    photographicMandible(mirrored: true, size: geometry.size)
                        .rotationEffect(
                            .degrees(jawAngle),
                            anchor: UnitPoint(x: 0.51, y: 0.91)
                        )

                    Image(uiImage: photos.body)
                        .resizable()
                        .interpolation(.medium)
                        .scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()

                    if let hat = photos.hat {
                        let size = geometry.size
                        let scale = max(size.width / 862, size.height / 1825)
                        let width = 862 * scale * 0.27
                        let height = width * hat.size.height / hat.size.width
                        Image(uiImage: hat)
                            .resizable()
                            .frame(width: width, height: height)
                            .position(x: size.width / 2 - 0.005 * 862 * scale,
                                      y: size.height / 2 + 0.217 * 1825 * scale - height / 2)
                    }
                }
                .scaleEffect(0.62, anchor: .bottom)
                .offset(y: 0)
            }
            .animation(
                reduceMotion ? nil : .timingCurve(0.82, 0.0, 0.16, 1.0, duration: 0.10),
                value: clasp
            )
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The glow photograph is a faint violet haze; rotating its hue keeps that
    /// softness and alpha for every beetle instead of flooding it with the accent.
    private func glow(size: CGSize) -> some View {
        Image(uiImage: photos.glow)
            .resizable()
            .scaledToFill()
            .frame(width: size.width, height: size.height)
            .clipped()
            .hueRotation(.degrees(photos.appearance.glowHueShift))
    }

    private func photographicMandible(mirrored: Bool, size: CGSize) -> some View {
        Image(uiImage: photos.mandible)
            .resizable()
            .interpolation(.medium)
            .scaledToFill()
            .frame(width: size.width, height: size.height)
            .clipped()
            .scaleEffect(x: mirrored ? -1 : 1, y: 1)
    }
}

/// Shows no pressed-state dimming, so beetle artwork is never drawn translucent.
struct OpaqueButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

/// A text-only button whose whole 44 pt tall area responds to taps.
struct TextButton: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
    }
}

/// Press feedback by scale only, so artwork stays fully opaque while pressed.
struct PressScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(StagMotion.press, value: configuration.isPressed)
    }
}

private struct BeetlePhotos: Sendable {
    let appearance: StagAppearance
    let body: UIImage
    let mandible: UIImage
    let glow: UIImage
    let hat: UIImage?
}

/// NSCache is thread-safe, so the first frame can load synchronously while
/// later skin changes decode off the main thread.
private final class PhotoCache: @unchecked Sendable {
    static let shared = PhotoCache()
    private let images = NSCache<NSString, UIImage>()

    init() { images.totalCostLimit = 32 * 1024 * 1024 }

    func prepare(_ appearance: StagAppearance) -> BeetlePhotos? {
        let id = appearance.beetle.rawValue
        let custom = appearance.beetle != .classic
        // Decode the layers side by side; the first frame waits for all of them.
        let layers = (custom ? [id + "-body", id + "-jaw"] : ["StagBody-v2", "StagMandible-v2"])
            + ["StagGlow"] + (appearance.accessory.map { [$0.rawValue + "-accessory"] } ?? [])
        DispatchQueue.concurrentPerform(iterations: layers.count) { _ = image(layers[$0]) }
        let body = custom ? image(id + "-body") : nil
        let jaw = custom ? image(id + "-jaw") : nil
        let complete = body != nil && jaw != nil
        guard let body = complete ? body : image("StagBody-v2"),
              let jaw = complete ? jaw : image("StagMandible-v2"),
              let glow = image("StagGlow") else { return nil }
        let hat = appearance.accessory.flatMap { image($0.rawValue + "-accessory") }
        return BeetlePhotos(appearance: appearance, body: body, mandible: jaw, glow: glow, hat: hat)
    }

    private func image(_ name: String) -> UIImage? {
        if let cached = images.object(forKey: name as NSString) { return cached }
        guard let path = Bundle.main.path(forResource: name, ofType: "png"),
              let original = UIImage(contentsOfFile: path) else { return nil }
        let image = original.preparingForDisplay() ?? original
        if let bitmap = image.cgImage {
            images.setObject(image, forKey: name as NSString, cost: bitmap.bytesPerRow * bitmap.height)
        }
        return image
    }
}
