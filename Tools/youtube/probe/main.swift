import Foundation

func fetch(_ url: URL, ua: String, range: Bool) async -> (Int, Data) {
    var req = URLRequest(url: url, timeoutInterval: 20)
    req.setValue(ua, forHTTPHeaderField: "User-Agent")
    if range { req.setValue("bytes=0-1023", forHTTPHeaderField: "Range") }
    do {
        let (data, resp) = try await URLSession.shared.data(for: req)
        return ((resp as? HTTPURLResponse)?.statusCode ?? -1, data)
    } catch { return (-1, Data(error.localizedDescription.utf8)) }
}

func firstURI(in playlist: String, base: URL) -> URL? {
    playlist.split(separator: "\n").map(String.init)
        .first { !$0.hasPrefix("#") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        .flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }
}

let arg = CommandLine.arguments.dropFirst().first ?? ""
guard let url = YouTubeExtractor.youTubeURL(from: arg), let id = YouTubeExtractor.videoID(from: url) else {
    print("usage: probe <youtube url>"); exit(2)
}
do {
    let resolution = try await YouTubeExtractor.resolveCandidates(videoID: id); let candidates = resolution.candidates; resolution.clientNotes.forEach { print("note: \($0)") }
    print("Title: \(candidates[0].title)\nCandidates: \(candidates.count)")
    for c in candidates {
        let exp = c.expiresAt.map { "expires in \(Int($0.timeIntervalSinceNow / 60)) min" } ?? "no expiry"
        if c.source.hasSuffix("/hls") {
            let (s1, d1) = await fetch(c.url, ua: c.userAgent, range: false)
            var line = "\(c.source): master \(s1)"
            if s1 == 200, let v = firstURI(in: String(decoding: d1, as: UTF8.self), base: c.url) {
                let (s2, d2) = await fetch(v, ua: c.userAgent, range: false)
                line += ", variant \(s2)"
                if s2 == 200, let seg = firstURI(in: String(decoding: d2, as: UTF8.self), base: v) {
                    let (s3, _) = await fetch(seg, ua: c.userAgent, range: true)
                    line += ", first segment \(s3)"
                }
            }
            print("\(line)  [\(exp)]")
        } else {
            let (s, _) = await fetch(c.url, ua: c.userAgent, range: true)
            print("\(c.source): media \(s)  [\(exp)]")
        }
    }
} catch {
    print("Resolve failed: \(YouTubeExtractor.describe(error))")
    if let e = error as? LocalizedError, let d = e.errorDescription { print(d) }
}
