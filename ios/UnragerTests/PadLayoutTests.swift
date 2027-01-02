import Foundation
import Testing
import UIKit
@testable import Unrager

@Suite("Pad layout")
struct PadLayoutTests {
    @Test("A tall or narrow window floats the tabs in the bar, with no room for the sidebar to stand",
          arguments: [(1032, 1376), (834, 1194), (620, 1000), (320, 900), (375, 834), (592, 834), (834, 834), (834, 600), (917, 1032)])
    func bar(width: Int, height: Int) {
        let layout = PadLayout.resolve(window: CGSize(width: width, height: height))
        #expect(layout.chrome == .bottom)
        #expect(!layout.hasSidebarRoom)
    }

    @Test("A wide window stands the sidebar with two posts across beside it",
          arguments: [(1376, 1032), (1194, 834), (1133, 744), (1158, 756), (960, 744)])
    func sidebar(width: Int, height: Int) {
        let layout = PadLayout.resolve(window: CGSize(width: width, height: height))
        #expect(layout.chrome == .sidebar)
        #expect(layout.hasSidebarRoom)
        #expect(CGFloat(width) - layout.metrics.sidebar >= PadLayout.twoColumnBoard(layout.metrics))
    }

    @Test("Closing the sidebar hands the tabs to the bar, and keeps its room")
    func closedSidebar() {
        let closed = PadLayout.resolve(window: CGSize(width: 1376, height: 1032), closed: true)
        #expect(closed.chrome == .bottom)
        #expect(closed.hasSidebarRoom)
    }

    @Test("What kind of iPad it is comes from the screen, never the window")
    func frameFromScreen() {
        let shortOnBig = PadLayout.resolve(window: CGSize(width: 1032, height: 600),
                                           screen: CGSize(width: 1376, height: 1032))
        #expect(shortOnBig.frame == .regular)
        let miniWindow = PadLayout.resolve(window: CGSize(width: 1133, height: 744),
                                           screen: CGSize(width: 1133, height: 744))
        #expect(miniWindow.frame == .mini)
        #expect(PadLayout.board(window: CGSize(width: 1032, height: 600),
                                screen: CGSize(width: 1376, height: 1032)).dense == false)
    }

    @Test("The board adds a column as the window widens, and drops one as it narrows")
    func boardColumns() {
        #expect(MasonryLayout.columns(for: 320) == 1)
        #expect(MasonryLayout.columns(for: 640) == 2)
        #expect(MasonryLayout.columns(for: 1008) == 3)
        #expect(MasonryLayout.columns(for: 1280) == 4)
        #expect(MasonryLayout.columns(for: 3000) == MasonryLayout.maximumColumns)
    }

    @Test("An iPad sets two posts across in portrait and three in a wide landscape window")
    func boardFrames() {
        #expect(PadLayout.board(window: CGSize(width: 1032, height: 1376)).maximumColumns == 2)
        #expect(PadLayout.board(window: CGSize(width: 1376, height: 1032)).maximumColumns == 3)
        #expect(PadLayout.board(window: CGSize(width: 744, height: 1133)).maximumColumns == 2)
        #expect(PadLayout.board(window: CGSize(width: 1133, height: 744)).maximumColumns == 3)
    }

    // MARK: - iPad mini

    @Test("A mini is measured as a mini, and a 13-inch window as a full-size iPad")
    func frames() {
        #expect(PadLayout.Frame.of(CGSize(width: 744, height: 1133)) == .mini)
        #expect(PadLayout.Frame.of(CGSize(width: 1133, height: 744)) == .mini)
        #expect(PadLayout.Frame.of(CGSize(width: 834, height: 1194)) == .regular)
        #expect(PadLayout.Frame.of(CGSize(width: 1032, height: 1376)) == .regular)
    }

    @Test("A mini on its side sets three posts across with the sidebar closed, and two beside it")
    func miniBoard() {
        let landscape = CGSize(width: 1133, height: 744)
        let board = PadLayout.board(window: landscape)
        #expect(board.minimumColumnWidth == PadLayout.metrics(for: .mini).boardColumnWidth)
        func columns(in width: CGFloat) -> Int {
            MasonryLayout.columns(for: min(width - 20, board.maximumWidth), minimum: board.minimumColumnWidth,
                                  maximum: board.maximumColumns, spacing: 10)
        }
        #expect(columns(in: landscape.width) == 3)
        #expect(min(landscape.width - 20, board.maximumWidth) == landscape.width - 20)
        #expect(columns(in: landscape.width - PadLayout.metrics(for: .mini).sidebar) == 2)

        let portrait = PadLayout.board(window: CGSize(width: 744, height: 1133))
        #expect(portrait.maximumColumns == 2)
        #expect(MasonryLayout.columns(for: 728) <= portrait.maximumColumns)
    }

    @Test("A mini's bar, clearance and sidebar all sit tighter than a full-size iPad's")
    func miniMetrics() {
        let mini = PadLayout.metrics(for: .mini)
        let regular = PadLayout.metrics(for: .regular)
        #expect(mini.sidebar < regular.sidebar)
        #expect(mini.barHeight < regular.barHeight)
        #expect(mini.barClearance < regular.barClearance)
        #expect(mini.barWidth < regular.barWidth)
    }

    @Test("Settings is the one tab whose list stays a column of forms")
    func boardTabs() {
        #expect(TabItem.home.offersBoard)
        #expect(TabItem.search.offersBoard)
        #expect(TabItem.notifications.offersBoard)
        #expect(!TabItem.settings.offersBoard)
    }

    @Test("A window that only grows taller can turn the board from three columns to two at the same width")
    func heightAloneTurnsTheBoard() {
        let screen = CGSize(width: 1366, height: 1024)
        let wide = PadLayout.board(window: CGSize(width: 970, height: 850), screen: screen)
        let tall = PadLayout.board(window: CGSize(width: 970, height: 1010), screen: screen)
        #expect(wide != tall)
        #expect(tall.maximumColumns == 2)
        #expect(wide.maximumColumns > tall.maximumColumns)
        let board = CGFloat(970 - 20)
        #expect(min(board, wide.maximumWidth) == min(board, tall.maximumWidth))
    }
}
