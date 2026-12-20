import XCTest

@testable import CmdTab

/// The Space-layout readings the private switch path depends on.
///
/// All three are pure over a `CGSCopyManagedDisplaySpaces`-shaped dictionary list, which is what
/// makes a two-display desk — and the one-Space second display that caused the 1.1.4 panel report —
/// expressible in a test at all.
final class SpaceLayoutTests: XCTestCase {
    private func display(_ id: String, _ spaces: [(id: UInt64, type: Int)]) -> [String: Any] {
        [
            "Display Identifier": id,
            "Spaces": spaces.map { ["ManagedSpaceID": NSNumber(value: $0.id), "type": $0.type] },
        ]
    }

    private func desk() -> [[String: Any]] {
        // The machine this was written on: a Desktop and a fullscreen Space on the main display,
        // one Desktop on the second.
        [
            display("main", [(1, 0), (553, 4)]),
            display("second", [(582, 0)]),
        ]
    }

    // MARK: - Panel confinement

    /// The 1.1.4 regression. A panel on the second display is tagged with every Space *that display*
    /// has, which is one — and that was read as a pin, so the repair ran and its post-check failed on
    /// 59 of 60 invocations. There is nothing to repair: a display with one Space cannot pin a window
    /// to it in any way that matters.
    func testASingleSpaceDisplayIsNeverConfined() {
        XCTAssertNil(SpaceMover.confinement([582], in: desk()))
    }

    /// The occurrence the repair exists for: a multi-Space display reporting one Space.
    func testOneTagOnAMultiSpaceDisplayIsConfined() {
        XCTAssertEqual(SpaceMover.confinement([553], in: desk()), 553)
        XCTAssertEqual(SpaceMover.confinement([1], in: desk()), 1)
    }

    /// Healthy is one tag per Space of the window's own display, fullscreen Spaces included — so a
    /// panel on the main display comes back with two.
    func testEverySpaceOfTheWindowsOwnDisplayIsHealthy() {
        XCTAssertNil(SpaceMover.confinement([1, 553], in: desk()))
    }

    /// Nothing to judge: no tag, several tags, or a tag the layout does not contain — all of which a
    /// reading racing a display change can produce. A missed repair is the cheap failure; rebuilding
    /// a healthy panel is not.
    func testAnEmptySeveralOrUnknownTagSetIsNeverConfined() {
        XCTAssertNil(SpaceMover.confinement([], in: desk()))
        XCTAssertNil(SpaceMover.confinement([1, 553, 582], in: desk()))
        XCTAssertNil(SpaceMover.confinement([999], in: desk()))
        XCTAssertNil(SpaceMover.confinement([999], in: []))
    }

    /// A single-Display machine that really does have one Desktop: healthy, and the old rule's own
    /// `userSpaceIDs(...).count > 1` guard would have said the same. Pinned here so a later change
    /// to the per-display rule cannot start repairing on it.
    func testAOneDesktopMachineIsNeverConfined() {
        let single = [display("only", [(7, 0)])]
        XCTAssertNil(SpaceMover.confinement([7], in: single))
    }

    // MARK: - Fullscreen Spaces

    /// What the menu bar expectation turns on: `type 4` is a fullscreen app's own Space, where the
    /// system hides the bar, and `type 0` is a Desktop, where it draws.
    func testTheSpaceTypeSaysWhetherTheMenuBarBelongs() {
        XCTAssertEqual(SpaceMover.isFullScreen(space: 553, in: desk()), true)
        XCTAssertEqual(SpaceMover.isFullScreen(space: 1, in: desk()), false)
        XCTAssertEqual(SpaceMover.isFullScreen(space: 582, in: desk()), false)
        XCTAssertNil(SpaceMover.isFullScreen(space: 999, in: desk()))
        XCTAssertNil(SpaceMover.isFullScreen(space: 1, in: []))
    }
}
