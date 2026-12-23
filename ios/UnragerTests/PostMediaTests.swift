import Foundation
import Testing
import UIKit
import UnragerKit
@testable import Unrager

/// A post by Ada carrying the named media, for tests of how a post's photos
/// and clips are laid out and browsed. Every address points at a closed port.
enum MediaPost {
    static func make(_ kinds: [String], id: String = "1", alts: [Int: String] = [:], quoting: String = "") throws -> Tweet {
        try UnragerJSON.decode(Tweet.self, from: Data(json(kinds, id: id, alts: alts, quoting: quoting).utf8))
    }

    static func json(_ kinds: [String], id: String = "1", alts: [Int: String] = [:], quoting: String = "") -> String {
        let media = kinds.enumerated().map { index, kind in
            let clip = kind == "photo" ? "null" : "\"http://127.0.0.1:9/\(id)-\(index).mp4\""
            let alt = alts[index].map { "\"\($0)\"" } ?? "null"
            return """
            {"kind":"\(kind)","url":"http://127.0.0.1:9/\(id)-\(index).jpg","video_url":\(clip),
             "alt_text":\(alt),"width":1600,"height":1200}
            """
        }.joined(separator: ",")
        return """
        {"rest_id":"\(id)","author":{"rest_id":"2","handle":"a","name":"Ada","verified":false,
          "followers":0,"following":0},"created_at":"2026-06-19T12:00:00Z","text":"post \(id)",
          "reply_count":0,"retweet_count":0,"like_count":0,"quote_count":0,"bookmark_count":0,
          "media":[\(media)],"url":"https://x.com/a/status/\(id)"\(quoting)}
        """
    }
}

@MainActor
@Suite("A post's photos and clips")
struct PostMediaTests {
    @Test("Photos, clips and GIFs are counted together, in the post's own order")
    func itemsKeepOrder() throws {
        let items = PostMediaItem.items(of: try MediaPost.make(["photo", "video", "animated_gif"], alts: [0: " A hill "]))
        #expect(items.map(\.kind) == [.photo, .clip, .gif])
        #expect(items.map(\.mediaIndex) == [0, 1, 2])
        #expect(items[0].altText == "A hill")
        #expect(items[1].altText == nil)
        #expect(PostMediaItem.position(1, in: items) == "Video 2 of 3")
        #expect(PostMediaItem.openAction(0, in: items) == "View photo 1 of 3")
        #expect(PostMediaItem.openAction(2, in: items) == "Play GIF 3 of 3")
        #expect(PostMediaItem.summary(of: items) == "1 photo, 1 video, 1 GIF")
    }

    @Test("A lone photo or clip is named without a number")
    func loneItem() throws {
        let photo = PostMediaItem.items(of: try MediaPost.make(["photo"]))
        #expect(PostMediaItem.position(0, in: photo) == "Photo")
        #expect(PostMediaItem.openAction(0, in: photo) == "View photo")
        #expect(PostMediaItem.summary(of: photo) == "1 photo")
        let gif = PostMediaItem.items(of: try MediaPost.make(["animated_gif"]))
        #expect(PostMediaItem.openAction(0, in: gif) == "Play GIF")
        #expect(PostMediaItem.summary(of: []) == nil)
    }

    @Test("A row asks for the picture of every photo and clip in a mixed post")
    func mixedPostLoadsEverything() throws {
        let mixed = try MediaPost.make(["photo", "video", "photo"])
        let requests = MediaContentView.imageRequests(for: mixed, contentWidth: 390, bleedsEdgeToEdge: true)
        #expect(requests.map(\.url.lastPathComponent) == ["1-0.jpg", "1-1.jpg", "1-2.jpg"])
        let lone = MediaContentView.imageRequests(for: try MediaPost.make(["video"]), contentWidth: 390, bleedsEdgeToEdge: true)
        #expect(lone.map(\.size) == [CGSize(width: 390, height: 293)])
    }

    @Test("A mixed post draws a tile for each item, and any of them opens at its own place")
    func mixedPostHasATileEach() throws {
        let surface = MediaContentView()
        #expect(surface.configure(with: try MediaPost.make(["photo", "video", "photo"]), imagesEnabled: false, contentWidth: 390))
        #expect(surface.hasVideo)
        let tiles = (0..<3).compactMap { surface.sourceView(at: $0) }
        #expect(Set(tiles.map(ObjectIdentifier.init)).count == 3)
        #expect(surface.sourceView(at: 9) === tiles[2])

        surface.configure(with: try MediaPost.make(["photo", "photo"]), imagesEnabled: false, contentWidth: 390)
        #expect(!surface.hasVideo)
    }

    @Test("Clips in one post take turns and come round to the first")
    func clipsTakeTurns() throws {
        let items = PostMediaItem.items(of: try MediaPost.make(["video", "photo", "animated_gif", "video"]))
        #expect(PhotoGridView.nextClip(after: 0, in: items) == 2)
        #expect(PhotoGridView.nextClip(after: 2, in: items) == 3)
        #expect(PhotoGridView.nextClip(after: 3, in: items) == 0)
    }

    @Test("Only the clip whose turn it is has a player, and a reused row has none")
    func playersComeAndGo() throws {
        let grid = PhotoGridView(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
        let items = PostMediaItem.items(of: try MediaPost.make(["photo", "video", "video"]))
        grid.configure(items: items, width: 390, imagesEnabled: true)
        #expect(grid.clipView(at: 1) == nil)
        grid.play()
        #expect(grid.clipView(at: 1) != nil)
        #expect(grid.clipView(at: 2) == nil)
        grid.clipView(at: 1)?.onReachedEnd?()
        #expect(grid.clipView(at: 2) != nil)
        grid.prepareForReuse()
        #expect(grid.clipView(at: 1) == nil && grid.clipView(at: 2) == nil)
    }

    @Test("VoiceOver hears what a mixed post has and can open each item")
    func spokenRow() throws {
        let cell = TweetCell(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
        cell.configure(with: try MediaPost.make(["photo", "video"], alts: [1: "A kite"]), imagesEnabled: false, contentWidth: 390)
        #expect(cell.accessibilityLabel?.contains("1 photo, 1 video. Video 2: A kite") == true)
        var opened: [Int] = []
        cell.onTapItem = { opened.append($0) }
        for name in ["View photo 1 of 2", "Play video 2 of 2"] {
            let action = try #require(cell.accessibilityCustomActions?.first { $0.name == name })
            _ = action.actionHandler?(action)
        }
        #expect(opened == [0, 1])
    }

    @Test("The media of a post and of the one it quotes are found by their ids")
    func surfacesByPost() throws {
        let quoted = MediaPost.json(["photo", "photo"], id: "7")
        let tweet = try MediaPost.make(["photo", "video"], quoting: ",\"quoted_tweet\":\(quoted)")
        let cell = TweetCell(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        cell.configure(with: tweet, imagesEnabled: false, contentWidth: 390)
        let own = try #require(cell.mediaSurface(for: "1"))
        let inner = try #require(cell.mediaSurface(for: "7"))
        #expect(own !== inner)
        #expect(own.hasVideo && !inner.hasVideo)
        #expect(cell.mediaSurface(for: "99") == nil)
    }
}

@MainActor
@Suite("The full-screen gallery")
struct MediaGalleryTests {
    /// A gallery on screen over tiles standing in for the feed's.
    private func open(_ kinds: [String], at page: Int, size: CGSize = CGSize(width: 400, height: 800)) throws
        -> (gallery: MediaViewerViewController, tiles: [AsyncImageView], window: UIWindow) {
        let items = PostMediaItem.items(of: try MediaPost.make(kinds))
        let tiles = items.map { _ in AsyncImageView(frame: CGRect(x: 0, y: 0, width: 50, height: 50)) }
        let gallery = MediaViewerViewController(items: items, startPage: page)
        gallery.enableZoom { tiles.indices.contains($0) ? tiles[$0] : nil }
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.rootViewController = gallery
        window.isHidden = false
        window.layoutIfNeeded()
        return (gallery, tiles, window)
    }

    private func pages(of gallery: MediaViewerViewController) throws -> UICollectionView {
        try #require(gallery.view.subviews.compactMap { $0 as? UICollectionView }.first)
    }

    @Test("It opens on the tapped item, and a window changing shape keeps it there")
    func keepsPageAcrossSizes() throws {
        let (gallery, _, window) = try open(["photo", "photo", "photo", "photo"], at: 2)
        let pages = try pages(of: gallery)
        #expect(gallery.page == 2)
        #expect(pages.contentOffset.x == 2 * pages.bounds.width)
        for size in [CGSize(width: 800, height: 400), CGSize(width: 320, height: 700)] {
            window.frame.size = size
            window.layoutIfNeeded()
            #expect(gallery.page == 2)
            #expect(pages.bounds.width == size.width + GalleryPageCell.gap)
            #expect(pages.contentOffset.x == 2 * pages.bounds.width)
        }
    }

    @Test("The tile of the open page is the empty one, and closing fills it again")
    func emptiesTheRightTile() throws {
        let (gallery, tiles, _) = try open(["photo", "photo", "photo"], at: 0)
        gallery.hideTile(forPage: 0)
        #expect(tiles.map(\.isHidden) == [true, false, false])
        gallery.debugRun(["2"])
        #expect(gallery.page == 2)
        #expect(tiles.map(\.isHidden) == [false, false, true])
        gallery.showTile()
        #expect(tiles.allSatisfy { !$0.isHidden })
    }

    @Test("A place outside the post opens its nearest item")
    func clampsStartPage() throws {
        let items = PostMediaItem.items(of: try MediaPost.make(["photo", "photo"]))
        #expect(MediaViewerViewController(items: items, startPage: 9).startPage == 1)
        #expect(MediaViewerViewController(items: items, startPage: -1).startPage == 0)
    }

    @Test("A photo is centred whether it arrives before its page is laid out, after, or on a reused page")
    func photosAreCentred() throws {
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30)).image { $0.fill(CGRect(x: 0, y: 0, width: 40, height: 30)) }
        let nowhere = try #require(URL(string: "http://127.0.0.1:9/x.jpg"))
        let whole = CGRect(x: 0, y: 250, width: 400, height: 300)
        let cell = GalleryPhotoCell(frame: .zero)
        cell.load(nowhere, maxPixel: 100, placeholder: picture, label: "")
        cell.frame = CGRect(x: 0, y: 0, width: 400 + GalleryPageCell.gap, height: 800)
        cell.layoutIfNeeded()
        #expect(cell.pictureFrame == whole)
        cell.prepareForReuse()
        cell.load(nowhere, maxPixel: 100, placeholder: picture, label: "")
        #expect(cell.pictureFrame == whole)
        cell.frame.size = CGSize(width: 300 + GalleryPageCell.gap, height: 425)
        cell.layoutIfNeeded()
        #expect(cell.pictureFrame == CGRect(x: 0, y: 100, width: 300, height: 225))
    }

    @Test("A double-tap fills the screen with a long screenshot, and zooms 2.5 times into one that nearly fits")
    func doubleTapScale() {
        let screen = CGSize(width: 420, height: 912)
        let long = GalleryPhotoCell.doubleTapScale(for: CGSize(width: 600, height: 3000), in: screen)
        #expect(abs(long - 420.0 / 182.4) < 0.01)
        #expect(GalleryPhotoCell.doubleTapScale(for: CGSize(width: 1080, height: 1920), in: screen) == 2.5)
        #expect(GalleryPhotoCell.doubleTapScale(for: CGSize(width: 5000, height: 500), in: screen) == 5)
        #expect(GalleryPhotoCell.doubleTapScale(for: .zero, in: screen) == 2.5)
    }

    @Test("A touch along the small pictures lands on the one under it, also past either end")
    func filmstripPages() {
        #expect(MediaFilmstripView.page(at: 10, width: 200, count: 4) == 0)
        #expect(MediaFilmstripView.page(at: 120, width: 200, count: 4) == 2)
        #expect(MediaFilmstripView.page(at: 500, width: 200, count: 4) == 3)
        #expect(MediaFilmstripView.page(at: -20, width: 200, count: 4) == 0)
        #expect(MediaFilmstripView.page(at: 5, width: 0, count: 4) == 0)
    }

    @Test("Clip times read as a clock")
    func clipTimes() {
        #expect(ClipControlsView.time(7.9) == "0:07")
        #expect(ClipControlsView.time(750) == "12:30")
        #expect(ClipControlsView.time(3725) == "1:02:05")
        #expect(ClipControlsView.time(.nan) == "0:00")
    }

    @Test("A tile shares only the grid corners it reaches into")
    func tileCorners() {
        let grid = CGRect(x: 0, y: 0, width: 200, height: 100)
        #expect(TileCorners.shared(CGRect(x: 0, y: 0, width: 99, height: 100), with: grid)
            == [.layerMinXMinYCorner, .layerMinXMaxYCorner])
        #expect(TileCorners.shared(CGRect(x: 101, y: 0, width: 99, height: 49), with: grid) == [.layerMaxXMinYCorner])
        #expect(TileCorners.shared(CGRect(x: 60, y: 20, width: 40, height: 40), with: grid).isEmpty)
    }

    @Test("No clip starts in a list while the gallery is over it, and one does once it has gone")
    func listsWaitForTheGallery() throws {
        let list = UICollectionView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), collectionViewLayout: OneRowLayout())
        let rows = OneRow(tweet: try MediaPost.make(["photo", "video"]))
        list.register(TweetCell.self, forCellWithReuseIdentifier: "row")
        list.dataSource = rows
        let below = UIWindow(frame: list.frame)
        below.addSubview(list)
        below.isHidden = false
        list.layoutIfNeeded()
        let cell = try #require(list.visibleCells.first as? TweetCell)
        let surface = try #require(cell.mediaSurface(for: "1"))

        let (gallery, _, window) = try open(["photo", "photo"], at: 0)
        InlineVideoPlayback.cover = gallery
        InlineVideoPlayback.settle(in: list, isShowing: true)
        #expect(surface.clipView(at: 1) == nil)
        window.rootViewController = nil
        InlineVideoPlayback.settle(in: list, isShowing: true)
        #expect((surface.clipView(at: 1) != nil) == InlineVideoPlayback.isAllowed)
        InlineVideoPlayback.pauseAll(in: list)
    }
}

private final class OneRowLayout: UICollectionViewFlowLayout {
    override func prepare() {
        itemSize = CGSize(width: 390, height: 400)
        super.prepare()
    }
}

/// A list of one post, for tests of what plays in a list.
@MainActor
private final class OneRow: NSObject, UICollectionViewDataSource {
    let tweet: Tweet

    init(tweet: Tweet) { self.tweet = tweet }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { 1 }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "row", for: indexPath)
        (cell as? TweetCell)?.configure(with: tweet, imagesEnabled: true, contentWidth: 390)
        return cell
    }
}
