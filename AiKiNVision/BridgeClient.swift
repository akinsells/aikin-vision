import Foundation
import UIKit

/// Talks to the AiKiN vision bridge running on VENGEANCE.
/// The bridge key is never compiled in: Akin pastes it once in Settings
/// and it is stored in UserDefaults on the phone only.
enum BridgeClient {
  static var baseURLString: String {
    let stored = UserDefaults.standard.string(forKey: "bridgeBase") ?? ""
    return stored.isEmpty ? "https://vision.smarternotharder.ai" : stored
  }

  static var bridgeKey: String {
    UserDefaults.standard.string(forKey: "bridgeKey") ?? ""
  }

  private static func url(path: String) -> URL? {
    var components = URLComponents(string: baseURLString + path)
    components?.queryItems = [URLQueryItem(name: "key", value: bridgeKey)]
    return components?.url
  }

  /// Lock-protected holder for a background-task identifier, so the
  /// expiration handler and the URLSession completion (both off the main
  /// actor) can end the task without capturing a mutable var — that
  /// capture was a Swift 6 "sending 'taskID' risks causing data races"
  /// error in run #38. Ending hops back to the main actor, where
  /// UIApplication lives.
  private final class BackgroundTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    func set(_ id: UIBackgroundTaskIdentifier) {
      lock.lock()
      identifier = id
      lock.unlock()
    }

    func end() {
      lock.lock()
      let id = identifier
      identifier = .invalid
      lock.unlock()
      guard id != .invalid else { return }
      Task { @MainActor in
        UIApplication.shared.endBackgroundTask(id)
      }
    }
  }

  /// POST a JPEG frame to the bridge. Fire and forget, but wrapped in a
  /// background task assertion so the upload completes even if the app
  /// has just been backgrounded.
  @MainActor
  static func postFrame(_ image: UIImage) {
    guard !bridgeKey.isEmpty, let url = url(path: "/frame"),
      let data = image.jpegData(compressionQuality: 0.6)
    else { return }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
    request.httpBody = data
    request.timeoutInterval = 10
    let box = BackgroundTaskBox()
    let taskID = UIApplication.shared.beginBackgroundTask(withName: "frame-upload") {
      box.end()
    }
    box.set(taskID)
    URLSession.shared.dataTask(with: request) { _, _, _ in
      box.end()
    }.resume()
  }

  /// POST one spoken utterance (16 kHz mono WAV) to the bridge.
  static func postAudio(_ wav: Data) async -> Bool {
    guard !bridgeKey.isEmpty, let url = url(path: "/audio") else { return false }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
    request.httpBody = wav
    request.timeoutInterval = 20
    do {
      let (_, response) = try await URLSession.shared.data(for: request)
      return (response as? HTTPURLResponse)?.statusCode == 200
    } catch {
      return false
    }
  }

  struct Reply: Decodable {
    var id: Double?
    var ts: Double?
    var text: String?
    var audio_ts: Double?
  }

  /// GET the latest spoken reply (text plus whether audio is attached).
  static func fetchReply() async -> Reply? {
    guard !bridgeKey.isEmpty, let url = url(path: "/reply") else { return nil }
    do {
      let (data, _) = try await URLSession.shared.data(from: url)
      return try JSONDecoder().decode(Reply.self, from: data)
    } catch {
      return nil
    }
  }

  /// GET the latest reply audio (MP3).
  static func fetchReplyAudio() async -> Data? {
    guard !bridgeKey.isEmpty, let url = url(path: "/reply.mp3") else { return nil }
    do {
      let (data, response) = try await URLSession.shared.data(from: url)
      guard (response as? HTTPURLResponse)?.statusCode == 200, data.count > 1000 else {
        return nil
      }
      return data
    } catch {
      return nil
    }
  }

  struct Feed: Decodable {
    var ts: Double?
    var text: String?
    var image: String?
  }

  /// GET the latest lens message from the bridge.
  static func fetchFeed() async -> Feed? {
    guard !bridgeKey.isEmpty, let url = url(path: "/feed") else { return nil }
    do {
      let (data, _) = try await URLSession.shared.data(from: url)
      return try JSONDecoder().decode(Feed.self, from: data)
    } catch {
      return nil
    }
  }

  /// GET bridge status; returns latest frame age in seconds if reachable.
  static func fetchStatus() async -> Double? {
    guard !bridgeKey.isEmpty, let url = url(path: "/status") else { return nil }
    struct Status: Decodable { var latest_frame_age_s: Double? }
    do {
      let (data, _) = try await URLSession.shared.data(from: url)
      return try JSONDecoder().decode(Status.self, from: data).latest_frame_age_s
    } catch {
      return nil
    }
  }
}
