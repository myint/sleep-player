# YouTube diagnostics

Use these when YouTube playback breaks, to find which InnerTube clients and formats still work.
They send requests to YouTube only (no personal data). Build outputs go in `build/` (gitignored).

```bash
mkdir -p build/yt
# Which clients return playable, un-ciphered streams? (edit the client list in sweep/main.swift)
swiftc -o build/yt/sweep Tools/youtube/sweep/main.swift && build/yt/sweep 'https://www.youtube.com/watch?v=...'
# Do candidate streams actually play in AVPlayer (muted), and which byte ranges are refused?
swiftc -o build/yt/avtest Tools/youtube/avtest/main.swift && build/yt/avtest 'https://www.youtube.com/watch?v=...'
# Run the app's own extractor and check each candidate it returns
swiftc -o build/yt/probe SleepPlayer/Services/YouTubeExtractor.swift Tools/youtube/probe/main.swift && build/yt/probe 'https://www.youtube.com/watch?v=...'
# List a playlist or channel the way the app does (second argument: max pages to fetch)
swiftc -o build/yt/playlist SleepPlayer/Services/YouTubeExtractor.swift SleepPlayer/Services/YouTubePlaylist.swift Tools/youtube/playlist/main.swift && build/yt/playlist 'https://www.youtube.com/@...' 3
```

Note: a stream answering the first 1 KB with HTTP 206 is not proof it works. YouTube serves
the first ~1 KB and then returns 403 without a PO token. `avtest` checks mid-file ranges and
real AVPlayer playback, which is what matters.

Findings on 2026-11-28: only `ANDROID` (20.10.38) itag 18 (360p muxed MP4) played. IOS, ANDROID_VR,
and all adaptive formats (incl. audio-only) were refused after the first ~1 KB; TV/web clients
were blocked ("Sign in to confirm you're not a bot") or unavailable.
