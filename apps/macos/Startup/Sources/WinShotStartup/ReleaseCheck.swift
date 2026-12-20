import Foundation

public enum ReleaseCheck {
    private static let tags = "macos-v"

    public static func newest(after current: String) async throws -> String? {
        struct Release: Decodable { let tag_name: String; let draft: Bool; let prerelease: Bool }
        let endpoint = URL(string: "https://api.github.com/repos/IsaiahCalvo/WinShot/releases?per_page=100")!
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 10
        let (bytes, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode([Release].self, from: bytes)
            .lazy.filter { !$0.draft && !$0.prerelease && $0.tag_name.hasPrefix(tags) }
            .map { String($0.tag_name.dropFirst(tags.count)) }
            .filter { $0.compare(current, options: .numeric) == .orderedDescending }
            .max { $0.compare($1, options: .numeric) == .orderedAscending }
    }

    public static func url(for version: String) -> URL {
        URL(string: "https://github.com/IsaiahCalvo/WinShot/releases/tag/")!.appendingPathComponent(tags + version)
    }
}
