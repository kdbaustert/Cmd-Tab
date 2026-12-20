import XCTest

@testable import CmdTab

final class NeighborResizeTests: XCTestCase {
    private func window(
        _ id: CGWindowID, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat
    ) -> SharedEdge.Window {
        SharedEdge.Window(id: id, pid: 1, frame: CGRect(x: x, y: y, width: width, height: height))
    }

    // MARK: What the drag did

    func testAnEdgeDragMovesOneSideAndACornerDragTwo() {
        let start = CGRect(x: 0, y: 0, width: 500, height: 800)
        XCTAssertEqual(
            SharedEdge.movedSides(from: start, to: CGRect(x: 0, y: 0, width: 560, height: 800)),
            [.right])
        XCTAssertEqual(
            SharedEdge.movedSides(from: start, to: CGRect(x: 40, y: 0, width: 460, height: 700)),
            [.left, .bottom])
        XCTAssertEqual(SharedEdge.movedSides(from: start, to: start), [])
    }

    /// A tile dragged out by its titlebar changes size too, as it gets its old size back.
    func testAMoveIsNotAResizeEvenWhenTheSizeChanges() {
        let start = CGRect(x: 0, y: 0, width: 500, height: 800)
        XCTAssertNil(SharedEdge.movedSides(from: start, to: start.offsetBy(dx: 30, dy: 0)))
        XCTAssertNil(
            SharedEdge.movedSides(from: start, to: CGRect(x: 0, y: 60, width: 300, height: 400)))
    }

    // MARK: Who follows

    func testTheOtherHalfFollows() {
        let left = window(1, 0, 0, 500, 800)
        let right = window(2, 500, 0, 500, 800)
        XCTAssertEqual(
            SharedEdge.followers(of: left, side: .right, among: [left, right], gap: 0), [2: .left])
        XCTAssertEqual(
            SharedEdge.followers(of: left, side: .left, among: [left, right], gap: 0), [:],
            "the edge against the screen is shared with nobody")
    }

    func testTheGapIsAllowedFor() {
        let top = window(1, 0, 0, 500, 390)
        let bottom = window(2, 0, 430, 500, 370)
        XCTAssertEqual(
            SharedEdge.followers(of: top, side: .bottom, among: [top, bottom], gap: 40), [2: .top])
        XCTAssertEqual(
            SharedEdge.followers(of: top, side: .bottom, among: [top, bottom], gap: 0), [:])
    }

    func testAQuarterTakesTheWholeSeamWithIt() {
        let left = window(1, 0, 0, 500, 800)
        let topRight = window(2, 500, 0, 500, 400)
        let bottomRight = window(3, 500, 400, 500, 400)
        XCTAssertEqual(
            SharedEdge.followers(
                of: topRight, side: .left, among: [left, topRight, bottomRight], gap: 0),
            [1: .right, 3: .left])
    }

    func testFourQuartersMoveInPairs() {
        let quarters = [
            window(1, 0, 0, 500, 400), window(2, 500, 0, 500, 400),
            window(3, 0, 400, 500, 400), window(4, 500, 400, 500, 400),
        ]
        XCTAssertEqual(
            SharedEdge.followers(of: quarters[0], side: .right, among: quarters, gap: 0),
            [2: .left])
        XCTAssertEqual(
            SharedEdge.followers(of: quarters[0], side: .bottom, among: quarters, gap: 0),
            [3: .top])
    }

    func testAWindowThatOnlyTouchesTheCornerStaysPut() {
        let source = window(1, 0, 0, 500, 400)
        let offset = window(2, 500, 350, 500, 400)
        XCTAssertEqual(
            SharedEdge.followers(of: source, side: .right, among: [source, offset], gap: 0), [:])
    }

    // MARK: Where it lands

    func testOnlyTheSharedSideMoves() {
        let frame = CGRect(x: 500, y: 0, width: 500, height: 800)
        XCTAssertEqual(
            SharedEdge.frame(frame, moving: .left, by: 60),
            CGRect(x: 560, y: 0, width: 440, height: 800))
        XCTAssertEqual(
            SharedEdge.frame(frame, moving: .bottom, by: -100),
            CGRect(x: 500, y: 0, width: 500, height: 700))
    }

    func testANeighbourIsNotPushedBelowTheMinimum() {
        let frame = CGRect(x: 500, y: 0, width: 500, height: 800)
        XCTAssertEqual(
            SharedEdge.frame(frame, moving: .left, by: 900),
            CGRect(
                x: 1000 - SharedEdge.minimumLength, y: 0, width: SharedEdge.minimumLength,
                height: 800))
        let narrow = CGRect(x: 0, y: 0, width: 60, height: 800)
        XCTAssertEqual(
            SharedEdge.frame(narrow, moving: .right, by: -20), narrow,
            "one already narrower keeps its size")
    }

    func testABuriedWindowIsLeftOut() {
        let front = window(1, 0, 0, 1000, 800)
        let buried = window(2, 500, 0, 500, 800)
        let peeking = window(3, 800, 0, 1000, 800)
        XCTAssertEqual(SharedEdge.visible([front, buried, peeking]), [front, peeking])
    }
}
