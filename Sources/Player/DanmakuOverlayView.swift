import SwiftUI
import EmbyCore

/// Pre-allocated, jitter-free 120Hz ProMotion danmaku overlay backed by `EmbyCore.DanmakuTimelineLayout`:
/// - Stable pre-allocated lanes (flying comments never teleport vertically)
/// - O(log N) binary search window lookup (10,000+ comments at 120Hz with minimal CPU)
/// - Smooth wall-clock interpolation while playing, AND direct `currentTime` binding when paused/seeking
public struct DanmakuOverlayView: View {
    let comments: [DanmakuComment]
    let currentTime: Double
    let isPlaying: Bool
    let playbackRate: Float
    let style: DanmakuStyle

    @State private var layout = DanmakuTimelineLayout(comments: [], style: DanmakuStyle(), viewportWidth: 1024, viewportHeight: 768)
    @State private var lastViewportSize: CGSize = CGSize(width: 1024, height: 768)
    @State private var anchorMediaTime: Double = 0
    @State private var anchorWallTime: Date = Date()

    public init(
        comments: [DanmakuComment],
        currentTime: Double,
        isPlaying: Bool,
        playbackRate: Float = 1.0,
        style: DanmakuStyle
    ) {
        self.comments = comments
        self.currentTime = currentTime
        self.isPlaying = isPlaying
        self.playbackRate = playbackRate
        self.style = style
    }

    public var body: some View {
        let clamped = style.clamped()
        let baseTime = currentTime
        let playing = isPlaying
        let rate = Double(max(0.25, playbackRate))

        GeometryReader { geo in
            let viewportSize = (geo.size.width > 10 && geo.size.height > 10) ? geo.size : lastViewportSize
            let activeLayout: DanmakuTimelineLayout = {
                if !layout.items.isEmpty || comments.isEmpty || !clamped.enabled {
                    return layout
                }
                return DanmakuTimelineLayout(
                    comments: comments,
                    style: clamped,
                    viewportWidth: Double(viewportSize.width),
                    viewportHeight: Double(viewportSize.height)
                )
            }()

            ZStack {
                Color.clear
                if clamped.enabled && !activeLayout.items.isEmpty {
                    if playing {
                        TimelineView(.animation) { timeline in
                            Canvas { context, size in
                                let smoothMediaTime: Double
                                if abs(anchorMediaTime - baseTime) < 0.001 {
                                    let dt = max(0, min(0.75, timeline.date.timeIntervalSince(anchorWallTime)))
                                    smoothMediaTime = anchorMediaTime + dt * rate
                                } else {
                                    smoothMediaTime = baseTime
                                }
                                drawDanmaku(
                                    in: &context,
                                    size: size,
                                    layout: activeLayout,
                                    mediaTime: smoothMediaTime,
                                    clamped: clamped
                                )
                            }
                            .frame(width: geo.size.width, height: geo.size.height)
                        }
                    } else {
                        Canvas { context, size in
                            drawDanmaku(
                                in: &context,
                                size: size,
                                layout: activeLayout,
                                mediaTime: baseTime,
                                clamped: clamped
                            )
                        }
                        .frame(width: geo.size.width, height: geo.size.height)
                    }
                }
            }
            .allowsHitTesting(false)
            .onAppear {
                let sz = (geo.size.width > 10 && geo.size.height > 10) ? geo.size : lastViewportSize
                lastViewportSize = sz
                anchorMediaTime = currentTime
                anchorWallTime = Date()
                rebuildLayout(comments: comments, style: style, viewportSize: sz)
            }
            .onChange(of: geo.size) { newSize in
                guard newSize.width > 10, newSize.height > 10 else { return }
                guard abs(newSize.width - lastViewportSize.width) > 8 || abs(newSize.height - lastViewportSize.height) > 8 else { return }
                lastViewportSize = newSize
                rebuildLayout(comments: comments, style: style, viewportSize: newSize)
            }
            .onChange(of: comments) { newComments in
                rebuildLayout(comments: newComments, style: style, viewportSize: viewportSize)
            }
            .onChange(of: style) { newStyle in
                rebuildLayout(comments: comments, style: newStyle, viewportSize: viewportSize)
            }
            .onChange(of: currentTime) { newTime in
                anchorMediaTime = newTime
                anchorWallTime = Date()
            }
            .onChange(of: isPlaying) { _ in
                anchorMediaTime = currentTime
                anchorWallTime = Date()
            }
            .onChange(of: playbackRate) { _ in
                anchorMediaTime = currentTime
                anchorWallTime = Date()
            }
        }
    }

    private func rebuildLayout(comments sourceComments: [DanmakuComment], style sourceStyle: DanmakuStyle, viewportSize: CGSize) {
        layout = DanmakuTimelineLayout(
            comments: sourceComments,
            style: sourceStyle,
            viewportWidth: Double(viewportSize.width),
            viewportHeight: Double(viewportSize.height)
        )
    }

    private func drawDanmaku(
        in context: inout GraphicsContext,
        size: CGSize,
        layout: DanmakuTimelineLayout,
        mediaTime: Double,
        clamped: DanmakuStyle
    ) {
        let shiftedTime = mediaTime + clamped.timeOffsetSeconds
        let fontSize = 18.0 * clamped.fontScale
        let laneHeight = fontSize * 1.45
        let visible = layout.visibleItems(at: shiftedTime)
        guard !visible.isEmpty else { return }

        let font = Font.system(size: fontSize, weight: clamped.bold ? .bold : .medium)
        let shadowColor = Color.black.opacity(clamped.opacity * 0.85)

        for active in visible {
            let elapsed = shiftedTime - active.startTime
            let progress = elapsed / active.duration
            let comment = active.comment
            let x: CGFloat
            let y: CGFloat
            switch comment.mode {
            case .scroll:
                x = size.width - CGFloat(progress) * (size.width + CGFloat(active.estimatedWidth))
                y = CGFloat(active.lane) * laneHeight + 44
            case .top:
                x = size.width / 2
                y = CGFloat(active.lane) * laneHeight + 44
            case .bottom:
                x = size.width / 2
                y = size.height - CGFloat(active.lane + 1) * laneHeight - 48
            }

            let rgb = comment.colorRGB
            let color = Color(
                red: Double((rgb >> 16) & 0xFF) / 255.0,
                green: Double((rgb >> 8) & 0xFF) / 255.0,
                blue: Double(rgb & 0xFF) / 255.0
            ).opacity(clamped.opacity)

            let text = active.displayText
            let shadowText = Text(text).font(font).foregroundColor(shadowColor)
            let mainText = Text(text).font(font).foregroundColor(color)

            let anchor: UnitPoint = comment.mode == .scroll ? .topLeading : .top
            context.draw(shadowText, at: CGPoint(x: x + 1.2, y: y + 1.2), anchor: anchor)
            context.draw(mainText, at: CGPoint(x: x, y: y), anchor: anchor)
        }
    }
}
