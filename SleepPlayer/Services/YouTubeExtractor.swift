import Foundation
import os

/// Resolves a YouTube link into a stream URL that AVPlayer can play directly.
///
/// This talks to YouTube's private "InnerTube" player endpoint (the same one the
/// official apps use). It is NOT a stable public API: YouTube changes it without
/// notice. Everything that is likely to need updating lives in `clients` below,
/// so when YouTube playback breaks, start there (compare against the client
/// definitions in yt-dlp's `yt_dlp/extractor/youtube/_base.py`, which tracks
/// YouTube's changes closely).
///
/// We deliberately only use clients that return plain, un-ciphered stream URLs,
/// so no JavaScript signature deciphering is needed.
enum YouTubeExtractor {

    /// YouTube resolution, playback failures, and retries. View in Console.app (filter on
    /// subsystem com.sleepplayer.SleepPlayer) or with:
    /// `log show --last 1d --info --predicate 'subsystem == "com.sleepplayer.SleepPlayer"'`
    static let log = Logger(subsystem: "com.sleepplayer.SleepPlayer", category: "YouTube")

    // MARK: - Public types

    struct Stream {
        let videoID: String
        let title: String
        let url: URL
        let hasVideo: Bool
        /// Which client and format produced this stream, e.g. "ANDROID/mp4" (for diagnostics and retries).
        let source: String
        /// HTTP User-Agent the stream host expects (must match the client that resolved it).
        let userAgent: String
        /// When the stream URL stops working (YouTube URLs expire after ~6 hours).
        let expiresAt: Date?
    }

    enum ExtractionError: LocalizedError {
        case unavailable(String)
        /// YouTube refused to list a playlist or channel (e.g. "This playlist type is unviewable.").
        case listUnavailable(String)
        case noPlayableStream
        case badResponse(Int)
        /// A channel or playlist that doesn't exist or isn't public. The value is "channel" or "playlist".
        case notFound(String)
        case emptyPlaylist

        var errorDescription: String? {
            switch self {
            case .unavailable(let reason):
                return "YouTube says this video is unavailable: \(reason)"
            case .listUnavailable(let reason):
                return "YouTube can't list this playlist or channel: \(reason)"
            case .notFound(let kind):
                return "Couldn't find that YouTube \(kind). It may be private or deleted."
            case .emptyPlaylist:
                return "This YouTube playlist or channel has no videos that can be played."
            case .noPlayableStream:
                return "Couldn't find a playable stream for this YouTube video. YouTube may have changed its API, and SleepPlayer may need an update."
            case .badResponse(let status):
                return "Unexpected response from YouTube (HTTP \(status))."
            }
        }
    }

    // MARK: - Client definitions (the part that may need updating)

    struct Client {
        /// For diagnostics only.
        var label: String? = nil
        let name: String
        let version: String
        let userAgent: String
        /// Extra fields merged into `context.client`.
        let extra: [String: Any]
    }

    /// Tried in order until one returns a playable stream.
    ///
    /// Tested 2026-11-28 (see Tools/youtube/README.md): only the ANDROID client's progressive MP4
    /// (itag 18, 360p, audio+video) plays. Everything else is refused (HTTP 403) after the
    /// first ~1 KB without a PO token: all adaptive formats (incl. audio-only), every IOS
    /// format, and ANDROID_VR (which also needs visitorData). No client returned HLS.
    private static let clients: [Client] = [
        Client(
            name: "ANDROID",
            version: "20.10.38",
            userAgent: "com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip",
            extra: [
                "androidSdkVersion": 30,
                "osName": "Android",
                "osVersion": "11",
            ]
        ),
        // Same app without androidSdkVersion ("sdkless"); YouTube has treated the two differently.
        Client(
            label: "ANDROID-sdkless",
            name: "ANDROID",
            version: "20.10.38",
            userAgent: "com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip",
            extra: [
                "osName": "Android",
                "osVersion": "11",
            ]
        ),
    ]

    /// Used to list playlists and channels (the `browse` endpoint), not to get streams.
    static let webClient = Client(
        name: "WEB",
        version: "2.20251120.01.00",
        userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
        extra: [:]
    )

    // MARK: - URL parsing

    enum Link: Equatable {
        case video(id: String)
        /// `startVideoID` is set for watch links that are part of a playlist (watch?v=…&list=…).
        case playlist(id: String, startVideoID: String?)
        /// A channel URL (@handle, /channel/…, /c/…, /user/…), normalized to www.youtube.com.
        case channel(URL)
    }

    /// Classifies a YouTube video, playlist, or channel URL. Returns nil for anything else.
    static func link(from url: URL) -> Link? {
        guard let host = url.host?.lowercased() else { return nil }
        let path = url.pathComponents.filter { $0 != "/" }
        let list = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "list" })?.value

        if let id = videoID(from: url) {
            if let list = list, isBrowsablePlaylistID(list) {
                return .playlist(id: list, startVideoID: id)
            }
            return .video(id: id)
        }

        guard host == "youtube.com" || host.hasSuffix(".youtube.com"), let first = path.first else { return nil }
        if first == "playlist", let list = list, isPlaylistID(list) {
            return .playlist(id: list, startVideoID: nil)
        }
        var channelPath: String?
        if first.hasPrefix("@"), first.count > 1 {
            channelPath = first
        } else if ["channel", "c", "user"].contains(first), path.count >= 2 {
            channelPath = "\(first)/\(path[1])"
        }
        guard let channelPath = channelPath?.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let channelURL = URL(string: "https://www.youtube.com/\(channelPath)") else { return nil }
        return .channel(channelURL)
    }

    /// Returns the 11-character video ID if `url` is a YouTube video link, otherwise nil.
    static func videoID(from url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        let path = url.pathComponents.filter { $0 != "/" }
        var candidate: String?

        if host == "youtu.be" || host == "www.youtu.be" {
            candidate = path.first
        } else if host == "youtube.com" || host.hasSuffix(".youtube.com")
                    || host == "youtube-nocookie.com" || host.hasSuffix(".youtube-nocookie.com") {
            if path.first == "watch" {
                candidate = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "v" })?.value
            } else if path.count >= 2, ["shorts", "embed", "live", "v", "e"].contains(path[0]) {
                candidate = path[1]
            }
        }

        guard let id = candidate, isValidVideoID(id) else { return nil }
        return id
    }

    /// Parses user-typed text (which may lack a scheme) as a YouTube video, playlist, or channel URL.
    static func youTubeURL(from text: String) -> URL? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.contains("://") { trimmed = "https://" + trimmed }
        guard let url = URL(string: trimmed), link(from: url) != nil else { return nil }
        return url
    }

    static func isValidVideoID(_ id: String) -> Bool {
        id.count == 11 && isIDCharacters(id)
    }

    private static func isPlaylistID(_ id: String) -> Bool {
        id.count >= 2 && isIDCharacters(id)
    }

    /// Mixes (RD…) are generated per viewer and can't be listed; Watch Later and Liked videos need sign-in.
    /// A watch link with one of those just plays the video.
    private static func isBrowsablePlaylistID(_ id: String) -> Bool {
        isPlaylistID(id) && !id.hasPrefix("RD") && id != "WL" && id != "LL"
    }

    private static func isIDCharacters(_ id: String) -> Bool {
        id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    // MARK: - Resolution

    /// Returns every usable stream, best first: HLS, then progressive MP4, from each client.
    /// A stream that resolves can still be refused when played (e.g. HTTP 403), so callers
    /// should fall back to the next candidate.
    struct Resolution {
        let candidates: [Stream]
        /// Why some clients produced no streams, e.g. "ANDROID_VR: unavailable: Sign in…".
        let clientNotes: [String]
    }

    static func resolveCandidates(videoID: String) async throws -> Resolution {
        var perClient: [[Stream]] = []
        var firstError: Error?
        var notes: [String] = []

        // Query clients concurrently, keeping their priority order.
        try await withThrowingTaskGroup(of: (Int, Result<[Stream], Error>).self) { group in
            for (index, client) in clients.enumerated() {
                group.addTask {
                    do {
                        let response = try await fetchPlayerResponse(videoID: videoID, client: client)
                        return (index, .success(try streams(from: response, videoID: videoID, client: client)))
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }
            var results = [Int: Result<[Stream], Error>]()
            for try await (index, result) in group { results[index] = result }
            for index in clients.indices {
                switch results[index] {
                case .success(let streams)?:
                    perClient.append(streams)
                    if streams.isEmpty { notes.append("\(clients[index].label ?? clients[index].name): no un-ciphered streams") }
                case .failure(let error)?:
                    if firstError == nil { firstError = error }
                    let text = (error as? LocalizedError)?.errorDescription ?? describe(error)
                    notes.append("\(clients[index].label ?? clients[index].name): \(text)")
                case nil: break
                }
            }
        }

        let candidates = perClient.flatMap { $0 }
        if candidates.isEmpty {
            throw firstError ?? ExtractionError.noPlayableStream
        }
        return Resolution(candidates: candidates, clientNotes: notes)
    }

    /// Waits before retrying an InnerTube request that failed with a transient error.
    /// The first request after a long pause often fails (e.g. re-resolving an expired stream in
    /// the morning): the Mac just woke and isn't back online yet, or URLSession reused a
    /// connection that died while idle (-1005). A retry moments later succeeds.
    private static let retryDelays: [UInt64] = [1, 2, 4]

    private static func isTransient(_ error: Error) -> Bool {
        if case ExtractionError.badResponse(let status) = error {
            // Rate limited, or a server-side hiccup
            return status == 429 || (500...599).contains(status)
        }
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .networkConnectionLost, .notConnectedToInternet, .timedOut, .cannotFindHost,
             .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed, .secureConnectionFailed,
             .badServerResponse, .cannotParseResponse, .resourceUnavailable, .internationalRoamingOff,
             .callIsActive:
            return true
        default:
            return false
        }
    }

    private static func fetchPlayerResponse(videoID: String, client: Client) async throws -> [String: Any] {
        try await postInnerTube("player", body: [
            "videoId": videoID,
            "contentCheckOk": true,
            "racyCheckOk": true,
        ], client: client)
    }

    /// POSTs to an InnerTube endpoint (e.g. "player", "browse") as `client`, retrying transient network errors.
    /// Throws `ExtractionError.badResponse` for any HTTP status other than 200.
    static func postInnerTube(_ endpoint: String, body: [String: Any], client: Client) async throws -> [String: Any] {
        var attempt = 0
        while true {
            do {
                return try await postInnerTubeOnce(endpoint, body: body, client: client)
            } catch where isTransient(error) && attempt < retryDelays.count {
                log.info("\(client.label ?? client.name, privacy: .public) \(endpoint, privacy: .public) request failed (\(describe(error), privacy: .public)), retrying")
                try await Task.sleep(nanoseconds: retryDelays[attempt] * 1_000_000_000)
                attempt += 1
            }
        }
    }

    private static func postInnerTubeOnce(_ endpoint: String, body: [String: Any], client: Client) async throws -> [String: Any] {
        var clientContext: [String: Any] = [
            "clientName": client.name,
            "clientVersion": client.version,
            "hl": "en",
        ]
        clientContext.merge(client.extra) { _, new in new }

        var body = body
        body["context"] = ["client": clientContext]

        let url = URL(string: "https://www.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false")!
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(client.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ExtractionError.badResponse(status)
        }
        return json
    }

    private static func streams(from response: [String: Any], videoID: String, client: Client) throws -> [Stream] {
        let playability = response["playabilityStatus"] as? [String: Any]
        let status = playability?["status"] as? String
        guard status == "OK" else {
            let reason = (playability?["reason"] as? String) ?? status ?? "unknown reason"
            throw ExtractionError.unavailable(reason)
        }

        let details = response["videoDetails"] as? [String: Any]
        let title = (details?["title"] as? String) ?? "YouTube video \(videoID)"

        guard let streaming = response["streamingData"] as? [String: Any] else { return [] }

        var result: [Stream] = []
        func add(_ urlString: String?, hasVideo: Bool, kind: String) {
            guard let urlString = urlString, let url = URL(string: urlString) else { return }
            result.append(Stream(videoID: videoID, title: title, url: url, hasVideo: hasVideo,
                                 source: "\(client.label ?? client.name)/\(kind)", userAgent: client.userAgent,
                                 expiresAt: expiry(of: url, streaming: streaming)))
        }

        // Only formats with a plain "url" are usable; "signatureCipher" ones need JS deciphering.
        func directFormats(_ key: String) -> [[String: Any]] {
            ((streaming[key] as? [[String: Any]]) ?? []).filter { $0["url"] is String }
        }

        // 1. HLS manifest: muxed, adaptive quality, native to AVPlayer.
        add(streaming["hlsManifestUrl"] as? String, hasVideo: true, kind: "hls")

        // 2. Progressive MP4 with audio+video (typically itag 18, 360p).
        //    Adaptive formats ("adaptiveFormats", incl. audio-only) are not used: YouTube refuses
        //    them past the first ~1 KB without a PO token, and AVPlayer can't merge separate
        //    audio/video streams anyway.
        let muxed = directFormats("formats")
            .filter { ($0["mimeType"] as? String)?.hasPrefix("video/mp4") == true }
            .max { ($0["height"] as? Int ?? 0) < ($1["height"] as? Int ?? 0) }
        add(muxed?["url"] as? String, hasVideo: true, kind: "mp4")

        return result
    }

    /// Human-readable error including the underlying error chain (AVFoundation errors are vague on their own).
    static func describe(_ error: Error?) -> String {
        guard let error = error else { return "unknown error" }
        var codes: [String] = []
        var current: NSError? = error as NSError
        while let nsError = current {
            codes.append("\(nsError.domain) \(nsError.code)")
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return "\(error.localizedDescription) [\(codes.joined(separator: " → "))]"
    }

    private static func expiry(of url: URL, streaming: [String: Any]) -> Date? {
        // Stream URLs carry an "expire" Unix timestamp, either as a query item or
        // (for HLS manifests) as a path segment: .../expire/1700000000/...
        if let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "expire" })?.value,
           let seconds = TimeInterval(value) {
            return Date(timeIntervalSince1970: seconds)
        }
        let parts = url.pathComponents
        if let index = parts.firstIndex(of: "expire"), index + 1 < parts.count,
           let seconds = TimeInterval(parts[index + 1]) {
            return Date(timeIntervalSince1970: seconds)
        }
        if let seconds = (streaming["expiresInSeconds"] as? String).flatMap(TimeInterval.init) {
            return Date().addingTimeInterval(seconds)
        }
        return nil
    }
}
