import XCTest
@testable import PlayBoxPlus

@MainActor
final class FavoritesTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "pb-favorites-test-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func makeStore() -> FavoritesStore {
        FavoritesStore(defaults: defaults, key: "favorites-test")
    }

    private let torrentHash = "dd8255ecdc7ca55fb0bbf81323d87062db1f6d1c"
    private var magnet: String {
        "magnet:?xt=urn:btih:\(torrentHash)&dn=Big+Buck+Bunny"
    }
    private let date = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeVideo() -> SourceVideo {
        SourceVideo(
            sourceID: UUID(
                uuidString: "11111111-2222-3333-4444-555555555555")!,
            sourceName: "演示源",
            vodID: "42",
            title: "演示剧集",
            poster: "https://example.com/poster.jpg",
            remarks: "更新至第2集",
            year: "2026",
            area: "大陆",
            typeName: "电视剧",
            intro: "简介",
            lines: [PlayLine(name: "线路1", episodes: [
                Episode(name: "第1集",
                        url: "https://example.com/ep1.m3u8"),
                Episode(name: "第2集",
                        url: "https://example.com/ep2.m3u8"),
            ])],
            sourceKind: "maccms")
    }

    func testAddMagnetAndContains() {
        let store = makeStore()
        let item = FavoriteItem.link(magnet, createdAt: date)
        XCTAssertEqual(item.title, "Big Buck Bunny")
        XCTAssertEqual(item.infoHash, torrentHash)
        XCTAssertTrue(store.add(item), "first add is new")
        XCTAssertTrue(store.contains(item))
        XCTAssertEqual(store.items.count, 1)
    }

    func testMagnetDedupByInfoHash() {
        let store = makeStore()
        store.add(.link(magnet, createdAt: date))
        // Same torrent, different name/trackers/casing:
        // one favorite, latest snapshot wins, moved front.
        let again = FavoriteItem.link(
            "magnet:?xt=urn:btih:\(torrentHash.uppercased())"
                + "&dn=BBB&tr=udp://tracker.example:80",
            createdAt: date)
        XCTAssertFalse(store.add(again), "re-add is not new")
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(store.items.first?.title, "BBB")
    }

    func testLinkWithoutHashDedupByURL() {
        let store = makeStore()
        let link = "https://example.com/movie.mp4"
        store.add(.link(link, createdAt: date))
        store.add(.link(link, createdAt: date))
        XCTAssertEqual(store.items.count, 1)
        store.add(.link("https://example.com/other.mp4",
                        createdAt: date))
        XCTAssertEqual(store.items.count, 2)
        XCTAssertEqual(store.items.first?.title, "other.mp4",
                       "newest first")
    }

    func testSourceShowAndEpisodeAreDistinct() {
        let store = makeStore()
        let video = makeVideo()
        let show = FavoriteItem.source(video, createdAt: date)
        let episode = FavoriteItem.source(
            video, episode: video.lines[0].episodes[1],
            createdAt: date)
        XCTAssertNotEqual(show.id, episode.id)
        XCTAssertFalse(show.isEpisode)
        XCTAssertTrue(episode.isEpisode)
        XCTAssertEqual(episode.episodeName, "第2集")

        XCTAssertTrue(store.toggle(show))
        XCTAssertTrue(store.toggle(episode))
        XCTAssertEqual(store.items.count, 2)

        XCTAssertFalse(store.toggle(show), "toggle off")
        XCTAssertFalse(store.contains(show))
        XCTAssertTrue(store.contains(episode),
                      "episode favorite survives show removal")
        XCTAssertEqual(store.items.count, 1)
    }

    func testRemoveAndClear() {
        let store = makeStore()
        let a = FavoriteItem.link(magnet, createdAt: date)
        let b = FavoriteItem.source(makeVideo(), createdAt: date)
        store.add(a)
        store.add(b)
        store.remove(a)
        XCTAssertEqual(store.items.map(\.id), [b.id])
        store.remove(id: "missing")
        XCTAssertEqual(store.items.count, 1)
        store.clear()
        XCTAssertTrue(store.items.isEmpty)
    }

    func testRefreshUpdatesSnapshotWithoutReorder() {
        let store = makeStore()
        var video = makeVideo()
        video.lines = []
        store.add(.source(video, createdAt: date))
        store.add(.link(magnet, createdAt: date))
        // Lines arrive later; refresh fills them in place.
        store.refresh(.source(makeVideo(), createdAt: date))
        XCTAssertEqual(store.items.count, 2)
        XCTAssertEqual(store.items.first?.kind, .link,
                       "order unchanged")
        let show = store.items.first { $0.kind == .source }
        XCTAssertEqual(show?.lines.first?.episodes.count, 2)
        // Refreshing a non-favorite is a no-op.
        store.refresh(.link("https://example.com/x.mp4",
                            createdAt: date))
        XCTAssertEqual(store.items.count, 2)
    }

    func testPersistenceRoundTrip() {
        let store = makeStore()
        let video = makeVideo()
        store.add(.link(magnet, createdAt: date))
        store.add(.source(video,
                          episode: video.lines[0].episodes[0],
                          createdAt: date))
        store.add(.source(video, createdAt: date))

        let reloaded = makeStore()
        XCTAssertEqual(reloaded.items, store.items)
        XCTAssertEqual(reloaded.items.count, 3)
        let show = reloaded.items.first {
            $0.kind == .source && !$0.isEpisode
        }
        XCTAssertEqual(show?.sourceVideo?.title, "演示剧集")
        XCTAssertEqual(
            show?.sourceVideo?.lines.first?.episodes.count, 2)
        XCTAssertEqual(show?.poster,
                       "https://example.com/poster.jpg")

        // Removal persists too.
        reloaded.remove(reloaded.items[0])
        XCTAssertEqual(makeStore().items.count, 2)
    }

    func testCorruptDataLoadsEmpty() {
        defaults.set(Data("not json".utf8),
                     forKey: "favorites-test")
        let store = makeStore()
        XCTAssertTrue(store.items.isEmpty)
        store.add(.link(magnet, createdAt: date))
        XCTAssertEqual(makeStore().items.count, 1)
    }
}
