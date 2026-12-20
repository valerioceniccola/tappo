import AppKit
import Security

/// GIF search for "@gif" in the composer. The user's own GIPHY key lives
/// in the Keychain, never in the app or the repository; nothing is asked
/// of GIPHY until "@gif" is typed.
enum Giphy {
    struct Gif: Identifiable, Hashable {
        let id: String
        let title: String
        /// Small animated preview for the panel.
        let preview: URL
        /// The MP4 that is sent, as WhatsApp sends GIFs.
        let mp4: URL
        let width: CGFloat
        let height: CGFloat
    }

    // MARK: - Key

    private static let service = "com.valerioceniccola.tappo.giphy"

    static var key: String? {
        get {
            let query: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword, kSecAttrService: service,
                kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne,
            ]
            var item: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
                  let data = item as? Data, let text = String(data: data, encoding: .utf8),
                  !text.isEmpty else { return nil }
            return text
        }
        set {
            let base: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
            SecItemDelete(base as CFDictionary)
            let value = newValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !value.isEmpty else { return }
            var add = base
            add[kSecValueData] = Data(value.utf8)
            add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    // MARK: - Search

    /// No cookies or cache on disk: only the request itself.
    static let session = URLSession(configuration: {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.urlCache = URLCache(memoryCapacity: 8 << 20, diskCapacity: 0)
        c.timeoutIntervalForRequest = 15
        return c
    }())

    enum Failure: Error { case noKey, badKey, network }

    /// Trending GIFs when the query is empty.
    static func search(_ query: String) async throws -> [Gif] {
        guard let key else { throw Failure.noKey }
        let q = query.trimmingCharacters(in: .whitespaces)
        var parts = URLComponents(string: q.isEmpty ? "https://api.giphy.com/v1/gifs/trending" : "https://api.giphy.com/v1/gifs/search")!
        parts.queryItems = [
            URLQueryItem(name: "api_key", value: key),
            URLQueryItem(name: "limit", value: "24"),
            URLQueryItem(name: "rating", value: "pg-13"),
            URLQueryItem(name: "lang", value: "it"),
            URLQueryItem(name: "bundle", value: "messaging_non_clips"),
        ] + (q.isEmpty ? [] : [URLQueryItem(name: "q", value: q)])
        let (data, response) = try await session.data(from: parts.url!)
        if let http = response as? HTTPURLResponse, http.statusCode == 401 || http.statusCode == 403 { throw Failure.badKey }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["data"] as? [[String: Any]] else { throw Failure.network }
        return items.compactMap { item in
            guard let id = item["id"] as? String, let images = item["images"] as? [String: Any] else { return nil }
            func rendition(_ name: String) -> [String: Any]? { images[name] as? [String: Any] }
            let small = rendition("fixed_height_small") ?? rendition("fixed_height")
            guard let preview = (small?["url"] as? String).flatMap(URL.init(string:)),
                  let mp4 = ((rendition("original")?["mp4"] as? String) ?? (rendition("fixed_height")?["mp4"] as? String))
                    .flatMap(URL.init(string:)) else { return nil }
            let w = CGFloat(Double(small?["width"] as? String ?? "") ?? 100)
            let h = CGFloat(Double(small?["height"] as? String ?? "") ?? 100)
            return Gif(id: id, title: item["title"] as? String ?? "GIF", preview: preview, mp4: mp4, width: w, height: h)
        }
    }

    /// Downloads the MP4 and makes it a WhatsApp GIF (looping, silent).
    static func outgoing(_ gif: Gif) async -> OutgoingMedia? {
        guard let (data, _) = try? await session.data(from: gif.mp4) else { return nil }
        let file = Attachments.folder.appendingPathComponent("giphy-\(gif.id).mp4")
        guard (try? data.write(to: file)) != nil,
              var media = await Attachments.prepare(file, caption: nil), media.kind == .video else { return nil }
        media.gif = true
        return media
    }
}
