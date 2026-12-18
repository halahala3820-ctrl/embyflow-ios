import SwiftUI
import EmbyCore

public enum AppTheme {
    public static let accent = Color(red: 0.04, green: 0.49, blue: 1.0)
    public static let cardRadius: CGFloat = 12
    public static let posterAspect: CGFloat = 2.0 / 3.0
    public static let wideAspect: CGFloat = 16.0 / 9.0
}

public struct MediaBadgePill: View {
    let text: String
    var highlighted: Bool = false

    public init(_ text: String, highlighted: Bool = false) {
        self.text = text
        self.highlighted = highlighted
    }

    public var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                highlighted ? AppTheme.accent.opacity(0.22) : Color.primary.opacity(0.10),
                in: Capsule()
            )
            .foregroundStyle(highlighted ? AppTheme.accent : .primary)
    }
}

public struct PosterCard: View {
    let item: MediaItem
    let baseURL: String
    var width: CGFloat? = 132

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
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
                .clipShape(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))

                if let unplayed = item.userData?.unplayedItemCount, unplayed > 0 {
                    Text("\(unplayed)")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(AppTheme.accent, in: Capsule())
                        .padding(6)
                } else if item.userData?.played == true {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.white, .green)
                        .padding(6)
                }
            }

            Text(item.name)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .foregroundStyle(.primary)

            HStack(spacing: 6) {
                if let year = item.productionYear {
                    Text(String(year))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let rating = item.communityRating, rating > 0 {
                    Label(String(format: "%.1f", rating), systemImage: "star.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
        .frame(width: width)
    }
}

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
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottom) {
                CachedEmbyImage(url: imageURL)
                    .frame(width: width, height: width / AppTheme.wideAspect)
                    .clipped()

                LinearGradient(
                    colors: [.clear, .black.opacity(0.65)],
                    startPoint: .center,
                    endPoint: .bottom
                )

                HStack {
                    Button(action: onPlay) {
                        Image(systemName: "play.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(8)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    if let ticks = item.userData?.playbackPositionTicks, let total = item.runTimeTicks, total > 0 {
                        Text("\(EmbyFormatter.clock(ticks: ticks)) / \(EmbyFormatter.clock(ticks: total))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.9))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)

                if let pct = item.userData?.playedPercentage, pct > 0 {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(.white.opacity(0.25))
                            Rectangle()
                                .fill(AppTheme.accent)
                                .frame(width: geo.size.width * min(1, max(0, pct / 100.0)))
                        }
                    }
                    .frame(height: 3)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))

            Text(item.displayTitle)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)

            if let sub = item.episodeSubtitle {
                Text(sub)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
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
                .font(.system(size: 42))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.title3.bold())
                .multilineTextAlignment(.center)
            if let description, !description.isEmpty {
                Text(description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }
}
