import Foundation

/// Play history (v1.8.20): what was played, kept apart from
/// downloaded files. The local page used to scan the whole
/// Downloads folder, so half-downloaded task payloads showed
/// up as "local videos" and there was no real history list —
/// only resume positions in UserDefaults. History records
/// live here; deleting a record never deletes a file, and
/// deleting a file clears its record (TaskStore).
struct PlayHistoryEntry: Codable, Identifiable, Equatable {
    var urlString: String
    var title: String
    var isLocal: Bool
    var lastPlayed: Date
    var position: Double
    var id: String { urlString }
    var url: URL? { URL(string: urlString) }
}

enum PlayHistory {
    private static let key = "playbox.playHistory.v1"
    private static let limit = 100

    static func all() -> [PlayHistoryEntry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let entries = try? JSONDecoder().decode(
                [PlayHistoryEntry].self, from: data)
        else { return [] }
        return entries.sorted { $0.lastPlayed > $1.lastPlayed }
    }

    static func record(url: URL, title: String, position: Double) {
        // UI tests share one container; don't pollute history
        // with the sample clip (mock seeding writes directly).
        guard !ProcessInfo.processInfo.arguments.contains(
            where: { $0.hasPrefix("--uitest") }) else { return }
        var entries = all().filter { $0.urlString != url.absoluteString }
        entries.insert(PlayHistoryEntry(
            urlString: url.absoluteString,
            title: title.isEmpty ? url.lastPathComponent : title,
            isLocal: url.isFileURL,
            lastPlayed: Date(),
            position: position), at: 0)
        save(Array(entries.prefix(limit)))
    }

    static func remove(urlString: String) {
        save(all().filter { $0.urlString != urlString })
        UserDefaults.standard.removeObject(
            forKey: "playbox.resume." + urlString)
    }

    static func remove(urls: [URL]) {
        let gone = Set(urls.map(\.absoluteString))
        save(all().filter { !gone.contains($0.urlString) })
    }

    static func clear() {
        for entry in all() {
            UserDefaults.standard.removeObject(
                forKey: "playbox.resume." + entry.urlString)
        }
        UserDefaults.standard.removeObject(forKey: key)
    }

    /// UI-test seed: one history entry pointing at a mock file.
    static func seedMock(url: URL, title: String) {
        save([PlayHistoryEntry(
            urlString: url.absoluteString, title: title,
            isLocal: true, lastPlayed: Date(), position: 42)])
    }

    private static func save(_ entries: [PlayHistoryEntry]) {
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
