import SwiftUI
import EmbyCore

/// 120Hz ProMotion smooth danmaku overlay powered by SwiftUI Canvas + TimelineView
/// and the deterministic lane scheduler from EmbyCore.
public struct DanmakuOverlayView: View {
    let comments: [DanmakuComment]
    let currentTime: Double
    let isPlaying: Bool
    let style: DanmakuStyle

    @State private var prepared: [DanmakuComment] = []

    public init(comments: [DanmakuComment], currentTime: Double, isPlaying: Bool, style: DanmakuStyle) {
        self.comments = comments
        self.currentTime = currentTime
        self.isPlaying = isPlaying
        self.style = style
    }

    public var body: some View {
        let clamped = style.clamped()
        if clamped.enabled && !prepared.isEmpty {
            TimelineView(.animation(paused: !isPlaying)) { _ in
                Canvas { context, size in
                    let shiftedTime = currentTime + clamped.timeOffsetSeconds
                    let fontSize = 18.0 * clamped.fontScale
                    let laneHeight = fontSize * 1.45
                    let maxY = size.height * clamped.areaRatio
                    let laneCount = max(1, Int(maxY / laneHeight))
                    let duration = clamped.scrollDurationSeconds

                    let windowStart = shiftedTime - duration
                    let windowEnd = shiftedTime + 0.1

                    var scheduler = DanmakuLaneScheduler(laneCount: laneCount, viewportWidth: size.width)
                    let candidates = prepared.filter { $0.time >= windowStart && $0.time <= windowEnd }

                    for comment in candidates {
                        guard let active = scheduler.assignLane(for: comment, at: comment.time, duration: duration, charWidth: fontSize * 0.9) else {
                            continue
                        }
                        let elapsed = shiftedTime - active.startTime
                        guard elapsed >= 0 && elapsed <= active.duration else { continue }

                        let progress = elapsed / active.duration
                        let x: CGFloat
                        let y: CGFloat
                        switch comment.mode {
                        case .scroll:
                            x = size.width - CGFloat(progress) * (size.width + CGFloat(active.estimatedWidth))
                            y = CGFloat(active.lane) * laneHeight + 14
                        case .top:
                            x = size.width / 2
                            y = CGFloat(active.lane) * laneHeight + 14
                        case .bottom:
                            x = size.width / 2
                            y = size.height - CGFloat(active.lane + 1) * laneHeight - 24
                        }

                        let rgb = comment.colorRGB
                        let color = Color(
                            red: Double((rgb >> 16) & 0xFF) / 255.0,
                            green: Double((rgb >> 8) & 0xFF) / 255.0,
                            blue: Double(rgb & 0xFF) / 255.0
                        ).opacity(clamped.opacity)

                        let font = Font.system(size: fontSize, weight: clamped.bold ? .bold : .medium)
                        let shadowText = Text(active.displayText).font(font).foregroundStyle(.black.opacity(clamped.opacity * 0.85))
                        let mainText = Text(active.displayText).font(font).foregroundStyle(color)

                        let anchor: UnitPoint = comment.mode == .scroll ? .topLeading : .top
                        context.draw(shadowText, at: CGPoint(x: x + 1.2, y: y + 1.2), anchor: anchor)
                        context.draw(mainText, at: CGPoint(x: x, y: y), anchor: anchor)
                    }
                }
            }
            .allowsHitTesting(false)
            .onAppear { prepared = DanmakuProcessor.prepare(comments: comments, style: style) }
            .onChange(of: comments) { _, newValue in
                prepared = DanmakuProcessor.prepare(comments: newValue, style: style)
            }
            .onChange(of: style) { _, newStyle in
                prepared = DanmakuProcessor.prepare(comments: comments, style: newStyle)
            }
        }
    }
}
