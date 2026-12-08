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

  /// POST a JPEG frame to the bridge. Fire and forget.
  static func postFrame(_ image: UIImage) {
    guard !bridgeKey.isEmpty, let url = url(path: "/frame"),
      let data = image.jpegData(compressionQuality: 0.6)
    else { return }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
    request.httpBody = data
    request.timeoutInterval = 10
    URLSession.shared.dataTask(with: request).resume()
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
