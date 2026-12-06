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

/// Where we are in a YouTube playlist or channel (for the UI).
struct PlaylistStatus: Equatable {
    /// Playlist title, or channel name.
    let title: String
    /// 1-based position of the current video.
    let position: Int
    /// Number of videos loaded so far.
    let count: Int
    /// More videos exist beyond `count` (not loaded yet).
    let hasMore: Bool

    var hasPrevious: Bool { position > 1 }
    var hasNext: Bool { position < count || hasMore }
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
    /// Set while playing a YouTube playlist or channel.
    @Published private(set) var playlistStatus: PlaylistStatus?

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

    // Active YouTube playlist or channel (nil for single videos and local files)
    private struct YouTubeQueue {
        let title: String
        var entries: [YouTubeExtractor.PlaylistEntry]
        /// Token for loading more entries, nil once everything is loaded.
        var continuation: String?
        var index: Int
        /// Videos that failed in a row. After a few, stop skipping: YouTube is probably broken.
        /// Reset when a video plays to its end, not when it becomes ready: YouTube's usual
        /// refusal (HTTP 403) comes after the stream is ready.
        var consecutiveFailures = 0
        var recentFailures: [String] = []

        var entry: YouTubeExtractor.PlaylistEntry { entries[index] }
        var hasNext: Bool { index + 1 < entries.count || continuation != nil }
    }
    private var youTubeQueue: YouTubeQueue? {
        didSet { updatePlaylistStatus() }
    }
    private static let maxConsecutiveQueueFailures = 3

    private enum ResumeMode {
        case none
        /// Keep playing without touching the sleep timer (automatic recovery or advance).
        case continuePlayback
        /// Behave like the user pressed play.
        case userPlay
    }

    /// Whether playback should be running: set by play(), cleared by pause()/stop() (including the
    /// sleep timer's pause). Automatic recovery and playlist advances only resume if this is set.
    private var wantsPlayback = false

    // Incremented on every load so late YouTube resolutions for an old link are ignored.
    private var loadGeneration = 0

    init() {
        mediaPlayerService = MediaPlayerService(state: self)
    }

    func loadMedia(url: URL) {
        if !url.isFileURL, let link = YouTubeExtractor.link(from: url) {
            if case .video(let videoID) = link {
                loadYouTube(url: url, videoID: videoID)
            } else {
                loadYouTubeList(url: url, link: link)
            }
            return
        }

        loadGeneration += 1
        youTubeSession = nil
        youTubeQueue = nil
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

    /// Stops the current player and shows the loading state for a user-initiated YouTube load.
    private func beginYouTubeLoad(url: URL?, placeholder: String) {
        loadGeneration += 1
        mediaPlayerService?.pause()
        youTubeSession = nil
        errorMessage = nil
        currentFileURL = url
        currentFileName = placeholder
        mediaType = .unknown
        playbackState = .stopped
        currentTime = 0
        duration = 0
        isResolvingStream = true
        sleepTimerState?.resetTimer()
    }

    private func loadYouTube(url: URL, videoID: String) {
        youTubeQueue = nil
        beginYouTubeLoad(url: url, placeholder: "Loading YouTube video…")

        resolveYouTube(videoID: videoID, generation: loadGeneration) { [weak self] resolution in
            self?.startYouTubeVideo(resolution, resume: .userPlay)
        }
    }

    /// Plays a freshly resolved video from the beginning.
    private func startYouTubeVideo(_ resolution: YouTubeExtractor.Resolution, resume mode: ResumeMode) {
        let session = YouTubeSession(candidates: resolution.candidates, clientNotes: resolution.clientNotes)
        youTubeSession = session
        currentFileName = session.stream.title
        currentTime = 0
        duration = 0
        startStream(session.stream, at: 0)
        mediaKeyHandler?.updateNowPlayingInfo(
            title: session.stream.title, duration: 0, currentTime: 0,
            playbackRate: mode == .none ? 0.0 : 1.0
        )
        resume(mode)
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

    /// - Parameter onFailure: Called instead of showing the error (and clearing an initial load).
    private func resolveYouTube(videoID: String, generation: Int,
                                onFailure: ((String) -> Void)? = nil,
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
                    let description = (error as? LocalizedError)?.errorDescription
                        ?? YouTubeExtractor.describe(error)
                    if let onFailure = onFailure {
                        onFailure(description)
                        return
                    }
                    self.errorMessage = description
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
            knownMediaType: stream.hasVideo ? .video : .audio,
            continuesAfterEnd: youTubeQueue?.hasNext ?? false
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

    /// Mode for resuming after automatic recovery: keep playing only if playback was wanted.
    private var automaticResumeMode: ResumeMode {
        wantsPlayback ? .continuePlayback : .none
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
        let resumeMode = automaticResumeMode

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
        let details = (session.failures + session.clientNotes.map { "• \($0)" }).joined(separator: "\n")

        if youTubeQueue != nil {
            skipFailedQueueEntry("every stream was refused\n\(details)", resume: resumeMode)
            return
        }

        playbackState = .stopped
        errorMessage = "YouTube refused every stream for this video. YouTube may have changed something, and SleepPlayer may need an update.\n\n"
            + details
    }

    /// Called by the service (on the main thread) when the player item becomes ready.
    func playbackDidBecomeReady() {
        youTubeSession?.didRefresh = false
    }

    // MARK: - YouTube playlists and channels

    private func loadYouTubeList(url: URL, link: YouTubeExtractor.Link) {
        youTubeQueue = nil
        if case .channel = link {
            beginYouTubeLoad(url: url, placeholder: "Loading YouTube channel…")
        } else {
            beginYouTubeLoad(url: url, placeholder: "Loading YouTube playlist…")
        }
        let generation = loadGeneration

        Task {
            let result: Result<YouTubeExtractor.Playlist, Error>
            do {
                result = .success(try await YouTubeExtractor.fetchPlaylist(link))
            } catch {
                result = .failure(error)
            }
            await MainActor.run { [weak self] in
                guard let self = self, self.loadGeneration == generation else { return }
                switch result {
                case .success(let playlist):
                    self.youTubeQueue = YouTubeQueue(title: playlist.title, entries: playlist.entries,
                                                     continuation: playlist.continuation,
                                                     index: playlist.startIndex)
                    self.playQueueEntry(resume: .userPlay)
                case .failure(let error):
                    self.isResolvingStream = false
                    self.errorMessage = (error as? LocalizedError)?.errorDescription
                        ?? YouTubeExtractor.describe(error)
                    self.currentFileURL = nil
                    self.currentFileName = ""
                }
            }
        }
    }

    /// Resolves and plays the queue's current entry.
    ///
    /// For automatic advances (`.continuePlayback`), the previous video stays loaded until the
    /// next one is ready. It sits at its end with the player still "playing", so the sleep timer
    /// keeps counting and any fade carries on into the next video.
    private func playQueueEntry(resume mode: ResumeMode) {
        guard let entry = youTubeQueue?.entry else { return }
        loadGeneration += 1
        isResolvingStream = true
        currentFileName = entry.title

        resolveYouTube(videoID: entry.videoID, generation: loadGeneration, onFailure: { [weak self] description in
            self?.skipFailedQueueEntry(description, resume: mode)
        }, onSuccess: { [weak self] resolution in
            guard let self = self else { return }
            // If the user paused while the next video loaded, load it paused.
            self.startYouTubeVideo(resolution, resume: mode == .continuePlayback ? self.automaticResumeMode : mode)
        })
    }

    /// Moves to the next entry, fetching the next page of the playlist first if needed.
    private func advanceQueue(resume mode: ResumeMode) {
        guard var queue = youTubeQueue else { return }

        if queue.index + 1 < queue.entries.count {
            queue.index += 1
            youTubeQueue = queue
            playQueueEntry(resume: mode)
            return
        }

        guard let token = queue.continuation else {
            finishQueue()
            return
        }

        loadGeneration += 1
        let generation = loadGeneration
        isResolvingStream = true

        Task {
            let result: Result<(entries: [YouTubeExtractor.PlaylistEntry], continuation: String?), Error>
            do {
                result = .success(try await YouTubeExtractor.fetchMore(token))
            } catch {
                result = .failure(error)
            }
            await MainActor.run { [weak self] in
                guard let self = self, self.loadGeneration == generation, var queue = self.youTubeQueue else { return }
                switch result {
                case .success(let page):
                    queue.entries += page.entries
                    // An empty page would otherwise be requested forever
                    queue.continuation = page.entries.isEmpty ? nil : page.continuation
                    self.youTubeQueue = queue
                    if page.entries.isEmpty {
                        self.isResolvingStream = false
                        self.finishQueue()
                    } else {
                        self.advanceQueue(resume: mode)
                    }
                case .failure(let error):
                    // Keep the continuation, so Next can retry
                    self.isResolvingStream = false
                    self.mediaPlayerService?.pause()
                    self.wantsPlayback = false
                    self.errorMessage = "Couldn't load more videos from YouTube: "
                        + ((error as? LocalizedError)?.errorDescription ?? YouTubeExtractor.describe(error))
                }
            }
        }
    }

    /// Reached the end of the playlist.
    private func finishQueue() {
        mediaPlayerService?.pause()
        wantsPlayback = false
        updatePlaylistStatus()
    }

    /// The current entry can't be played (unavailable, or every stream refused): skip it.
    private func skipFailedQueueEntry(_ description: String, resume mode: ResumeMode) {
        guard var queue = youTubeQueue else { return }
        print("[YouTube] Skipping \(queue.entry.videoID): \(description)")
        queue.consecutiveFailures += 1
        queue.recentFailures.append("• \(queue.entry.title): \(description)")
        youTubeQueue = queue

        guard queue.consecutiveFailures < Self.maxConsecutiveQueueFailures, queue.hasNext else {
            isResolvingStream = false
            mediaPlayerService?.pause()
            wantsPlayback = false
            playbackState = .stopped
            errorMessage = "Couldn't play the next video in this playlist. YouTube may have changed something, and SleepPlayer may need an update.\n\n"
                + queue.recentFailures.joined(separator: "\n")
            return
        }
        advanceQueue(resume: mode)
    }

    /// Called by the service (on the main thread) when the current item plays to its end.
    func playbackDidReachEnd() {
        guard let queue = youTubeQueue, queue.hasNext, !isResolvingStream else { return }
        youTubeQueue?.consecutiveFailures = 0
        youTubeQueue?.recentFailures = []
        advanceQueue(resume: automaticResumeMode)
    }

    /// Skips to the next video in the playlist. Counts as user activity: restarts the sleep timer.
    func playNext() {
        guard let queue = youTubeQueue, queue.hasNext else { return }
        beginYouTubeLoad(url: currentFileURL, placeholder: "Loading YouTube video…")
        youTubeQueue?.consecutiveFailures = 0
        youTubeQueue?.recentFailures = []
        advanceQueue(resume: .userPlay)
    }

    /// Goes back to the previous video in the playlist. Counts as user activity: restarts the sleep timer.
    func playPrevious() {
        guard var queue = youTubeQueue, queue.index > 0 else { return }
        beginYouTubeLoad(url: currentFileURL, placeholder: "Loading YouTube video…")
        queue.index -= 1
        queue.consecutiveFailures = 0
        queue.recentFailures = []
        youTubeQueue = queue
        playQueueEntry(resume: .userPlay)
    }

    private func updatePlaylistStatus() {
        let status = youTubeQueue.map {
            PlaylistStatus(title: $0.title, position: $0.index + 1, count: $0.entries.count,
                           hasMore: $0.continuation != nil)
        }
        guard status != playlistStatus else { return }
        playlistStatus = status
        mediaKeyHandler?.setTrackNavigation(previous: status?.hasPrevious ?? false, next: status?.hasNext ?? false)
    }

    // MARK: - Playback

    func play() {
        guard !isResolvingStream else { return }
        wantsPlayback = true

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
        wantsPlayback = false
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
        wantsPlayback = false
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
        youTubeQueue = nil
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
