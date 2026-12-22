import SwiftUI
import EmbyCore

/// Apple TV+ Minimal Cinema design tokens for 极影 (iOS 16.0+ & iPadOS 16.0+).
public enum AppTheme {
    public static let brandName = "极影"
    public static let accent = Color(red: 0.05, green: 0.52, blue: 1.0)
    public static let ratingGold = Color(red: 1.0, green: 0.72, blue: 0.16)
    public static let cardRadius: CGFloat = 14
    public static let heroRadius: CGFloat = 18
    public static let posterAspect: CGFloat = 2.0 / 3.0
    public static let wideAspect: CGFloat = 16.0 / 9.0
}

public enum MediaBadgeStyle {
    case neutral
    case highlighted
    case glassOnMedia
}

public struct MediaBadgePill: View {
    let text: String
    var style: MediaBadgeStyle

    public init(_ text: String, highlighted: Bool = false) {
        self.text = text
        self.style = highlighted ? .highlighted : .neutral
    }

    public init(_ text: String, style: MediaBadgeStyle) {
        self.text = text
        self.style = style
    }

    public var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(backgroundShape)
            .foregroundStyle(foregroundColor)
    }

    @ViewBuilder
    private var backgroundShape: some View {
        switch style {
        case .highlighted:
            Capsule().fill(AppTheme.accent.opacity(0.18))
        case .neutral:
            Capsule().fill(Color.primary.opacity(0.08))
        case .glassOnMedia:
            Capsule()
                .fill(.ultraThinMaterial)
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.6))
        }
    }

    private var foregroundColor: Color {
        switch style {
        case .highlighted: return AppTheme.accent
        case .neutral: return .primary
        case .glassOnMedia: return .white
        }
    }
}

/// Apple TV+ style borderless cinema poster card with floating rating pill and subtle elevation.
public struct PosterCard: View {
    let item: MediaItem
    let baseURL: String
    var width: CGFloat? = 132

    public var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack {
                CachedEmbyImage(
                    url: EmbyClient.imageURL(
                        baseURL: baseURL,
                        itemId: item.id,
                        type: "Primary",
                        tag: item.imageTags?["Primary"],
                        maxWidth: 420
                    )
                )
                .aspectRatio(AppTheme.posterAspect, contentMode: .fit)

                // Subtle bottom scrim for floating rating legibility
                LinearGradient(
                    colors: [.clear, .clear, .black.opacity(0.55)],
                    startPoint: .top,
                    endPoint: .bottom
                )

                // Top-left 4K/DV quality badge + top-right watched/unplayed indicator
                VStack {
                    HStack {
                        if let quality = item.posterQualityBadge {
                            Text(quality)
                                .font(.system(size: 9.5, weight: .heavy))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2.5)
                                .background(
                                    quality == "杜比"
                                        ? LinearGradient(colors: [Color(red: 0.92, green: 0.62, blue: 0.12), Color(red: 0.80, green: 0.44, blue: 0.08)], startPoint: .leading, endPoint: .trailing)
                                        : LinearGradient(colors: [AppTheme.accent, AppTheme.accent.opacity(0.8)], startPoint: .leading, endPoint: .trailing),
                                    in: Capsule()
                                )
                                .padding(7)
                        }
                        Spacer()
                        if let unplayed = item.userData?.unplayedItemCount, unplayed > 0 {
                            Text("余\(unplayed)集")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2.5)
                                .background(AppTheme.accent.opacity(0.92), in: Capsule())
                                .padding(7)
                        } else if item.userData?.played == true {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(.white, .green)
                                .shadow(color: .black.opacity(0.3), radius: 2)
                                .padding(7)
                        }
                    }
                    Spacer()
                    // Bottom-left floating cinema rating pill
                    if let rating = item.communityRating, rating > 0 {
                        HStack {
                            HStack(spacing: 3) {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(AppTheme.ratingGold)
                                Text(String(format: "%.1f", rating))
                                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                            }
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2.5)
                            .background(.black.opacity(0.58), in: Capsule())
                            .padding(7)
                            Spacer()
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.16), radius: 7, x: 0, y: 4)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .foregroundStyle(.primary)

                if let year = item.productionYear {
                    Text(String(year))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: width)
    }
}

/// Apple TV+ style wide 16:9 "Continue Watching" card with frosted play emblem & crisp progress bar.
public struct WideContinueCard: View {
    let item: MediaItem
    let baseURL: String
    var width: CGFloat = 260
    let onPlay: () -> Void

    private var imageURL: URL? {
        if let thumbTag = item.imageTags?["Thumb"] {
            return EmbyClient.imageURL(baseURL: baseURL, itemId: item.id, type: "Thumb", tag: thumbTag, maxWidth: 640)
        }
        if let backdropTag = item.backdropImageTags?.first {
            return EmbyClient.imageURL(baseURL: baseURL, itemId: item.id, type: "Backdrop", tag: backdropTag, maxWidth: 640)
        }
        if let parentId = item.parentBackdropItemId, let tag = item.parentBackdropImageTags?.first {
            return EmbyClient.imageURL(baseURL: baseURL, itemId: parentId, type: "Backdrop", tag: tag, maxWidth: 640)
        }
        return EmbyClient.imageURL(baseURL: baseURL, itemId: item.id, type: "Primary", tag: item.imageTags?["Primary"], maxWidth: 640)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .bottom) {
                CachedEmbyImage(url: imageURL)
                    .frame(width: width, height: width / AppTheme.wideAspect)
                    .clipped()

                LinearGradient(
                    colors: [.clear, .black.opacity(0.18), .black.opacity(0.75)],
                    startPoint: .top,
                    endPoint: .bottom
                )

                VStack(spacing: 8) {
                    HStack(alignment: .bottom) {
                        Button(action: onPlay) {
                            Image(systemName: "play.fill")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().strokeBorder(.white.opacity(0.28), lineWidth: 0.6))
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        if let ticks = item.userData?.playbackPositionTicks, let total = item.runTimeTicks, total > 0 {
                            Text("\(EmbyFormatter.clock(ticks: ticks)) / \(EmbyFormatter.clock(ticks: total))")
                                .font(.caption2.weight(.medium).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.92))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.45), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 10)

                    if let pct = item.userData?.playedPercentage, pct > 0 {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(.white.opacity(0.28))
                                Capsule()
                                    .fill(Color.white)
                                    .frame(width: geo.size.width * min(1, max(0, pct / 100.0)))
                            }
                        }
                        .frame(height: 3.5)
                        .padding(.horizontal, 10)
                    }
                }
                .padding(.bottom, 9)
            }
            .clipShape(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.18), radius: 8, x: 0, y: 4)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayTitle)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .foregroundStyle(.primary)

                if let sub = item.episodeSubtitle {
                    Text(sub)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .frame(width: width)
    }
}

/// Cross-version empty / error state view compatible with iOS 16.0+ and iPadOS 16.0+.
public struct EmbyEmptyStateView: View {
    let title: String
    let systemImage: String
    let description: String?
    let actionTitle: String?
    let action: (() -> Void)?

    public init(
        _ title: String,
        systemImage: String,
        description: String? = nil,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.title = title
        self.systemImage = systemImage
        self.description = description
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.title3.bold())
                .multilineTextAlignment(.center)
            if let description, !description.isEmpty {
                Text(description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
    }
}

/// Smooth animated shimmer skeleton placeholder matching modern Chinese cinema apps.
public struct ShimmerPlaceholder: View {
    var cornerRadius: CGFloat = AppTheme.cardRadius
    @State private var phase: CGFloat = -1.0

    public init(cornerRadius: CGFloat = AppTheme.cardRadius) {
        self.cornerRadius = cornerRadius
    }

    public var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.secondary.opacity(0.14)
                LinearGradient(
                    colors: [.clear, Color.white.opacity(0.14), .clear],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: max(60, geo.size.width * 0.55))
                .offset(x: phase * max(120, geo.size.width))
            }
            .onAppear {
                withAnimation(.linear(duration: 1.35).repeatForever(autoreverses: false)) {
                    phase = 1.2
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}
