import Foundation

/// Lists the videos in a YouTube playlist or channel, using InnerTube's `browse` endpoint
/// as the WEB client. Like the player endpoint, this is a private API that changes without
/// notice. The response layout has changed before (playlistVideoRenderer → lockupViewModel),
/// so parsing looks for the list of video items anywhere in the response instead of relying
/// on exact paths.
extension YouTubeExtractor {

    struct PlaylistEntry {
        let videoID: String
        let title: String
    }

    struct Playlist {
        /// Playlist title, or channel name.
        let title: String
        var entries: [PlaylistEntry]
        /// Token for the next page of entries (YouTube returns 100 at a time), nil at the end.
        var continuation: String?
        /// Where to start playing (the video in a watch?v=…&list=… link, else 0).
        var startIndex: Int
    }

    /// When a watch link's video isn't in the first page, look this many more pages for it.
    private static let maxPagesToFindStartVideo = 10

    /// Fetches the first page of a playlist, or of a channel's Videos tab (newest first,
    /// without Shorts or live streams).
    static func fetchPlaylist(_ link: Link) async throws -> Playlist {
        switch link {
        case .video(let id):
            return Playlist(title: "", entries: [PlaylistEntry(videoID: id, title: "YouTube video \(id)")],
                            continuation: nil, startIndex: 0)

        case .playlist(let id, let startVideoID):
            let response = try await browse(["browseId": "VL" + id], notFound: "playlist")
            let page = try firstPage(of: response)
            let title = string(at: ["metadata", "playlistMetadataRenderer", "title"], in: response)
                ?? string(at: ["microformat", "microformatDataRenderer", "title"], in: response)
                ?? "YouTube playlist"
            var playlist = Playlist(title: title, entries: page.entries, continuation: page.continuation, startIndex: 0)
            if let startVideoID = startVideoID {
                try await seek(&playlist, to: startVideoID)
            }
            return playlist

        case .channel(let url):
            let resolved: [String: Any]
            do {
                resolved = try await postInnerTube("navigation/resolve_url", body: ["url": url.absoluteString],
                                                   client: webClient)
            } catch ExtractionError.badResponse(let status) where status == 400 || status == 404 {
                throw ExtractionError.notFound("channel")
            }
            guard let channelID = string(at: ["endpoint", "browseEndpoint", "browseId"], in: resolved),
                  channelID.hasPrefix("UC") else {
                throw ExtractionError.notFound("channel")
            }
            // Every channel has an auto-generated playlist of its Videos tab: "UULF" + the channel
            // ID without its "UC" prefix ("UU" would include Shorts and live streams).
            let response = try await browse(["browseId": "VLUULF" + channelID.dropFirst(2)], notFound: "channel")
            let page = try firstPage(of: response)
            let owner = firstValue(forKey: "videoOwnerRenderer", in: response["sidebar"] ?? [:])
                .flatMap { text(($0 as? [String: Any])?["title"]) }
            return Playlist(title: owner ?? url.lastPathComponent, entries: page.entries,
                            continuation: page.continuation, startIndex: 0)
        }
    }

    /// Fetches the page of entries after `continuation`.
    static func fetchMore(_ continuation: String) async throws -> (entries: [PlaylistEntry], continuation: String?) {
        let response = try await browse(["continuation": continuation], notFound: "playlist")
        return pageItems(in: response["onResponseReceivedActions"] ?? response)
    }

    // MARK: - Private

    private static func browse(_ body: [String: Any], notFound kind: String) async throws -> [String: Any] {
        do {
            return try await postInnerTube("browse", body: body, client: webClient)
        } catch ExtractionError.badResponse(let status) where status == 400 || status == 404 {
            // 400 "Request contains an invalid argument." is what a nonexistent playlist ID gets
            throw ExtractionError.notFound(kind)
        }
    }

    private static func firstPage(of response: [String: Any]) throws -> (entries: [PlaylistEntry], continuation: String?) {
        let page = pageItems(in: response["contents"] ?? [:])
        if page.entries.isEmpty {
            // e.g. "This playlist type is unviewable." for mixes
            let alerts = (response["alerts"] as? [Any] ?? []).compactMap {
                firstValue(forKey: "alertRenderer", in: $0).flatMap { text(($0 as? [String: Any])?["text"]) }
            }
            if let alert = alerts.first { throw ExtractionError.listUnavailable(alert) }
            throw ExtractionError.emptyPlaylist
        }
        return page
    }

    /// Pages through `playlist` until it contains `videoID`, and starts there. If it isn't found
    /// soon, the video is played first, followed by the playlist from the beginning.
    private static func seek(_ playlist: inout Playlist, to videoID: String) async throws {
        var pages = 0
        while true {
            if let index = playlist.entries.firstIndex(where: { $0.videoID == videoID }) {
                playlist.startIndex = index
                return
            }
            guard let token = playlist.continuation, pages < maxPagesToFindStartVideo else { break }
            let page = try await fetchMore(token)
            playlist.entries += page.entries
            playlist.continuation = page.entries.isEmpty ? nil : page.continuation
            pages += 1
        }
        playlist.entries.insert(PlaylistEntry(videoID: videoID, title: "YouTube video \(videoID)"), at: 0)
        playlist.startIndex = 0
    }

    /// Finds the array with the most video items under `root` (the playlist's item list),
    /// and the continuation token for the next page, which is the last element of that same
    /// array. (Other continuation tokens in the response load unrelated things, like
    /// suggested playlists.)
    private static func pageItems(in root: Any) -> (entries: [PlaylistEntry], continuation: String?) {
        var best: (entries: [PlaylistEntry], items: [Any]) = ([], [])

        func visit(_ node: Any) {
            if let array = node as? [Any] {
                let entries = array.compactMap(entry(from:))
                if entries.count > best.entries.count { best = (entries, array) }
                array.forEach(visit)
            } else if let dict = node as? [String: Any] {
                dict.values.forEach(visit)
            }
        }
        visit(root)

        let continuation = best.items.lazy.compactMap { item -> String? in
            guard let dict = item as? [String: Any],
                  let renderer = dict["continuationItemViewModel"] ?? dict["continuationItemRenderer"],
                  let command = firstValue(forKey: "continuationCommand", in: renderer) else { return nil }
            return firstValue(forKey: "token", in: command) as? String
        }.first
        return (best.entries, continuation)
    }

    private static func entry(from item: Any) -> PlaylistEntry? {
        guard let item = item as? [String: Any] else { return nil }
        if let lockup = item["lockupViewModel"] as? [String: Any] {
            guard lockup["contentType"] as? String == "LOCKUP_CONTENT_TYPE_VIDEO",
                  let id = lockup["contentId"] as? String, isValidVideoID(id) else { return nil }
            let title = text(value(at: ["metadata", "lockupMetadataViewModel", "title"], in: lockup))
            return PlaylistEntry(videoID: id, title: title ?? "YouTube video \(id)")
        }
        if let renderer = item["playlistVideoRenderer"] as? [String: Any] {
            guard let id = renderer["videoId"] as? String, isValidVideoID(id),
                  renderer["isPlayable"] as? Bool != false else { return nil }
            return PlaylistEntry(videoID: id, title: text(renderer["title"]) ?? "YouTube video \(id)")
        }
        return nil
    }

    // MARK: - JSON helpers

    /// Text from the shapes YouTube uses: "abc", {"content": "abc"}, {"simpleText": "abc"},
    /// or {"runs": [{"text": "a"}, {"text": "bc"}]}.
    private static func text(_ node: Any?) -> String? {
        if let string = node as? String { return string }
        guard let dict = node as? [String: Any] else { return nil }
        if let content = dict["content"] as? String { return content }
        if let simple = dict["simpleText"] as? String { return simple }
        if let runs = dict["runs"] as? [[String: Any]] {
            let joined = runs.compactMap { $0["text"] as? String }.joined()
            return joined.isEmpty ? nil : joined
        }
        return nil
    }

    private static func value(at path: [String], in root: Any) -> Any? {
        path.reduce(root as Any?) { ($0 as? [String: Any])?[$1] }
    }

    private static func string(at path: [String], in root: Any) -> String? {
        text(value(at: path, in: root))
    }

    /// Depth-first search for the first value stored under `key`.
    private static func firstValue(forKey key: String, in node: Any) -> Any? {
        if let dict = node as? [String: Any] {
            if let found = dict[key] { return found }
            for child in dict.values {
                if let found = firstValue(forKey: key, in: child) { return found }
            }
        } else if let array = node as? [Any] {
            for child in array {
                if let found = firstValue(forKey: key, in: child) { return found }
            }
        }
        return nil
    }
}
