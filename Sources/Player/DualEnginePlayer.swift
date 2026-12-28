import SwiftUI
import UIKit
import AVFoundation
import AVKit
import GLKit
import OpenGLES
import QuartzCore
import EmbyCore

#if canImport(Libmpv)
import Libmpv
#endif

/// Selectable libmpv video rendering backend on iOS / iPadOS:
/// - `.metal`: `vo=gpu-next` + MoltenVK + VideoToolbox (native 4K / 10-bit / HDR / Dolby Vision)
/// - `.openGLES`: `vo=libmpv` + `GLKView` + `EAGLContext` (zero MoltenVK/Vulkan — rock-solid anti-black-screen fallback!)
public enum MPVRenderBackend: String, Codable, CaseIterable, Identifiable, Sendable {
    case metal = "Metal 高清（默认）"
    case openGLES = "OpenGL 兼容（防黑屏）"

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .metal: return "Metal"
        case .openGLES: return "OpenGL"
        }
    }
}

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

/// Official MPVKit iOS CAMetalLayer subclass used as the backing `layerClass` of `MPVMetalBackingView`:
/// 1. Blocks MoltenVK transient <= 1x1 drawableSize glitches (mpv-player/mpv#13651).
/// 2. Updates `wantsExtendedDynamicRangeContent` strictly on the main thread.
/// Note: NEVER manually override `device` or force `drawableSize` externally — MoltenVK owns both!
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

/// Unified dual-engine playback controller:
/// - `MPVKit` (`Metal` or `OpenGL ES` selectable live!) for MKV/HEVC/HDR/DV/EAC3/ASS/4K
/// - `AVPlayer` (native Apple PiP / AirPlay / ultra-low power) for 8-bit SDR H.264 MP4/MOV/HLS
@MainActor
public final class DualEngineController: ObservableObject {
    public static var isMPVAvailable: Bool {
        #if canImport(Libmpv)
        return true
        #else
        return false
        #endif
    }

    /// Starts idle on `.avPlayer` (so offline Demo/Simulator tests never spin up MoltenVK unnecessarily)
    /// and switches cleanly to `.mpvKit` the instant `load(..., engine: .mpvKit)` is invoked.
    @Published public private(set) var activeEngine: ActivePlaybackEngine = .avPlayer
    @Published public private(set) var activeRenderBackend: MPVRenderBackend = .metal
    @Published public private(set) var mpvHostRevision: Int = 0
    @Published public private(set) var isPlaying: Bool = false
    @Published public private(set) var isBuffering: Bool = false
    @Published public private(set) var currentTime: Double = 0
    @Published public private(set) var duration: Double = 1
    @Published public private(set) var bufferedSeconds: Double = 0
    @Published public private(set) var cacheSpeedBytesPerSec: Double = 0
    @Published public private(set) var playbackRate: Float = 1.0
    @Published public private(set) var aspectMode: VideoAspectMode = .fit
    @Published public private(set) var decodedVideoSummary: String?
    @Published public private(set) var isHardwareDecodeEnabled: Bool = true
    @Published public private(set) var recentMPVWarnings: [String] = []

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

    // MPVKit backend controller & last load request (enables instant live Metal <-> OpenGL switching!)
    fileprivate var mpvHost: MPVEngineHost?
    private var lastMPVLoad: (url: URL, headers: [String: String], audioId: Int?, subtitleId: Int?, externalSub: URL?, allowAutoSubtitle: Bool, duration: Double)?
    private var activeLoadToken: UInt64 = 0
    private var mpvPausedForCache: Bool = false
    private var mpvCoreIdle: Bool = false
    private var mpvIsPaused: Bool = false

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

    public func setPreferredRenderBackend(_ backend: MPVRenderBackend) {
        guard activeRenderBackend != backend else { return }
        activeRenderBackend = backend
        guard activeEngine == .mpvKit, let last = lastMPVLoad else { return }
        // Live-rebuild MPV host on the new renderer and resume at exact timestamp!
        let resumeAt = currentTime
        mpvHost?.destroy()
        mpvHost = nil
        mpvHostRevision += 1
        load(
            url: last.url,
            engine: .mpvKit,
            headers: last.headers,
            startSeconds: resumeAt,
            initialAudioMpvId: last.audioId,
            initialSubtitleMpvId: last.subtitleId,
            externalSubtitleURL: last.externalSub,
            allowAutoSubtitle: last.allowAutoSubtitle,
            fallbackDuration: last.duration
        )
    }

    /// Immediately stops the outgoing episode and zeroes scrubber/progress state the instant the user taps "下一集" or picks another episode,
    /// preventing stale 100% EOF/time-pos events from leaking onto the next episode while PlaybackInfo is loading!
    public func prepareForEpisodeSwitch(nextDuration: Double) {
        activeLoadToken &+= 1
        let nextToken = activeLoadToken
        stopInternal(pauseMPV: false)
        mpvHost?.stopForTrackSwitch(newToken: nextToken)
        duration = max(1, nextDuration)
        currentTime = 0
        bufferedSeconds = 0
        cacheSpeedBytesPerSec = 0
        mpvPausedForCache = true
        mpvCoreIdle = true
        mpvIsPaused = false
        isPlaying = false
        isBuffering = true
        decodedVideoSummary = nil
        recentMPVWarnings = []
    }

    public func load(
        url: URL,
        engine: ActivePlaybackEngine,
        headers: [String: String],
        startSeconds: Double,
        initialAudioMpvId: Int?,
        initialSubtitleMpvId: Int?,
        externalSubtitleURL: URL?,
        allowAutoSubtitle: Bool = false,
        fallbackDuration: Double
    ) {
        activeLoadToken &+= 1
        let loadToken = activeLoadToken
        let reuseMPV = (activeEngine == .mpvKit && engine == .mpvKit && mpvHost != nil && mpvHost?.backend == activeRenderBackend)
        stopInternal(pauseMPV: !reuseMPV)
        if !reuseMPV && engine == .mpvKit && mpvHost != nil {
            mpvHost?.destroy()
            mpvHost = nil
            mpvHostRevision += 1
        }

        activeEngine = engine
        duration = max(1, fallbackDuration)
        currentTime = max(0, startSeconds)
        bufferedSeconds = 0
        cacheSpeedBytesPerSec = 0
        mpvPausedForCache = true
        mpvCoreIdle = true
        mpvIsPaused = false
        isBuffering = true
        decodedVideoSummary = nil
        recentMPVWarnings = []

        switch engine {
        case .mpvKit:
            #if canImport(Libmpv)
            lastMPVLoad = (url, headers, initialAudioMpvId, initialSubtitleMpvId, externalSubtitleURL, allowAutoSubtitle, fallbackDuration)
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
                allowAutoSubtitle: allowAutoSubtitle,
                rate: playbackRate,
                hwdecEnabled: isHardwareDecodeEnabled,
                loadToken: loadToken
            )
            #else
            loadAVPlayer(url: url, headers: headers, startSeconds: startSeconds)
            #endif
        case .avPlayer:
            lastMPVLoad = nil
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
            mpvIsPaused = false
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
            mpvIsPaused = true
            isPlaying = false
            isBuffering = false
        case .avPlayer:
            avPlayer.pause()
            isPlaying = false
            isBuffering = false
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
            break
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

    public func toggleHardwareDecoding() {
        isHardwareDecodeEnabled.toggle()
        mpvHost?.setHardwareDecode(enabled: isHardwareDecodeEnabled)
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
        lastMPVLoad = nil
    }

    private func recomputeMPVBuffering() {
        isBuffering = !mpvIsPaused && (mpvPausedForCache || mpvCoreIdle)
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
            mpvIsPaused = true
            isPlaying = false
        }
    }

    fileprivate func ensureMPVHost() -> MPVEngineHost {
        if let existing = mpvHost, existing.backend == activeRenderBackend { return existing }
        let host = MPVEngineHost(backend: activeRenderBackend) { [weak self] token, update in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Drop ANY stale in-flight event emitted by a previous episode (prevents 100% scrubber/EOF leakage!)
                if token != 0 && token != self.activeLoadToken { return }
                switch update {
                case .timePos(let t):
                    self.currentTime = t
                case .duration(let d):
                    if d > 1 { self.duration = d }
                case .paused(let p):
                    self.mpvIsPaused = p
                    self.isPlaying = !p
                    self.recomputeMPVBuffering()
                case .pausedForCache(let b):
                    self.mpvPausedForCache = b
                    self.recomputeMPVBuffering()
                case .coreIdle(let idle):
                    self.mpvCoreIdle = idle
                    self.recomputeMPVBuffering()
                case .cacheDuration(let c):
                    self.bufferedSeconds = max(0, c)
                case .cacheSpeed(let bps):
                    self.cacheSpeedBytesPerSec = max(0, bps)
                case .videoStats(let summary):
                    self.decodedVideoSummary = summary
                case .logWarning(let line):
                    self.recentMPVWarnings.append(line)
                    if self.recentMPVWarnings.count > 6 {
                        self.recentMPVWarnings.removeFirst(self.recentMPVWarnings.count - 6)
                    }
                case .loadFailed(let reason):
                    self.mpvPausedForCache = false
                    self.mpvCoreIdle = false
                    self.isBuffering = false
                    self.isPlaying = false
                    self.onLoadFailed?(reason)
                case .eof:
                    self.isPlaying = false
                    self.isBuffering = false
                    self.onPlaybackEnded?()
                }
            }
        }
        mpvHost = host
        host.setAllowBackgroundAudio(allowBackgroundAudio)
        return host
    }
}

// MARK: - MPVKit 1.1.1 Unified Host (Supports BOTH Metal `gpu-next` AND OpenGL ES `vo=libmpv`)

fileprivate enum MPVEventUpdate: Sendable {
    case timePos(Double)
    case duration(Double)
    case paused(Bool)
    case pausedForCache(Bool)
    case coreIdle(Bool)
    case cacheDuration(Double)
    case cacheSpeed(Double)
    case videoStats(String)
    case logWarning(String)
    case loadFailed(String)
    case eof
}

fileprivate final class MPVEngineHost: NSObject, @unchecked Sendable {
    let backend: MPVRenderBackend
    private let queue = DispatchQueue(label: "com.embyflow.mpv", qos: .userInitiated)
    private let onUpdate: @Sendable (UInt64, MPVEventUpdate) -> Void
    private var allowBackgroundAudio: Bool = false

    #if canImport(Libmpv)
    private var mpv: OpaquePointer?
    fileprivate var mpvGL: OpaquePointer?
    private var pendingLoad: (() -> Void)?
    private var pendingExternalSubtitleURL: URL?
    private var isFileLoaded: Bool = false
    private var isAwaitingNewFile: Bool = false
    private var currentLoadToken: UInt64 = 0
    private var currentAspectMode: VideoAspectMode = .fit
    private var currentSubScale: Double = 1.0
    private var currentSubDelay: Double = 0.0
    private var currentSubPos: Int = 96
    #endif

    init(backend: MPVRenderBackend, onUpdate: @escaping @Sendable (UInt64, MPVEventUpdate) -> Void) {
        self.backend = backend
        self.onUpdate = onUpdate
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(handleBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleForeground), name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleForeground), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func setAllowBackgroundAudio(_ allow: Bool) {
        queue.async { [weak self] in
            self?.allowBackgroundAudio = allow
        }
    }

    /// Initializes libmpv **synchronously on the Main Thread** once the Metal backing view is attached to a live `UIWindow`!
    @MainActor
    func initializeMetalOnMainThread(metalLayer: MPVMetalLayer) {
        #if canImport(Libmpv)
        guard self.mpv == nil else { return }
        guard let handle = mpv_create() else {
            self.onUpdate(0, .loadFailed("无法创建 libmpv 播放实例"))
            return
        }

        mpv_request_log_messages(handle, "warn")

        // Pass exact 64-bit pointer address of the view's root `MPVMetalLayer`
        var layerPtr = Int64(bitPattern: UInt64(UInt(bitPattern: Unmanaged.passUnretained(metalLayer).toOpaque())))
        mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &layerPtr)

        mpv_set_option_string(handle, "subs-match-os-language", "yes")
        mpv_set_option_string(handle, "subs-fallback", "yes")
        mpv_set_option_string(handle, "vo", "gpu-next")
        mpv_set_option_string(handle, "gpu-api", "vulkan")
        mpv_set_option_string(handle, "gpu-context", "moltenvk")
        mpv_set_option_string(handle, "hwdec", "videotoolbox")
        mpv_set_option_string(handle, "video-rotate", "no")
        configureCommonStreamingOptions(handle)

        let initStatus = mpv_initialize(handle)
        guard initStatus >= 0 else {
            mpv_terminate_destroy(handle)
            self.onUpdate(0, .loadFailed("Metal 渲染初始化失败（\(initStatus)），可切 OpenGL 兼容模式"))
            return
        }

        finishMainThreadSetup(handle: handle)
        #endif
    }

    /// Initializes libmpv with `vo=libmpv` + OpenGL ES 2.0 (`GLKView` + `mpv_render_context_create`).
    /// Completely bypasses MoltenVK/Vulkan — rock-solid fallback if Metal ever shows black screen!
    @MainActor
    func initializeOpenGLOnMainThread(glView: GLKView) {
        #if canImport(Libmpv)
        guard self.mpv == nil else { return }
        guard let handle = mpv_create() else {
            self.onUpdate(0, .loadFailed("无法创建 libmpv 播放实例"))
            return
        }

        mpv_request_log_messages(handle, "warn")
        mpv_set_option_string(handle, "subs-match-os-language", "yes")
        mpv_set_option_string(handle, "subs-fallback", "yes")
        mpv_set_option_string(handle, "vo", "libmpv")
        mpv_set_option_string(handle, "hwdec", "videotoolbox")
        mpv_set_option_string(handle, "video-rotate", "no")
        configureCommonStreamingOptions(handle)

        let initStatus = mpv_initialize(handle)
        guard initStatus >= 0 else {
            mpv_terminate_destroy(handle)
            self.onUpdate(0, .loadFailed("OpenGL 渲染初始化失败（\(initStatus)）"))
            return
        }

        let api = UnsafeMutableRawPointer(mutating: (MPV_RENDER_API_TYPE_OPENGL as NSString).utf8String)
        var initParams = mpv_opengl_init_params(
            get_proc_address: { _, name in
                guard let name else { return nil }
                let symbol = CFStringCreateWithCString(kCFAllocatorDefault, name, CFStringBuiltInEncodings.ASCII.rawValue)
                let bundle = CFBundleGetBundleWithIdentifier("com.apple.opengles" as CFString)
                return CFBundleGetFunctionPointerForName(bundle, symbol)
            },
            get_proc_address_ctx: nil
        )
        var glCtx: OpaquePointer?
        let status = withUnsafeMutablePointer(to: &initParams) { initPtr in
            var params = [
                mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: api),
                mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, data: initPtr),
                mpv_render_param()
            ]
            return mpv_render_context_create(&glCtx, handle, &params)
        }
        guard status >= 0, let glCtx else {
            mpv_terminate_destroy(handle)
            self.onUpdate(0, .loadFailed("OpenGL Render Context 创建失败（\(status)）"))
            return
        }
        self.mpvGL = glCtx
        mpv_render_context_set_update_callback(
            glCtx,
            { rawCtx in
                guard let rawCtx else { return }
                let view = Unmanaged<GLKView>.fromOpaque(rawCtx).takeUnretainedValue()
                DispatchQueue.main.async { [weak view] in
                    view?.display()
                }
            },
            UnsafeMutableRawPointer(Unmanaged.passUnretained(glView).toOpaque())
        )

        finishMainThreadSetup(handle: handle)
        #endif
    }

    #if canImport(Libmpv)
    private func configureCommonStreamingOptions(_ handle: OpaquePointer) {
        mpv_set_option_string(handle, "keep-open", "yes")
        mpv_set_option_string(handle, "cache", "yes")
        mpv_set_option_string(handle, "cache-pause", "yes")
        mpv_set_option_string(handle, "cache-pause-initial", "yes")
        mpv_set_option_string(handle, "cache-pause-wait", "3")
        mpv_set_option_string(handle, "demuxer-max-bytes", "160MiB")
        mpv_set_option_string(handle, "demuxer-max-back-bytes", "48MiB")
        mpv_set_option_string(handle, "demuxer-readahead-secs", "120")
        mpv_set_option_string(handle, "network-timeout", "20")
        mpv_set_option_string(handle, "stream-lavf-o", "reconnect=1,reconnect_streamed=1,reconnect_delay_max=5")
        // Chinese subtitle language preference, iOS native PingFang SC font fallback, and GBK/GB18030 codepage support
        mpv_set_option_string(handle, "slang", "zh,chi,zho,zh-Hans,zh-Hant,chs,cht,sc,tc")
        mpv_set_option_string(handle, "sub-font", "PingFang SC")
        mpv_set_option_string(handle, "sub-codepage", "utf8:gb18030")
        mpv_set_option_string(handle, "sub-ass-force-margins", "no")
        mpv_set_option_string(handle, "sub-auto", "no")
    }

    @MainActor
    private func finishMainThreadSetup(handle: OpaquePointer) {
        self.mpv = handle
        self.applyAspectModeLocked(self.currentAspectMode, handle: handle)
        self.applySubtitleAppearanceLocked(handle: handle)

        mpv_observe_property(handle, 1, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 2, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 3, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 4, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 5, "demuxer-cache-duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 6, "eof-reached", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 7, "core-idle", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 8, "cache-speed", MPV_FORMAT_INT64)

        let ctx = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        mpv_set_wakeup_callback(handle, { rawCtx in
            guard let rawCtx else { return }
            let host = Unmanaged<MPVEngineHost>.fromOpaque(rawCtx).takeUnretainedValue()
            host.drainEvents()
        }, ctx)

        queue.async { [weak self] in
            guard let self else { return }
            if let pending = self.pendingLoad {
                self.pendingLoad = nil
                pending()
            }
        }
    }
    #endif

    func stopForTrackSwitch(newToken: UInt64) {
        #if canImport(Libmpv)
        queue.async { [weak self] in
            guard let self else { return }
            self.currentLoadToken = newToken
            self.isAwaitingNewFile = true
            self.isFileLoaded = false
            self.pendingExternalSubtitleURL = nil
            self.pendingLoad = nil
            guard self.mpv != nil else { return }
            self.runCommand(["stop"])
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
        allowAutoSubtitle: Bool,
        rate: Float,
        hwdecEnabled: Bool,
        loadToken: UInt64
    ) {
        #if canImport(Libmpv)
        queue.async { [weak self] in
            guard let self else { return }
            self.currentLoadToken = loadToken
            self.isAwaitingNewFile = true
            self.isFileLoaded = false
            let execute: () -> Void = {
                guard let handle = self.mpv else { return }
                self.currentLoadToken = loadToken
                self.isAwaitingNewFile = true
                self.isFileLoaded = false
                if let ua = headers["User-Agent"] {
                    mpv_set_option_string(handle, "user-agent", ua)
                }
                let customFields = headers
                    .filter { $0.key.lowercased() != "user-agent" }
                    .map { "\($0.key): \($0.value)" }
                    .joined(separator: ",")
                mpv_set_option_string(handle, "http-header-fields", customFields)

                if startSeconds > 5 {
                    mpv_set_option_string(handle, "start", String(format: "%.1f", startSeconds))
                } else {
                    mpv_set_option_string(handle, "start", "0")
                }

                mpv_set_property_string(handle, "hwdec", hwdecEnabled ? "videotoolbox" : "no")
                mpv_set_property_string(handle, "vid", "auto")
                mpv_set_property_string(handle, "aid", audioId.map(String.init) ?? "auto")
                let initialSid: String
                if let subtitleId {
                    initialSid = "\(subtitleId)"
                } else if externalSubtitleURL != nil {
                    initialSid = "no"
                } else if allowAutoSubtitle {
                    initialSid = "auto"
                } else {
                    initialSid = "no"
                }
                mpv_set_property_string(handle, "sid", initialSid)
                self.applyAspectModeLocked(self.currentAspectMode, handle: handle)
                self.applySubtitleAppearanceLocked(handle: handle)

                var speed = Double(rate)
                mpv_set_property(handle, "speed", MPV_FORMAT_DOUBLE, &speed)

                // Issue `loadfile` BEFORE unpausing so we NEVER resume a previous 100%-EOF file held by `keep-open=yes`!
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
            guard let self else { return }
            if self.isFileLoaded {
                let target = url.isFileURL ? url.path : url.absoluteString
                self.runCommand(["sub-add", target, "select"])
            } else {
                self.pendingExternalSubtitleURL = url
            }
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

    func setHardwareDecode(enabled: Bool) {
        #if canImport(Libmpv)
        queue.async { [weak self] in
            guard let self, let handle = self.mpv else { return }
            mpv_set_property_string(handle, "hwdec", enabled ? "videotoolbox" : "no")
            self.emitCurrentVideoStats(handle: handle)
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
        let glToFree = self.mpvGL
        self.mpvGL = nil
        if let glToFree {
            mpv_render_context_set_update_callback(glToFree, nil, nil)
        }
        queue.async { [weak self] in
            guard let self, let handle = self.mpv else { return }
            self.mpv = nil
            self.pendingLoad = nil
            self.pendingExternalSubtitleURL = nil
            mpv_set_wakeup_callback(handle, nil, nil)
            if let glToFree {
                mpv_render_context_free(glToFree)
            }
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
                hwdecText = "VideoToolbox"
            }
        }
        if w > 0 && h > 0 {
            self.onUpdate(self.currentLoadToken, .videoStats("\(w)×\(h) · \(hwdecText) · \(backend.shortLabel)"))
        }
    }

    private func drainEvents() {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv else { return }
            while let eventPtr = mpv_wait_event(handle, 0) {
                let event = eventPtr.pointee
                if event.event_id == MPV_EVENT_NONE { break }
                let token = self.currentLoadToken

                if event.event_id == MPV_EVENT_LOG_MESSAGE, let dataPtr = event.data {
                    let msg = dataPtr.assumingMemoryBound(to: mpv_event_log_message.self).pointee
                    let prefix = msg.prefix.map { String(cString: $0) } ?? "mpv"
                    let text = (msg.text.map { String(cString: $0) } ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        let line = "[\(prefix)] \(text)"
                        self.onUpdate(token, .logWarning(line))
                        Task { await DiagnosticHub.shared.log(.warn, category: "MPV/\(prefix)", text) }
                    }
                } else if event.event_id == MPV_EVENT_FILE_LOADED || event.event_id == MPV_EVENT_PLAYBACK_RESTART || event.event_id == MPV_EVENT_VIDEO_RECONFIG {
                    if event.event_id == MPV_EVENT_FILE_LOADED {
                        self.isAwaitingNewFile = false
                        self.isFileLoaded = true
                        // Unpause cleanly once the NEW file is loaded (keeps keep-open EOF from pausing next episode!)
                        var playFlag: Int32 = 0
                        mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &playFlag)
                        if let extSub = self.pendingExternalSubtitleURL {
                            self.pendingExternalSubtitleURL = nil
                            let target = extSub.isFileURL ? extSub.path : extSub.absoluteString
                            self.runCommand(["sub-add", target, "select"])
                        }
                    }
                    guard !self.isAwaitingNewFile else { continue }
                    var pausedFlag: Int32 = 0
                    if mpv_get_property(handle, "pause", MPV_FORMAT_FLAG, &pausedFlag) >= 0 {
                        self.onUpdate(token, .paused(pausedFlag != 0))
                    }
                    if event.event_id == MPV_EVENT_PLAYBACK_RESTART {
                        self.onUpdate(token, .pausedForCache(false))
                        self.onUpdate(token, .coreIdle(false))
                    }
                    self.emitCurrentVideoStats(handle: handle)
                } else if event.event_id == MPV_EVENT_END_FILE, let dataPtr = event.data {
                    let endInfo = dataPtr.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                    if endInfo.reason == MPV_END_FILE_REASON_ERROR {
                        self.onUpdate(token, .loadFailed("视频流加载失败（错误码 \(endInfo.error)）"))
                    } else if endInfo.reason == MPV_END_FILE_REASON_EOF && !self.isAwaitingNewFile {
                        self.onUpdate(token, .eof)
                    }
                } else if event.event_id == MPV_EVENT_PROPERTY_CHANGE, let dataPtr = event.data {
                    // Completely ignore old-episode property callbacks (especially time-pos=100% and eof-reached=true!)
                    // while awaiting the newly requested episode's `MPV_EVENT_FILE_LOADED`!
                    guard !self.isAwaitingNewFile else { continue }
                    let prop = dataPtr.assumingMemoryBound(to: mpv_event_property.self).pointee
                    let name = String(cString: prop.name)
                    if prop.format == MPV_FORMAT_DOUBLE, let valPtr = prop.data {
                        let val = valPtr.assumingMemoryBound(to: Double.self).pointee
                        switch name {
                        case "time-pos": self.onUpdate(token, .timePos(val))
                        case "duration": self.onUpdate(token, .duration(val))
                        case "demuxer-cache-duration": self.onUpdate(token, .cacheDuration(val))
                        default: break
                        }
                    } else if prop.format == MPV_FORMAT_FLAG, let valPtr = prop.data {
                        let flag = valPtr.assumingMemoryBound(to: Int32.self).pointee != 0
                        switch name {
                        case "pause": self.onUpdate(token, .paused(flag))
                        case "paused-for-cache": self.onUpdate(token, .pausedForCache(flag))
                        case "core-idle": self.onUpdate(token, .coreIdle(flag))
                        case "eof-reached": if flag { self.onUpdate(token, .eof) }
                        default: break
                        }
                    } else if prop.format == MPV_FORMAT_INT64, let valPtr = prop.data {
                        let val = valPtr.assumingMemoryBound(to: Int64.self).pointee
                        if name == "cache-speed" {
                            self.onUpdate(token, .cacheSpeed(Double(val)))
                        }
                    }
                }
            }
        }
    }
    #endif
}

// MARK: - SwiftUI Surface View (Metal Backing Layer + OpenGL ES Fallback)

public struct DualEngineSurfaceView: View {
    @ObservedObject var controller: DualEngineController

    public init(controller: DualEngineController) {
        self.controller = controller
    }

    public var body: some View {
        switch controller.activeEngine {
        case .mpvKit:
            Group {
                if controller.activeRenderBackend == .metal {
                    MPVMetalHostRepresentable(host: controller.ensureMPVHost())
                } else {
                    MPVOpenGLHostRepresentable(host: controller.ensureMPVHost())
                }
            }
            .id("\(controller.activeRenderBackend.rawValue)-\(controller.mpvHostRevision)")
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

/// UIView whose own backing CoreAnimation layer IS `MPVMetalLayer` (zero floating sublayer desync!).
private final class MPVMetalBackingView: UIView {
    override class var layerClass: AnyClass { MPVMetalLayer.self }
    var metalLayer: MPVMetalLayer { layer as! MPVMetalLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        metalLayer.contentsScale = UIScreen.main.nativeScale
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = UIColor.black.cgColor
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }
}

private struct MPVMetalHostRepresentable: UIViewControllerRepresentable {
    let host: MPVEngineHost

    func makeUIViewController(context: Context) -> MPVMetalHostViewController {
        MPVMetalHostViewController(host: host)
    }

    func updateUIViewController(_ uiViewController: MPVMetalHostViewController, context: Context) {}
}

/// Initializes MoltenVK `libmpv` ON THE MAIN THREAD strictly AFTER the `MPVMetalBackingView`
/// has a live `UIWindow` and non-zero `bounds` (fixes `.fullScreenCover` window==nil black screen!).
private final class MPVMetalHostViewController: UIViewController {
    private let host: MPVEngineHost
    private var didInitializeMPV = false

    private var metalBackingView: MPVMetalBackingView { view as! MPVMetalBackingView }

    init(host: MPVEngineHost) {
        self.host = host
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }

    override func loadView() {
        view = MPVMetalBackingView(frame: .zero)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        attachIfReady()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let scale = view.window?.screen.nativeScale ?? UIScreen.main.nativeScale
        if metalBackingView.metalLayer.contentsScale != scale {
            metalBackingView.metalLayer.contentsScale = scale
        }
        attachIfReady()
    }

    private func attachIfReady() {
        guard !didInitializeMPV,
              view.window != nil,
              view.bounds.width > 1,
              view.bounds.height > 1 else { return }
        didInitializeMPV = true
        host.initializeMetalOnMainThread(metalLayer: metalBackingView.metalLayer)
    }
}

/// Official MPVKit OpenGL ES (`GLKView` + `EAGLContext` + `vo=libmpv`) fallback renderer.
/// Completely bypasses MoltenVK & Vulkan so video renders reliably on ANY iOS/iPadOS GPU!
private struct MPVOpenGLHostRepresentable: UIViewControllerRepresentable {
    let host: MPVEngineHost

    func makeUIViewController(context: Context) -> MPVOpenGLHostViewController {
        MPVOpenGLHostViewController(host: host)
    }

    func updateUIViewController(_ uiViewController: MPVOpenGLHostViewController, context: Context) {}
}

private final class MPVOpenGLHostViewController: GLKViewController {
    private let host: MPVEngineHost
    private var didInitializeMPV = false
    private var defaultFBO: GLint = -1

    init(host: MPVEngineHost) {
        self.host = host
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        isPaused = true // Driven purely by `mpv_render_context_set_update_callback`
        guard let context = EAGLContext(api: .openGLES2) else { return }
        EAGLContext.setCurrent(context)
        if let glView = view as? GLKView {
            glView.context = context
            glView.enableSetNeedsDisplay = false
            glView.backgroundColor = .black
            glView.contentScaleFactor = UIScreen.main.nativeScale
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        attachIfReady()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        attachIfReady()
    }

    private func attachIfReady() {
        guard !didInitializeMPV,
              view.window != nil,
              view.bounds.width > 1,
              view.bounds.height > 1,
              let glView = view as? GLKView else { return }
        didInitializeMPV = true
        EAGLContext.setCurrent(glView.context)
        host.initializeOpenGLOnMainThread(glView: glView)
    }

    override func glkView(_ view: GLKView, drawIn rect: CGRect) {
        #if canImport(Libmpv)
        guard let mpvGL = host.mpvGL else { return }
        glClearColor(0, 0, 0, 1)
        glClear(UInt32(GL_COLOR_BUFFER_BIT))
        glGetIntegerv(UInt32(GL_FRAMEBUFFER_BINDING), &defaultFBO)
        var dims: [GLint] = [0, 0, 0, 0]
        glGetIntegerv(GLenum(GL_VIEWPORT), &dims)
        var fbo = mpv_opengl_fbo(
            fbo: Int32(defaultFBO),
            w: Int32(dims[2]),
            h: Int32(dims[3]),
            internal_format: 0
        )
        var flip: CInt = 1
        withUnsafeMutablePointer(to: &flip) { flipPtr in
            withUnsafeMutablePointer(to: &fbo) { fboPtr in
                var params = [
                    mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_FBO, data: fboPtr),
                    mpv_render_param(type: MPV_RENDER_PARAM_FLIP_Y, data: flipPtr),
                    mpv_render_param()
                ]
                mpv_render_context_render(mpvGL, &params)
            }
        }
        #endif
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
            let pip = AVPictureInPictureController(playerLayer: view.playerLayer)
            onPiPReady(pip)
        }
        return view
    }

    func updateUIView(_ uiView: AVPlayerContainerView, context: Context) {
        uiView.playerLayer.player = player
        uiView.playerLayer.videoGravity = gravity
    }
}

private final class AVPlayerContainerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
