import Foundation

// Lists a YouTube playlist or channel the way the app does, to check that listing still works.
// usage: playlist <youtube playlist/channel/watch url> [max pages]

let args = CommandLine.arguments.dropFirst()
guard let url = args.first.flatMap(YouTubeExtractor.youTubeURL(from:)),
      let link = YouTubeExtractor.link(from: url) else {
    print("usage: playlist <youtube playlist, channel, or watch?v=…&list=… url> [max pages]"); exit(2)
}
let maxPages = args.dropFirst().first.flatMap(Int.init) ?? 3
print("Link: \(link)")

do {
    var playlist = try await YouTubeExtractor.fetchPlaylist(link)
    print("Title: \(playlist.title)")
    print("Page 1: \(playlist.entries.count) entries, start at index \(playlist.startIndex)")
    var pages = 1
    while let token = playlist.continuation, pages < maxPages {
        let page = try await YouTubeExtractor.fetchMore(token)
        pages += 1
        print("Page \(pages): \(page.entries.count) entries")
        playlist.entries += page.entries
        playlist.continuation = page.continuation
    }
    let ids = playlist.entries.map(\.videoID)
    print("Total: \(ids.count) entries, \(Set(ids).count) unique, more: \(playlist.continuation != nil)")
    for (index, entry) in playlist.entries.enumerated() where index < 3 || index == playlist.startIndex || index >= ids.count - 2 {
        print("  \(index): \(entry.videoID) \(entry.title)")
    }
} catch {
    print("Failed: \((error as? LocalizedError)?.errorDescription ?? YouTubeExtractor.describe(error))")
}
