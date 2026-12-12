import Testing
import UIKit
@testable import Unrager

@MainActor
private final class GridSource: NSObject, UICollectionViewDataSource {
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { 4 }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath)
        -> UICollectionViewCell {
        collectionView.dequeueReusableCell(withReuseIdentifier: "cell", for: indexPath)
    }
}

private final class BlankCell: UICollectionViewCell {}

@MainActor
private func makeGrid() -> (grid: UICollectionView, source: GridSource) {
    let layout = UICollectionViewFlowLayout()
    layout.itemSize = CGSize(width: 100, height: 100)
    layout.minimumLineSpacing = 10
    layout.minimumInteritemSpacing = 10
    let grid = UICollectionView(frame: CGRect(x: 0, y: 0, width: 210, height: 300), collectionViewLayout: layout)
    grid.register(BlankCell.self, forCellWithReuseIdentifier: "cell")
    let source = GridSource()
    grid.dataSource = source
    grid.reloadData()
    grid.layoutIfNeeded()
    return (grid, source)
}

@Suite("Pointer effects and the keyboard cursor")
struct PointerAndKeyCursorTests {
    @Test("Custom controls carry one system pointer effect")
    @MainActor
    func customControlsHover() {
        #expect(ActionButton(symbol: "heart").hoverStyle != nil)
        #expect(ChipControl(title: "All").hoverStyle != nil)
        #expect(LikedPostCardView().hoverStyle != nil)
    }

    @Test("A board card lifts under the pointer and a list row does not")
    @MainActor
    func cardPointerFollowsTheSurface() {
        let cell = TweetCell(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        #expect(cell.hoverStyle == nil)
        cell.showsCardSurface = true
        #expect(cell.hoverStyle != nil)
        cell.showsCardSurface = false
        #expect(cell.hoverStyle == nil)
    }

    @Test("Arrow keys step down a column and across to the next one")
    @MainActor
    func cursorWalksAGrid() {
        let (grid, source) = makeGrid()
        withExtendedLifetime(source) {
            let cursor = CollectionKeyboardCursor(collectionView: grid)

            #expect(cursor.move(.down))
            #expect(cursor.indexPath == IndexPath(item: 2, section: 0))
            #expect(cursor.move(.right))
            #expect(cursor.indexPath == IndexPath(item: 3, section: 0))
            #expect(cursor.move(.up))
            #expect(cursor.indexPath == IndexPath(item: 1, section: 0))
            #expect(cursor.move(.left))
            #expect(cursor.indexPath == IndexPath(item: 0, section: 0))

            cursor.clear()
            #expect(cursor.indexPath == nil)
        }
    }
}
