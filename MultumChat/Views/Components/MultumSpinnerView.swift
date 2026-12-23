import SwiftUI

/// Animated double-M rainbow brand spinner matching `Design/AppIcon/MultumChat-spinner.svg`.
/// Draws arch 1, arch 2, and then the right tail (layered behind the arches),
/// then erases them in the same order from start to end.
struct MultumSpinnerView: View {
    var height: CGFloat = 18
    var showsTrack: Bool = false

    private let cycleDuration: TimeInterval = 2.4

    private static let rainbowGradient = LinearGradient(
        colors: [
            Color(red: 1.00, green: 0.23, blue: 0.42), // #FF3B6B
            Color(red: 1.00, green: 0.62, blue: 0.11), // #FF9F1C
            Color(red: 1.00, green: 0.90, blue: 0.00), // #FFE600
            Color(red: 0.13, green: 0.90, blue: 0.55), // #22E58B
            Color(red: 0.22, green: 0.74, blue: 0.97), // #38BDF8
            Color(red: 0.66, green: 0.33, blue: 0.97)  // #A855F7
        ],
        startPoint: .bottomLeading,
        endPoint: .topTrailing
    )

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
            let elapsed = context.date.timeIntervalSinceReferenceDate
            let progress = elapsed.truncatingRemainder(dividingBy: cycleDuration) / cycleDuration
            let state = phase(for: progress)
            let width = height * (220.0 / 140.0)
            let lineWidth = max(1.8, height * (18.0 / 140.0))
            let strokeStyle = StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)

            ZStack {
                if showsTrack {
                    TailShape().stroke(Color.primary.opacity(0.10), style: strokeStyle)
                    Arch1Shape().stroke(Color.primary.opacity(0.10), style: strokeStyle)
                    Arch2Shape().stroke(Color.primary.opacity(0.10), style: strokeStyle)
                }

                // Tail is layered behind arch 1 and arch 2.
                if state.tailEnd > state.tailStart {
                    TailShape()
                        .trim(from: state.tailStart, to: state.tailEnd)
                        .stroke(Self.rainbowGradient, style: strokeStyle)
                }
                if state.arch1End > state.arch1Start {
                    Arch1Shape()
                        .trim(from: state.arch1Start, to: state.arch1End)
                        .stroke(Self.rainbowGradient, style: strokeStyle)
                }
                if state.arch2End > state.arch2Start {
                    Arch2Shape()
                        .trim(from: state.arch2Start, to: state.arch2End)
                        .stroke(Self.rainbowGradient, style: strokeStyle)
                }
            }
            .frame(width: width, height: height)
        }
        .accessibilityLabel("Loading")
    }

    private struct PhaseState {
        var arch1Start: CGFloat = 0
        var arch1End: CGFloat = 0
        var arch2Start: CGFloat = 0
        var arch2End: CGFloat = 0
        var tailStart: CGFloat = 0
        var tailEnd: CGFloat = 0
    }

    private func easeInOut(_ t: Double) -> CGFloat {
        let clamped = max(0, min(1, t))
        if clamped < 0.5 {
            return CGFloat(2 * clamped * clamped)
        }
        return CGFloat(1 - pow(-2 * clamped + 2, 2) / 2)
    }

    private func phase(for p: Double) -> PhaseState {
        var s = PhaseState()
        if p < 0.19 {
            s.arch1End = easeInOut(p / 0.19)
        } else if p < 0.38 {
            s.arch1End = 1
            s.arch2End = easeInOut((p - 0.19) / 0.19)
        } else if p < 0.52 {
            s.arch1End = 1
            s.arch2End = 1
            s.tailEnd = easeInOut((p - 0.38) / 0.14)
        } else if p < 0.60 {
            s.arch1End = 1
            s.arch2End = 1
            s.tailEnd = 1
        } else if p < 0.74 {
            s.arch1Start = easeInOut((p - 0.60) / 0.14)
            s.arch1End = 1
            s.arch2End = 1
            s.tailEnd = 1
        } else if p < 0.88 {
            s.arch1Start = 1
            s.arch1End = 1
            s.arch2Start = easeInOut((p - 0.74) / 0.14)
            s.arch2End = 1
            s.tailEnd = 1
        } else if p < 0.97 {
            s.arch1Start = 1
            s.arch1End = 1
            s.arch2Start = 1
            s.arch2End = 1
            s.tailStart = easeInOut((p - 0.88) / 0.09)
            s.tailEnd = 1
        }
        return s
    }

    private struct Arch1Shape: Shape {
        func path(in rect: CGRect) -> Path {
            let sx = rect.width / 220.0
            let sy = rect.height / 140.0
            var path = Path()
            path.move(to: CGPoint(x: 22 * sx, y: 106 * sy))
            path.addLine(to: CGPoint(x: 22 * sx, y: 62 * sy))
            path.addArc(
                center: CGPoint(x: 52 * sx, y: 62 * sy),
                radius: 30 * min(sx, sy),
                startAngle: .degrees(180),
                endAngle: .degrees(0),
                clockwise: false
            )
            path.addLine(to: CGPoint(x: 82 * sx, y: 106 * sy))
            return path
        }
    }

    private struct Arch2Shape: Shape {
        func path(in rect: CGRect) -> Path {
            let sx = rect.width / 220.0
            let sy = rect.height / 140.0
            var path = Path()
            path.move(to: CGPoint(x: 82 * sx, y: 106 * sy))
            path.addLine(to: CGPoint(x: 82 * sx, y: 62 * sy))
            path.addArc(
                center: CGPoint(x: 112 * sx, y: 62 * sy),
                radius: 30 * min(sx, sy),
                startAngle: .degrees(180),
                endAngle: .degrees(0),
                clockwise: false
            )
            path.addLine(to: CGPoint(x: 142 * sx, y: 106 * sy))
            return path
        }
    }

    private struct TailShape: Shape {
        func path(in rect: CGRect) -> Path {
            let sx = rect.width / 220.0
            let sy = rect.height / 140.0
            var path = Path()
            path.move(to: CGPoint(x: 142 * sx, y: 82 * sy))
            path.addArc(
                center: CGPoint(x: 170 * sx, y: 82 * sy),
                radius: 28 * min(sx, sy),
                startAngle: .degrees(180),
                endAngle: .degrees(0),
                clockwise: false
            )
            path.addLine(to: CGPoint(x: 198 * sx, y: 106 * sy))
            return path
        }
    }
}
