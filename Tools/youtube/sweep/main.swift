// Diagnostic: which InnerTube clients currently return playable, un-ciphered streams?
import Foundation

struct C { let name, version, ua: String; let extra: [String: Any] }
let clients: [C] = [
  C(name: "IOS", version: "20.10.4", ua: "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
    extra: ["deviceMake": "Apple", "deviceModel": "iPhone16,2", "osName": "iPhone", "osVersion": "18.3.2.22D82"]),
  C(name: "ANDROID_VR", version: "1.62.27", ua: "com.google.android.apps.youtube.vr.oculus/1.62.27 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
    extra: ["deviceMake": "Oculus", "deviceModel": "Quest 3", "androidSdkVersion": 32, "osName": "Android", "osVersion": "12L"]),
  C(name: "ANDROID_VR", version: "1.65.10", ua: "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
    extra: ["deviceMake": "Oculus", "deviceModel": "Quest 3", "androidSdkVersion": 32, "osName": "Android", "osVersion": "12L"]),
  C(name: "ANDROID", version: "20.10.38", ua: "com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip",
    extra: ["androidSdkVersion": 30, "osName": "Android", "osVersion": "11"]),
  C(name: "ANDROID", version: "20.10.38", ua: "com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip",
    extra: ["osName": "Android", "osVersion": "11"]),  // "sdkless" variant
  C(name: "TVHTML5", version: "7.20250923.13.00", ua: "Mozilla/5.0 (ChromiumStylePlatform) Cobalt/Version", extra: [:]),
  C(name: "TVHTML5_SIMPLY", version: "1.0", ua: "Mozilla/5.0 (ChromiumStylePlatform) Cobalt/Version", extra: [:]),
  C(name: "WEB_EMBEDDED_PLAYER", version: "1.20250923.21.00", ua: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", extra: [:]),
  C(name: "MWEB", version: "2.20250925.01.00", ua: "Mozilla/5.0 (iPad; CPU OS 16_7_10 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1,gzip(gfe)", extra: [:]),
]

func get(_ url: URL, ua: String, range: Bool) async -> (Int, String) {
  var r = URLRequest(url: url, timeoutInterval: 20)
  r.setValue(ua, forHTTPHeaderField: "User-Agent")
  if range { r.setValue("bytes=0-1023", forHTTPHeaderField: "Range") }
  guard let (d, resp) = try? await URLSession.shared.data(for: r) else { return (-1, "") }
  return ((resp as? HTTPURLResponse)?.statusCode ?? -1, String(decoding: d, as: UTF8.self))
}
func firstURI(_ text: String, base: URL) -> URL? {
  text.split(separator: "\n").map(String.init).first { !$0.hasPrefix("#") && !$0.isEmpty }
    .flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }
}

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
  guard let (d, resp) = try? await URLSession.shared.data(for: r) else { print("    request failed"); return nil }
  let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
  guard code == 200, let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { print("    HTTP \(code)"); return nil }
  return j
}

func test(_ id: String, _ c: C, visitor: String?) async -> String? {
  print("\(c.name) \(c.version)\(c.extra["androidSdkVersion"] == nil && c.name == "ANDROID" ? " (sdkless)" : "")\(visitor == nil ? "" : " +visitor"):")
  guard let j = await player(id, c, visitor: visitor) else { return nil }
  let newVisitor = (j["responseContext"] as? [String: Any])?["visitorData"] as? String
  let ps = j["playabilityStatus"] as? [String: Any]
  let status = ps?["status"] as? String ?? "?"
  print("    playability: \(status)\(ps?["reason"].map { " — \($0)" } ?? "")")
  guard let sd = j["streamingData"] as? [String: Any] else { return newVisitor }
  let f = (sd["formats"] as? [[String: Any]]) ?? [], a = (sd["adaptiveFormats"] as? [[String: Any]]) ?? []
  let direct = (f + a).filter { $0["url"] != nil }, ciphered = (f + a).count - direct.count
  print("    hls: \(sd["hlsManifestUrl"] != nil), muxed: \(f.count), adaptive: \(a.count), direct urls: \(direct.count), ciphered: \(ciphered), serverAbr: \(sd["serverAbrStreamingUrl"] != nil)")
  if let h = sd["hlsManifestUrl"] as? String, let u = URL(string: h) {
    let (s1, t1) = await get(u, ua: c.ua, range: false); var line = "    hls master \(s1)"
    if s1 == 200, let v = firstURI(t1, base: u) {
      let (s2, t2) = await get(v, ua: c.ua, range: false); line += ", variant \(s2)"
      if s2 == 200, let seg = firstURI(t2, base: v) { line += ", segment \((await get(seg, ua: c.ua, range: true)).0)" }
    }
    print(line)
  }
  for fmt in direct.prefix(3) {
    if let s = fmt["url"] as? String, let u = URL(string: s) {
      let mime = (fmt["mimeType"] as? String ?? "").split(separator: ";").first ?? ""
      print("    itag \(fmt["itag"] ?? "?") \(mime): \((await get(u, ua: c.ua, range: true)).0)")
    }
  }
  return newVisitor
}

let arg = CommandLine.arguments.dropFirst().first ?? "https://www.youtube.com/watch?v=Pr_rbxivLbM"
let id = URLComponents(string: arg)?.queryItems?.first { $0.name == "v" }?.value ?? arg
print("video \(id)\n")
var visitor: String?
for c in clients { if let v = await test(id, c, visitor: nil), visitor == nil { visitor = v } }
if let v = visitor {
  print("\n--- retrying with visitorData from YouTube ---")
  for c in clients { _ = await test(id, c, visitor: v) }
}
