# CLAUDE.md - Project Context for AI Assistants

This file contains context and implementation details for AI assistants working on this project in future sessions.

## Project Overview

**Sleep Timer Media Player** is a native macOS application that plays audio and video files with an integrated sleep timer that fades out and pauses playback after a configurable duration.

**Purpose**: Allow users to fall asleep while listening to audio/watching video, with automatic fade-out and pause (resumable).

**Current Status**: ✅ **Fully Functional** - Core features complete and tested. Builds successfully with Xcode 13.4+.

## Quick Context

- **Technology**: Swift 5.9+ with SwiftUI
- **Platform**: macOS 12.0 (Monterey) or later
- **Architecture**: MVVM pattern with Observable state objects
- **Build System**: Xcode project (not Swift Package Manager)
- **Version Control**: Git (2 commits as of initial implementation)

## Project Structure

```
sleep-player/
├── SleepPlayer.xcodeproj/           # Xcode project configuration
├── SleepPlayer/                     # Source code directory
│   ├── App/
│   │   └── SleepPlayerApp.swift    # @main entry point, wires up state objects
│   ├── Models/
│   │   ├── MediaPlayerState.swift  # Observable state for media playback
│   │   └── SleepTimerState.swift   # Observable state for timer
│   ├── Services/
│   │   ├── MediaPlayerService.swift    # AVPlayer wrapper, audio/video detection
│   │   ├── SleepTimerService.swift     # Timer countdown + volume fade logic
│   │   ├── MediaKeyHandler.swift       # MPRemoteCommandCenter integration
│   │   ├── YouTubeExtractor.swift      # YouTube link → AVPlayer stream URL
│   │   └── YouTubePlaylist.swift       # YouTube playlist/channel → list of videos
│   ├── Views/
│   │   ├── ContentView.swift           # Main container, conditional video display
│   │   ├── VideoPlayerView.swift       # SwiftUI VideoPlayer wrapper
│   │   ├── PlayerControlsView.swift    # Playback UI + file picker
│   │   └── SleepTimerView.swift        # Timer UI with presets
│   ├── Assets.xcassets/            # App icon (currently default)
│   ├── Info.plist                  # App metadata
│   └── SleepPlayer.entitlements    # Sandboxing permissions
├── Tools/youtube/                  # YouTube diagnostics (not part of the app build)
├── Makefile                        # Build automation (build, dmg, install)
├── README.md                       # User-facing documentation
├── CLAUDE.md                       # This file (AI context)
└── .gitignore                      # Xcode-specific ignores

```

## Architecture & Design Decisions

### MVVM Pattern
- **Models**: `MediaPlayerState`, `SleepTimerState` - Observable objects published to views
- **Views**: SwiftUI views that observe state changes
- **Services**: Business logic classes that manipulate state

### Key Design Choices

1. **AVPlayer over AVAudioPlayer**
   - Chosen to support both audio AND video with single API
   - More complex but unified approach

2. **No Persistence**
   - Deliberate decision to keep app simple
   - Fresh start every launch
   - Could be added via UserDefaults or AppStorage

3. **Fade-out Implementation**
   - 80 steps at 0.1s intervals = 8 second fade
   - Volume interpolation from current → 0
   - Pauses (not stops) so playback is resumable
   - Volume reset to 1.0 after pause for next playback

4. **State Wiring**
   - `SleepTimerService` needs reference to `MediaPlayerState` to control volume/pause
   - Connected in `SleepPlayerApp.onAppear`
   - `MediaKeyHandler` similarly wired to `MediaPlayerState`

5. **Media Type Detection**
   - Async check for video tracks using `AVAsset.loadTracks(withMediaType: .video)`
   - UI conditionally shows VideoPlayer only when `mediaType == .video`

6. **Media Control Integration**
   - Info.plist declares app as `public.app-category.music` for proper media player categorization
   - Now Playing Info set aggressively (on load, play, pause) to claim media control priority
   - `playbackState` explicitly set to `.playing` or `.paused` for macOS media key routing

## Implementation Details

### MediaPlayerService (SleepPlayer/Services/MediaPlayerService.swift)

**Key Methods**:
- `loadMedia(url:)` - Creates AVPlayer, detects media type, adds observers
- `play()`, `pause()`, `stop()` - Playback control
- `setVolume(_:)` - Used by fade-out logic
- `detectMediaType(asset:)` - Async check for video tracks

**Important Notes**:
- Uses `AVPlayerItem` observer for status tracking
- Adds periodic time observer (0.5s interval) for progress updates
- Cleanup in `deinit` to remove observers

### SleepTimerService (SleepPlayer/Services/SleepTimerService.swift)

**Key Methods**:
- `start(duration:)` - Starts countdown timer
- `cancel()` - Stops timer and fade
- `timerExpired()` - Triggers fade-out
- `startFadeOut()` - 80-step volume reduction

**Important Notes**:
- Uses Foundation `Timer` (not Combine)
- Needs reference to `MediaPlayerState` set via `setMediaPlayerState(_:)`
- Resets volume to 1.0 after fade completes (0.5s delay)

### MediaKeyHandler (SleepPlayer/Services/MediaKeyHandler.swift)

**Key Methods**:
- `setupRemoteCommandCenter()` - Registers play/pause/toggle handlers (on main thread)
- `updateNowPlayingInfo(...)` - Sets MPNowPlayingInfoCenter metadata and playback state

**Important Notes**:
- Uses `MPRemoteCommandCenter.shared()` for media key handling
- Handlers return `.success` or `.commandFailed`
- Needs reference to `MediaPlayerState` for play/pause actions
- **Critical**: Sets `MPNowPlayingInfoCenter.default().playbackState` to claim media control priority
- Updates Now Playing Info on main thread for thread safety
- Called from `MediaPlayerState.play()`, `pause()`, and `loadMedia()` to aggressively claim control

### YouTubeExtractor (SleepPlayer/Services/YouTubeExtractor.swift)

Plays YouTube links (File > Open YouTube URL..., ⇧⌘O) with no external dependencies.

- Calls YouTube's private InnerTube endpoint (`/youtubei/v1/player`) posing as official app clients
- Only uses clients that return un-ciphered URLs, so no JavaScript signature deciphering
- Uses the `ANDROID` client; plays the progressive muxed MP4 (itag 18, **360p**). As of 2026-11-28 every
  other client/format (IOS, ANDROID_VR, all adaptive formats incl. audio-only) is refused with HTTP 403
  after the first ~1 KB without a PO token, and no client returns HLS
- `resolveCandidates` returns all candidate streams; if one fails to play, `MediaPlayerState` falls back to
  the next at the same position
- Stream URLs expire (~6h). `MediaPlayerState.play()` re-resolves expired streams and resumes at the
  same position; a failure on an expired stream re-resolves immediately
- InnerTube requests are retried (after 1s, 2s, 4s) on transient network errors and HTTP 429/5xx: the
  re-resolve on unpause after a long pause often hits a just-woken Mac or a dead idle connection (-1005)
- Logs go to the unified log (`YouTubeExtractor.log`): `log show --last 1d --info --predicate
  'subsystem == "com.sleepplayer.SleepPlayer"'`. Ask the user for this when diagnosing a failure
- `loadGeneration` in `MediaPlayerState` discards results from stale resolutions
- `knownMediaType` is passed to `MediaPlayerService` because HLS assets don't expose tracks via `AVAsset`
- Requires the `com.apple.security.network.client` entitlement

**Recovering from failures** (`MediaPlayerState`, "Recovering from YouTube failures"):
- Most failures are transient (network blip, Mac just woke, CDN hiccup; AVFoundation reports these as
  vague `NSOSStatusErrorDomain`/`CoreMediaErrorDomain` errors) and play fine moments later. So when every
  candidate of a video fails, or resolution fails, the video is re-resolved and resumed at the same position
  after 2, 5, 15, 30, 60 s (`retryDelays`) before it is skipped (playlists) or an error is shown. Before
  this, one blip skipped three videos in seconds and stopped the playlist
- Not retried: `ExtractionError.unavailable` (private/removed video). A stream that played ≥30 s before
  failing gets a fresh set of retries
- `NWPathMonitor`: when the network comes back, a pending retry runs immediately. When we give up while
  offline, nothing is skipped; playback stops instead
- Stall watchdog (`MediaPlayerService`): a remote stream stuck buffering for 45 s is reported as a failure
  (AVPlayer otherwise waits indefinitely). Not after the item reached its end (playlists wait there)
- After giving up, Play (or a media key) retries what failed (`retryOnPlay`); Play during a retry wait
  retries immediately. `recoveryStatus` shows "Connection problem. Retrying…" in the UI

### YouTube playlists and channels (SleepPlayer/Services/YouTubePlaylist.swift)

`YouTubeExtractor.link(from:)` classifies links as `.video`, `.playlist(id, startVideoID)`, or `.channel(url)`.

- Lists videos with InnerTube's `browse` endpoint as the `WEB` client (100 per page, continuation tokens)
- Channels: `navigation/resolve_url` turns @handle, /channel/, /c/, /user/ URLs into a channel ID; then the
  channel's auto-generated Videos-tab playlist `UULF` + ID without `UC` is browsed (newest first, no Shorts
  or live streams; `UU` would include them)
- Parsing finds the array with the most video items (`lockupViewModel` as of 2026-12, formerly
  `playlistVideoRenderer`) rather than exact paths; the continuation token is taken from that same array
  (other tokens in the response load unrelated things such as suggested playlists)
- `watch?v=X&list=L` starts at X (paging up to 10 pages to find it). Mixes (`RD…`), `WL`, and `LL` can't be
  browsed, so those links play just the video

**Queue behavior** (`YouTubeQueue` in `MediaPlayerState`):
- Every video except the last is loaded with `continuesAfterEnd`: no end-of-file fade, and
  `actionAtItemEnd = .none` so the rate stays at 1 when it ends (verified). The state never sees a pause, so
  the sleep timer keeps counting and a fade in progress carries into the next video (new players start at
  `state.volume`). `AVPlayerItemDidPlayToEndTime` → `playbackDidReachEnd()` → `advanceQueue`
- Automatic advances use `.continuePlayback` (no timer reset) and only play if `wantsPlayback` is still set
  (cleared by `pause()`, including the sleep timer's pause, and `stop()`)
- Manual Previous/Next (buttons, ⌘←/⌘→, media keys) count as user activity: timer resets, like play
- The last video keeps the normal end-of-file fade and pause ("Stop before end")
- Pages load on demand (failed page loads are retried like videos). Unplayable videos are skipped after
  their retries; after 3 skips in a row (counter resets when a video plays to its end) playback stops with
  an error

**When YouTube playback breaks** (expected periodically — this is not a stable API): run the tools in
`Tools/youtube/` (see its README; `playlist` checks listing) to find a working client/format, then update the `clients` array
(client names, versions, User-Agents). Compare against yt-dlp's client definitions in
`yt_dlp/extractor/youtube/_base.py`. A 206 for the first 1 KB is not proof a stream works; use `avtest`.
If every un-ciphered client is gone, this approach needs signature deciphering (running YouTube's
player JS) or PO tokens, which is a much bigger change.

### UI Components

**ContentView**:
- Conditionally displays `VideoPlayerView` when `mediaType == .video`
- Shows audio placeholder (music note icon) for audio files
- Integrates `PlayerControlsView` and `SleepTimerView`

**PlayerControlsView**:
- File picker using `NSOpenPanel` with UTType filtering
- Play/pause button (spacebar shortcut)
- Stop button
- Volume slider
- Progress scrubber (seek functionality)
- Time displays (current/duration)

**SleepTimerView**:
- Preset buttons (15, 30, 45, 60 min)
- Start/Cancel buttons
- Countdown display (MM:SS format)
- Connects `SleepTimerService` to `MediaPlayerState` on start

**VideoPlayerView**:
- SwiftUI `VideoPlayer` with `.disabled(true)` to prevent default controls
- Only displayed when `mediaType == .video`

## Known Issues & Limitations

### Current Limitations
1. **No local playlists** - Only YouTube playlists and channels play as a sequence; YouTube Mixes are not supported
2. **No persistence** - Settings/state not saved between launches
3. **No custom timer duration** - Only preset buttons available
4. **macOS 12.0+ only** - Originally targeted 12.0 for SwiftUI features

### Compatibility Fixes Applied
- Removed `.windowResizability(.contentSize)` - Only available in macOS 13+
- Using basic `WindowGroup` instead

### Potential Issues
- **Video aspect ratio** relies on VideoPlayer's automatic handling
- **No error handling** for invalid files (will fail silently or crash)
- **Media control priority** - macOS prioritizes the most recently active media player; if another app is playing, pause it first

## Common Tasks for Future Sessions

### Adding Persistence
1. Use `@AppStorage` in `MediaPlayerState` for volume, last file URL
2. Use `@AppStorage` in `SleepTimerState` for default timer duration
3. Store playback position using `UserDefaults`

Example:
```swift
@AppStorage("lastFileURL") private var lastFileURLString: String = ""
@AppStorage("defaultTimerDuration") private var timerDuration: TimeInterval = 1800
```

### Adding Playlist Support
1. Add `PlaylistState` model with array of URLs
2. Add next/previous buttons to `PlayerControlsView`
3. Modify `MediaPlayerService` to handle playlist progression
4. Add UI for playlist management (add/remove/reorder)

### Improving Error Handling
1. Add error states to `MediaPlayerState`
2. Use `do-catch` in `MediaPlayerService.loadMedia`
3. Display alerts in UI when file fails to load
4. Validate file types before loading

### Adding Keyboard Shortcuts
1. Use `.keyboardShortcut()` modifier on buttons
2. Add menu bar with keyboard shortcut hints
3. Register global hotkeys (requires accessibility permissions)

### Testing Checklist
- [x] Load MP3 file - verify playback
- [x] Load MP4 file - verify video displays
- [x] Set 1-minute timer - verify fade + pause works
- [x] Press AirPod button - verify play/pause works (fully functional)
- [ ] Seek through media - verify scrubber works
- [ ] Change file while playing - verify cleanup works
- [ ] Cancel timer mid-countdown - verify timer stops

## Build & Development

### Building with Makefile (Recommended)

A comprehensive Makefile is provided for development and distribution:

```bash
# Show all available commands
make help

# Build (Release configuration)
make build

# Build and run
make run

# Build debug version
make debug

# Clean all build artifacts
make clean

# Create distributable DMG
make dmg

# Create DMG with custom version
make dmg VERSION=1.2.0

# Install to /Applications
make install
```

**Makefile Configuration**:
- **Build directory**: `build/DerivedData/`
- **Output path**: `build/DerivedData/Build/Products/Release/SleepPlayer.app`
- **DMG output**: `SleepPlayer.dmg` (in project root)
- **Default configuration**: Release
- **Default version**: 1.6.0

**DMG Creation**:
- The `make dmg` target creates a compressed disk image (UDZO format)
- Includes symbolic link to /Applications for drag-and-drop installation
- Uses zlib compression level 9 for smallest file size
- Volume name: "Sleep Timer Media Player"

### Manual Building (without Makefile)

```bash
# Command line build
xcodebuild -project SleepPlayer.xcodeproj -scheme SleepPlayer -configuration Debug build

# Or open in Xcode
open SleepPlayer.xcodeproj
# Then press ⌘R
```

### Running
```bash
# Run built app (with Makefile)
make run

# Or manually
open build/DerivedData/Build/Products/Release/SleepPlayer.app
```

### Common Xcode Issues

**"Build input file cannot be found"**
- Check that source files are in correct locations
- Verify file references in project.pbxproj

**Swift version errors**
- Ensure deployment target is macOS 12.0
- Check Swift version in build settings (should be 5.0+)

**Signing errors**
- Use "Sign to Run Locally" in project settings
- Or set up development team in Signing & Capabilities

## Code Patterns

### Adding a New View
1. Create Swift file in `Views/` directory
2. Define SwiftUI `View` struct
3. Add `@EnvironmentObject` for needed state
4. Import in parent view and use
5. Add to Xcode project if not auto-added

### Adding a New Service
1. Create Swift file in `Services/` directory
2. Define class (not struct, need reference semantics)
3. Add weak reference to state object to avoid retain cycles
4. Wire up in `SleepPlayerApp.onAppear` if needed

### Observable State Pattern
```swift
class MyState: ObservableObject {
    @Published var property: Type = defaultValue

    func updateProperty() {
        property = newValue  // Automatically publishes change
    }
}
```

## Git Workflow

### Commits So Far
1. Initial implementation (all source files)
2. Xcode project + directory structure fix

### Recommended Commit Strategy
- Commit after each feature addition
- Use descriptive messages following existing pattern
- Include Claude Code attribution if desired

### Branching (if needed)
```bash
git checkout -b feature/playlist-support
# Make changes
git commit -m "Add playlist support with queue management"
git checkout master
git merge feature/playlist-support
```

## AVFoundation Notes

### Supported Formats
- **Audio**: Anything `AVAudioPlayer` supports (MP3, AAC, M4A, FLAC, WAV, AIFF, ALAC)
- **Video**: Anything `AVPlayer` supports (MP4, MOV, M4V with H.264/HEVC)
- OGG/Opus **NOT** supported natively

### File Type Detection
Using `UniformTypeIdentifiers`:
```swift
panel.allowedContentTypes = [.audiovisualContent, .audio, .movie, .video, .mpeg4Movie]
```

### Player Lifecycle
1. Create `AVAsset` from URL
2. Create `AVPlayerItem` from asset
3. Create `AVPlayer` from playerItem
4. Add observers (status, time)
5. Call `play()` to start
6. Clean up observers in `deinit`

## SwiftUI Patterns Used

### State Management
- `@StateObject` for ownership (in App)
- `@EnvironmentObject` for dependency injection
- `@Published` for observable properties

### Layout
- `VStack`, `HStack` for arrangement
- `.frame()` for sizing constraints
- `.padding()` for spacing

### Conditional Views
```swift
if condition {
    ViewA()
} else {
    ViewB()
}
```

## Future AI Assistant Notes

### When Making Changes
1. **Read files first** - Always use Read tool before editing
2. **Test builds** - Run `xcodebuild` after significant changes
3. **Check compatibility** - Verify macOS 12.0 compatibility
4. **Update this file** - Add notes about new features/patterns

### Common Requests & Solutions

**"Add dark mode support"**
- SwiftUI supports dark mode automatically
- Can customize with `.preferredColorScheme()` modifier

**"Make UI look better"**
- Adjust spacing, padding, colors
- Add SF Symbols icons (already using some)
- Consider macOS design guidelines

**"Add more timer presets"**
- Edit `presetDurations` array in `SleepTimerView.swift`
- Add more tuples: `("90 min", 90 * 60)`

**"Support more file formats"**
- AVFoundation limitation - can't add OGG/Opus without external library
- Could integrate FFmpeg but significantly increases complexity

### Debugging Tips
- Use Xcode's debugger (breakpoints)
- Add `print()` statements in Services for logging
- Check Console.app for crash logs
- Use Instruments for performance profiling

## References

- [AVFoundation Documentation](https://developer.apple.com/av-foundation/)
- [SwiftUI Documentation](https://developer.apple.com/xcode/swiftui/)
- [MPRemoteCommandCenter](https://developer.apple.com/documentation/mediaplayer/mpremotecommandcenter)

---

**Last Updated**: 2026-12-06
**Project Version**: 1.6.0
**Build Status**: ✅ Builds successfully with Xcode 13.4+

## Version Management

**IMPORTANT**: When bumping versions, update ALL of the following locations:
1. `SleepPlayer/Info.plist` - `CFBundleShortVersionString` and `CFBundleVersion`
2. `Makefile` - `VERSION ?= x.x.x` (line 19)
3. `CLAUDE.md` - "Default version" in Makefile Configuration section
4. `CLAUDE.md` - "Project Version" near the end of the file
5. `CLAUDE.md` - Add new entry in Recent Updates section

## Recent Updates

### 2026-12-06 - Version 1.6.0
- Play YouTube playlists and channels (File > Open YouTube URL...); videos play in sequence
- Sleep timer and fade carry across videos; only the last video fades out early
- Previous/Next buttons, ⌘←/⌘→, and media-key next/previous track
- Retry YouTube requests on transient network errors (e.g. resuming after the Mac wakes)

### 2026-11-28 - Version 1.5.0
- Play YouTube links (File > Open YouTube URL..., ⇧⌘O) with a built-in extractor, no external dependencies
- Fall back to other candidate streams; re-resolve expired stream URLs on resume
- Detailed error messages; diagnostic tools in `Tools/youtube/`

### 2026-01-09 - Version 1.4.0
- Simplified volume management: always reset to 100%
- Removed volume tracking logic (volumeBeforeFade)
- Pause/unpause now resets timer and volume for predictable behavior
- Audio always resets to 100% after fade-out completes
- More consistent and simpler user experience

### 2025-12-27 - Version 1.3.0
- Simplified window management: app now quits when window closes
- Removed complex window recreation logic (62 lines removed, 10 added)
- Fixed file opening reliability on both macOS 12 and macOS 15
- Cleaner, more maintainable codebase
- App behavior now matches QuickTime Player (quits on window close)

### 2025-12-27 - Version 1.2.0
- Changed default sleep timer cutoff duration from 120 to 180 seconds
- Added support for opening files via double-click and file associations
- Implemented single window instance enforcement
- Removed quit-on-close behavior (window closes but app stays running)
- Added proper window recreation when opening files after window closure
- Updated app icon with increased whitespace to match macOS design
- Changed default sleep timer duration from 30 to 20 minutes
- Made window height dynamic based on content
- Removed seek forward/backward buttons (kept keyboard shortcuts)
- Added View menu items for seek controls with arrow key shortcuts
- Added Help menu item linking to GitHub repository
- Improved file loading reliability after window recreation
- Hide "Sleep Timer Media Player" title text when media is loaded
- Fixed state clearing when window closes

### 2025-12-26 - Version 1.1.0
- Quit app when window closes (QuickTime Player behavior)
- App now stops playback, cancels timer, and terminates when window is closed

### 2025-12-26 - AirPods Media Control Fix
- Fixed AirPods button integration by implementing proper Now Playing Info updates
- Added explicit `playbackState` setting to claim media control priority
- Updated Info.plist with `LSApplicationCategoryType` = `public.app-category.music`
- All Now Playing updates now happen on main thread for stability
- Media control is claimed immediately when loading and playing files
