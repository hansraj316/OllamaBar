import Foundation

/// A published GitHub release, as `GET /repos/{owner}/{repo}/releases/latest` returns it.
struct ReleaseInfo: Decodable, Equatable {
    let tagName: String
    let htmlURL: URL
    var draft: Bool = false
    var prerelease: Bool = false

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name", htmlURL = "html_url", draft, prerelease
    }

    init(tagName: String, htmlURL: URL, draft: Bool = false, prerelease: Bool = false) {
        self.tagName = tagName
        self.htmlURL = htmlURL
        self.draft = draft
        self.prerelease = prerelease
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tagName    = try c.decode(String.self, forKey: .tagName)
        htmlURL    = try c.decode(URL.self, forKey: .htmlURL)
        draft      = (try? c.decodeIfPresent(Bool.self, forKey: .draft)) ?? false
        prerelease = (try? c.decodeIfPresent(Bool.self, forKey: .prerelease)) ?? false
    }

    /// The tag without its leading `v`: `v4.0.1` → `4.0.1`.
    var version: String { tagName.hasPrefix("v") ? String(tagName.dropFirst()) : tagName }
}

/// Asks GitHub once a day whether a newer OllamaBar has been released. It only reads the public
/// releases API: nothing about the user or their usage is sent.
enum UpdateChecker {
    static let latestReleaseURL = URL(string: "https://api.github.com/repos/hansraj316/OllamaBar/releases/latest")!
    static let interval: Duration = .seconds(24 * 60 * 60)

    /// Numeric parts of a version: `v4.0.1-beta.2` → [4, 0, 1]. Empty for `dev` builds.
    static func components(_ version: String) -> [Int] {
        var text = version.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        let core = text.split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
        var parts: [Int] = []
        for piece in core.split(separator: ".") {
            guard let number = Int(piece) else { break }
            parts.append(number)
        }
        return parts
    }

    /// True when `candidate` is a later version than `current`. `4.1` equals `4.1.0`.
    /// A build with no version number (`dev`) never asks to update.
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let new = components(candidate), old = components(current)
        guard !new.isEmpty, !old.isEmpty else { return false }
        for i in 0..<max(new.count, old.count) {
            let a = i < new.count ? new[i] : 0
            let b = i < old.count ? old[i] : 0
            if a != b { return a > b }
        }
        return false
    }

    /// The release in `data` if it is a published, stable version newer than `currentVersion`.
    static func update(from data: Data, currentVersion: String) -> ReleaseInfo? {
        guard let release = try? JSONDecoder().decode(ReleaseInfo.self, from: data),
              !release.draft, !release.prerelease,
              isNewer(release.version, than: currentVersion) else { return nil }
        return release
    }

    /// Fetches the latest release. `nil` when offline, rate-limited or nothing newer exists.
    static func check(currentVersion: String, session: URLSession = .shared) async -> ReleaseInfo? {
        var request = URLRequest(url: latestReleaseURL, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("OllamaBar/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return update(from: data, currentVersion: currentVersion)
    }
}
