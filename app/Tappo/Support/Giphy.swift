import AppKit

/// GIF search for "@gif" in the composer. The user's own GIPHY key lives
/// in a private file in Application Support, never in the repository; nothing is asked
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

    /// A file only the user can read, in Tappo's own folder. Not the
    /// Keychain: every rebuilt copy of the app is signed differently and
    /// the Keychain asked for the Mac password each time.
    private static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Tappo/giphy-key")
    }

    /// Read once and kept in memory; nothing is read until it is needed.
    private static var cached: String??

    static var key: String? {
        get {
            if let cached { return cached }
            let text = (try? String(contentsOf: file, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let value = (text?.isEmpty ?? true) ? nil : text
            cached = .some(value)
            return value
        }
        set {
            let value = newValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fm = FileManager.default
            if value.isEmpty {
                try? fm.removeItem(at: file)
                cached = .some(nil)
                return
            }
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Created with 0600 before the key is written into it.
            fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            try? Data(value.utf8).write(to: file)
            cached = .some(value)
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
