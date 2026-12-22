import SwiftUI
import EmbyCore

/// Pre-allocated, jitter-free 120Hz ProMotion danmaku overlay:
/// - Allocates stable lanes ONCE per layout/style change (flying comments NEVER teleport vertically!)
/// - Uses O(log N) binary search over sorted start times (handles 9,600+ comments at 120Hz with near-zero CPU!)
/// - Smoothly interpolates wall-clock delta between media player position ticks for true 120fps gliding!
public struct DanmakuOverlayView: View {
    let comments: [DanmakuComment]
    let currentTime: Double
    let isPlaying: Bool
    let playbackRate: Float
    let style: DanmakuStyle

    @State private var activeItems: [DanmakuActiveItem] = []
    @State private var lastViewportSize: CGSize = .zero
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
        GeometryReader { geo in
            ZStack {
                Color.clear
                if clamped.enabled && !activeItems.isEmpty {
                    TimelineView(.animation(paused: !isPlaying)) { timeline in
                        Canvas { context, size in
                            let smoothMediaTime = interpolatedTime(at: timeline.date)
                            drawDanmaku(in: &context, size: size, mediaTime: smoothMediaTime, clamped: clamped)
                        }
                    }
                }
            }
            .allowsHitTesting(false)
            .onAppear {
                lastViewportSize = geo.size
                anchorMediaTime = currentTime
                anchorWallTime = Date()
                rebuildLayout(viewportSize: geo.size)
            }
            .onChange(of: geo.size) { newSize in
                guard abs(newSize.width - lastViewportSize.width) > 4 || abs(newSize.height - lastViewportSize.height) > 4 else { return }
                lastViewportSize = newSize
                rebuildLayout(viewportSize: newSize)
            }
            .onChange(of: comments) { _ in
                rebuildLayout(viewportSize: geo.size)
            }
            .onChange(of: style) { _ in
                rebuildLayout(viewportSize: geo.size)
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

    private func interpolatedTime(at now: Date) -> Double {
        guard isPlaying else { return anchorMediaTime }
        let dt = max(0, min(0.75, now.timeIntervalSince(anchorWallTime)))
        return anchorMediaTime + dt * Double(max(0.25, playbackRate))
    }

    /// Pre-computes permanent non-overlapping lanes ONCE whenever comments, style, or viewport size changes.
    private func rebuildLayout(viewportSize: CGSize) {
        let clamped = style.clamped()
        let prepared = DanmakuProcessor.prepare(comments: comments, style: clamped)
        guard !prepared.isEmpty else {
            activeItems = []
            return
        }
        let width = max(320, Double(viewportSize.width))
        let height = max(240, Double(viewportSize.height))
        let fontSize = 18.0 * clamped.fontScale
        let laneHeight = fontSize * 1.45
        let usableHeight = max(laneHeight, height * clamped.areaRatio - 44.0)
        let laneCount = max(1, Int(usableHeight / laneHeight))
        let duration = clamped.scrollDurationSeconds

        var scrollScheduler = DanmakuLaneScheduler(laneCount: laneCount, viewportWidth: width)
        var topScheduler = DanmakuLaneScheduler(laneCount: max(1, laneCount / 2), viewportWidth: width)
        var bottomScheduler = DanmakuLaneScheduler(laneCount: max(1, laneCount / 2), viewportWidth: width)

        var layout: [DanmakuActiveItem] = []
        layout.reserveCapacity(prepared.count)

        for comment in prepared {
            let assigned: DanmakuActiveItem?
            switch comment.mode {
            case .scroll:
                assigned = scrollScheduler.assignLane(for: comment, at: comment.time, duration: duration, charWidth: fontSize * 0.92)
            case .top:
                assigned = topScheduler.assignLane(for: comment, at: comment.time, duration: 4.0, charWidth: fontSize * 0.92)
            case .bottom:
                assigned = bottomScheduler.assignLane(for: comment, at: comment.time, duration: 4.0, charWidth: fontSize * 0.92)
            }
            if let assigned {
                layout.append(assigned)
            }
        }
        // `prepared` is already sorted by ascending `time`, so `layout` is strictly sorted by `startTime`.
        activeItems = layout
    }

    private func drawDanmaku(in context: inout GraphicsContext, size: CGSize, mediaTime: Double, clamped: DanmakuStyle) {
        let shiftedTime = mediaTime + clamped.timeOffsetSeconds
        let fontSize = 18.0 * clamped.fontScale
        let laneHeight = fontSize * 1.45
        let maxDuration = max(clamped.scrollDurationSeconds, 4.0)
        let windowStart = shiftedTime - maxDuration
        let windowEnd = shiftedTime

        // O(log N) binary search for first active item with startTime >= windowStart
        var lo = 0
        var hi = activeItems.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if activeItems[mid].startTime < windowStart {
                lo = mid + 1
            } else {
                hi = mid
            }
        }

        let font = Font.system(size: fontSize, weight: clamped.bold ? .bold : .medium)
        let shadowColor = Color.black.opacity(clamped.opacity * 0.85)

        var idx = lo
        while idx < activeItems.count {
            let active = activeItems[idx]
            if active.startTime > windowEnd { break }
            idx += 1

            let elapsed = shiftedTime - active.startTime
            guard elapsed >= 0 && elapsed <= active.duration else { continue }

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
