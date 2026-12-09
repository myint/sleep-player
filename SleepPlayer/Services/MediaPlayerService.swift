import Foundation
import AVFoundation
import Combine

class MediaPlayerService {
    var player: AVPlayer?
    private weak var state: MediaPlayerState?
    private var playerItemObserver: NSKeyValueObservation?
    private var rateObserver: NSKeyValueObservation?
    private var timeObserver: Any?
    private var failedToEndObserver: NSObjectProtocol?
    private var playedToEndObserver: NSObjectProtocol?
    private var timeControlObserver: NSKeyValueObservation?
    /// Reports a stall as a failure if the stream doesn't recover in time.
    private var stallCheck: DispatchWorkItem?
    /// The item played to its end: waiting there is expected (playlists), not a stall.
    private var reachedEnd = false
    /// A remote stream that stops delivering data for this long is treated as failed, so the
    /// state can re-resolve it. Otherwise AVPlayer can wait indefinitely (e.g. a connection
    /// that died while the Mac slept).
    private static let stallTimeout: TimeInterval = 45
    /// False when another video follows this one: play to the real end instead of fading out early.
    private var endFadeEnabled = true
    /// Status and failed-to-end notifications can both fire for one failure; report it once.
    private var didReportFailure = false
    private var hasTriggeredEndFade = false
    private var timeUpdateCounter = 0

    init(state: MediaPlayerState) {
        self.state = state
        setupAudioSession()
    }

    private func setupAudioSession() {
        #if os(macOS)
        // macOS doesn't use AVAudioSession the same way as iOS
        // Audio session setup is handled differently
        #endif
    }

    /// - Parameters:
    ///   - userAgent: HTTP User-Agent for remote streams (YouTube requires the one used to resolve the URL).
    ///   - knownMediaType: Skip track detection (HLS assets don't expose tracks via AVAsset).
    ///   - continuesAfterEnd: Another item follows this one (playlist). Skip the end-of-file fade, and
    ///     keep the player "playing" at the end so the sleep timer and any fade in progress carry on
    ///     into the next item. The state is told via `playbackDidReachEnd()`.
    func loadMedia(url: URL, userAgent: String? = nil, knownMediaType: MediaType? = nil,
                   continuesAfterEnd: Bool = false) {
        // Clean up existing player
        cleanup()

        hasTriggeredEndFade = false
        endFadeEnabled = !continuesAfterEnd

        var options: [String: Any] = [:]
        if let userAgent = userAgent {
            options["AVURLAssetHTTPHeaderFieldsKey"] = ["User-Agent": userAgent]
        }
        let asset = AVURLAsset(url: url, options: options)
        let playerItem = AVPlayerItem(asset: asset)

        player = AVPlayer(playerItem: playerItem)
        // With .none the rate stays at 1 when the item ends, so the state never sees a pause
        player?.actionAtItemEnd = continuesAfterEnd ? .none : .pause

        // Detect media type (audio vs video)
        if let knownMediaType = knownMediaType {
            state?.mediaType = knownMediaType
        } else {
            detectMediaType(asset: asset)
        }

        // Observe player item status
        playerItemObserver = playerItem.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard let self = self, let state = self.state else { return }

            switch item.status {
            case .readyToPlay:
                state.duration = item.duration.seconds
                state.errorMessage = nil
                DispatchQueue.main.async { state.playbackDidBecomeReady() }
                // Now Playing Info will be set by play() method
            case .failed:
                let description = Self.failureDescription(item, error: item.error)
                DispatchQueue.main.async { self.reportFailure(description) }
            case .unknown:
                break
            @unknown default:
                break
            }
        }

        // Streams can fail after becoming ready (e.g. segment requests refused mid-playback)
        failedToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: playerItem, queue: .main
        ) { [weak self] notification in
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            self?.reportFailure(Self.failureDescription(playerItem, error: error))
        }

        playedToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: playerItem, queue: .main
        ) { [weak self] _ in
            guard let self = self, self.player != nil else { return }
            self.reachedEnd = true
            self.cancelStallCheck()
            self.state?.playbackDidReachEnd()
        }

        if !url.isFileURL {
            timeControlObserver = player?.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
                DispatchQueue.main.async { self?.timeControlStatusChanged(player) }
            }
        }

        // Observe playback rate changes (for video player controls)
        rateObserver = player?.observe(\.rate, options: [.new]) { [weak self] player, _ in
            guard let self = self, let state = self.state else { return }

            // Schedule in default mode only to avoid dismissing menus
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue as CFTypeRef) {
                if player.rate > 0 {
                    // Playing
                    if state.playbackState != .playing {
                        state.playbackState = .playing
                        // Auto-start or resume timer
                        if let sleepTimerState = state.sleepTimerState {
                            if !sleepTimerState.isActive {
                                sleepTimerState.startTimer()
                            } else if sleepTimerState.isPaused {
                                sleepTimerState.resumeTimer()
                            }
                        }
                    }
                } else {
                    // Paused
                    if state.playbackState == .playing {
                        state.playbackState = .paused
                        // Pause timer
                        state.sleepTimerState?.pauseTimer()
                    }
                }

                // Update Now Playing Info with current playback rate
                state.mediaKeyHandler?.updateNowPlayingInfo(
                    title: state.currentFileName,
                    duration: state.duration,
                    currentTime: state.currentTime,
                    playbackRate: player.rate
                )
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }

        // Add periodic time observer to update current time and check for end fade
        let interval = CMTime(seconds: 1.0, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        timeUpdateCounter = 0
        let queue = DispatchQueue(label: "com.sleepplayer.timeobserver")
        timeObserver = player?.addPeriodicTimeObserver(forInterval: interval, queue: queue) { [weak self] time in
            guard let self = self, let state = self.state else { return }

            let currentTime = time.seconds

            // Update UI every second, using default mode only to avoid dismissing menus
            // Timeline updates will pause while menus are open, which is standard macOS behavior
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue as CFTypeRef) {
                state.currentTime = currentTime
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())

            // Update Now Playing Info every 5 seconds to reduce overhead
            self.timeUpdateCounter += 1
            if self.timeUpdateCounter >= 5 {
                self.timeUpdateCounter = 0
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue as CFTypeRef) {
                    state.mediaKeyHandler?.updateNowPlayingInfo(
                        title: state.currentFileName,
                        duration: state.duration,
                        currentTime: currentTime,
                        playbackRate: self.player?.rate ?? 0.0
                    )
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }

            // Check if we should start fade-out near end of file
            if self.endFadeEnabled, let sleepTimerState = state.sleepTimerState {
                let duration = state.duration
                let chopEndDuration = sleepTimerState.chopEndDuration
                let fadeDuration = sleepTimerState.fadeDuration
                let timeRemaining = duration - currentTime
                // Calculate when fade should start: chop end duration plus fade duration
                let fadeStartThreshold = chopEndDuration + fadeDuration

                // Reset the fade trigger if we're outside the fade zone
                // This allows seeking to re-trigger the end-of-file fade
                if timeRemaining > fadeStartThreshold {
                    self.hasTriggeredEndFade = false
                }

                // Start fade if we're within (chop end + fade) duration of the end
                // Only do this if duration is valid and we're actually playing
                // PRIORITY: End-of-file fade takes priority over sleep timer
                if !self.hasTriggeredEndFade && duration > 0 && timeRemaining > 0 && timeRemaining <= fadeStartThreshold {
                    self.hasTriggeredEndFade = true

                    // Trigger fade - schedule in default mode only
                    CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue as CFTypeRef) {
                        // Cancel any sleep timer fade in progress to prioritize end-of-file
                        if sleepTimerState.isFading {
                            sleepTimerState.sleepTimerService?.cancel()
                        }
                        sleepTimerState.sleepTimerService?.triggerEndOfFileFade()
                    }
                    CFRunLoopWakeUp(CFRunLoopGetMain())
                }
            }
        }

        // Set initial volume
        player?.volume = state?.volume ?? 1.0
    }

    /// Starts the stall timer while a remote stream is buffering, and cancels it otherwise.
    private func timeControlStatusChanged(_ player: AVPlayer) {
        guard player === self.player else { return }
        cancelStallCheck()
        guard player.timeControlStatus == .waitingToPlayAtSpecifiedRate, !reachedEnd else { return }

        let check = DispatchWorkItem { [weak self, weak player] in
            guard let self = self, let player = player, player === self.player, !self.reachedEnd,
                  player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
            // Stop it from resuming on its own while the state reloads the stream
            player.pause()
            self.reportFailure("Playback stalled: no data from the stream for \(Int(Self.stallTimeout)) seconds"
                               + " (\(player.reasonForWaitingToPlay?.rawValue ?? "unknown reason"))")
        }
        stallCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.stallTimeout, execute: check)
    }

    private func cancelStallCheck() {
        stallCheck?.cancel()
        stallCheck = nil
    }

    /// Must be called on the main thread.
    private func reportFailure(_ description: String) {
        guard !didReportFailure, player != nil else { return }
        didReportFailure = true
        state?.handlePlaybackFailure(description)
    }

    private static func failureDescription(_ item: AVPlayerItem, error: Error?) -> String {
        var text = YouTubeExtractor.describe(error ?? item.error)
        // AVFoundation errors are vague; the error log has the HTTP status of failed requests.
        if let event = item.errorLog()?.events.last {
            text += " (status \(event.errorStatusCode)"
            if let comment = event.errorComment { text += ": \(comment)" }
            text += ")"
        }
        return text
    }

    private func detectMediaType(asset: AVAsset) {
        Task {
            do {
                let tracks = try await asset.loadTracks(withMediaType: .video)
                await MainActor.run {
                    if tracks.isEmpty {
                        state?.mediaType = .audio
                    } else {
                        state?.mediaType = .video
                    }
                }
            } catch {
                // Log error but default to audio (most common case)
                print("Error detecting media type: \(error.localizedDescription)")
                await MainActor.run {
                    state?.mediaType = .audio
                }
            }
        }
    }

    func play() {
        player?.play()
    }

    func pause() {
        player?.pause()
    }

    func stop() {
        player?.pause()
        player?.seek(to: .zero)
    }

    func seek(to time: TimeInterval) {
        let cmTime = CMTime(seconds: time, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        player?.seek(to: cmTime)
        reachedEnd = false
    }

    func setVolume(_ volume: Float) {
        player?.volume = volume
    }

    private func cleanup() {
        playerItemObserver?.invalidate()
        playerItemObserver = nil
        rateObserver?.invalidate()
        rateObserver = nil
        timeControlObserver?.invalidate()
        timeControlObserver = nil
        cancelStallCheck()
        reachedEnd = false
        if let failedToEndObserver = failedToEndObserver {
            NotificationCenter.default.removeObserver(failedToEndObserver)
            self.failedToEndObserver = nil
        }
        if let playedToEndObserver = playedToEndObserver {
            NotificationCenter.default.removeObserver(playedToEndObserver)
            self.playedToEndObserver = nil
        }
        didReportFailure = false
        if let timeObserver = timeObserver {
            player?.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        player = nil
        hasTriggeredEndFade = false
    }

    deinit {
        cleanup()
    }
}
