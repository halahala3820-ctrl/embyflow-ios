import SwiftUI
import UIKit
import AVFoundation
import AVKit
import QuartzCore
import EmbyCore

#if canImport(Libmpv)
import Libmpv
#endif

/// Custom CAMetalLayer matching MPVKit's official iOS workarounds:
/// 1. Ignores MoltenVK transient 1x1 drawableSize glitches (prevents flicker / black frame).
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
/// - `MPVKit` (`libmpv` + MoltenVK/Metal + VideoToolbox HDR/DV + libass) for 4K MKV / EAC3 / ASS / subrip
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
    @Published public private(set) var isAspectFill: Bool = false

    public var onPlaybackEnded: (() -> Void)?

    // AVPlayer backend state
    let avPlayer = AVPlayer()
    var pipController: AVPictureInPictureController?
    private var avTimeObserver: Any?
    private var avEndObserver: NSObjectProtocol?

    // MPVKit backend controller (created lazily when MPVKit engine is chosen)
    fileprivate var mpvHost: MPVEngineHost?

    public init() {}

    /// Sets deterministic timeline values for offline UI verification mode.
    public func setDemoPreviewState(currentTime: Double, duration: Double) {
        self.duration = max(1, duration)
        self.currentTime = max(0, min(self.duration, currentTime))
        self.isPlaying = false
        self.isBuffering = false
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
        stopInternal()
        activeEngine = engine
        duration = max(1, fallbackDuration)
        currentTime = max(0, startSeconds)
        isBuffering = true

        switch engine {
        case .mpvKit:
            #if canImport(Libmpv)
            let host = ensureMPVHost()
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

    public func setAspectFill(_ fill: Bool) {
        isAspectFill = fill
        switch activeEngine {
        case .mpvKit:
            mpvHost?.setAspectFill(fill)
        case .avPlayer:
            break // handled by AVPlayerSurfaceView videoGravity binding
        }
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
    }

    // MARK: - AVPlayer Backend

    private func loadAVPlayer(url: URL, headers: [String: String], startSeconds: Double) {
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)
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

    private func stopInternal() {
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
        mpvHost?.setPaused(true)
        isPlaying = false
    }

    fileprivate func ensureMPVHost() -> MPVEngineHost {
        if let existing = mpvHost { return existing }
        let host = MPVEngineHost { [weak self] update in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch update {
                case .timePos(let t): self.currentTime = t
                case .duration(let d): if d > 1 { self.duration = d }
                case .paused(let p): self.isPlaying = !p
                case .buffering(let b): self.isBuffering = b
                case .cacheDuration(let c): self.bufferedSeconds = max(0, c)
                case .eof:
                    self.isPlaying = false
                    self.onPlaybackEnded?()
                }
            }
        }
        mpvHost = host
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
    case eof
}

fileprivate final class MPVEngineHost: NSObject, @unchecked Sendable {
    let metalLayer = MPVMetalLayer()
    private let queue = DispatchQueue(label: "com.embyflow.mpv", qos: .userInitiated)
    private let onUpdate: @Sendable (MPVEventUpdate) -> Void

    #if canImport(Libmpv)
    private var mpv: OpaquePointer?
    private var pendingLoad: (() -> Void)?
    #endif

    init(onUpdate: @escaping @Sendable (MPVEventUpdate) -> Void) {
        self.onUpdate = onUpdate
        super.init()
        metalLayer.contentsScale = UIScreen.main.nativeScale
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
            mpv_set_option_string(handle, "vo", "gpu-next")
            mpv_set_option_string(handle, "gpu-api", "vulkan")
            mpv_set_option_string(handle, "gpu-context", "moltenvk")
            mpv_set_option_string(handle, "hwdec", "videotoolbox")
            mpv_set_option_string(handle, "target-colorspace-hint", "yes")
            mpv_set_option_string(handle, "video-rotate", "no")
            mpv_set_option_string(handle, "subs-match-os-language", "yes")
            mpv_set_option_string(handle, "subs-fallback", "yes")
            mpv_set_option_string(handle, "keep-open", "yes")
            mpv_set_option_string(handle, "demuxer-max-bytes", "64MiB")
            mpv_set_option_string(handle, "demuxer-max-back-bytes", "32MiB")

            guard mpv_initialize(handle) >= 0 else {
                mpv_terminate_destroy(handle)
                self.mpv = nil
                return
            }

            mpv_observe_property(handle, 1, "time-pos", MPV_FORMAT_DOUBLE)
            mpv_observe_property(handle, 2, "duration", MPV_FORMAT_DOUBLE)
            mpv_observe_property(handle, 3, "pause", MPV_FORMAT_FLAG)
            mpv_observe_property(handle, 4, "paused-for-cache", MPV_FORMAT_FLAG)
            mpv_observe_property(handle, 5, "demuxer-cache-duration", MPV_FORMAT_DOUBLE)
            mpv_observe_property(handle, 6, "eof-reached", MPV_FORMAT_FLAG)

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

                mpv_set_property_string(handle, "aid", audioId.map(String.init) ?? "auto")
                mpv_set_property_string(handle, "sid", subtitleId.map(String.init) ?? "no")
                var speed = Double(rate)
                mpv_set_property(handle, "speed", MPV_FORMAT_DOUBLE, &speed)

                var flag: Int32 = 0
                mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &flag)

                self.runCommand(["loadfile", url.absoluteString, "replace"])
                if let extSub = externalSubtitleURL {
                    self.runCommand(["sub-add", extSub.absoluteString, "select"])
                }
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

    func setAspectFill(_ fill: Bool) {
        #if canImport(Libmpv)
        queue.async { [weak self] in
            guard let handle = self?.mpv else { return }
            var val: Double = fill ? 1.0 : 0.0
            mpv_set_property(handle, "panscan", MPV_FORMAT_DOUBLE, &val)
        }
        #endif
    }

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

    func destroy() {
        NotificationCenter.default.removeObserver(self)
        #if canImport(Libmpv)
        queue.async { [weak self] in
            guard let self, let handle = self.mpv else { return }
            self.mpv = nil
            mpv_set_wakeup_callback(handle, nil, nil)
            mpv_terminate_destroy(handle)
        }
        #endif
    }

    @objc private func handleBackground() {
        #if canImport(Libmpv)
        queue.async { [weak self] in
            guard let handle = self?.mpv else { return }
            var flag: Int32 = 1
            mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &flag)
            mpv_set_option_string(handle, "vid", "no")
        }
        #endif
    }

    @objc private func handleForeground() {
        #if canImport(Libmpv)
        queue.async { [weak self] in
            guard let handle = self?.mpv else { return }
            mpv_set_option_string(handle, "vid", "auto")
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

    private func drainEvents() {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv else { return }
            while let eventPtr = mpv_wait_event(handle, 0) {
                let event = eventPtr.pointee
                if event.event_id == MPV_EVENT_NONE { break }
                if event.event_id == MPV_EVENT_PROPERTY_CHANGE, let dataPtr = event.data {
                    let prop = dataPtr.assumingMemoryBound(to: mpv_event_property.self).pointee
                    let name = String(cString: prop.name)
                    if prop.format == MPV_FORMAT_DOUBLE, let valPtr = prop.data {
                        let val = valPtr.assumingMemoryBound(to: Double.self).pointee
                        switch name {
                        case "time-pos": self.onUpdate(.timePos(val))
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
                        default: break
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
        case .avPlayer:
            AVPlayerSurfaceRepresentable(
                player: controller.avPlayer,
                isAspectFill: controller.isAspectFill
            ) { pip in
                controller.pipController = pip
            }
        }
    }
}

private struct MPVHostContainerRepresentable: UIViewRepresentable {
    let host: MPVEngineHost

    func makeUIView(context: Context) -> MPVMetalContainerView {
        let view = MPVMetalContainerView(metalLayer: host.metalLayer)
        host.attachToLayerIfNeeded()
        return view
    }

    func updateUIView(_ uiView: MPVMetalContainerView, context: Context) {
        uiView.setNeedsLayout()
    }
}

private final class MPVMetalContainerView: UIView {
    private let metalLayer: MPVMetalLayer

    init(metalLayer: MPVMetalLayer) {
        self.metalLayer = metalLayer
        super.init(frame: .zero)
        backgroundColor = .black
        layer.addSublayer(metalLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = bounds
        CATransaction.commit()
    }
}

private struct AVPlayerSurfaceRepresentable: UIViewRepresentable {
    let player: AVPlayer
    let isAspectFill: Bool
    let onPiPReady: (AVPictureInPictureController?) -> Void

    func makeUIView(context: Context) -> AVPlayerContainerView {
        let view = AVPlayerContainerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = isAspectFill ? .resizeAspectFill : .resizeAspect
        if AVPictureInPictureController.isPictureInPictureSupported() {
            let controller = AVPictureInPictureController(playerLayer: view.playerLayer)
            DispatchQueue.main.async { onPiPReady(controller) }
        }
        return view
    }

    func updateUIView(_ uiView: AVPlayerContainerView, context: Context) {
        uiView.playerLayer.videoGravity = isAspectFill ? .resizeAspectFill : .resizeAspect
    }
}

private final class AVPlayerContainerView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
