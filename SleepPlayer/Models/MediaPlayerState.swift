import Foundation
import AVFoundation
import Combine

enum PlaybackState {
    case stopped
    case playing
    case paused
}

enum MediaType {
    case audio
    case video
    case unknown
}

class MediaPlayerState: ObservableObject {
    @Published var currentFileURL: URL?
    @Published var currentFileName: String = ""
    @Published var mediaType: MediaType = .unknown
    @Published var playbackState: PlaybackState = .stopped
    @Published var currentTime: TimeInterval = 0
    @Published var duration: TimeInterval = 0
    @Published var volume: Float = 1.0
    @Published var errorMessage: String?
    /// True while a YouTube link is being resolved into a stream URL.
    @Published var isResolvingStream = false

    private var mediaPlayerService: MediaPlayerService?
    private var cancellables = Set<AnyCancellable>()

    // Reference to sleep timer for auto-start/pause/reset
    weak var sleepTimerState: SleepTimerState?

    // Reference to media key handler for Now Playing updates
    weak var mediaKeyHandler: MediaKeyHandler?

    // Callback to request file picker (set by App)
    var onRequestFileOpen: (() -> Void)?

    // Active YouTube video (nil for local files)
    private struct YouTubeSession {
        /// Playable streams, best first. If one is refused, fall back to the next.
        var candidates: [YouTubeExtractor.Stream]
        var index = 0
        /// Set after re-resolving expired URLs, so a failing refresh doesn't loop.
        var didRefresh = false
        /// Why earlier candidates failed (shown if all of them fail).
        var failures: [String] = []
        /// Why some clients returned no candidates at all.
        var clientNotes: [String] = []

        var stream: YouTubeExtractor.Stream { candidates[index] }
    }
    private var youTubeSession: YouTubeSession?

    private enum ResumeMode {
        case none
        /// Keep playing without touching the sleep timer (automatic recovery).
        case continuePlayback
        /// Behave like the user pressed play.
        case userPlay
    }

    // Incremented on every load so late YouTube resolutions for an old link are ignored.
    private var loadGeneration = 0

    init() {
        mediaPlayerService = MediaPlayerService(state: self)
    }

    func loadMedia(url: URL) {
        if !url.isFileURL, let videoID = YouTubeExtractor.videoID(from: url) {
            loadYouTube(url: url, videoID: videoID)
            return
        }

        loadGeneration += 1
        youTubeSession = nil
        isResolvingStream = false

        // Clear any previous errors
        errorMessage = nil

        currentFileURL = url
        currentFileName = url.lastPathComponent
        mediaPlayerService?.loadMedia(url: url)

        // Immediately claim media control by setting Now Playing Info
        // This happens even before playback starts to take priority over other apps
        mediaKeyHandler?.updateNowPlayingInfo(
            title: currentFileName,
            duration: 0, // Will be updated when duration is available
            currentTime: 0,
            playbackRate: 0.0
        )

        // Reset timer when loading new file
        sleepTimerState?.resetTimer()

        // Auto-play immediately after loading
        play()
    }

    // MARK: - YouTube

    private func loadYouTube(url: URL, videoID: String) {
        loadGeneration += 1
        let generation = loadGeneration

        mediaPlayerService?.pause()
        youTubeSession = nil
        errorMessage = nil
        currentFileURL = url
        currentFileName = "Loading YouTube video…"
        mediaType = .unknown
        playbackState = .stopped
        currentTime = 0
        duration = 0
        isResolvingStream = true
        sleepTimerState?.resetTimer()

        resolveYouTube(videoID: videoID, generation: generation) { [weak self] resolution in
            guard let self = self else { return }
            let session = YouTubeSession(candidates: resolution.candidates, clientNotes: resolution.clientNotes)
            self.youTubeSession = session
            self.currentFileName = session.stream.title
            self.startStream(session.stream, at: 0)
            self.mediaKeyHandler?.updateNowPlayingInfo(
                title: session.stream.title, duration: 0, currentTime: 0, playbackRate: 0.0
            )
            self.sleepTimerState?.resetTimer()
            self.play()
        }
    }

    /// Re-resolves the current YouTube video (its stream URLs expired) and resumes at `time`.
    private func refreshYouTubeStream(resumeAt time: TimeInterval, resume: ResumeMode) {
        guard let old = youTubeSession else { return }
        loadGeneration += 1
        let generation = loadGeneration
        isResolvingStream = true

        resolveYouTube(videoID: old.stream.videoID, generation: generation) { [weak self] resolution in
            guard let self = self else { return }
            let candidates = resolution.candidates
            // Prefer the same kind of stream that was working before.
            let index = candidates.firstIndex { $0.source == old.stream.source } ?? 0
            let session = YouTubeSession(candidates: candidates, index: index,
                                         didRefresh: true, failures: old.failures,
                                         clientNotes: resolution.clientNotes)
            self.youTubeSession = session
            self.startStream(session.stream, at: time)
            self.resume(resume)
        }
    }

    private func resolveYouTube(videoID: String, generation: Int,
                                onSuccess: @escaping (YouTubeExtractor.Resolution) -> Void) {
        Task {
            let result: Result<YouTubeExtractor.Resolution, Error>
            do {
                result = .success(try await YouTubeExtractor.resolveCandidates(videoID: videoID))
            } catch {
                result = .failure(error)
            }
            await MainActor.run { [weak self] in
                guard let self = self, self.loadGeneration == generation else { return }
                self.isResolvingStream = false
                switch result {
                case .success(let resolution):
                    onSuccess(resolution)
                case .failure(let error):
                    self.errorMessage = (error as? LocalizedError)?.errorDescription
                        ?? YouTubeExtractor.describe(error)
                    if self.youTubeSession == nil {
                        // Initial load failed - return to the empty state
                        self.currentFileURL = nil
                        self.currentFileName = ""
                    }
                }
            }
        }
    }

    private func startStream(_ stream: YouTubeExtractor.Stream, at time: TimeInterval) {
        print("[YouTube] Playing \(stream.source) stream for \(stream.videoID)")
        mediaPlayerService?.loadMedia(
            url: stream.url,
            userAgent: stream.userAgent,
            knownMediaType: stream.hasVideo ? .video : .audio
        )
        if time > 0 {
            seek(to: time)
        }
    }

    private func resume(_ mode: ResumeMode) {
        switch mode {
        case .none: break
        case .continuePlayback: mediaPlayerService?.play()
        case .userPlay: play()
        }
    }

    /// Called by the service (on the main thread) when the current player item fails.
    func handlePlaybackFailure(_ description: String) {
        guard var session = youTubeSession else {
            errorMessage = description
            playbackState = .stopped
            return
        }

        print("[YouTube] \(session.stream.source) failed: \(description)")
        // Don't start playing on our own if the user had paused.
        let resumeMode: ResumeMode = playbackState == .paused ? .none : .continuePlayback

        // Expired URLs: get fresh ones (once) and pick up where we left off.
        if let expiresAt = session.stream.expiresAt, expiresAt.timeIntervalSinceNow < 60, !session.didRefresh {
            session.didRefresh = true
            youTubeSession = session
            refreshYouTubeStream(resumeAt: currentTime, resume: resumeMode)
            return
        }

        session.failures.append("• \(session.stream.source): \(description)")

        // Refused (e.g. HTTP 403) - fall back to the next candidate stream.
        if session.index + 1 < session.candidates.count {
            session.index += 1
            youTubeSession = session
            startStream(session.stream, at: currentTime)
            resume(resumeMode)
            return
        }

        youTubeSession = session
        playbackState = .stopped
        errorMessage = "YouTube refused every stream for this video. YouTube may have changed something, and SleepPlayer may need an update.\n\n"
            + (session.failures + session.clientNotes.map { "• \($0)" }).joined(separator: "\n")
    }

    /// Called by the service (on the main thread) when the player item becomes ready.
    func playbackDidBecomeReady() {
        youTubeSession?.didRefresh = false
    }

    // MARK: - Playback

    func play() {
        guard !isResolvingStream else { return }

        // YouTube stream URLs expire after a few hours (e.g. paused overnight) - refresh first
        if let expiresAt = youTubeSession?.stream.expiresAt, expiresAt.timeIntervalSinceNow < 60 {
            refreshYouTubeStream(resumeAt: currentTime, resume: .userPlay)
            return
        }

        // Reset volume to 100% when playing/resuming
        setVolume(1.0)

        mediaPlayerService?.play()
        // Don't set playbackState here - let the rate observer update it
        // This prevents race conditions between manual state updates and AVPlayer state

        // Immediately claim media control by updating Now Playing Info
        mediaKeyHandler?.updateNowPlayingInfo(
            title: currentFileName,
            duration: duration,
            currentTime: currentTime,
            playbackRate: 1.0  // Set to 1.0 to indicate playing
        )

        // Reset and start timer when playing/resuming
        sleepTimerState?.resetTimer()
        sleepTimerState?.startTimer()
    }

    func pause() {
        mediaPlayerService?.pause()
        // Don't set playbackState here - let the rate observer update it
        // This prevents race conditions between manual state updates and AVPlayer state

        // Update Now Playing Info to indicate paused state
        mediaKeyHandler?.updateNowPlayingInfo(
            title: currentFileName,
            duration: duration,
            currentTime: currentTime,
            playbackRate: 0.0  // Set to 0.0 to indicate paused
        )

        // Reset timer and volume to 100% when pausing
        sleepTimerState?.resetTimer()
        setVolume(1.0)
    }

    func stop() {
        mediaPlayerService?.stop()
        playbackState = .stopped
        currentTime = 0
    }

    func clearMedia() {
        // Stop playback first
        stop()

        // Clear all media state
        loadGeneration += 1
        youTubeSession = nil
        isResolvingStream = false
        currentFileURL = nil
        currentFileName = ""
        mediaType = .unknown
        duration = 0
        currentTime = 0
        playbackState = .stopped
        errorMessage = nil

        // Clean up the player service
        mediaPlayerService = MediaPlayerService(state: self)
    }

    func seek(to time: TimeInterval) {
        mediaPlayerService?.seek(to: time)
    }

    func setVolume(_ newVolume: Float) {
        volume = newVolume
        mediaPlayerService?.setVolume(newVolume)
    }

    func getPlayer() -> AVPlayer? {
        return mediaPlayerService?.player
    }
}
