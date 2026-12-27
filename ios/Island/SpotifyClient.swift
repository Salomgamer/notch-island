import UIKit

/// Owns the Spotify session inside the app. Refresh tokens rotate, so only one
/// side may refresh them; the page hands its tokens over and just gets updates.
@MainActor
final class SpotifyClient {
    struct Song: Equatable { var id, title, artist, image, url: String }
    private struct Grant: Codable { var gid, cid, access, refresh: String; var expires: Date }
    private struct SignedOut: Error {}

    private(set) var song: Song?
    private(set) var art: UIImage?
    var onUpdate: (([String: Any]) -> Void)?

    private var last: [String: Any]?
    private var loop: Task<Void, Never>?
    private var refreshing: Task<Void, Error>?
    private var grant: Grant? {
        didSet { UserDefaults.standard.set(grant.flatMap { try? JSONEncoder().encode($0) }, forKey: "spotify") }
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: "spotify") {
            grant = try? JSONDecoder().decode(Grant.self, from: data)
        }
    }

    /// Called with whatever the page has stored. An unknown `gid` is a new sign-in.
    func adopt(_ message: [String: Any]) {
        guard let refresh = message["refresh"] as? String, let cid = message["cid"] as? String else {
            pause()
            grant = nil; song = nil; art = nil; last = nil
            return
        }
        let gid = message["gid"] as? String ?? ""
        if grant?.gid != gid {
            pause()
            song = nil; art = nil; last = nil
            grant = Grant(gid: gid, cid: cid, access: message["access"] as? String ?? "", refresh: refresh,
                          expires: Date(timeIntervalSince1970: (message["exp"] as? Double ?? 0) / 1000))
        }
        if let last { onUpdate?(last) }
        resume()
    }

    func resume() {
        guard loop == nil, grant != nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let wait = await self?.poll() else { break }
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
            if !Task.isCancelled { self?.loop = nil }
        }
    }

    func pause() { loop?.cancel(); loop = nil }

    /// Returns seconds until the next poll, or nil to stop.
    private func poll() async -> Double? {
        guard let current = grant else { return nil }
        do {
            if Date() >= current.expires { try await refresh() }
            guard let access = grant?.access else { return nil }
            var request = URLRequest(url: URL(string: "https://api.spotify.com/v1/me/player/currently-playing?additional_types=track,episode")!)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            if Task.isCancelled { return nil }
            let http = response as? HTTPURLResponse
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            switch http?.statusCode ?? 0 {
            case 200:
                await show(json.flatMap(Self.parse))
                return 10
            case 204:
                await show(nil)
                return 10
            case 401:
                grant?.expires = .distantPast
                return 10
            case 429:
                let quota = String(decoding: data, as: UTF8.self).contains("QUOTA_EXCEEDED")
                let retry = Double(http?.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 30
                if quota { fail("Spotify usage limit reached. Trying again later.") }
                return max(quota ? 900 : 10, retry)
            case let code:
                let text = (json?["error"] as? [String: Any])?["message"] as? String
                fail("Spotify said: \(text ?? String(code))")
                return 60
            }
        } catch is SignedOut {
            grant = nil; song = nil; art = nil
            send(["state": "out"])
            return nil
        } catch {
            return Task.isCancelled ? nil : 10 // offline: keep what is on screen
        }
    }

    private func refresh() async throws {
        if let refreshing { return try await refreshing.value }
        // Separate task: cancelling the poll must not lose a rotated token.
        let task = Task { [weak self] in
            guard let self, let old = self.grant else { return }
            var form = URLComponents()
            form.queryItems = [.init(name: "grant_type", value: "refresh_token"),
                               .init(name: "refresh_token", value: old.refresh),
                               .init(name: "client_id", value: old.cid)]
            var request = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard self.grant?.gid == old.gid else { return }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 400 || code == 401 { throw SignedOut() }
            guard code == 200, let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let access = json["access_token"] as? String else { throw URLError(.badServerResponse) }
            self.grant?.access = access
            if let next = json["refresh_token"] as? String { self.grant?.refresh = next }
            self.grant?.expires = Date().addingTimeInterval((json["expires_in"] as? Double ?? 3600) - 60)
        }
        refreshing = task
        defer { refreshing = nil }
        try await task.value
    }

    private static func parse(_ json: [String: Any]) -> Song? {
        guard json["is_playing"] as? Bool == true, let item = json["item"] as? [String: Any] else { return nil }
        let artists = (item["artists"] as? [[String: Any]])?.compactMap { $0["name"] as? String }.joined(separator: ", ")
        let show = (item["show"] as? [String: Any])?["name"] as? String
        let images = (item["album"] as? [String: Any] ?? item)["images"] as? [[String: Any]]
        return Song(id: item["uri"] as? String ?? "", title: item["name"] as? String ?? "", artist: artists ?? show ?? "",
                    image: images?.first?["url"] as? String ?? "",
                    url: (item["external_urls"] as? [String: Any])?["spotify"] as? String ?? "")
    }

    private func show(_ next: Song?) async {
        let changed = next?.image != song?.image
        song = next
        if let next {
            send(["state": "song", "id": next.id, "title": next.title, "artist": next.artist, "img": next.image, "url": next.url])
        } else {
            send(["state": "none"])
        }
        guard changed || (art == nil && next != nil) else { return }
        art = nil
        guard let next, let url = URL(string: next.image), let (data, _) = try? await URLSession.shared.data(from: url) else { return }
        if song?.image == next.image { art = UIImage(data: data) }
    }

    private func fail(_ text: String) {
        song = nil; art = nil
        send(["state": "error", "msg": String(text.prefix(150))])
    }

    private func send(_ message: [String: Any]) { last = message; onUpdate?(message) }
}
