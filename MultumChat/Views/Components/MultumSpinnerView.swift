import SwiftUI
import QuartzCore

/// Animated double-M rainbow brand spinner matching `Design/AppIcon/MultumChat-spinner.svg`.
/// Driven by Core Animation (`CAShapeLayer` + `CAKeyframeAnimation`) so it animates smoothly
/// in the system Render Server even when the main thread is busy syncing or laying out UI.
struct MultumSpinnerView: View {
    static let cycleDuration: TimeInterval = 2.4

    var height: CGFloat = 18
    var showsTrack: Bool = false

    private var width: CGFloat { height * (220.0 / 140.0) }

    var body: some View {
        MultumSpinnerRepresentable(height: height, showsTrack: showsTrack)
            .frame(width: width, height: height)
            .accessibilityLabel("Loading")
    }
}

/// Wrapper that keeps `MultumSpinnerView` visible until the current full animation cycle
/// reaches its blank gap (`0.97 * cycleDuration`), preventing abrupt mid-stroke cuts or flicker.
struct DebouncedMultumSpinner: View {
    let isActive: Bool
    var height: CGFloat = 18
    var showsTrack: Bool = false

    @State private var isVisible = false
    @State private var shownAt: Date?
    @State private var hideTask: Task<Void, Never>?

    var body: some View {
        Group {
            if isVisible {
                MultumSpinnerView(height: height, showsTrack: showsTrack)
            }
        }
        .onAppear { updateVisibility(active: isActive) }
        .onChange(of: isActive) { _, active in updateVisibility(active: active) }
        .onDisappear {
            hideTask?.cancel()
            hideTask = nil
        }
    }

    private func updateVisibility(active: Bool) {
        if active {
            hideTask?.cancel()
            hideTask = nil
            if !isVisible {
                isVisible = true
                shownAt = Date()
            }
        } else if isVisible, hideTask == nil {
            let cycle = MultumSpinnerView.cycleDuration
            let elapsed = Date().timeIntervalSince(shownAt ?? Date())
            let remainder = elapsed.truncatingRemainder(dividingBy: cycle)
            let delay = max(0, cycle * 0.95 - remainder)
            hideTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                if !isActive {
                    isVisible = false
                    shownAt = nil
                }
                hideTask = nil
            }
        }
    }
}

#if os(macOS)
import AppKit

private struct MultumSpinnerRepresentable: NSViewRepresentable {
    var height: CGFloat
    var showsTrack: Bool

    func makeNSView(context: Context) -> MultumSpinnerHostView {
        let view = MultumSpinnerHostView()
        view.configure(height: height, showsTrack: showsTrack)
        return view
    }

    func updateNSView(_ nsView: MultumSpinnerHostView, context: Context) {
        nsView.configure(height: height, showsTrack: showsTrack)
    }
}

private final class MultumSpinnerHostView: NSView {
    private let renderer = MultumSpinnerLayerRenderer()

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(renderer.rootLayer)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer?.addSublayer(renderer.rootLayer)
    }

    func configure(height: CGFloat, showsTrack: Bool) {
        renderer.configure(height: height, showsTrack: showsTrack)
    }

    override func layout() {
        super.layout()
        renderer.layout(in: bounds)
    }
}
#else
import UIKit

private struct MultumSpinnerRepresentable: UIViewRepresentable {
    var height: CGFloat
    var showsTrack: Bool

    func makeUIView(context: Context) -> MultumSpinnerHostView {
        let view = MultumSpinnerHostView()
        view.configure(height: height, showsTrack: showsTrack)
        return view
    }

    func updateUIView(_ uiView: MultumSpinnerHostView, context: Context) {
        uiView.configure(height: height, showsTrack: showsTrack)
    }
}

private final class MultumSpinnerHostView: UIView {
    private let renderer = MultumSpinnerLayerRenderer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.addSublayer(renderer.rootLayer)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        isUserInteractionEnabled = false
        layer.addSublayer(renderer.rootLayer)
    }

    func configure(height: CGFloat, showsTrack: Bool) {
        renderer.configure(height: height, showsTrack: showsTrack)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        renderer.layout(in: bounds)
    }
}
#endif

private final class MultumSpinnerLayerRenderer {
    let rootLayer = CALayer()
    private let trackContainer = CALayer()
    private let gradientLayer = CAGradientLayer()
    private let maskContainer = CALayer()

    private let tailTrack = CAShapeLayer()
    private let arch1Track = CAShapeLayer()
    private let arch2Track = CAShapeLayer()

    private let tailLayer = CAShapeLayer()
    private let arch1Layer = CAShapeLayer()
    private let arch2Layer = CAShapeLayer()

    private let cycleDuration: CFTimeInterval = 2.4
    private var lastHeight: CGFloat = 0
    private var animationsInstalled = false

    init() {
        gradientLayer.colors = [
            CGColor(red: 1.00, green: 0.23, blue: 0.42, alpha: 1.0), // #FF3B6B
            CGColor(red: 1.00, green: 0.62, blue: 0.11, alpha: 1.0), // #FF9F1C
            CGColor(red: 1.00, green: 0.90, blue: 0.00, alpha: 1.0), // #FFE600
            CGColor(red: 0.13, green: 0.90, blue: 0.55, alpha: 1.0), // #22E58B
            CGColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 1.0), // #38BDF8
            CGColor(red: 0.66, green: 0.33, blue: 0.97, alpha: 1.0)  // #A855F7
        ]
        // Matches SwiftUI LinearGradient(.bottomLeading -> .topTrailing) with flipped Y
        gradientLayer.startPoint = CGPoint(x: 0.0, y: 1.0)
        gradientLayer.endPoint = CGPoint(x: 1.0, y: 0.0)

        for track in [tailTrack, arch1Track, arch2Track] {
            track.fillColor = nil
            track.lineCap = .round
            track.lineJoin = .round
            track.strokeColor = CGColor(gray: 0.5, alpha: 0.18)
            trackContainer.addSublayer(track)
        }

        // Tail is layered behind arch 1 and arch 2.
        for stroke in [tailLayer, arch1Layer, arch2Layer] {
            stroke.fillColor = nil
            stroke.lineCap = .round
            stroke.lineJoin = .round
            stroke.strokeColor = CGColor(gray: 1.0, alpha: 1.0)
            stroke.strokeStart = 0
            stroke.strokeEnd = 0
            maskContainer.addSublayer(stroke)
        }

        gradientLayer.mask = maskContainer
        rootLayer.addSublayer(trackContainer)
        rootLayer.addSublayer(gradientLayer)
    }

    func configure(height: CGFloat, showsTrack: Bool) {
        trackContainer.isHidden = !showsTrack
        if abs(lastHeight - height) > 0.01 {
            lastHeight = height
            let lineWidth = max(1.8, height * (18.0 / 140.0))
            for layer in [tailTrack, arch1Track, arch2Track, tailLayer, arch1Layer, arch2Layer] {
                layer.lineWidth = lineWidth
            }
        }
        if !animationsInstalled {
            installAnimations()
            animationsInstalled = true
        }
    }

    func layout(in bounds: CGRect) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rootLayer.frame = bounds
        trackContainer.frame = bounds
        gradientLayer.frame = bounds
        maskContainer.frame = bounds

        let arch1Path = Self.makeArch1Path(in: bounds)
        let arch2Path = Self.makeArch2Path(in: bounds)
        let tailPath = Self.makeTailPath(in: bounds)

        arch1Track.path = arch1Path
        arch2Track.path = arch2Path
        tailTrack.path = tailPath
        arch1Layer.path = arch1Path
        arch2Layer.path = arch2Path
        tailLayer.path = tailPath
        CATransaction.commit()
    }

    private func installAnimations() {
        let ease = CAMediaTimingFunction(controlPoints: 0.42, 0.0, 0.58, 1.0)
        let linear = CAMediaTimingFunction(name: .linear)

        // Arch 1: draws 0..0.19, holds 0.19..0.56, erases 0.56..0.69
        addStrokeAnimation(
            to: arch1Layer,
            keyPath: "strokeEnd",
            keyTimes: [0.0, 0.19, 0.90, 1.0],
            values: [0.0, 1.0, 1.0, 0.0],
            timingFunctions: [ease, linear, linear]
        )
        addStrokeAnimation(
            to: arch1Layer,
            keyPath: "strokeStart",
            keyTimes: [0.0, 0.56, 0.69, 0.90, 1.0],
            values: [0.0, 0.0, 1.0, 1.0, 0.0],
            timingFunctions: [linear, ease, linear, linear]
        )

        // Arch 2: draws 0.19..0.37, holds 0.37..0.69, erases 0.69..0.81
        addStrokeAnimation(
            to: arch2Layer,
            keyPath: "strokeEnd",
            keyTimes: [0.0, 0.19, 0.37, 0.90, 1.0],
            values: [0.0, 0.0, 1.0, 1.0, 0.0],
            timingFunctions: [linear, ease, linear, linear]
        )
        addStrokeAnimation(
            to: arch2Layer,
            keyPath: "strokeStart",
            keyTimes: [0.0, 0.69, 0.81, 0.90, 1.0],
            values: [0.0, 0.0, 1.0, 1.0, 0.0],
            timingFunctions: [linear, ease, linear, linear]
        )

        // Tail: draws 0.37..0.50, holds 0.50..0.81, erases 0.81..0.90
        addStrokeAnimation(
            to: tailLayer,
            keyPath: "strokeEnd",
            keyTimes: [0.0, 0.37, 0.50, 0.90, 1.0],
            values: [0.0, 0.0, 1.0, 1.0, 0.0],
            timingFunctions: [linear, ease, linear, linear]
        )
        addStrokeAnimation(
            to: tailLayer,
            keyPath: "strokeStart",
            keyTimes: [0.0, 0.81, 0.90, 1.0],
            values: [0.0, 0.0, 1.0, 0.0],
            timingFunctions: [linear, ease, linear]
        )
    }

    private func addStrokeAnimation(
        to layer: CAShapeLayer,
        keyPath: String,
        keyTimes: [NSNumber],
        values: [CGFloat],
        timingFunctions: [CAMediaTimingFunction]
    ) {
        let anim = CAKeyframeAnimation(keyPath: keyPath)
        anim.keyTimes = keyTimes
        anim.values = values
        anim.timingFunctions = timingFunctions
        anim.duration = cycleDuration
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        layer.add(anim, forKey: "multum.\(keyPath)")
    }

    private static func makeArch1Path(in rect: CGRect) -> CGPath {
        let sx = rect.width / 220.0
        let sy = rect.height / 140.0
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 22 * sx, y: 106 * sy))
        path.addLine(to: CGPoint(x: 22 * sx, y: 62 * sy))
        path.addArc(
            center: CGPoint(x: 52 * sx, y: 62 * sy),
            radius: 30 * min(sx, sy),
            startAngle: .pi,
            endAngle: 0,
            clockwise: false
        )
        path.addLine(to: CGPoint(x: 82 * sx, y: 106 * sy))
        return path
    }

    private static func makeArch2Path(in rect: CGRect) -> CGPath {
        let sx = rect.width / 220.0
        let sy = rect.height / 140.0
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 82 * sx, y: 106 * sy))
        path.addLine(to: CGPoint(x: 82 * sx, y: 62 * sy))
        path.addArc(
            center: CGPoint(x: 112 * sx, y: 62 * sy),
            radius: 30 * min(sx, sy),
            startAngle: .pi,
            endAngle: 0,
            clockwise: false
        )
        path.addLine(to: CGPoint(x: 142 * sx, y: 106 * sy))
        return path
    }

    private static func makeTailPath(in rect: CGRect) -> CGPath {
        let sx = rect.width / 220.0
        let sy = rect.height / 140.0
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 142 * sx, y: 82 * sy))
        path.addArc(
            center: CGPoint(x: 170 * sx, y: 82 * sy),
            radius: 28 * min(sx, sy),
            startAngle: .pi,
            endAngle: 0,
            clockwise: false
        )
        path.addLine(to: CGPoint(x: 198 * sx, y: 106 * sy))
        return path
    }
}
