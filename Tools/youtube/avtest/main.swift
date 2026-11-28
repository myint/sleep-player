// Diagnostic: do candidate streams actually play in AVPlayer (muted), and which byte ranges does YouTube allow?
import Foundation
import AVFoundation

struct C { let label, name, version, ua: String; let extra: [String: Any]; let needsVisitor: Bool }
let clients: [C] = [
  C(label: "IOS", name: "IOS", version: "20.10.4", ua: "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
    extra: ["deviceMake": "Apple", "deviceModel": "iPhone16,2", "osName": "iPhone", "osVersion": "18.3.2.22D82"], needsVisitor: false),
  C(label: "ANDROID", name: "ANDROID", version: "20.10.38", ua: "com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip",
    extra: ["androidSdkVersion": 30, "osName": "Android", "osVersion": "11"], needsVisitor: false),
  C(label: "ANDROID sdkless", name: "ANDROID", version: "20.10.38", ua: "com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip",
    extra: ["osName": "Android", "osVersion": "11"], needsVisitor: false),
  C(label: "ANDROID_VR 1.65.10 +visitor", name: "ANDROID_VR", version: "1.65.10", ua: "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
    extra: ["deviceMake": "Oculus", "deviceModel": "Quest 3", "androidSdkVersion": 32, "osName": "Android", "osVersion": "12L"], needsVisitor: true),
]

func player(_ id: String, _ c: C, visitor: String?) async -> [String: Any]? {
  var client: [String: Any] = ["clientName": c.name, "clientVersion": c.version, "hl": "en"]
  client.merge(c.extra) { $1 }
  if let v = visitor { client["visitorData"] = v }
  let body: [String: Any] = ["videoId": id, "contentCheckOk": true, "racyCheckOk": true, "context": ["client": client]]
  var r = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!, timeoutInterval: 20)
  r.httpMethod = "POST"; r.httpBody = try? JSONSerialization.data(withJSONObject: body)
  r.setValue("application/json", forHTTPHeaderField: "Content-Type")
  r.setValue(c.ua, forHTTPHeaderField: "User-Agent")
  r.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
  if let v = visitor { r.setValue(v, forHTTPHeaderField: "X-Goog-Visitor-Id") }
  guard let (d, _) = try? await URLSession.shared.data(for: r) else { return nil }
  return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
}

func status(_ url: URL, ua: String?, range: String?) async -> String {
  var r = URLRequest(url: url, timeoutInterval: 20)
  if let ua = ua { r.setValue(ua, forHTTPHeaderField: "User-Agent") }
  if let range = range { r.setValue(range, forHTTPHeaderField: "Range") }
  // Only read headers + a little body
  guard let (bytes, resp) = try? await URLSession.shared.bytes(for: r) else { return "err" }
  var n = 0; do { for try await _ in bytes { n += 1; if n >= 2048 { break } } } catch {}
  return "\((resp as? HTTPURLResponse)?.statusCode ?? -1)"
}

func avPlay(_ url: URL, ua: String) async -> String {
  let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": ua]])
  let item = AVPlayerItem(asset: asset)
  let p = AVPlayer(playerItem: item); p.volume = 0; p.isMuted = true
  p.play()
  var failure: String?
  let obs = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: nil) { n in
    failure = (n.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError).map { "\($0.domain) \($0.code)" } }
  // Also seek to the middle partway through, like resuming / scrubbing does
  for i in 0..<24 {
    try? await Task.sleep(nanoseconds: 500_000_000)
    if item.status == .failed || failure != nil { break }
    if i == 12, item.duration.seconds.isFinite { await p.seek(to: CMTime(seconds: item.duration.seconds / 2, preferredTimescale: 600)); p.play() }
  }
  NotificationCenter.default.removeObserver(obs)
  let t = p.currentTime().seconds; p.pause()
  var s = "status=\(["unknown","ready","failed"][item.status.rawValue]) time=\(String(format: "%.1f", t))s of \(String(format: "%.0f", item.duration.seconds))s"
  if let e = item.error as NSError? {
    s += " error=\(e.domain) \(e.code)"
    if let u = e.userInfo[NSUnderlyingErrorKey] as? NSError { s += " ← \(u.domain) \(u.code)" }
  }
  if let f = failure { s += " failedToEnd=\(f)" }
  if let ev = item.errorLog()?.events.last { s += " lastHTTP=\(ev.errorStatusCode)" }
  return s
}

let arg = CommandLine.arguments.dropFirst().first ?? "https://www.youtube.com/watch?v=Pr_rbxivLbM"
let id = URLComponents(string: arg)?.queryItems?.first { $0.name == "v" }?.value ?? arg
let visitor = ((await player(id, clients[0], visitor: nil))?["responseContext"] as? [String: Any])?["visitorData"] as? String
print("video \(id), visitorData: \(visitor != nil)\n")

for c in clients {
  print("== \(c.label)")
  guard let j = await player(id, c, visitor: c.needsVisitor ? visitor : nil),
        let sd = j["streamingData"] as? [String: Any] else { print("   no streamingData"); continue }
  let all = ((sd["formats"] as? [[String: Any]]) ?? []) + ((sd["adaptiveFormats"] as? [[String: Any]]) ?? [])
  for itag in [18, 140] {
    guard let f = all.first(where: { $0["itag"] as? Int == itag }), let s = f["url"] as? String, let u = URL(string: s) else {
      print("   itag \(itag): not offered"); continue }
    let len = Int(f["contentLength"] as? String ?? "") ?? 0
    let mid = len / 2
    print("   itag \(itag) (\(len / 1_000_000) MB):")
    print("      ranges: 0-1023 \(await status(u, ua: c.ua, range: "bytes=0-1023")), mid \(await status(u, ua: c.ua, range: "bytes=\(mid)-\(mid + 1023)")), open 'bytes=0-' \(await status(u, ua: c.ua, range: "bytes=0-")), no range \(await status(u, ua: c.ua, range: nil)), default UA \(await status(u, ua: nil, range: "bytes=0-1023"))")
    print("      AVPlayer: \(await avPlay(u, ua: c.ua))")
  }
}
