import SwiftUI
import UIKit
import AVFoundation
import AVKit
import QuartzCore
import Metal
import EmbyCore

#if canImport(Libmpv)
import Libmpv
#endif

/// Four Chinese-video-app standard aspect/fill modes for iPhone & iPad full-screen viewing.
public enum VideoAspectMode: String, CaseIterable, Identifiable, Sendable {
    case fit = "原始比例"
    case stretch = "铺满屏幕"
    case fill = "等比裁满"
    case ratio16x9 = "16:9"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .fit: return "rectangle.arrowtriangle.2.inward"
        case .stretch: return "arrow.up.left.and.arrow.down.right.rectangle"
        case .fill: return "rectangle.arrowtriangle.2.outward"
        case .ratio16x9: return "aspectratio"
        }
    }

    public var next: VideoAspectMode {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .fit }
        return all[(idx + 1) % all.count]
    }
}

/// Custom CAMetalLayer matching MPVKit's official iOS workarounds:
/// 1. Ignores MoltenVK transient <= 1x1 drawableSize glitches (prevents black frame / flicker).
/// 2. Sets `wantsExtendedDynamicRangeContent` strictly on the main thread for true HDR/EDR brightness.
final class MPVMetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            if Int(newValue.width) > 1 && Int(newValue.height) > 1 {
                super.drawableSize = newValue
            }
        }
    }

    override var wantsExtendedDynamicRangeContent: Bool {
        get { super.wantsExtendedDynamicRangeContent }
        set {
            if Thread.isMainThread {
                super.wantsExtendedDynamicRangeContent = newValue
            } else {
                DispatchQueue.main.sync {
                    super.wantsExtendedDynamicRangeContent = newValue
                }
            }
        }
    }
}

/// Unified dual-engine playback controller seamlessly switching between:
/// - `MPVKit` (`libmpv` + MoltenVK/Metal + VideoToolbox 4K HDR/DV + libass) for 4K MKV / EAC3 / ASS / subrip
/// - `AVPlayer` (native Apple PiP / AirPlay / ultra-low power) for native MP4 / MOV / HLS
@MainActor
public final class DualEngineController: ObservableObject {
    public static var isMPVAvailable: Bool {
        #if canImport(Libmpv)
        return true
        #else
        return false
        #endif
    }

    @Published public private(set) var activeEngine: ActivePlaybackEngine = .avPlayer
    @Published public private(set) var isPlaying: Bool = false
    @Published public private(set) var isBuffering: Bool = false
    @Published public private(set) var currentTime: Double = 0
    @Published public private(set) var duration: Double = 1
    @Published public private(set) var bufferedSeconds: Double = 0
    @Published public private(set) var playbackRate: Float = 1.0
    @Published public private(set) var aspectMode: VideoAspectMode = .fit
    @Published public private(set) var decodedVideoSummary: String?
    @Published public private(set) var mpvHostRevision: Int = 0
    public var allowBackgroundAudio: Bool = false {
        didSet {
            mpvHost?.setAllowBackgroundAudio(allowBackgroundAudio)
        }
    }

    public var isAspectFill: Bool {
        aspectMode == .fill || aspectMode == .stretch
    }

    public var onPlaybackEnded: (() -> Void)?
    public var onLoadFailed: ((String) -> Void)?

    // AVPlayer backend state
    let avPlayer = AVPlayer()
    var pipController: AVPictureInPictureController?
    private var avTimeObserver: Any?
    private var avEndObserver: NSObjectProtocol?
    private var avStatusObservation: NSKeyValueObservation?

    // MPVKit backend controller & last load request (for automatic black-screen `vo=gpu` fallback)
    fileprivate var mpvHost: MPVEngineHost?
    private var lastMPVLoadParams: (url: URL, headers: [String: String], audioId: Int?, subtitleId: Int?, externalSub: URL?, duration: Double)?
    private var usingFallbackGPU: Bool = false
    private var lastObservedTimePos: Double = -1

    public init() {}

    /// Sets deterministic timeline values for offline UI verification mode.
    public func setDemoPreviewState(currentTime: Double, duration: Double) {
        self.duration = max(1, duration)
        self.currentTime = max(0, min(self.duration, currentTime))
        self.bufferedSeconds = min(max(0, self.duration - self.currentTime), 1650)
        self.isPlaying = false
        self.isBuffering = false
        self.decodedVideoSummary = "3840×2160 · 硬解"
    }

    public func load(
        url: URL,
        engine: ActivePlaybackEngine,
        headers: [String: String],
        startSeconds: Double,
        initialAudioMpvId: Int?,
        initialSubtitleMpvId: Int?,
        externalSubtitleURL: URL?,
        fallbackDuration: Double
    ) {
        let reuseMPV = (activeEngine == .mpvKit && engine == .mpvKit && mpvHost != nil)
        stopInternal(pauseMPV: !reuseMPV)
        activeEngine = engine
        duration = max(1, fallbackDuration)
        currentTime = max(0, startSeconds)
        lastObservedTimePos = -1
        isBuffering = true
        decodedVideoSummary = nil

        switch engine {
        case .mpvKit:
            #if canImport(Libmpv)
            lastMPVLoadParams = (url, headers, initialAudioMpvId, initialSubtitleMpvId, externalSubtitleURL, fallbackDuration)
            let host = ensureMPVHost()
            isPlaying = true
            host.setAspectMode(aspectMode)
            host.load(
                url: url,
                headers: headers,
                startSeconds: startSeconds,
                audioId: initialAudioMpvId,
                subtitleId: initialSubtitleMpvId,
                externalSubtitleURL: externalSubtitleURL,
                rate: playbackRate
            )
            #else
            loadAVPlayer(url: url, headers: headers, startSeconds: startSeconds)
            #endif
        case .avPlayer:
            lastMPVLoadParams = nil
            loadAVPlayer(url: url, headers: headers, startSeconds: startSeconds)
        }
    }

    public func togglePlayPause() {
        isPlaying ? pause() : play()
    }

    public func play() {
        switch activeEngine {
        case .mpvKit:
            mpvHost?.setPaused(false)
            mpvHost?.setSpeed(Double(playbackRate))
            isPlaying = true
        case .avPlayer:
            avPlayer.playImmediately(atRate: playbackRate)
            isPlaying = true
        }
    }

    public func pause() {
        switch activeEngine {
        case .mpvKit:
            mpvHost?.setPaused(true)
            isPlaying = false
        case .avPlayer:
            avPlayer.pause()
            isPlaying = false
        }
    }

    public func seek(to seconds: Double) {
        let clamped = max(0, min(duration, seconds))
        currentTime = clamped
        switch activeEngine {
        case .mpvKit:
            mpvHost?.seek(to: clamped)
        case .avPlayer:
            avPlayer.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    public func setRate(_ rate: Float, temporary: Bool = false) {
        if !temporary { playbackRate = rate }
        switch activeEngine {
        case .mpvKit:
            mpvHost?.setSpeed(Double(rate))
        case .avPlayer:
            if isPlaying || temporary {
                avPlayer.rate = rate
            }
        }
    }

    public func setAspectMode(_ mode: VideoAspectMode) {
        aspectMode = mode
        switch activeEngine {
        case .mpvKit:
            mpvHost?.setAspectMode(mode)
        case .avPlayer:
            break // handled by AVPlayerSurfaceRepresentable videoGravity binding
        }
    }

    public func setAspectFill(_ fill: Bool) {
        setAspectMode(fill ? .stretch : .fit)
    }

    public func selectAudioTrack(mpvId: Int?, languageCode: String?) {
        switch activeEngine {
        case .mpvKit:
            if let mpvId { mpvHost?.setAudioTrack(mpvId) }
        case .avPlayer:
            applyAVMediaSelection(.audible, languageCode: languageCode)
        }
    }

    public func selectSubtitleTrack(mpvId: Int?, externalURL: URL?, languageCode: String?) {
        switch activeEngine {
        case .mpvKit:
            if let externalURL {
                mpvHost?.addExternalSubtitle(externalURL)
            } else {
                mpvHost?.setSubtitleTrack(mpvId)
            }
        case .avPlayer:
            applyAVMediaSelection(.legible, languageCode: languageCode)
        }
    }

    public func setSubtitleAppearance(scale: Double, delay: Double, bottomPos: Int) {
        mpvHost?.setSubtitleAppearance(scale: scale, delay: delay, bottomPos: bottomPos)
    }

    public func startPiPIfAvailable() {
        if activeEngine == .avPlayer, pipController?.isPictureInPicturePossible == true {
            pipController?.startPictureInPicture()
        }
    }

    public var isPiPAvailable: Bool {
        activeEngine == .avPlayer && (pipController?.isPictureInPicturePossible == true)
    }

    public func shutdown() {
        stopInternal()
        mpvHost?.destroy()
        mpvHost = nil
        lastMPVLoadParams = nil
        usingFallbackGPU = false
    }

    // MARK: - AVPlayer Backend

    private func loadAVPlayer(url: URL, headers: [String: String], startSeconds: Double) {
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)
        avStatusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if observedItem.status == .failed {
                    self.isBuffering = false
                    self.isPlaying = false
                    let msg = observedItem.error?.localizedDescription ?? "原生播放器加载失败"
                    self.onLoadFailed?(msg)
                } else if observedItem.status == .readyToPlay {
                    if self.avPlayer.timeControlStatus == .playing {
                        self.isBuffering = false
                    }
                }
            }
        }
        avPlayer.replaceCurrentItem(with: item)

        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        avTimeObserver = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if time.seconds.isFinite { self.currentTime = time.seconds }
                if let dur = self.avPlayer.currentItem?.duration.seconds, dur.isFinite, dur > 1 {
                    self.duration = dur
                }
                if let range = self.avPlayer.currentItem?.loadedTimeRanges.first?.timeRangeValue {
                    self.bufferedSeconds = max(0, (range.start.seconds + range.duration.seconds) - self.currentTime)
                }
                let size = self.avPlayer.currentItem?.presentationSize ?? .zero
                if size.width > 0 && size.height > 0 && self.decodedVideoSummary == nil {
                    self.decodedVideoSummary = "\(Int(size.width))×\(Int(size.height)) · 原生硬解"
                }
                self.isPlaying = self.avPlayer.timeControlStatus == .playing
                self.isBuffering = self.avPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate
            }
        }

        avEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isPlaying = false
                self?.onPlaybackEnded?()
            }
        }

        if startSeconds > 5 {
            avPlayer.seek(to: CMTime(seconds: startSeconds, preferredTimescale: 600))
        }
        avPlayer.playImmediately(atRate: playbackRate)
        isPlaying = true
    }

    private func applyAVMediaSelection(_ characteristic: AVMediaCharacteristic, languageCode: String?) {
        guard let item = avPlayer.currentItem,
              let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: characteristic) else { return }
        guard let lang = languageCode?.lowercased() else {
            item.select(nil, in: group)
            return
        }
        if let option = group.options.first(where: {
            ($0.locale?.language.languageCode?.identifier.lowercased() ?? "").contains(lang)
        }) {
            item.select(option, in: group)
        }
    }

    private func stopInternal(pauseMPV: Bool = true) {
        avStatusObservation?.invalidate()
        avStatusObservation = nil
        if let obs = avTimeObserver {
            avPlayer.removeTimeObserver(obs)
            avTimeObserver = nil
        }
        if let endObs = avEndObserver {
            NotificationCenter.default.removeObserver(endObs)
            avEndObserver = nil
        }
        avPlayer.pause()
        avPlayer.replaceCurrentItem(with: nil)
        if pauseMPV {
            mpvHost?.setPaused(true)
            isPlaying = false
        }
    }

    fileprivate func ensureMPVHost() -> MPVEngineHost {
        if let existing = mpvHost { return existing }
        let host = MPVEngineHost(useFallbackGPU: usingFallbackGPU) { [weak self] update in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch update {
                case .timePos(let t):
                    self.currentTime = t
                    if self.lastObservedTimePos >= 0 && t > self.lastObservedTimePos + 0.08 && self.isBuffering {
                        self.isBuffering = false
                    }
                    self.lastObservedTimePos = t
                case .duration(let d): if d > 1 { self.duration = d }
                case .paused(let p): self.isPlaying = !p
                case .buffering(let b): self.isBuffering = b
                case .cacheDuration(let c): self.bufferedSeconds = max(0, c)
                case .videoStats(let summary): self.decodedVideoSummary = summary
                case .loadFailed(let reason):
                    self.isBuffering = false
                    self.isPlaying = false
                    self.onLoadFailed?(reason)
                case .videoOutputFailed:
                    // Stage-2 automatic black-screen recovery: rebuild MPV host with classic `vo=gpu` + `videotoolbox-copy`
                    guard !self.usingFallbackGPU, let params = self.lastMPVLoadParams else { return }
                    self.usingFallbackGPU = true
                    let resumeAt = self.currentTime
                    self.mpvHost?.destroy()
                    self.mpvHost = nil
                    self.mpvHostRevision += 1
                    let rebuilt = self.ensureMPVHost()
                    rebuilt.setAspectMode(self.aspectMode)
                    rebuilt.load(
                        url: params.url,
                        headers: params.headers,
                        startSeconds: resumeAt,
                        audioId: params.audioId,
                        subtitleId: params.subtitleId,
                        externalSubtitleURL: params.externalSub,
                        rate: self.playbackRate
                    )
                case .eof:
                    self.isPlaying = false
                    self.onPlaybackEnded?()
                }
            }
        }
        mpvHost = host
        host.setAllowBackgroundAudio(allowBackgroundAudio)
        return host
    }
}

// MARK: - MPVKit / Libmpv Native Host

fileprivate enum MPVEventUpdate: Sendable {
    case timePos(Double)
    case duration(Double)
    case paused(Bool)
    case buffering(Bool)
    case cacheDuration(Double)
    case videoStats(String)
    case loadFailed(String)
    case videoOutputFailed
    case eof
}

fileprivate final class MPVEngineHost: NSObject, @unchecked Sendable {
    let metalLayer = MPVMetalLayer()
    private let queue = DispatchQueue(label: "com.embyflow.mpv", qos: .userInitiated)
    private let onUpdate: @Sendable (MPVEventUpdate) -> Void
    private let useFallbackGPU: Bool
    private let supportsEDR: Bool
    private var allowBackgroundAudio: Bool = false

    func setAllowBackgroundAudio(_ allow: Bool) {
        queue.async { [weak self] in
            self?.allowBackgroundAudio = allow
        }
    }

    #if canImport(Libmpv)
    private var mpv: OpaquePointer?
    private var pendingLoad: (() -> Void)?
    private var pendingExternalSubtitleURL: URL?
    private var currentAspectMode: VideoAspectMode = .fit
    private var currentSubScale: Double = 1.0
    private var currentSubDelay: Double = 0.0
    private var currentSubPos: Int = 96
    private var voConfigured: Bool = false
    private var videoWidth: Int64 = 0
    private var playbackStartPos: Double?
    private var videoRecoveryStage: Int = 0
    #endif

    init(useFallbackGPU: Bool = false, onUpdate: @escaping @Sendable (MPVEventUpdate) -> Void) {
        self.useFallbackGPU = useFallbackGPU
        self.supportsEDR = UIScreen.main.potentialEDRHeadroom > 1.05
        self.onUpdate = onUpdate
        super.init()
        let scale = UIScreen.main.nativeScale
        metalLayer.device = MTLCreateSystemDefaultDevice()
        metalLayer.contentsScale = scale
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = UIColor.black.cgColor

        NotificationCenter.default.addObserver(self, selector: #selector(handleBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleForeground), name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func attachToLayerIfNeeded() {
        #if canImport(Libmpv)
        queue.async { [weak self] in
            guard let self, self.mpv == nil else { return }
            guard let handle = mpv_create() else { return }
            self.mpv = handle

            var layerRef = self.metalLayer
            mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &layerRef)
            // Primary: modern MoltenVK `gpu-next` without brittle forced FBO/EDR on SDR iPads.
            // Automatic Stage-2 fallback: classic `vo=gpu` + `videotoolbox-copy` if an exotic encode ever fails VO!
            mpv_set_option_string(handle, "vo", self.useFallbackGPU ? "gpu" : "gpu-next")
            mpv_set_option_string(handle, "gpu-api", "vulkan")
            mpv_set_option_string(handle, "gpu-context", "moltenvk")
            mpv_set_option_string(handle, "hwdec", self.useFallbackGPU ? "videotoolbox-copy" : "videotoolbox")
            mpv_set_option_string(handle, "hwdec-codecs", self.useFallbackGPU ? "h264,hevc" : "h264,hevc,vp9,av1")
            if !self.useFallbackGPU {
                mpv_set_option_string(handle, "target-colorspace-hint", self.supportsEDR ? "yes" : "no")
                mpv_set_option_string(handle, "tone-mapping", "spline")
                mpv_set_option_string(handle, "dscale", "mitchell")
            }
            mpv_set_option_string(handle, "scale", "bilinear")
            mpv_set_option_string(handle, "cscale", "bilinear")
            mpv_set_option_string(handle, "video-sync", "audio")
            mpv_set_option_string(handle, "video-rotate", "no")
            mpv_set_option_string(handle, "subs-match-os-language", "yes")
            mpv_set_option_string(handle, "subs-fallback", "yes")
            mpv_set_option_string(handle, "keep-open", "yes")
            mpv_set_option_string(handle, "network-timeout", "15")
            mpv_set_option_string(handle, "demuxer-max-bytes", "96MiB")
            mpv_set_option_string(handle, "demuxer-max-back-bytes", "48MiB")

            guard mpv_initialize(handle) >= 0 else {
                mpv_terminate_destroy(handle)
                self.mpv = nil
                self.onUpdate(.loadFailed("播放器视频渲染引擎初始化失败"))
                return
            }

            self.applyAspectModeLocked(self.currentAspectMode, handle: handle)
            self.applySubtitleAppearanceLocked(handle: handle)

            mpv_observe_property(handle, 1, "time-pos", MPV_FORMAT_DOUBLE)
            mpv_observe_property(handle, 2, "duration", MPV_FORMAT_DOUBLE)
            mpv_observe_property(handle, 3, "pause", MPV_FORMAT_FLAG)
            mpv_observe_property(handle, 4, "paused-for-cache", MPV_FORMAT_FLAG)
            mpv_observe_property(handle, 5, "demuxer-cache-duration", MPV_FORMAT_DOUBLE)
            mpv_observe_property(handle, 6, "eof-reached", MPV_FORMAT_FLAG)
            mpv_observe_property(handle, 7, "vo-configured", MPV_FORMAT_FLAG)
            mpv_observe_property(handle, 8, "video-params/w", MPV_FORMAT_INT64)

            let ctx = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
            mpv_set_wakeup_callback(handle, { rawCtx in
                guard let rawCtx else { return }
                let host = Unmanaged<MPVEngineHost>.fromOpaque(rawCtx).takeUnretainedValue()
                host.drainEvents()
            }, ctx)

            if let pending = self.pendingLoad {
                self.pendingLoad = nil
                pending()
            }
        }
        #endif
    }

    func load(
        url: URL,
        headers: [String: String],
        startSeconds: Double,
        audioId: Int?,
        subtitleId: Int?,
        externalSubtitleURL: URL?,
        rate: Float
    ) {
        #if canImport(Libmpv)
        queue.async { [weak self] in
            guard let self else { return }
            let execute: () -> Void = {
                guard let handle = self.mpv else { return }
                if let ua = headers["User-Agent"] {
                    mpv_set_option_string(handle, "user-agent", ua)
                }
                let customFields = headers
                    .filter { $0.key.lowercased() != "user-agent" }
                    .map { "\($0.key): \($0.value)" }
                    .joined(separator: ",")
                if !customFields.isEmpty {
                    mpv_set_option_string(handle, "http-header-fields", customFields)
                }

                if startSeconds > 5 {
                    mpv_set_option_string(handle, "start", String(format: "%.1f", startSeconds))
                } else {
                    mpv_set_option_string(handle, "start", "0")
                }

                // Reset video health tracking for this load
                self.voConfigured = false
                self.videoWidth = 0
                self.playbackStartPos = nil
                self.videoRecoveryStage = 0

                // Always guarantee video track is enabled (fixes audio-only black screen after background/switch)
                mpv_set_property_string(handle, "hwdec", self.useFallbackGPU ? "videotoolbox-copy" : "videotoolbox")
                mpv_set_property_string(handle, "vid", "auto")
                mpv_set_property_string(handle, "aid", audioId.map(String.init) ?? "auto")
                mpv_set_property_string(handle, "sid", subtitleId.map(String.init) ?? "no")
                self.applyAspectModeLocked(self.currentAspectMode, handle: handle)
            self.applySubtitleAppearanceLocked(handle: handle)

                var speed = Double(rate)
                mpv_set_property(handle, "speed", MPV_FORMAT_DOUBLE, &speed)

                var flag: Int32 = 0
                mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &flag)
                self.onUpdate(.paused(false))

                // Defer external `sub-add` until `MPV_EVENT_FILE_LOADED` so libmpv never discards it!
                self.pendingExternalSubtitleURL = externalSubtitleURL
                self.runCommand(["loadfile", url.absoluteString, "replace"])
            }

            if self.mpv != nil {
                execute()
            } else {
                self.pendingLoad = execute
            }
        }
        #endif
    }

    func setPaused(_ paused: Bool) {
        #if canImport(Libmpv)
        queue.async { [weak self] in
            guard let handle = self?.mpv else { return }
            var flag: Int32 = paused ? 1 : 0
            mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &flag)
        }
        #endif
    }

    func seek(to seconds: Double) {
        #if canImport(Libmpv)
        queue.async { [weak self] in
            self?.runCommand(["seek", String(format: "%.2f", seconds), "absolute"])
        }
        #endif
    }

    func setSpeed(_ speed: Double) {
        #if canImport(Libmpv)
        queue.async { [weak self] in
            guard let handle = self?.mpv else { return }
            var val = speed
            mpv_set_property(handle, "speed", MPV_FORMAT_DOUBLE, &val)
        }
        #endif
    }

    func setAspectMode(_ mode: VideoAspectMode) {
        #if canImport(Libmpv)
        queue.async { [weak self] in
            guard let self else { return }
            self.currentAspectMode = mode
            guard let handle = self.mpv else { return }
            self.applyAspectModeLocked(mode, handle: handle)
        }
        #endif
    }

    #if canImport(Libmpv)
    private func applyAspectModeLocked(_ mode: VideoAspectMode, handle: OpaquePointer) {
        var panscan: Double = 0.0
        switch mode {
        case .fit:
            mpv_set_property_string(handle, "keepaspect", "yes")
            mpv_set_property_string(handle, "video-aspect-override", "-1")
            panscan = 0.0
        case .stretch:
            mpv_set_property_string(handle, "keepaspect", "no")
            mpv_set_property_string(handle, "video-aspect-override", "-1")
            panscan = 0.0
        case .fill:
            mpv_set_property_string(handle, "keepaspect", "yes")
            mpv_set_property_string(handle, "video-aspect-override", "-1")
            panscan = 1.0
        case .ratio16x9:
            mpv_set_property_string(handle, "keepaspect", "yes")
            mpv_set_property_string(handle, "video-aspect-override", "16:9")
            panscan = 0.0
        }
        mpv_set_property(handle, "panscan", MPV_FORMAT_DOUBLE, &panscan)
    }
    #endif

    func setAudioTrack(_ mpvId: Int) {
        #if canImport(Libmpv)
        queue.async { [weak self] in
            guard let handle = self?.mpv else { return }
            mpv_set_property_string(handle, "aid", "\(mpvId)")
        }
        #endif
    }

    func setSubtitleTrack(_ mpvId: Int?) {
        #if canImport(Libmpv)
        queue.async { [weak self] in
            guard let handle = self?.mpv else { return }
            mpv_set_property_string(handle, "sid", mpvId.map(String.init) ?? "no")
        }
        #endif
    }

    func addExternalSubtitle(_ url: URL) {
        #if canImport(Libmpv)
        queue.async { [weak self] in
            self?.runCommand(["sub-add", url.absoluteString, "select"])
        }
        #endif
    }

    func setSubtitleAppearance(scale: Double, delay: Double, bottomPos: Int) {
        #if canImport(Libmpv)
        queue.async { [weak self] in
            guard let self else { return }
            self.currentSubScale = min(2.0, max(0.5, scale))
            self.currentSubDelay = min(10.0, max(-10.0, delay))
            self.currentSubPos = min(100, max(70, bottomPos))
            guard let handle = self.mpv else { return }
            self.applySubtitleAppearanceLocked(handle: handle)
        }
        #endif
    }

    #if canImport(Libmpv)
    private func applySubtitleAppearanceLocked(handle: OpaquePointer) {
        var scale = currentSubScale
        var delay = currentSubDelay
        var pos = Int64(currentSubPos)
        mpv_set_property(handle, "sub-scale", MPV_FORMAT_DOUBLE, &scale)
        mpv_set_property(handle, "sub-delay", MPV_FORMAT_DOUBLE, &delay)
        mpv_set_property(handle, "sub-pos", MPV_FORMAT_INT64, &pos)
    }
    #endif

    func destroy() {
        NotificationCenter.default.removeObserver(self)
        #if canImport(Libmpv)
        queue.async { [weak self] in
            guard let self, let handle = self.mpv else { return }
            self.mpv = nil
            self.pendingExternalSubtitleURL = nil
            mpv_set_wakeup_callback(handle, nil, nil)
            mpv_terminate_destroy(handle)
        }
        #endif
    }

    @objc private func handleBackground() {
        #if canImport(Libmpv)
        queue.async { [weak self] in
            guard let self, let handle = self.mpv else { return }
            if !self.allowBackgroundAudio {
                var flag: Int32 = 1
                mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &flag)
            }
            // Always disable GPU video rendering in background so iOS never terminates Metal
            mpv_set_property_string(handle, "vid", "no")
        }
        #endif
    }

    @objc private func handleForeground() {
        #if canImport(Libmpv)
        queue.async { [weak self] in
            guard let handle = self?.mpv else { return }
            mpv_set_property_string(handle, "vid", "auto")
        }
        #endif
    }

    #if canImport(Libmpv)
    private func runCommand(_ args: [String]) {
        guard let handle = mpv else { return }
        var cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs where ptr != nil { free(ptr) }
        }
        var constArgs = cArgs.map { UnsafePointer($0) }
        mpv_command_async(handle, 0, &constArgs)
    }

    private func emitCurrentVideoStats(handle: OpaquePointer) {
        var w: Int64 = 0
        var h: Int64 = 0
        mpv_get_property(handle, "video-params/w", MPV_FORMAT_INT64, &w)
        mpv_get_property(handle, "video-params/h", MPV_FORMAT_INT64, &h)
        var hwdecText = "硬解"
        if let cStr = mpv_get_property_string(handle, "hwdec-current") {
            let raw = String(cString: cStr)
            mpv_free(cStr)
            if raw == "no" || raw.isEmpty {
                hwdecText = "软解"
            } else {
                hwdecText = "VideoToolbox 硬解"
            }
        }
        if w > 0 && h > 0 {
            self.onUpdate(.videoStats("\(w)×\(h) · \(hwdecText)"))
        }
    }

    private func drainEvents() {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv else { return }
            while let eventPtr = mpv_wait_event(handle, 0) {
                let event = eventPtr.pointee
                if event.event_id == MPV_EVENT_NONE { break }

                if event.event_id == MPV_EVENT_FILE_LOADED || event.event_id == MPV_EVENT_PLAYBACK_RESTART || event.event_id == MPV_EVENT_VIDEO_RECONFIG {
                    if event.event_id == MPV_EVENT_FILE_LOADED, let extSub = self.pendingExternalSubtitleURL {
                        self.pendingExternalSubtitleURL = nil
                        self.runCommand(["sub-add", extSub.absoluteString, "select"])
                    }
                    var pausedFlag: Int32 = 0
                    if mpv_get_property(handle, "pause", MPV_FORMAT_FLAG, &pausedFlag) >= 0 {
                        self.onUpdate(.paused(pausedFlag != 0))
                    }
                    self.onUpdate(.buffering(false))
                    self.emitCurrentVideoStats(handle: handle)
                } else if event.event_id == MPV_EVENT_END_FILE, let dataPtr = event.data {
                    let endInfo = dataPtr.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                    if endInfo.reason == MPV_END_FILE_REASON_ERROR {
                        self.onUpdate(.loadFailed("视频流加载失败（错误码 \(endInfo.error)）"))
                    } else if endInfo.reason == MPV_END_FILE_REASON_EOF {
                        self.onUpdate(.eof)
                    }
                } else if event.event_id == MPV_EVENT_PROPERTY_CHANGE, let dataPtr = event.data {
                    let prop = dataPtr.assumingMemoryBound(to: mpv_event_property.self).pointee
                    let name = String(cString: prop.name)
                    if prop.format == MPV_FORMAT_DOUBLE, let valPtr = prop.data {
                        let val = valPtr.assumingMemoryBound(to: Double.self).pointee
                        switch name {
                        case "time-pos":
                            self.onUpdate(.timePos(val))
                            if self.playbackStartPos == nil {
                                self.playbackStartPos = val
                            }
                            let elapsedSinceStart = val - (self.playbackStartPos ?? val)
                            // Automatic black-screen self-healing: audio advancing, but VO never configured / video width == 0!
                            if (!self.voConfigured || self.videoWidth == 0) {
                                if elapsedSinceStart >= 1.2 && self.videoRecoveryStage == 0 {
                                    self.videoRecoveryStage = 1
                                    mpv_set_property_string(handle, "hwdec", "no")
                                    mpv_set_property_string(handle, "vid", "no")
                                    mpv_set_property_string(handle, "vid", "auto")
                                } else if elapsedSinceStart >= 3.2 && self.videoRecoveryStage == 1 {
                                    self.videoRecoveryStage = 2
                                    self.onUpdate(.videoOutputFailed)
                                }
                            }
                        case "duration": self.onUpdate(.duration(val))
                        case "demuxer-cache-duration": self.onUpdate(.cacheDuration(val))
                        default: break
                        }
                    } else if prop.format == MPV_FORMAT_FLAG, let valPtr = prop.data {
                        let flag = valPtr.assumingMemoryBound(to: Int32.self).pointee != 0
                        switch name {
                        case "pause": self.onUpdate(.paused(flag))
                        case "paused-for-cache": self.onUpdate(.buffering(flag))
                        case "eof-reached": if flag { self.onUpdate(.eof) }
                        case "vo-configured":
                            self.voConfigured = flag
                            if flag { self.emitCurrentVideoStats(handle: handle) }
                        default: break
                        }
                    } else if prop.format == MPV_FORMAT_INT64, let valPtr = prop.data {
                        let val = valPtr.assumingMemoryBound(to: Int64.self).pointee
                        if name == "video-params/w" {
                            self.videoWidth = val
                            if val > 0 { self.emitCurrentVideoStats(handle: handle) }
                        }
                    }
                }
            }
        }
    }
    #endif
}

// MARK: - SwiftUI Surface View

public struct DualEngineSurfaceView: View {
    @ObservedObject var controller: DualEngineController

    public init(controller: DualEngineController) {
        self.controller = controller
    }

    public var body: some View {
        switch controller.activeEngine {
        case .mpvKit:
            MPVHostContainerRepresentable(host: controller.ensureMPVHost())
                .id(controller.mpvHostRevision)
        case .avPlayer:
            AVPlayerSurfaceRepresentable(
                player: controller.avPlayer,
                aspectMode: controller.aspectMode
            ) { pip in
                controller.pipController = pip
            }
        }
    }
}

private struct MPVHostContainerRepresentable: UIViewRepresentable {
    let host: MPVEngineHost

    func makeUIView(context: Context) -> MPVMetalContainerView {
        MPVMetalContainerView(metalLayer: host.metalLayer) {
            host.attachToLayerIfNeeded()
        }
    }

    func updateUIView(_ uiView: MPVMetalContainerView, context: Context) {
        uiView.setNeedsLayout()
    }
}

private final class MPVMetalContainerView: UIView {
    private let metalLayer: MPVMetalLayer
    private let onValidBoundsReady: () -> Void
    private var hasAttached = false

    init(metalLayer: MPVMetalLayer, onValidBoundsReady: @escaping () -> Void) {
        self.metalLayer = metalLayer
        self.onValidBoundsReady = onValidBoundsReady
        super.init(frame: .zero)
        backgroundColor = .black
        layer.addSublayer(metalLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            setNeedsLayout()
            layoutIfNeeded()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // CRITICAL: Never initialize MoltenVK before this view is attached to a live UIWindow with valid bounds!
        // Attaching while `window == nil` (during fullScreenCover pre-layout) causes audio-only black screens on iPad.
        guard let win = window, bounds.width > 1, bounds.height > 1 else { return }
        if metalLayer.superlayer !== self.layer {
            self.layer.addSublayer(metalLayer)
        }
        let scale = win.screen.nativeScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.contentsScale = scale
        metalLayer.frame = bounds
        metalLayer.drawableSize = CGSize(
            width: max(2, (bounds.width * scale).rounded()),
            height: max(2, (bounds.height * scale).rounded())
        )
        CATransaction.commit()

        if !hasAttached {
            hasAttached = true
            // Dispatch onto next main runloop tick so CoreAnimation commits the layer into the window render tree first
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else {
                    self?.hasAttached = false
                    return
                }
                self.onValidBoundsReady()
            }
        }
    }
}

private struct AVPlayerSurfaceRepresentable: UIViewRepresentable {
    let player: AVPlayer
    let aspectMode: VideoAspectMode
    let onPiPReady: (AVPictureInPictureController?) -> Void

    private var gravity: AVLayerVideoGravity {
        switch aspectMode {
        case .fit, .ratio16x9: return .resizeAspect
        case .stretch: return .resize
        case .fill: return .resizeAspectFill
        }
    }

    func makeUIView(context: Context) -> AVPlayerContainerView {
        let view = AVPlayerContainerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = gravity
        if AVPictureInPictureController.isPictureInPictureSupported() {
            let controller = AVPictureInPictureController(playerLayer: view.playerLayer)
            DispatchQueue.main.async { onPiPReady(controller) }
        }
        return view
    }

    func updateUIView(_ uiView: AVPlayerContainerView, context: Context) {
        uiView.playerLayer.videoGravity = gravity
    }
}

private final class AVPlayerContainerView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
