import Foundation
import AVFoundation
import Combine
import Network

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
    /// True while a YouTube link is being resolved into a stream URL (or waiting to retry).
    @Published var isResolvingStream = false
    /// Set while playing a YouTube playlist or channel.
    @Published private(set) var playlistStatus: PlaylistStatus?
    /// Set while recovering from a YouTube failure, e.g. "Connection problem. Retrying…".
    @Published private(set) var recoveryStatus: String?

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
        /// Videos skipped in a row (each after all its retries failed). After a few, stop:
        /// YouTube is probably broken. Reset when a video plays to its end, not when it becomes
        /// ready: YouTube's usual refusal (HTTP 403) comes after the stream is ready.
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

    /// Whether playback should be running: set by play() and user-initiated loads, cleared by
    /// pause()/stop() (including the sleep timer's pause). Automatic recovery and playlist
    /// advances only resume if this is set.
    private var wantsPlayback = false

    // Incremented on every load so late YouTube resolutions for an old link are ignored.
    private var loadGeneration = 0

    // MARK: Recovery state

    /// Failures of one thing being retried: a video, or loading the next page of a playlist.
    private struct Recovery {
        /// A video ID, or `pageRecoveryKey`.
        let key: String
        var retries = 0
        /// Every failure so far (shown if we give up).
        var failures: [String] = []
    }
    private var recovery: Recovery?
    private static let pageRecoveryKey = "playlist page"

    /// Most YouTube failures are transient: a network blip, the Mac just woke up, a dropped idle
    /// connection, a CDN hiccup. A fresh resolution moments later usually plays fine, so a failed
    /// video is retried (resuming where it stopped) after these delays before it is skipped.
    private static let retryDelays: [TimeInterval] = [2, 5, 15, 30, 60]
    /// A stream that played this long before failing was working: its failure gets fresh retries.
    private static let healthyPlayDuration: TimeInterval = 30

    /// A scheduled retry. Runs early if the network comes back or the user presses Play.
    private var pendingRetry: (id: Int, action: () -> Void)?
    private var nextRetryID = 0
    /// After giving up on a failure, Play retries it (instead of resuming a dead player).
    private var retryOnPlay: (() -> Void)?
    /// Position the current stream started from, to tell how long it played before failing.
    private var streamStartTime: TimeInterval = 0

    private let pathMonitor = NWPathMonitor()
    private var isNetworkAvailable = true

    init() {
        mediaPlayerService = MediaPlayerService(state: self)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            self?.networkStatusChanged(available: path.status == .satisfied)
        }
        pathMonitor.start(queue: .main)
    }

    deinit {
        pathMonitor.cancel()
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
        resetRecovery()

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
        wantsPlayback = true
        youTubeSession = nil
        resetRecovery()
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
        playYouTubeVideo(videoID, at: 0, resume: .userPlay)
    }

    /// Resolves `videoID` and plays it from `time`. Failures are retried (see `retryVideo`).
    ///
    /// The current player is left alone until the new stream is resolved. For automatic playlist
    /// advances, the previous video sits at its end with the player still "playing", so the sleep
    /// timer keeps counting and any fade carries on into the next video.
    private func playYouTubeVideo(_ videoID: String, at time: TimeInterval, resume mode: ResumeMode) {
        loadGeneration += 1
        let generation = loadGeneration
        isResolvingStream = true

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
                    self.startYouTubeVideo(resolution, at: time, resume: mode)
                case .failure(let error):
                    let description = (error as? LocalizedError)?.errorDescription
                        ?? YouTubeExtractor.describe(error)
                    // The video itself is unavailable (private, removed, ...): retrying won't help
                    var retryable = true
                    if case .unavailable? = error as? YouTubeExtractor.ExtractionError { retryable = false }
                    self.retryVideo(videoID, after: description, at: time, resume: mode, retryable: retryable)
                }
            }
        }
    }

    /// Plays a freshly resolved video from `time`.
    private func startYouTubeVideo(_ resolution: YouTubeExtractor.Resolution, at time: TimeInterval,
                                   resume mode: ResumeMode) {
        let session = YouTubeSession(candidates: resolution.candidates, clientNotes: resolution.clientNotes)
        youTubeSession = session
        currentFileName = session.stream.title
        currentTime = time
        if time == 0 { duration = 0 }
        startStream(session.stream, at: time)
        // If the user paused while this loaded, load it paused
        let effectiveMode = wantsPlayback ? mode : .none
        mediaKeyHandler?.updateNowPlayingInfo(
            title: session.stream.title, duration: duration, currentTime: time,
            playbackRate: effectiveMode == .none ? 0.0 : 1.0
        )
        resume(effectiveMode)
    }

    private func startStream(_ stream: YouTubeExtractor.Stream, at time: TimeInterval) {
        YouTubeExtractor.log.info("Playing \(stream.source, privacy: .public) stream for \(stream.videoID, privacy: .public) from \(Int(time))s")
        streamStartTime = time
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

    /// Called by the service (on the main thread) when the current player item fails or stalls.
    func handlePlaybackFailure(_ description: String) {
        guard var session = youTubeSession else {
            errorMessage = description
            playbackState = .stopped
            return
        }

        YouTubeExtractor.log.error("\(session.stream.source, privacy: .public) failed at \(Int(self.currentTime))s: \(description, privacy: .public)")
        let time = currentTime
        let failure = "\(session.stream.source): \(description)"

        // It played fine for a while (then the network dropped, or the URL expired): retry afresh.
        if time - streamStartTime >= Self.healthyPlayDuration {
            recovery = nil
        }

        // Expired URLs: every candidate has expired too, so get fresh ones right away.
        let expired = session.stream.expiresAt.map { $0.timeIntervalSinceNow < 60 } ?? false

        // Refused (e.g. HTTP 403) - fall back to the next candidate stream.
        if !expired, session.index + 1 < session.candidates.count {
            noteFailure(key: session.stream.videoID, failure)
            session.index += 1
            youTubeSession = session
            startStream(session.stream, at: time)
            resume(wantsPlayback ? .continuePlayback : .none)
            return
        }

        retryVideo(session.stream.videoID, after: failure, at: time, resume: .continuePlayback,
                   immediately: expired)
    }

    /// Called by the service (on the main thread) when the player item becomes ready.
    func playbackDidBecomeReady() {
        recoveryStatus = nil
    }

    // MARK: - Recovering from YouTube failures

    /// Retries `videoID` from `time` after the next backoff delay. Once the retries are used up
    /// (or right away if `retryable` is false), skips it in a playlist or stops with an error.
    private func retryVideo(_ videoID: String, after failure: String, at time: TimeInterval,
                            resume mode: ResumeMode, retryable: Bool = true, immediately: Bool = false) {
        noteFailure(key: videoID, failure)
        let scheduled = retryable && scheduleRetry(immediately: immediately) { [weak self] in
            self?.playYouTubeVideo(videoID, at: time, resume: mode)
        }
        if !scheduled {
            giveUpOnVideo(videoID, at: time, resume: mode)
        }
    }

    private func noteFailure(key: String, _ failure: String) {
        if recovery?.key != key { recovery = Recovery(key: key) }
        recovery?.failures.append("• \(failure)")
    }

    /// Runs `action` after the next retry delay for the current `recovery`. Returns false when
    /// the retries are used up. Loading anything else in the meantime cancels the retry.
    private func scheduleRetry(immediately: Bool = false, _ action: @escaping () -> Void) -> Bool {
        guard var current = recovery, current.retries < Self.retryDelays.count else { return false }
        let delay = immediately ? 0 : Self.retryDelays[current.retries]
        current.retries += 1
        recovery = current

        loadGeneration += 1
        let generation = loadGeneration
        isResolvingStream = true
        recoveryStatus = isNetworkAvailable ? "Connection problem. Retrying…" : "Waiting for the network…"
        YouTubeExtractor.log.info("Retry \(current.retries) of \(Self.retryDelays.count) for \(current.key, privacy: .public) in \(Int(delay))s")

        nextRetryID += 1
        let id = nextRetryID
        pendingRetry = (id, { [weak self] in
            guard let self = self, self.loadGeneration == generation else { return }
            action()
        })
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.runPendingRetry(id: id)
        }
        return true
    }

    private func runPendingRetry(id: Int) {
        guard let pending = pendingRetry, pending.id == id else { return }
        pendingRetry = nil
        pending.action()
    }

    private func networkStatusChanged(available: Bool) {
        let cameBack = available && !isNetworkAvailable
        guard available != isNetworkAvailable else { return }
        isNetworkAvailable = available
        YouTubeExtractor.log.info("Network \(available ? "available" : "unavailable", privacy: .public)")
        guard let pending = pendingRetry else { return }
        if cameBack {
            // Don't wait out the backoff delay
            runPendingRetry(id: pending.id)
        } else {
            recoveryStatus = "Waiting for the network…"
        }
    }

    /// Retries are used up (or the video is unavailable): skip it, or stop with an error.
    private func giveUpOnVideo(_ videoID: String, at time: TimeInterval, resume mode: ResumeMode) {
        var failures = recovery?.failures ?? []
        if let session = youTubeSession, session.stream.videoID == videoID {
            failures += session.clientNotes.map { "• \($0)" }
        }
        let details = failures.joined(separator: "\n")
        let retry = { [weak self] in
            guard let self = self else { return }
            self.youTubeQueue?.consecutiveFailures = 0
            self.youTubeQueue?.recentFailures = []
            self.playYouTubeVideo(videoID, at: time, resume: .userPlay)
        }

        // Offline: the next video would fail too, so don't skip anything.
        if !isNetworkAvailable {
            stopAfterFailure("Lost the network connection.", details: details, retryOnPlay: retry)
            return
        }

        if youTubeQueue != nil {
            skipFailedQueueEntry(details, resume: mode)
            return
        }

        if youTubeSession == nil {
            // The video never loaded - return to the empty state
            stopAfterFailure("Couldn't play this YouTube video.", details: details, retryOnPlay: nil)
            currentFileURL = nil
            currentFileName = ""
            return
        }

        stopAfterFailure("Couldn't play this YouTube video, even after retrying. If this keeps happening, "
                         + "YouTube may have changed something, and SleepPlayer may need an update.",
                         details: details, retryOnPlay: retry)
    }

    /// Stops playback and shows an error. If `retry` is set, pressing Play runs it.
    private func stopAfterFailure(_ summary: String, details: String, retryOnPlay retry: (() -> Void)?) {
        YouTubeExtractor.log.error("Giving up: \(summary, privacy: .public)\n\(details, privacy: .public)")
        loadGeneration += 1
        isResolvingStream = false
        resetRecovery()
        retryOnPlay = retry
        mediaPlayerService?.pause()
        wantsPlayback = false
        playbackState = .stopped

        var message = summary
        if retry != nil { message += " Press Play to try again." }
        if !details.isEmpty { message += "\n\n" + details }
        errorMessage = message
    }

    private func resetRecovery() {
        recovery = nil
        pendingRetry = nil
        retryOnPlay = nil
        recoveryStatus = nil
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
    private func playQueueEntry(resume mode: ResumeMode) {
        guard let entry = youTubeQueue?.entry else { return }
        currentFileName = entry.title
        playYouTubeVideo(entry.videoID, at: 0, resume: mode)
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
                self.isResolvingStream = false
                switch result {
                case .success(let page):
                    queue.entries += page.entries
                    // An empty page would otherwise be requested forever
                    queue.continuation = page.entries.isEmpty ? nil : page.continuation
                    self.youTubeQueue = queue
                    if page.entries.isEmpty {
                        self.finishQueue()
                    } else {
                        self.advanceQueue(resume: mode)
                    }
                case .failure(let error):
                    // Keep the continuation, so a retry (or Next) can try again
                    let description = (error as? LocalizedError)?.errorDescription ?? YouTubeExtractor.describe(error)
                    self.noteFailure(key: Self.pageRecoveryKey, "Loading more videos: \(description)")
                    let scheduled = self.scheduleRetry { [weak self] in self?.advanceQueue(resume: mode) }
                    if !scheduled {
                        self.stopAfterFailure("Couldn't load more videos from YouTube.",
                                              details: self.recovery?.failures.joined(separator: "\n") ?? "",
                                              retryOnPlay: { [weak self] in self?.advanceQueue(resume: .userPlay) })
                    }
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

    /// The current entry can't be played (unavailable, or failed every retry): skip it.
    private func skipFailedQueueEntry(_ details: String, resume mode: ResumeMode) {
        guard var queue = youTubeQueue else { return }
        YouTubeExtractor.log.error("Skipping \(queue.entry.videoID, privacy: .public): \(details, privacy: .public)")
        queue.consecutiveFailures += 1
        queue.recentFailures.append("\(queue.entry.title):\n\(details)")
        youTubeQueue = queue
        recovery = nil

        guard queue.consecutiveFailures < Self.maxConsecutiveQueueFailures, queue.hasNext else {
            let summary = queue.consecutiveFailures > 1
                ? "Couldn't play \(queue.consecutiveFailures) videos in a row in this playlist, even after retrying."
                : "Couldn't play the last video in this playlist, even after retrying."
            stopAfterFailure(summary + " If this keeps happening, YouTube may have changed something, and SleepPlayer may need an update.",
                             details: queue.recentFailures.joined(separator: "\n\n"),
                             retryOnPlay: { [weak self] in
                                 self?.youTubeQueue?.consecutiveFailures = 0
                                 self?.youTubeQueue?.recentFailures = []
                                 self?.playQueueEntry(resume: .userPlay)
                             })
            return
        }
        advanceQueue(resume: mode)
    }

    /// Called by the service (on the main thread) when the current item plays to its end.
    func playbackDidReachEnd() {
        guard let queue = youTubeQueue, queue.hasNext, !isResolvingStream else { return }
        youTubeQueue?.consecutiveFailures = 0
        youTubeQueue?.recentFailures = []
        recovery = nil
        advanceQueue(resume: .continuePlayback)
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
        // After a failure we gave up on, Play retries it
        if let retry = retryOnPlay {
            retryOnPlay = nil
            errorMessage = nil
            wantsPlayback = true
            retry()
            return
        }
        // Waiting to retry a failure: the user wants it now
        if let pending = pendingRetry {
            wantsPlayback = true
            runPendingRetry(id: pending.id)
            return
        }
        guard !isResolvingStream else { return }
        wantsPlayback = true

        // YouTube stream URLs expire after a few hours (e.g. paused overnight) - refresh first
        if let stream = youTubeSession?.stream, let expiresAt = stream.expiresAt, expiresAt.timeIntervalSinceNow < 60 {
            playYouTubeVideo(stream.videoID, at: currentTime, resume: .userPlay)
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
        resetRecovery()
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
