import AVFoundation
import Testing
import UIKit
@testable import Unrager

@MainActor
@Suite("Handing an inline clip to full screen")
struct VideoHandoffTests {
    private func clip(_ name: String = "a", isGIF: Bool = false) throws -> MediaPlayerView {
        let view = MediaPlayerView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        view.configure(posterURL: nil, videoURL: try #require(URL(string: "http://127.0.0.1:9/\(name).mp4")), isGIF: isGIF,
                       aspectRatio: 16.0 / 9.0, fills: true, posterSize: .zero, imagesEnabled: false)
        return view
    }

    @Test("A lent player keeps playing while its row is paused, and comes back muted as the row plays")
    func lentPlayerIsLeftAlone() throws {
        let view = try clip()
        let player = try #require(view.lendPlayer())
        player.isMuted = false
        player.play()
        view.pause()
        #expect(player.rate > 0)
        #expect(view.lendPlayer() == nil)

        view.takeBack(player)
        #expect(!view.isLent)
        #expect(player.isMuted)
        #expect(player.actionAtItemEnd == .none)
        view.pause()
        #expect(player.rate == 0)
    }

    @Test("A row reused for another post lets go of the player without stopping it")
    func reusedRowLetsGo() throws {
        let view = try clip()
        let player = try #require(view.lendPlayer())
        player.isMuted = false
        player.play()
        view.configure(posterURL: nil, videoURL: try #require(URL(string: "http://127.0.0.1:9/b.mp4")), isGIF: false,
                       aspectRatio: 1, fills: true, posterSize: .zero, imagesEnabled: false)
        #expect(player.rate > 0)
        #expect(!view.isLent)
        view.takeBack(player)
        #expect(!player.isMuted)
        #expect(view.lendPlayer() !== player)
        player.pause()
    }
}
