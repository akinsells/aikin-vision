import UIKit

final class BridgeClient {
    static let base = "https://vision.smarternotharder.ai"
    static var key: String { UserDefaults.standard.string(forKey: "bridgeKey") ?? "" }
    static func postFrame(_ image: UIImage) {
        guard let jpg = image.jpegData(compressionQuality: 0.6) else { return }
        var req = URLRequest(url: URL(string: "\(base)/frame?key=\(key)")!)
        req.httpMethod = "POST"
        req.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        req.httpBody = jpg.base64EncodedData()
        URLSession.shared.dataTask(with: req).resume()
    }
    static func fetchFeed() async -> String {
        guard let url = URL(string: "\(base)/feed?key=\(key)"),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = obj["text"] as? String else { return "" }
        return text
    }
}
