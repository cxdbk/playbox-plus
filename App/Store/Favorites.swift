import Foundation
import SwiftUI
import UIKit

/// 我的收藏: magnet/ed2k/http links from the parse preview
/// and shows/episodes from 视频源 detail, in one list.
///
/// A favorite is a self-contained snapshot (poster, lines,
/// episode URLs), so it still opens/plays after the source
/// list changes or the source is removed; placeholder
/// episode URLs (huangguo://, htmlpage://, tokendetail://)
/// resolve at play time exactly like SourceDetailView does.
/// Deleting a favorite never touches downloads or history.
struct FavoriteItem: Codable, Identifiable, Equatable, Hashable {
    enum Kind: String, Codable {
        /// magnet / ed2k / http link from 解析预览.
        case link
        /// 视频源 show, or one episode of it when
        /// `episodeURL` is set.
        case source
    }

    /// Dedup key: link hash (or raw link), or
    /// sourceID+vodID (+episode URL for episode favorites).
    var id: String
    var kind: Kind
    var title: String
    var subtitle: String
    /// Poster URL for source favorites; empty for links.
    var poster: String
    /// The favorited link (kind == .link).
    var link: String?
    var infoHash: String?
    var totalSize: Int64?
    // Source snapshot (kind == .source).
    var sourceID: UUID?
    var sourceName: String?
    var vodID: String?
    var sourceKind: String?
    var typeName: String?
    var year: String?
    var area: String?
    var remarks: String?
    var intro: String?
    var lines: [FavoriteLine]
    /// Set only for episode favorites: tap plays this
    /// episode directly instead of opening the detail page.
    var episodeName: String?
    var episodeURL: String?
    var createdAt: Date

    var isEpisode: Bool { episodeURL != nil }

    /// Rebuild the detail-page model from the snapshot.
    var sourceVideo: SourceVideo? {
        guard kind == .source else { return nil }
        return SourceVideo(
            sourceID: sourceID ?? UUID(),
            sourceName: sourceName ?? "",
            vodID: vodID ?? "",
            title: title,
            poster: poster,
            remarks: remarks ?? "",
            year: year ?? "",
            area: area ?? "",
            typeName: typeName ?? "",
            intro: intro ?? "",
            lines: lines.map { line in
                PlayLine(name: line.name, episodes: line.episodes.map {
                    Episode(name: $0.name, url: $0.url)
                })
            },
            sourceKind: sourceKind ?? "")
    }

    /// Favorite a magnet/ed2k/http link. Magnet links are
    /// parsed for hash/name/size defaults, and dedup by
    /// infohash, so the same torrent with different
    /// trackers or display name is one favorite.
    static func link(_ rawLink: String,
                     title: String? = nil,
                     infoHash: String? = nil,
                     totalSize: Int64? = nil,
                     createdAt: Date = Date()) -> FavoriteItem {
        let link = rawLink.trimmingCharacters(
            in: .whitespacesAndNewlines)
        var hash = infoHash?.lowercased()
        var name = title
        var size = totalSize
        let lower = link.lowercased()
        if lower.hasPrefix("magnet:"),
           let magnet = try? MagnetLinkParser.parse(link) {
            hash = hash ?? magnet.primaryInfoHash
            name = name ?? magnet.displayName
            size = size ?? magnet.exactLength
        }
        let kindLabel = lower.hasPrefix("magnet:")
            ? "磁力链接"
            : (lower.hasPrefix("ed2k://") ? "ed2k 链接" : "HTTP 链接")
        var subtitle = kindLabel
        if let size {
            subtitle += " · " + PBFormat.bytes(size)
        }
        let fallbackTitle = hash.map { "未命名（\($0.prefix(8))…）" }
            ?? URL(string: link)?.lastPathComponent
            ?? link
        return FavoriteItem(
            id: hash.map { "link:hash:\($0)" } ?? "link:\(link)",
            kind: .link,
            title: (name?.isEmpty == false) ? name! : fallbackTitle,
            subtitle: subtitle,
            poster: "",
            link: link,
            infoHash: hash,
            totalSize: size,
            lines: [],
            createdAt: createdAt)
    }

    /// Favorite a whole show (episode == nil) or one
    /// episode of it, snapshotting poster + play lines.
    static func source(_ video: SourceVideo,
                       episode: Episode? = nil,
                       createdAt: Date = Date()) -> FavoriteItem {
        var id = "source:\(video.sourceID.uuidString)-\(video.vodID)"
        if let episode { id += ":ep:\(episode.url)" }
        let subtitle = [video.sourceName, video.typeName,
                        video.year, video.remarks]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        return FavoriteItem(
            id: id,
            kind: .source,
            title: video.title,
            subtitle: subtitle,
            poster: video.poster,
            sourceID: video.sourceID,
            sourceName: video.sourceName,
            vodID: video.vodID,
            sourceKind: video.sourceKind,
            typeName: video.typeName,
            year: video.year,
            area: video.area,
            remarks: video.remarks,
            intro: video.intro,
            lines: video.lines.map { line in
                FavoriteLine(name: line.name, episodes: line.episodes.map {
                    FavoriteEpisode(name: $0.name, url: $0.url)
                })
            },
            episodeName: episode?.name,
            episodeURL: episode?.url,
            createdAt: createdAt)
    }
}

struct FavoriteLine: Codable, Equatable, Hashable {
    var name: String
    var episodes: [FavoriteEpisode]
}

struct FavoriteEpisode: Codable, Equatable, Hashable {
    var name: String
    var url: String
}

/// Favorites store: JSON in UserDefaults (same pattern as
/// PlayHistory), newest first, dedup by `FavoriteItem.id`.
@MainActor
final class FavoritesStore: ObservableObject {
    static let shared = FavoritesStore()

    @Published private(set) var items: [FavoriteItem] = []

    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard,
         key: String = "playbox.favorites.v1") {
        self.defaults = defaults
        self.key = key
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode(
               [FavoriteItem].self, from: data) {
            items = decoded
        }
    }

    func contains(id: String) -> Bool {
        items.contains { $0.id == id }
    }

    func contains(_ item: FavoriteItem) -> Bool {
        contains(id: item.id)
    }

    /// Add, or replace + move to front when already
    /// favorited (fresh title/poster/lines win).
    /// Returns true when the favorite is new.
    @discardableResult
    func add(_ item: FavoriteItem) -> Bool {
        let isNew = !contains(item)
        items.removeAll { $0.id == item.id }
        items.insert(item, at: 0)
        persist()
        return isNew
    }

    /// Update a stored snapshot in place (no reorder),
    /// e.g. detail lines arriving after favoriting.
    /// No-op when not favorited.
    func refresh(_ item: FavoriteItem) {
        guard let index = items.firstIndex(
            where: { $0.id == item.id }) else { return }
        var updated = item
        updated.createdAt = items[index].createdAt
        items[index] = updated
        persist()
    }

    /// Returns true when now favorited.
    @discardableResult
    func toggle(_ item: FavoriteItem) -> Bool {
        if contains(item) {
            remove(id: item.id)
            return false
        }
        add(item)
        return true
    }

    func remove(id: String) {
        items.removeAll { $0.id == id }
        persist()
    }

    func remove(_ item: FavoriteItem) {
        remove(id: item.id)
    }

    func clear() {
        items = []
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            defaults.set(data, forKey: key)
        }
    }
}

// MARK: - Favorites list

/// 我的收藏 page: poster thumbnails for shows/episodes,
/// icon tiles for links. Tap a show to open its detail
/// page, an episode to play it, a link to reopen it in
/// the 首页 parse preview. Swipe / long-press to delete.
/// Generic over the host tab's route type: tapping a
/// show pushes a value route (built by the host) so
/// 首页/我的 stacks stay homogeneous and restorable.
struct FavoritesView<Route: Hashable>: View {
    let sourceRoute: (SourceVideo) -> Route

    init(sourceRoute: @escaping (SourceVideo) -> Route) {
        self.sourceRoute = sourceRoute
    }

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var favorites = FavoritesStore.shared
    // Theme-dependent row fill: observe the store so a
    // switch restyles in place (see Theme.swift).
    @ObservedObject private var themeStore = PBThemeStore.shared
    @State private var toast: PBToast?
    @State private var playing: FavoritePlayback?
    @State private var resolvingID: String?
    @State private var onlineItem: FavoriteItem?

    private var sourceItems: [FavoriteItem] {
        favorites.items.filter { $0.kind == .source }
    }
    private var linkItems: [FavoriteItem] {
        favorites.items.filter { $0.kind == .link }
    }

    var body: some View {
        Group {
            if favorites.items.isEmpty {
                emptyState
            } else {
                list
            }
        }
        .pbToast($toast)
        .pbGlassBackground()
        .navigationTitle("我的收藏")
        .pbGlassBar(.navigationBar)
        .toolbar {
            if !favorites.items.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    EditButton()
                        .accessibilityIdentifier("favorites-edit")
                }
            }
        }
        .fullScreenCover(item: $playing) { playback in
            makePlayer(playback)
        }
        // 收藏磁链点开是在线播放界面 (2026-12-31):
        // parse preview + 云播/本地流 actions in a
        // sheet here, not a jump back to 首页.
        .sheet(item: $onlineItem) { item in
            NavigationStack {
                ScrollView {
                    ParseSectionView(
                        initialText: item.link ?? "",
                        onLeave: { onlineItem = nil })
                        .padding(16)
                }
                .pbGlassBackground()
                .navigationTitle("在线播放")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(
                        placement: .cancellationAction) {
                        Button("关闭") {
                            onlineItem = nil
                        }
                    }
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "star")
                .font(.largeTitle)
                .foregroundStyle(PBTheme.accent)
            Text("还没有收藏").font(.headline)
            Text("在视频源详情页点「收藏」，或在磁链解析预览里点「收藏」，就会出现在这里。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .pbCard()
        .padding(16)
        .padding(.bottom, PBLayout.tabClearance)
        .pbContentWidth(PBLayout.column)
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityIdentifier("favorites-empty")
    }

    private var list: some View {
        List {
            if !sourceItems.isEmpty {
                Section("视频源剧集（\(sourceItems.count)）") {
                    ForEach(sourceItems) { item in
                        sourceRow(item)
                    }
                    .onDelete { delete($0, from: sourceItems) }
                }
            }
            if !linkItems.isEmpty {
                Section("磁力与链接（\(linkItems.count)）") {
                    ForEach(linkItems) { item in
                        linkRow(item)
                    }
                    .onDelete { delete($0, from: linkItems) }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom) {
            Color.clear.frame(height: PBLayout.tabClearance)
        }
        .listRowBackground(themeStore.rowFill)
        .listRowSeparatorTint(themeStore.isLight
                ? Color.black.opacity(0.12)
                : Color.white.opacity(0.12))
        .pbContentWidth(PBLayout.column)
        .accessibilityIdentifier("favorites-list")
    }

    @ViewBuilder
    private func sourceRow(_ item: FavoriteItem) -> some View {
        if item.isEpisode {
            Button {
                playEpisode(item)
            } label: {
                rowLabel(item, trailing: resolvingID == item.id
                         ? nil : "play.circle.fill")
            }
            .buttonStyle(.pbPlain)
            .disabled(resolvingID != nil)
            .accessibilityIdentifier("favorite-row-\(item.id)")
            .contextMenu { deleteButton(item) }
        } else if let video = item.sourceVideo {
            NavigationLink(value: sourceRoute(video)) {
                rowLabel(item, trailing: nil)
            }
            .accessibilityIdentifier("favorite-row-\(item.id)")
            .contextMenu { deleteButton(item) }
        }
    }

    private func linkRow(_ item: FavoriteItem) -> some View {
        Button {
            openLink(item)
        } label: {
            rowLabel(item, trailing: "play.circle.fill")
        }
        .buttonStyle(.pbPlain)
        .accessibilityIdentifier("favorite-row-\(item.id)")
        .contextMenu {
            Button {
                if let link = item.link {
                    UIPasteboard.general.string = link
                    toast = .ok("链接已复制")
                }
            } label: {
                Label("复制链接", systemImage: "doc.on.doc")
            }
            deleteButton(item)
        }
    }

    private func deleteButton(_ item: FavoriteItem) -> some View {
        Button(role: .destructive) {
            favorites.remove(item)
            toast = .ok("已删除收藏")
        } label: {
            Label("删除收藏", systemImage: "trash")
        }
    }

    private func rowLabel(_ item: FavoriteItem,
                          trailing: String?) -> some View {
        HStack(spacing: 12) {
            thumbnail(item)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.subheadline.bold())
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let episodeName = item.episodeName {
                    Text(episodeName)
                        .font(.caption)
                        .foregroundStyle(PBTheme.accent)
                        .lineLimit(1)
                }
                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text("收藏于 \(item.createdAt.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if resolvingID == item.id {
                ProgressView()
            } else if let trailing {
                Image(systemName: trailing)
                    .foregroundStyle(PBTheme.accent)
            }
        }
        .contentShape(Rectangle())
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func thumbnail(_ item: FavoriteItem) -> some View {
        // Same pin-and-overlay pattern as the detail poster:
        // PosterImage fills via overlay, never overflows.
        Color.clear
            .frame(width: 54, height: 72)
            .overlay {
                if item.kind == .source, !item.poster.isEmpty,
                   let video = item.sourceVideo {
                    PosterImage(video: video)
                } else {
                    ZStack {
                        Color.white.opacity(0.06)
                        Image(systemName: item.kind == .source
                              ? "film"
                              : (item.link?.lowercased()
                                     .hasPrefix("magnet:") == true
                                 ? "magnet" : "link"))
                            .foregroundStyle(PBTheme.accent)
                    }
                }
            }
            .background(Color.white.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .clipped()
    }

    // MARK: - Actions

    private func delete(_ offsets: IndexSet,
                        from section: [FavoriteItem]) {
        for index in offsets {
            favorites.remove(section[index])
        }
        toast = .ok("已删除收藏")
    }

    /// Open the 在线播放界面 for this link: the
    /// parse section (preview + cloud/local stream
    /// play) in a sheet, link passed explicitly
    /// (pendingParseText races 首页's resident parse
    /// section, which can consume it first).
    private func openLink(_ item: FavoriteItem) {
        guard item.link != nil else { return }
        onlineItem = item
    }

    private func playEpisode(_ item: FavoriteItem) {
        guard let video = item.sourceVideo,
              let episodeURL = item.episodeURL,
              resolvingID == nil else { return }
        let episode = Episode(name: item.episodeName ?? item.title,
                              url: episodeURL)
        resolvingID = item.id
        Task {
            do {
                let url = try await Self.resolve(
                    episode: episode, video: video)
                playing = FavoritePlayback(
                    video: video, episode: episode, url: url)
            } catch {
                PBHaptics.warning()
                toast = .warn(error.localizedDescription)
            }
            resolvingID = nil
        }
    }

    /// Player with the episode's line as playlist, same
    /// wiring as SourceDetailView.makePlayer.
    private func makePlayer(_ playback: FavoritePlayback)
        -> PlayerView {
        let video = playback.video
        let line = video.lines.first {
            $0.episodes.contains {
                $0.url == playback.episode.url
            }
        } ?? video.lines.first
        var player = PlayerView(
            url: playback.url,
            headers: SourceDetailView.playbackHeaders(for: video),
            title: "\(video.title) \(playback.episode.name)")
        player.episodes = line?.episodes ?? []
        player.resolveEpisode = { next in
            try await Self.resolve(episode: next, video: video)
        }
        return player
    }

    /// Placeholder episode URLs resolve the same way
    /// SourceDetailView.play does. MainActor because
    /// VideoSourceStore is.
    @MainActor
    static func resolve(episode: Episode,
                        video: SourceVideo) async throws -> URL {
        if episode.url.hasPrefix("tokendetail://") {
            let detailed = try await VideoSourceStore.shared
                .detail(for: video)
            guard let stream = detailed.lines
                .flatMap({ $0.episodes })
                .first(where: { $0.url.hasPrefix("http") }),
                  let streamURL = URL(string: stream.url)
            else {
                throw NSError(
                    domain: "Favorites", code: -1,
                    userInfo: [NSLocalizedDescriptionKey:
                                  "没拿到播放地址"])
            }
            return streamURL
        }
        if episode.url.hasPrefix("huangguo://") {
            guard let source = VideoSourceStore.shared
                .sources.first(where: {
                    $0.id == video.sourceID
                }) else {
                throw NSError(
                    domain: "Favorites", code: -1,
                    userInfo: [NSLocalizedDescriptionKey:
                                  "黄果源不存在"])
            }
            return try await HuangguoClient.resolve(
                source: source, placeholder: episode.url)
        }
        if episode.url.hasPrefix("htmlpage://") {
            return try await HTMLSourceClient.resolveStream(
                page: String(episode.url.dropFirst(11)))
        }
        guard let url = URL(string: episode.url) else {
            throw NSError(
                domain: "Favorites", code: -1,
                userInfo: [NSLocalizedDescriptionKey:
                              "播放地址无效"])
        }
        return url
    }
}

private struct FavoritePlayback: Identifiable {
    let id = UUID()
    let video: SourceVideo
    let episode: Episode
    let url: URL
}
