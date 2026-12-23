import Foundation

public enum ReleaseCheck {
    public enum InstallChannel: String, Equatable {
        case direct
        case homebrew

        public var displayName: String {
            switch self {
            case .direct: "Direct download (GitHub Releases)"
            case .homebrew: "Homebrew Cask"
            }
        }

        public static func detect(bundleURL: URL = Bundle.main.bundleURL) -> Self {
            let resolved = bundleURL.resolvingSymlinksInPath().path
            if resolved.contains("/Caskroom/winshot-x/") { return .homebrew }
            return .direct
        }
    }

    public struct UpdateHandoff: Equatable {
        public let version: String
        public let channel: InstallChannel
        public let actionTitle: String
        public let detail: String
        public let url: URL
    }

    private static let tags = "macos-v"

    public static func newest(
        after current: String,
        transport: ((URLRequest) async throws -> (Data, URLResponse))? = nil
    ) async throws -> String? {
        let endpoint = URL(string: "https://api.github.com/repos/IsaiahCalvo/WinShot/releases?per_page=100")!
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 10
        let fetch = transport ?? { try await URLSession.shared.data(for: $0) }
        let (bytes, response) = try await fetch(request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try parseNewest(from: bytes, after: current)
    }

    public static func parseNewest(from bytes: Data, after current: String) throws -> String? {
        struct Release: Decodable { let tag_name: String; let draft: Bool; let prerelease: Bool }
        return try JSONDecoder().decode([Release].self, from: bytes)
            .lazy.filter { !$0.draft && !$0.prerelease && $0.tag_name.hasPrefix(tags) }
            .map { String($0.tag_name.dropFirst(tags.count)) }
            .filter { $0.compare(current, options: .numeric) == .orderedDescending }
            .max { $0.compare($1, options: .numeric) == .orderedAscending }
    }

    public static func url(for version: String) -> URL {
        URL(string: "https://github.com/IsaiahCalvo/WinShot/releases/tag/")!.appendingPathComponent(tags + version)
    }

    public static func handoff(for version: String, channel: InstallChannel = .detect()) -> UpdateHandoff {
        let releaseURL = url(for: version)
        switch channel {
        case .direct:
            return UpdateHandoff(
                version: version,
                channel: .direct,
                actionTitle: "View release",
                detail: "Download WinShot X \(version) from GitHub Releases.",
                url: releaseURL
            )
        case .homebrew:
            return UpdateHandoff(
                version: version,
                channel: .homebrew,
                actionTitle: "View Homebrew release",
                detail: "Run brew upgrade --cask winshot-x or open the macos-v\(version) release.",
                url: releaseURL
            )
        }
    }
}
