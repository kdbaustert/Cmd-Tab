import ApplicationServices
import CoreGraphics
import XCTest

@testable import CmdTab

/// The tiling geometry, which is the part of window tiling that can be checked without a window.
///
/// Every frame here is in Accessibility coordinates — top-left origin, y growing downward — which
/// is the one thing about this maths that is easy to get backwards: "top half" is the *lower* y.
final class WindowTilingTests: XCTestCase {
    /// A 1600×1000 usable area starting 25pt down, as a menu bar would leave it.
    private let area = CGRect(x: 0, y: 25, width: 1600, height: 1000)
    private let window = CGRect(x: 400, y: 300, width: 800, height: 600)

    private func frame(_ arrangement: WindowArrangement, fraction: CGFloat = 0.5) -> CGRect? {
        arrangement.frame(in: area, current: window, fraction: fraction)
    }

    /// The arrangements that ship with a chord.
    ///
    /// Three families deliberately ship unbound — focus, swap and the nudges — because there is no
    /// arrow combination left to give them; see `WindowArrangement.defaultHotkey`. Every test below
    /// that asks a question about "the default chords" means these, and asking it of an arrangement
    /// that has none would be asserting against a `nil` nobody promised anything about.
    private var bound: [(WindowArrangement, Hotkey)] {
        WindowArrangement.allCases.compactMap { a in a.defaultHotkey.map { (a, $0) } }
    }

    // MARK: - Halves

    func testLeftHalfTakesTheLeadingEdgeAndFullHeight() {
        XCTAssertEqual(frame(.leftHalf), CGRect(x: 0, y: 25, width: 800, height: 1000))
    }

    func testRightHalfIsFlushWithTheTrailingEdge() {
        XCTAssertEqual(frame(.rightHalf), CGRect(x: 800, y: 25, width: 800, height: 1000))
    }

    /// The half that hugs the *top* of the screen is the one at the area's minimum y — the trap in
    /// a flipped coordinate space.
    func testTopHalfStartsAtTheTopOfTheUsableArea() {
        XCTAssertEqual(frame(.topHalf), CGRect(x: 0, y: 25, width: 1600, height: 500))
    }

    func testBottomHalfIsFlushWithTheBottomEdge() {
        XCTAssertEqual(frame(.bottomHalf), CGRect(x: 0, y: 525, width: 1600, height: 500))
        XCTAssertEqual(frame(.bottomHalf)?.maxY, area.maxY)
    }

    // MARK: - Width cycling

    func testATwoThirdsRightHalfStaysFlushWithTheTrailingEdge() {
        let two3 = WindowArrangement.cycleFractions[1]
        let frame = frame(.rightHalf, fraction: two3)
        XCTAssertEqual(frame?.maxX, area.maxX)
        XCTAssertEqual(frame?.width ?? 0, area.width * two3, accuracy: 0.001)
    }

    func testCycleFractionsStartAtAHalfAndCoverThirds() {
        XCTAssertEqual(WindowArrangement.cycleFractions.first, 0.5)
        XCTAssertEqual(Set(WindowArrangement.cycleFractions).count, 3)
    }

    func testOnlyHalvesCycle() {
        let cycling = WindowArrangement.allCases.filter(\.cycles)
        XCTAssertEqual(Set(cycling), Set([.leftHalf, .rightHalf, .topHalf, .bottomHalf]))
    }

    // MARK: - Corners

    func testCornersQuarterTheAreaAndMeetInTheMiddle() {
        XCTAssertEqual(frame(.topLeft), CGRect(x: 0, y: 25, width: 800, height: 500))
        XCTAssertEqual(frame(.topRight), CGRect(x: 800, y: 25, width: 800, height: 500))
        XCTAssertEqual(frame(.bottomLeft), CGRect(x: 0, y: 525, width: 800, height: 500))
        XCTAssertEqual(frame(.bottomRight), CGRect(x: 800, y: 525, width: 800, height: 500))
    }

    // MARK: - Maximize, centre, restore

    func testMaximizeFillsTheUsableAreaRatherThanTheWholeScreen() {
        XCTAssertEqual(frame(.maximize), area)
    }

    func testCenterKeepsTheWindowSize() {
        let centred = frame(.center)
        XCTAssertEqual(centred?.size, window.size)
        XCTAssertEqual(centred?.midX, area.midX)
        XCTAssertEqual(centred?.midY, area.midY)
    }

    /// A window larger than the screen is clamped rather than centred off both edges.
    func testCenterClampsAWindowBiggerThanTheScreen() {
        let huge = CGRect(x: -200, y: -200, width: 3000, height: 2000)
        let centred = WindowArrangement.center.frame(in: area, current: huge, fraction: 0.5)
        XCTAssertEqual(centred, area)
    }

    /// Restore is not computed from the screen — the caller substitutes the saved frame.
    func testRestoreHasNoComputedFrame() {
        XCTAssertNil(frame(.restore))
    }

    /// Full height at the width the window already had, and the mirror of it. The preserved axis is
    /// copied from the window rather than recomputed, which is what makes the pair compose.
    func testTheHalfMaximizesKeepTheOtherAxisExactly() {
        let tall = frame(.maximizeHeight)
        XCTAssertEqual(tall?.minX, window.minX)
        XCTAssertEqual(tall?.width, window.width)
        XCTAssertEqual(tall?.minY, area.minY)
        XCTAssertEqual(tall?.height, area.height)

        let wide = frame(.maximizeWidth)
        XCTAssertEqual(wide?.minY, window.minY)
        XCTAssertEqual(wide?.height, window.height)
        XCTAssertEqual(wide?.minX, area.minX)
        XCTAssertEqual(wide?.width, area.width)
    }

    /// Pressing one then the other is `maximize`, exactly. The second press sees the first's output
    /// as its `current`, which is the only way the two can compose without a special case.
    func testHeightThenWidthIsMaximize() {
        let tall = try? XCTUnwrap(frame(.maximizeHeight))
        let both = WindowArrangement.maximizeWidth.frame(
            in: area, current: tall ?? .zero, fraction: 0.5)
        XCTAssertEqual(both, area)
    }

    /// Nine tenths of the usable area, centred — so the margin is equal on all four sides and the
    /// screen stays visible around it.
    func testAlmostMaximizeLeavesAnEqualMarginOnEverySide() {
        let almost = try? XCTUnwrap(frame(.almostMaximize))
        XCTAssertEqual(almost?.width ?? 0, area.width * 0.9, accuracy: 0.001)
        XCTAssertEqual(almost?.height ?? 0, area.height * 0.9, accuracy: 0.001)
        XCTAssertEqual(almost?.midX ?? 0, area.midX, accuracy: 0.001)
        XCTAssertEqual(almost?.midY ?? 0, area.midY, accuracy: 0.001)
        // Equal margins, which is the claim the centring is making.
        XCTAssertEqual(
            (almost?.minX ?? 0) - area.minX, area.maxX - (almost?.maxX ?? 0), accuracy: 0.001)
        XCTAssertEqual(
            (almost?.minY ?? 0) - area.minY, area.maxY - (almost?.maxY ?? 0), accuracy: 0.001)
    }

    // MARK: - Per-edge resize

    /// Each of the eight moves exactly one edge and leaves the other three where they were. This is
    /// the whole difference from `larger`/`smaller`, which move all four around the centre.
    func testEachEdgeResizeMovesOnlyItsOwnEdge() throws {
        let unchanged: [WindowArrangement: [KeyPath<CGRect, CGFloat>]] = [
            .growLeft: [\.maxX, \.minY, \.maxY], .shrinkLeft: [\.maxX, \.minY, \.maxY],
            .growRight: [\.minX, \.minY, \.maxY], .shrinkRight: [\.minX, \.minY, \.maxY],
            .growUp: [\.minX, \.maxX, \.maxY], .shrinkUp: [\.minX, \.maxX, \.maxY],
            .growDown: [\.minX, \.maxX, \.minY], .shrinkDown: [\.minX, \.maxX, \.minY],
        ]
        for arrangement in WindowArrangement.edgeResizes {
            let result = try XCTUnwrap(frame(arrangement), "\(arrangement.rawValue)")
            for edge in try XCTUnwrap(unchanged[arrangement]) {
                XCTAssertEqual(
                    result[keyPath: edge], window[keyPath: edge], accuracy: 0.001,
                    "\(arrangement.rawValue) moved an edge it should not have")
            }
        }
    }

    /// Grow widens, shrink narrows, and one of each returns the window to where it started — the
    /// same round-trip promise `larger`/`smaller` make, one edge at a time.
    func testGrowAndShrinkOfTheSameEdgeCancelOut() throws {
        for (grow, shrink) in [
            (WindowArrangement.growLeft, WindowArrangement.shrinkLeft),
            (.growRight, .shrinkRight), (.growUp, .shrinkUp), (.growDown, .shrinkDown),
        ] {
            let grown = try XCTUnwrap(grow.frame(in: area, current: window, fraction: 0.5))
            XCTAssertGreaterThan(
                grown.width * grown.height, window.width * window.height,
                "\(grow.rawValue) should enlarge")
            let back = try XCTUnwrap(shrink.frame(in: area, current: grown, fraction: 0.5))
            XCTAssertEqual(back.minX, window.minX, accuracy: 0.001)
            XCTAssertEqual(back.minY, window.minY, accuracy: 0.001)
            XCTAssertEqual(back.width, window.width, accuracy: 0.001)
            XCTAssertEqual(back.height, window.height, accuracy: 0.001)
        }
    }

    /// A held-down grow stops at the screen rather than walking the window off it, and stops
    /// writing at all once it is there — nil, so `apply` skips the Accessibility round-trip.
    func testGrowingStopsAtTheScreenEdgeAndThenDoesNothing() throws {
        var current = window
        for _ in 0..<40 {
            guard let next = WindowArrangement.growLeft.frame(
                in: area, current: current, fraction: 0.5)
            else { break }
            current = next
        }
        XCTAssertEqual(current.minX, area.minX, accuracy: 0.001)
        XCTAssertEqual(current.maxX, window.maxX, accuracy: 0.001)
        XCTAssertNil(
            WindowArrangement.growLeft.frame(in: area, current: current, fraction: 0.5),
            "an edge already against the screen should write nothing")
    }

    /// A held-down shrink stops at a window that can still be grabbed rather than at a sliver.
    func testShrinkingStopsAtTheMinimumRatherThanVanishing() {
        var current = window
        for _ in 0..<60 {
            guard let next = WindowArrangement.shrinkRight.frame(
                in: area, current: current, fraction: 0.5)
            else { break }
            current = next
        }
        XCTAssertGreaterThanOrEqual(current.width, 120)
        XCTAssertEqual(current.minX, window.minX, accuracy: 0.001)
    }

    /// An edge already past the screen is not pulled back to it. A window reaching down under the
    /// Dock took "grow bottom edge" as a cut back to the screen's bottom — the press that shrank
    /// it.
    func testGrowingAnEdgeAlreadyPastTheScreenLeavesItAlone() {
        let underTheDock = CGRect(x: 400, y: 300, width: 800, height: 900)  // maxY 1200 > 1025
        XCTAssertNil(
            WindowArrangement.growDown.frame(in: area, current: underTheDock, fraction: 0.5))
        let offTheLeft = CGRect(x: -100, y: 300, width: 800, height: 600)
        XCTAssertNil(WindowArrangement.growLeft.frame(in: area, current: offTheLeft, fraction: 0.5))
        // The edges that are on screen still grow as usual.
        let grown = WindowArrangement.growRight.frame(in: area, current: offTheLeft, fraction: 0.5)
        XCTAssertGreaterThan(grown?.maxX ?? 0, offTheLeft.maxX)
        XCTAssertEqual(grown?.minX, offTheLeft.minX)
    }

    /// A window already narrower or shorter than the floor is not stretched up to it by a *shrink*,
    /// which used to widen it past its own far edge.
    func testShrinkingAWindowAlreadyUnderTheFloorDoesNothing() {
        let sliver = CGRect(x: 700, y: 500, width: 100, height: 80)
        for arrangement in [WindowArrangement.shrinkLeft, .shrinkRight, .shrinkUp, .shrinkDown] {
            XCTAssertNil(
                arrangement.frame(in: area, current: sliver, fraction: 0.5),
                "\(arrangement.rawValue) moved an edge outward")
        }
    }

    // MARK: - Gaps

    /// The whole gap against a screen edge, half of it at a seam — so two neighbours end up exactly
    /// one gap apart, the same distance as each is from the outside.
    func testTwoHalvesEndUpOneGapApart() {
        let gap: CGFloat = 20
        let left = TilingGap.inset(frame(.leftHalf)!, in: area, gap: gap)
        let right = TilingGap.inset(frame(.rightHalf)!, in: area, gap: gap)
        XCTAssertEqual(right.minX - left.maxX, gap, accuracy: 0.001)
        XCTAssertEqual(left.minX - area.minX, gap, accuracy: 0.001)
        XCTAssertEqual(area.maxX - right.maxX, gap, accuracy: 0.001)
    }

    func testMaximizeTakesTheFullGapOnEveryEdge() {
        let gap: CGFloat = 16
        let maximized = TilingGap.inset(frame(.maximize)!, in: area, gap: gap)
        XCTAssertEqual(maximized.minX - area.minX, gap, accuracy: 0.001)
        XCTAssertEqual(maximized.minY - area.minY, gap, accuracy: 0.001)
        XCTAssertEqual(area.maxX - maximized.maxX, gap, accuracy: 0.001)
        XCTAssertEqual(area.maxY - maximized.maxY, gap, accuracy: 0.001)
    }

    /// A corner has two outside edges and two seams, and has to tell them apart.
    func testACornerTakesFullGapOutsideAndHalfAtItsSeams() {
        let gap: CGFloat = 24
        let corner = TilingGap.inset(frame(.topLeft)!, in: area, gap: gap)
        XCTAssertEqual(corner.minX - area.minX, gap, accuracy: 0.001)
        XCTAssertEqual(corner.minY - area.minY, gap, accuracy: 0.001)
        XCTAssertEqual(frame(.topLeft)!.maxX - corner.maxX, gap / 2, accuracy: 0.001)
        XCTAssertEqual(frame(.topLeft)!.maxY - corner.maxY, gap / 2, accuracy: 0.001)
    }

    /// The thirds are computed by division and land a hair off the exact edge; without the slack in
    /// `TilingGap` the right third would take an inner gap on the side against the screen.
    func testTheOuterThirdsStillReadAsScreenEdges() {
        let gap: CGFloat = 18
        let left = TilingGap.inset(frame(.leftThird)!, in: area, gap: gap)
        let right = TilingGap.inset(frame(.rightThird)!, in: area, gap: gap)
        XCTAssertEqual(left.minX - area.minX, gap, accuracy: 0.001)
        XCTAssertEqual(area.maxX - right.maxX, gap, accuracy: 0.001)
    }

    /// Every space between and around the thirds is one gap — which is what the eye reads — and the
    /// two outer thirds match each other.
    ///
    /// The middle third comes out half a gap *wider*, because it spends a half gap on each of its
    /// two seams where its neighbours spend a whole one on the screen edge. That is not an accident
    /// of this implementation: Rectangle's `GapCalculation.applyGaps` insets by the full gap and
    /// hands back half on each shared edge, which is the same arithmetic, so a window landing here
    /// lands where someone coming from Rectangle expects it to.
    func testThirdsAreEvenlySpacedAndTheOutersMatch() {
        let gap: CGFloat = 12
        let thirds = [WindowArrangement.leftThird, .centerThird, .rightThird]
            .map { TilingGap.inset(frame($0)!, in: area, gap: gap) }
        XCTAssertEqual(thirds[0].minX - area.minX, gap, accuracy: 0.001)
        XCTAssertEqual(thirds[1].minX - thirds[0].maxX, gap, accuracy: 0.001)
        XCTAssertEqual(thirds[2].minX - thirds[1].maxX, gap, accuracy: 0.001)
        XCTAssertEqual(area.maxX - thirds[2].maxX, gap, accuracy: 0.001)
        XCTAssertEqual(thirds[0].width, thirds[2].width, accuracy: 0.001)
        XCTAssertEqual(thirds[1].width - thirds[0].width, gap / 2, accuracy: 0.001)
    }

    func testZeroGapChangesNothing() {
        for arrangement in WindowArrangement.tilingArrangements {
            guard let plain = frame(arrangement) else { continue }
            XCTAssertEqual(TilingGap.inset(plain, in: area, gap: 0), plain)
        }
    }

    /// Every tile, spelled out against the rule rather than checked edge by edge: whole gap on a
    /// screen edge, half at a seam. This is also Rectangle's `GapCalculation` arithmetic, so a
    /// window lands where someone coming from Rectangle expects it to.
    func testEveryTileFollowsWholeOutsideHalfAtSeam() {
        let g: CGFloat = 20
        for arrangement in WindowArrangement.tilingArrangements {
            guard let plain = frame(arrangement) else { continue }
            let l = plain.minX - area.minX <= 1 ? g : g / 2
            let r = area.maxX - plain.maxX <= 1 ? g : g / 2
            let t = plain.minY - area.minY <= 1 ? g : g / 2
            let b = area.maxY - plain.maxY <= 1 ? g : g / 2
            XCTAssertEqual(
                TilingGap.inset(plain, in: area, gap: g),
                CGRect(
                    x: plain.minX + l, y: plain.minY + t,
                    width: plain.width - l - r, height: plain.height - t - b),
                "\(arrangement.rawValue)")
        }
    }

    /// A hand-edited defaults entry cannot ask for more than the slider offers.
    func testTheStoredGapIsHeldInsideTheSliderRange() {
        XCTAssertEqual(TilingGap.clamp(-10), 0)
        XCTAssertEqual(TilingGap.clamp(0), 0)
        XCTAssertEqual(TilingGap.clamp(24), 24)
        XCTAssertEqual(TilingGap.clamp(TilingGap.maximum + 200), TilingGap.maximum)
    }

    /// A gap wider than the tile would invert the frame; the tile is left alone instead.
    func testAnAbsurdGapIsRefusedRatherThanInverting() {
        let tiny = CGRect(x: area.minX, y: area.minY, width: 40, height: 30)
        XCTAssertEqual(TilingGap.inset(tiny, in: area, gap: 60), tiny)
        for arrangement in WindowArrangement.tilingArrangements {
            guard let plain = frame(arrangement) else { continue }
            let inset = TilingGap.inset(
                plain, in: area, gap: TilingGap.maximum)
            XCTAssertGreaterThan(inset.width, 0, "\(arrangement.rawValue) inverted")
            XCTAssertGreaterThan(inset.height, 0, "\(arrangement.rawValue) inverted")
        }
    }

    /// Centre keeps the window's own size and restore puts back a frame the user chose, so neither
    /// takes a gap — nor do the moves, which change no geometry at all.
    func testOnlyTilingArrangementsTakeAGap() {
        XCTAssertFalse(WindowArrangement.center.takesGap)
        XCTAssertFalse(WindowArrangement.restore.takesGap)
        XCTAssertFalse(WindowArrangement.previousDisplay.takesGap)
        XCTAssertFalse(WindowArrangement.nextDisplay.takesGap)
        XCTAssertFalse(WindowArrangement.previousDesktop.takesGap)
        XCTAssertFalse(WindowArrangement.nextDesktop.takesGap)
        // The families that keep the size the user pressed their way to. Insetting one of these
        // would make every "make larger" grow the window and then take some of it back.
        for arrangement in [WindowArrangement.larger, .smaller] + WindowArrangement.nudges
            + WindowArrangement.focusMoves + WindowArrangement.swaps
        {
            XCTAssertFalse(arrangement.takesGap, "\(arrangement.rawValue) should take no gap")
        }
        // The new fractions-of-the-screen tiles do take one, like every other tile.
        for arrangement in [WindowArrangement.topThird, .bottomThird, .leftTwoThirds, .rightTwoThirds] {
            XCTAssertTrue(arrangement.takesGap, "\(arrangement.rawValue) should take a gap")
        }
        for arrangement in [WindowArrangement.leftHalf, .topRight, .centerThird, .maximize] {
            XCTAssertTrue(arrangement.takesGap, "\(arrangement.rawValue) should take a gap")
        }
    }

    // MARK: - Bindings

    func testDisabledTilingMatchesNoGeometry() {
        var tiling = WindowTilingBindings.defaults
        tiling.isEnabled = false
        for arrangement in WindowArrangement.tilingArrangements {
            guard let chord = arrangement.defaultHotkey else { continue }
            XCTAssertNil(
                tiling.arrangement(code: chord.keyCode, flags: chord.modifiers),
                "\(arrangement.rawValue) should be inert while tiling is off")
        }
    }

    /// The audit and the matcher have to agree about what can fire, or the Overview stops seeing
    /// collisions it exists to report.
    ///
    /// The regression this pins: `fires` was written out twice, once as the matcher's candidate list
    /// and once as the `active:` argument in `ShortcutAudit.entries`, and the second copy read
    /// `isEnabled || isMove`. A focus chord is neither a move nor gated, so with tiling switched off
    /// the matcher fired it and the audit called it inert — and an inert entry is dropped before
    /// collisions are computed, so binding a focus chord over a direct activation produced no
    /// warning anywhere.
    func testFiresAgreesWithTheMatcherForEveryArrangement() {
        for enabled in [true, false] {
            for desktop in [true, false] {
                var tiling = WindowTilingBindings.defaults
                tiling.isEnabled = enabled
                tiling.desktopMoves = desktop
                // A chord nothing else claims, given to one arrangement at a time, so the matcher's
                // answer isolates that arrangement's gating from every other rule in the function.
                let chord = Hotkey(
                    keyCode: 45,  // N
                    modifierRaw: CGEventFlags.maskControl.union(.maskAlternate)
                        .union(.maskCommand).rawValue)
                for arrangement in WindowArrangement.allCases {
                    var probe = tiling
                    for other in WindowArrangement.allCases { probe.bindings[other] = nil }
                    probe.bindings[arrangement] = chord
                    let matched = probe.arrangement(code: chord.keyCode, flags: chord.modifiers)
                    XCTAssertEqual(
                        probe.fires(arrangement), matched == arrangement,
                        "\(arrangement.rawValue) with tiling \(enabled), desktop moves \(desktop)")
                }
            }
        }
    }

    /// The specific case the regression hid: focus fires with tiling off, so the audit must call it
    /// active or a collision on that chord goes unreported.
    func testFocusChordsFireAndCountAsActiveWithTilingOff() {
        var tiling = WindowTilingBindings.defaults
        tiling.isEnabled = false
        for arrangement in WindowArrangement.focusMoves {
            XCTAssertTrue(tiling.fires(arrangement), "\(arrangement.rawValue) should fire")
        }
        // A swap is the other side of that line, and must stay inert with the switch off.
        for arrangement in WindowArrangement.swaps {
            XCTAssertFalse(tiling.fires(arrangement), "\(arrangement.rawValue) should be inert")
        }
    }

    /// The switch is about resizing. A move changes no layout, so it fires either way — the whole
    /// point of splitting the two families in `arrangement(code:flags:)`.
    func testDisabledTilingStillMatchesTheMoves() throws {
        var tiling = WindowTilingBindings.defaults
        tiling.isEnabled = false
        tiling.desktopMoves = true
        // The moves that ship with a chord. The four absolute display targets are moves too and
        // ship unbound — see `testTheAbsoluteDisplayTargetsShipUnbound` — so asking them for a
        // default here would be asserting against a nil nobody promised anything about.
        for arrangement in WindowArrangement.moves {
            guard let chord = arrangement.defaultHotkey else { continue }
            XCTAssertEqual(
                tiling.arrangement(code: chord.keyCode, flags: chord.modifiers), arrangement,
                "\(arrangement.rawValue) should fire with tiling off")
        }
    }

    /// The absolute display targets are ungated like every other move, and unbound like every other
    /// family that has no key left to take.
    ///
    /// Both halves matter. Ungated, because a move changes no layout and the tiling switch is about
    /// layout; unbound, because how many of the four *mean* anything depends on how many displays
    /// are plugged in, and claiming four chords for rows that are mostly inert on a laptop is the
    /// guess this app declines to make everywhere else.
    func testTheAbsoluteDisplayTargetsShipUnbound() {
        XCTAssertEqual(WindowArrangement.displayTargets.count, 4)
        for (index, arrangement) in WindowArrangement.displayTargets.enumerated() {
            XCTAssertEqual(arrangement.displayIndex, index)
            XCTAssertNil(arrangement.defaultHotkey, "\(arrangement.rawValue) should ship unbound")
            XCTAssertTrue(arrangement.isMove)
            XCTAssertTrue(arrangement.isUngated)
            XCTAssertTrue(arrangement.movesAcrossDisplays)
            // No frame of its own: the destination is another display's area, which `apply`
            // substitutes. Answering with a rectangle on *this* screen would tile rather than move.
            XCTAssertNil(arrangement.frame(in: area, current: window, fraction: 0.5))
        }
        // The relative pair moves across displays too, and nothing else does.
        XCTAssertEqual(
            Set(WindowArrangement.allCases.filter(\.movesAcrossDisplays)),
            Set(WindowArrangement.displayTargets + [.previousDisplay, .nextDisplay]))
    }

    /// A cleared move is still cleared: ungating them is not a licence to revive a binding the user
    /// has handed back.
    func testAClearedMoveDoesNotFireWithTilingOff() throws {
        var tiling = WindowTilingBindings.defaults
        tiling.isEnabled = false
        let chord = try XCTUnwrap(WindowArrangement.nextDisplay.defaultHotkey)
        tiling.bindings[.nextDisplay] = nil
        XCTAssertNil(tiling.arrangement(code: chord.keyCode, flags: chord.modifiers))
    }

    /// The Desktop moves answer to a switch of their own on top of the tiling one, because the
    /// gesture behind them takes the pointer and opens Mission Control — see `DesktopMover`.
    func testDesktopMovesAreInertUntilSwitchedOn() throws {
        var tiling = WindowTilingBindings.defaults
        tiling.isEnabled = true
        tiling.desktopMoves = false
        for arrangement in [WindowArrangement.previousDesktop, .nextDesktop] {
            let chord = try XCTUnwrap(arrangement.defaultHotkey)
            XCTAssertNil(
                tiling.arrangement(code: chord.keyCode, flags: chord.modifiers),
                "\(arrangement.rawValue) should not fire with the Desktop switch off")
        }
    }

    /// The switch is specific to its own family: turning it off must not take the display moves —
    /// or anything else — down with it.
    func testTheDesktopSwitchLeavesTheOtherArrangementsAlone() throws {
        var tiling = WindowTilingBindings.defaults
        tiling.isEnabled = true
        tiling.desktopMoves = false
        let next = try XCTUnwrap(WindowArrangement.nextDisplay.defaultHotkey)
        XCTAssertEqual(
            tiling.arrangement(code: next.keyCode, flags: next.modifiers), .nextDisplay)
        let left = try XCTUnwrap(WindowArrangement.leftHalf.defaultHotkey)
        XCTAssertEqual(tiling.arrangement(code: left.keyCode, flags: left.modifiers), .leftHalf)
    }

    func testDesktopMovesFireWithTilingOffOnceSwitchedOn() throws {
        var tiling = WindowTilingBindings.defaults
        tiling.isEnabled = false
        tiling.desktopMoves = true
        for arrangement in [WindowArrangement.previousDesktop, .nextDesktop] {
            let chord = try XCTUnwrap(arrangement.defaultHotkey)
            XCTAssertEqual(
                tiling.arrangement(code: chord.keyCode, flags: chord.modifiers), arrangement,
                "\(arrangement.rawValue) should fire with tiling off but its own switch on")
        }
    }

    /// Following defaults to on, and is a *stored* default rather than a fallback: the loader has to
    /// tell "absent" from "explicitly false", because `bool(forKey:)` reports false for both and
    /// would ship the opposite of what is documented.
    func testFollowingADesktopMoveDefaultsToOn() {
        XCTAssertTrue(WindowTilingBindings.defaults.followsDesktopMove)
        XCTAssertFalse(WindowTilingBindings.defaults.desktopMoves)
    }

    /// The follow switch is about what happens *after* a move; it must not decide whether the move
    /// happens at all. Turning it off still leaves the chords firing.
    func testTurningFollowingOffStillFiresTheMove() throws {
        var tiling = WindowTilingBindings.defaults
        tiling.desktopMoves = true
        tiling.followsDesktopMove = false
        for arrangement in [WindowArrangement.previousDesktop, .nextDesktop] {
            let chord = try XCTUnwrap(arrangement.defaultHotkey)
            XCTAssertEqual(
                tiling.arrangement(code: chord.keyCode, flags: chord.modifiers), arrangement,
                "\(arrangement.rawValue) should still fire with following off")
        }
    }

    /// The Desktop chords are ordinary bindings: whatever the user records replaces the default,
    /// and the default stops firing. Nothing about the family is special-cased in the recorder — it
    /// is `TilingShortcutRecorder` over `WindowArrangement`, like every other row on the pane.
    func testACustomDesktopChordReplacesTheDefault() throws {
        var tiling = WindowTilingBindings.defaults
        tiling.desktopMoves = true
        let custom = Hotkey(
            keyCode: 46,  // M
            modifierRaw: CGEventFlags.maskControl.union(.maskAlternate).union(.maskCommand).rawValue)
        tiling.bindings[.nextDesktop] = custom
        XCTAssertEqual(
            tiling.arrangement(code: custom.keyCode, flags: custom.modifiers), .nextDesktop)
        let old = try XCTUnwrap(WindowArrangement.nextDesktop.defaultHotkey)
        XCTAssertNil(
            tiling.arrangement(code: old.keyCode, flags: old.modifiers),
            "the replaced default must stop firing")
    }

    /// Cleared means handed back to whatever app wants the chord, not "fall back to the default".
    func testAClearedDesktopChordFiresNothing() throws {
        var tiling = WindowTilingBindings.defaults
        tiling.desktopMoves = true
        let chord = try XCTUnwrap(WindowArrangement.previousDesktop.defaultHotkey)
        tiling.bindings[.previousDesktop] = nil
        XCTAssertNil(tiling.arrangement(code: chord.keyCode, flags: chord.modifiers))
    }

    /// Each family steps one the right way, and the two families are disjoint — nothing is both a
    /// display move and a Desktop move.
    func testEachMoveFamilyStepsInBothDirections() {
        XCTAssertEqual(WindowArrangement.previousDesktop.desktopStep, -1)
        XCTAssertEqual(WindowArrangement.nextDesktop.desktopStep, 1)
        XCTAssertNil(WindowArrangement.previousDisplay.desktopStep)
        XCTAssertNil(WindowArrangement.nextDisplay.desktopStep)
        XCTAssertNil(WindowArrangement.previousDesktop.displayStep)
        XCTAssertNil(WindowArrangement.nextDesktop.displayStep)
        XCTAssertNil(WindowArrangement.leftHalf.desktopStep)
    }

    /// The named Desktop targets: 0-based, in Desktop order, disjoint from every other family, and
    /// behind the same switch as the relative pair — one gesture, however the Desktop is spelled.
    func testTheDesktopTargetsAreOrderedAndGatedLikeTheRelativeMoves() {
        XCTAssertEqual(WindowArrangement.desktopTargets.compactMap(\.desktopIndex), Array(0...8))
        XCTAssertEqual(WindowArrangement.desktop1.desktopIndex, 0)
        XCTAssertEqual(WindowArrangement.desktop9.desktopIndex, 8)
        XCTAssertNil(WindowArrangement.desktop3.desktopStep, "named, not relative")
        XCTAssertNil(WindowArrangement.desktop3.displayIndex, "a Desktop, not a display")
        XCTAssertTrue(WindowArrangement.desktop3.isDesktopMove)
        XCTAssertTrue(WindowArrangement.desktop3.isMove)

        var tiling = WindowTilingBindings.defaults
        let chord = Hotkey(
            keyCode: 22, modifierRaw: CGEventFlags.maskControl.union(.maskAlternate).rawValue)
        tiling.bindings[.desktop3] = chord
        tiling.desktopMoves = false
        XCTAssertNil(
            tiling.arrangement(code: chord.keyCode, flags: chord.modifiers),
            "a named Desktop move answers to the Desktop-moves switch")
        tiling.desktopMoves = true
        XCTAssertEqual(tiling.arrangement(code: chord.keyCode, flags: chord.modifiers), .desktop3)
    }

    /// The four move chords have to be four distinct combinations, or one of them silently shadows
    /// another — the arrows are shared and only the modifiers tell them apart.
    func testTheMoveChordsDoNotCollide() throws {
        // The bound ones. Two unbound arrangements both have a nil default, which is not a
        // collision — it is two rows waiting for a chord.
        let moves = WindowArrangement.moves.filter { $0.defaultHotkey != nil }
        XCTAssertEqual(moves.count, 4)
        for (index, arrangement) in moves.enumerated() {
            for other in moves[moves.index(after: index)...] {
                XCTAssertNotEqual(
                    arrangement.defaultHotkey, other.defaultHotkey,
                    "\(arrangement.rawValue) and \(other.rawValue) share a default chord")
            }
        }
        for arrangement in moves {
            XCTAssertTrue(
                try XCTUnwrap(arrangement.defaultHotkey).isUsableGlobally,
                "\(arrangement.rawValue) needs a globally usable default")
        }
    }

    /// The gated and ungated sets partition the arrangements, and the ungated one is exactly the
    /// moves plus the focus chords.
    ///
    /// A **swap** is on the gated side and that is the assertion worth having here: it is the one
    /// new family that could plausibly have gone either way, since it does not resize a window —
    /// but it does move two of them into each other's frames, which is a layout change, so it waits
    /// on the switch captioned about layout.
    func testTheGatedAndUngatedSetsPartitionTheArrangements() {
        XCTAssertEqual(
            Set(WindowArrangement.ungated).union(WindowArrangement.tilingArrangements),
            Set(WindowArrangement.allCases))
        XCTAssertTrue(
            Set(WindowArrangement.ungated).isDisjoint(with: WindowArrangement.tilingArrangements))
        XCTAssertEqual(
            Set(WindowArrangement.moves),
            Set(
                [.previousDisplay, .nextDisplay, .previousDesktop, .nextDesktop]
                    + WindowArrangement.displayTargets + WindowArrangement.desktopTargets))
        XCTAssertEqual(
            Set(WindowArrangement.ungated),
            Set(WindowArrangement.moves).union(WindowArrangement.focusMoves))
        for swap in WindowArrangement.swaps {
            XCTAssertTrue(
                WindowArrangement.tilingArrangements.contains(swap),
                "a swap rearranges windows, so it waits on the tiling switch")
        }
    }

    func testEnabledTilingMatchesItsOwnChord() throws {
        var tiling = WindowTilingBindings.defaults
        tiling.isEnabled = true
        let left = try XCTUnwrap(WindowArrangement.leftHalf.defaultHotkey)
        XCTAssertEqual(tiling.arrangement(code: left.keyCode, flags: left.modifiers), .leftHalf)
    }

    /// Exact match: an extra modifier on top of the binding is a different chord, and must fall
    /// through to whatever app is in front rather than tiling.
    func testAnExtraModifierDoesNotMatch() throws {
        var tiling = WindowTilingBindings.defaults
        tiling.isEnabled = true
        let left = try XCTUnwrap(WindowArrangement.leftHalf.defaultHotkey)
        XCTAssertNil(
            tiling.arrangement(
                code: left.keyCode, flags: left.modifiers.union(.maskAlternate)))
    }

    /// A cleared binding hands its chord back: nothing matches it, and the arrangement is not
    /// silently revived from its default.
    func testAClearedBindingMatchesNothing() throws {
        var tiling = WindowTilingBindings.defaults
        tiling.isEnabled = true
        let left = try XCTUnwrap(WindowArrangement.leftHalf.defaultHotkey)
        tiling.bindings[.leftHalf] = nil
        XCTAssertNil(tiling.arrangement(code: left.keyCode, flags: left.modifiers))
    }

    func testClearingOneBindingLeavesTheRestAlone() throws {
        var tiling = WindowTilingBindings.defaults
        tiling.isEnabled = true
        tiling.bindings[.leftHalf] = nil
        let right = try XCTUnwrap(WindowArrangement.rightHalf.defaultHotkey)
        XCTAssertEqual(tiling.arrangement(code: right.keyCode, flags: right.modifiers), .rightHalf)
    }

    func testDefaultsHaveNoConflicts() {
        let tiling = WindowTilingBindings.defaults
        for arrangement in WindowArrangement.allCases {
            XCTAssertEqual(tiling.conflicts(with: arrangement), [])
        }
    }

    func testTwoArrangementsOnOneChordReportEachOther() throws {
        var tiling = WindowTilingBindings.defaults
        tiling.bindings[.center] = try XCTUnwrap(WindowArrangement.leftHalf.defaultHotkey)
        XCTAssertEqual(tiling.conflicts(with: .leftHalf), [.center])
        XCTAssertEqual(tiling.conflicts(with: .center), [.leftHalf])
    }

    /// An unassigned arrangement conflicts with nothing, however many others are also unassigned —
    /// "both cleared" is not a clash.
    func testClearedBindingsDoNotConflictWithEachOther() {
        var tiling = WindowTilingBindings.defaults
        tiling.bindings[.center] = nil
        tiling.bindings[.restore] = nil
        XCTAssertEqual(tiling.conflicts(with: .center), [])
    }

    // MARK: - Stored bindings

    /// Nothing at its default is written, so a chord this app later changes still reaches every
    /// install that never changed it.
    func testTheDefaultChordsStoreNothing() {
        XCTAssertEqual(
            WindowTilingStore.storedBindings(WindowTilingBindings.defaults.bindings), [:])
    }

    /// A cleared chord is the one absence that has to be written down — left out, it would read
    /// back as its default and the clear would not stick.
    func testAClearedDefaultIsStoredAndReadsBackCleared() {
        var bindings = WindowTilingBindings.defaults.bindings
        bindings[.leftHalf] = nil
        let stored = WindowTilingStore.storedBindings(bindings)
        XCTAssertEqual(stored, ["leftHalf": []])
        XCTAssertEqual(WindowTilingStore.bindings(stored: stored), bindings)
    }

    /// A changed chord and a newly bound one — an arrangement that ships unbound — both round-trip,
    /// and are all that is written.
    func testChangedAndNewlyBoundChordsRoundTrip() throws {
        var bindings = WindowTilingBindings.defaults.bindings
        let cmdOpt = CGEventFlags([.maskCommand, .maskAlternate]).rawValue
        bindings[.leftHalf] = Hotkey(keyCode: 0, modifierRaw: cmdOpt)
        XCTAssertNil(WindowArrangement.nudgeLeft.defaultHotkey)
        bindings[.nudgeLeft] = Hotkey(keyCode: 1, modifierRaw: cmdOpt)
        let stored = WindowTilingStore.storedBindings(bindings)
        XCTAssertEqual(Set(stored.keys), ["leftHalf", "nudgeLeft"])
        XCTAssertEqual(WindowTilingStore.bindings(stored: stored), bindings)
    }

    // MARK: - Arrow modifiers for the halves

    func testTheHalvesShipOnControlCommand() {
        XCTAssertEqual(WindowTilingBindings.defaults.halfArrowModifiers, .controlCommand)
    }

    func testEachArrowChoiceRebindsTheFourHalvesAndNothingElse() {
        for choice in HalfArrowModifiers.allCases {
            var tiling = WindowTilingBindings.defaults
            tiling.isEnabled = true
            tiling.bindHalves(to: choice)

            XCTAssertEqual(tiling.halfArrowModifiers, choice)
            XCTAssertEqual(tiling.arrangement(code: 123, flags: choice.flags), .leftHalf)
            XCTAssertEqual(tiling.arrangement(code: 124, flags: choice.flags), .rightHalf)
            XCTAssertEqual(tiling.arrangement(code: 126, flags: choice.flags), .topHalf)
            XCTAssertEqual(tiling.arrangement(code: 125, flags: choice.flags), .bottomHalf)
            for arrangement in WindowArrangement.allCases
            where !WindowArrangement.halves.contains(arrangement) {
                XCTAssertEqual(tiling.bindings[arrangement], arrangement.defaultHotkey)
            }
        }
    }

    func testArrowChoicesAnotherArrangementHoldsAreNotOffered() {
        var tiling = WindowTilingBindings.defaults
        XCTAssertEqual(
            tiling.freeHalfArrowModifiers,
            [
                .controlCommand, .controlOption, .optionCommand, .controlOptionShift,
                .optionShiftCommand, .controlOptionShiftCommand,
            ])

        for move in [WindowArrangement.previousDesktop, .nextDesktop] {
            tiling.bindings[move] = nil
        }
        tiling.bindings[.nextDisplay] = HalfArrowModifiers.optionCommand.hotkey(for: .topHalf)
        XCTAssertTrue(tiling.freeHalfArrowModifiers.contains(.controlOptionCommand))
        XCTAssertFalse(tiling.freeHalfArrowModifiers.contains(.optionCommand))

        tiling.bindHalves(to: .optionCommand)
        XCTAssertTrue(tiling.freeHalfArrowModifiers.contains(.optionCommand))
    }

    func testARecordedOrClearedHalfMatchesNoArrowChoice() {
        var tiling = WindowTilingBindings.defaults
        tiling.bindings[.topHalf] = HalfArrowModifiers.controlOption.hotkey(for: .topHalf)
        XCTAssertNil(tiling.halfArrowModifiers)
        tiling.bindings[.topHalf] = nil
        XCTAssertNil(tiling.halfArrowModifiers)
    }

    // MARK: - Restore defaults

    /// The Tiling tab's button puts its own rows back and leaves the other two window tabs' chords
    /// exactly as they were — it used to replace the whole table, clearing a focus chord or a
    /// display move set two tabs away with no confirmation.
    func testRestoringTilingDefaultsLeavesTheOtherTabsChordsAlone() {
        let custom = Hotkey(
            keyCode: 0, modifierRaw: CGEventFlags([.maskCommand, .maskAlternate]).rawValue)
        var bindings = WindowTilingBindings.defaults
        bindings.bindings[.leftHalf] = custom
        // Ships unbound and sits on the Tiling tab, so the reset has to take it back to unbound.
        bindings.bindings[.nudgeLeft] = custom
        bindings.bindings[.focusLeft] = custom  // Mouse & Focus
        bindings.bindings[.previousDisplay] = custom  // Displays & Desktops
        bindings.bindings[.desktop1] = custom  // Displays & Desktops

        bindings.restoreTilingDefaults()

        XCTAssertEqual(bindings.bindings[.leftHalf], WindowArrangement.leftHalf.defaultHotkey)
        XCTAssertNil(bindings.bindings[.nudgeLeft])
        XCTAssertEqual(bindings.bindings[.focusLeft], custom)
        XCTAssertEqual(bindings.bindings[.previousDisplay], custom)
        XCTAssertEqual(bindings.bindings[.desktop1], custom)
    }

    /// A default chord recorded since on another tab's row stays with that row: restoring it
    /// would put it on a Tiling row that comes first in case order, and the other row's chord would
    /// stop firing.
    func testRestoringTilingDefaultsLeavesAChordAnotherTabNowHolds() {
        guard let leftDefault = WindowArrangement.leftHalf.defaultHotkey else {
            return XCTFail("Left half ships bound")
        }
        var bindings = WindowTilingBindings.defaults
        bindings.bindings[.leftHalf] = nil
        bindings.bindings[.focusLeft] = leftDefault  // Mouse & Focus

        bindings.restoreTilingDefaults()

        XCTAssertNil(bindings.bindings[.leftHalf])
        XCTAssertEqual(bindings.bindings[.focusLeft], leftDefault)
        XCTAssertEqual(bindings.bindings[.rightHalf], WindowArrangement.rightHalf.defaultHotkey)
        XCTAssertTrue(bindings.conflicts(with: .focusLeft).isEmpty)
    }

    /// The rows the Tiling tab draws and the rows its Restore defaults button resets are one set
    /// written down twice — the view's group table and the gating predicate the reset reads — and
    /// an arrangement added to one without the other would either be unresettable or be reset from
    /// a tab that never shows it.
    @MainActor
    func testTheTilingTabShowsExactlyTheArrangementsRestoreDefaultsResets() {
        // Read out here: `groups` belongs to a view, and the assertion's arguments are autoclosures
        // that run off the main actor.
        let shown = Set(TilingSettings.groups.flatMap(\.arrangements))
        XCTAssertEqual(shown, Set(WindowArrangement.allCases.filter { !$0.isUngated }))
    }

    // MARK: - Trigger collisions

    /// A chord the switcher trigger claims can never reach the tiling branch — the tap matches the
    /// trigger first — so the recorder has to refuse it rather than store a binding that looks set.
    @MainActor
    func testAChordMatchingTheSwitcherTriggerIsReported() {
        let behavior = BehaviorStore.shared
        let trigger = behavior.hotkey
        XCTAssertNotNil(WindowTilingBindings.triggerClaiming(trigger, in: behavior))
    }

    /// Shift is the reverse-direction modifier, not part of the trigger's identity, so ⇧ on top of
    /// the trigger's chord is still the trigger.
    @MainActor
    func testShiftDoesNotRescueAChordFromTheTrigger() {
        let behavior = BehaviorStore.shared
        let trigger = behavior.hotkey
        let shifted = Hotkey(
            keyCode: trigger.keyCode,
            modifierRaw: trigger.modifiers.union(.maskShift).rawValue)
        XCTAssertNotNil(WindowTilingBindings.triggerClaiming(shifted, in: behavior))
    }

    @MainActor
    func testDefaultTilingChordsAreClearOfTheTrigger() {
        let behavior = BehaviorStore.shared
        for (arrangement, chord) in bound {
            XCTAssertNil(
                WindowTilingBindings.triggerClaiming(chord, in: behavior),
                "\(arrangement.rawValue) collides with a switcher trigger")
        }
    }

    /// A scoped trigger is matched ahead of tiling with Shift ignored, exactly like the two
    /// built-ins — so one on ⌃⌘← takes Left half *and* ⌃⌘⇧← (Move to previous display) with it.
    /// Every per-row check used to ask about the built-ins alone.
    @MainActor
    func testAScopedTriggerClaimsATilingChordWhateverShiftDoes() {
        let ctrlCmd = CGEventFlags([.maskControl, .maskCommand]).rawValue
        let ctrlCmdShift = CGEventFlags([.maskControl, .maskCommand, .maskShift]).rawValue
        var scoped = ScopedTriggers()
        scoped.triggers = [
            ScopedTrigger(
                id: "a", hotkey: Hotkey(keyCode: 123, modifierRaw: ctrlCmd), scope: .allWindows)
        ]
        let behavior = BehaviorStore.shared

        XCTAssertEqual(
            WindowTilingBindings.triggerClaiming(
                Hotkey(keyCode: 123, modifierRaw: ctrlCmd), in: behavior, scoped: scoped),
            "the “All windows” shortcut")
        XCTAssertNotNil(
            WindowTilingBindings.triggerClaiming(
                Hotkey(keyCode: 123, modifierRaw: ctrlCmdShift), in: behavior, scoped: scoped))
        XCTAssertNil(
            WindowTilingBindings.triggerClaiming(
                Hotkey(keyCode: 124, modifierRaw: ctrlCmd), in: behavior, scoped: scoped))
    }

    /// A scoped row is claimed only by the scoped triggers listed ahead of it — the matcher takes
    /// the first in order, so the ones after lose to it — and an unbound one claims nothing.
    @MainActor
    func testOnlyTheScopedTriggersAheadOfARowCanClaimItsChord() {
        let ctrlCmd = CGEventFlags([.maskControl, .maskCommand]).rawValue
        let chord = Hotkey(keyCode: 123, modifierRaw: ctrlCmd)
        var scoped = ScopedTriggers()
        scoped.triggers = [
            ScopedTrigger(id: "first", hotkey: chord, scope: .frontApp),
            ScopedTrigger(id: "second", hotkey: chord, scope: .minimized),
            ScopedTrigger(id: "unbound", hotkey: Hotkey(keyCode: -1, modifierRaw: 0), scope: .tabs),
        ]
        let behavior = BehaviorStore.shared

        XCTAssertNil(
            WindowTilingBindings.triggerClaiming(
                chord, in: behavior, scoped: scoped.preceding("first")))
        XCTAssertEqual(
            WindowTilingBindings.triggerClaiming(
                chord, in: behavior, scoped: scoped.preceding("second")),
            "the “This app's windows” shortcut")
        XCTAssertEqual(scoped.preceding("unbound").triggers.map(\.id), ["first", "second"])
        XCTAssertNil(
            WindowTilingBindings.triggerClaiming(
                Hotkey(keyCode: 124, modifierRaw: ctrlCmd), in: behavior, scoped: scoped))
    }

    /// Every arrangement that ships bound holds a chord no other bound one holds.
    ///
    /// Restricted to the bound ones, and that is not a weakening of the invariant — it is the whole
    /// of it. Three families ship with no chord at all, and "they all share the absence of one" is
    /// not a collision: nothing fires, so nothing can shadow anything.
    func testEveryBoundArrangementHasADistinctDefaultChord() {
        let chords = bound.map { "\($0.1.keyCode):\($0.1.modifierRaw)" }
        XCTAssertEqual(Set(chords).count, bound.count)
        // A guard on the guard: if every arrangement somehow lost its default, the assertion above
        // would pass over an empty list.
        XCTAssertGreaterThan(bound.count, 10)
    }

    /// The three unbound families are unbound *on purpose* — see `defaultHotkey`. Asserted rather
    /// than left implicit, because the failure it prevents is silent in both directions: a chord
    /// added here claims a system-wide combination on every install that has tiling on, and one
    /// removed from a bound family leaves a documented default that does not exist.
    func testFocusSwapAndNudgeShipUnbound() {
        for arrangement in WindowArrangement.focusMoves + WindowArrangement.swaps
            + WindowArrangement.nudges
        {
            XCTAssertNil(
                arrangement.defaultHotkey, "\(arrangement.rawValue) should ship unbound")
        }
        for arrangement in [WindowArrangement.topThird, .bottomThird, .leftTwoThirds, .rightTwoThirds] {
            XCTAssertNil(arrangement.defaultHotkey, "\(arrangement.rawValue) should ship unbound")
        }
        XCTAssertNotNil(WindowArrangement.larger.defaultHotkey)
        XCTAssertNotNil(WindowArrangement.smaller.defaultHotkey)
    }

    /// Every default is anchored on ⌃⌘, the combination macOS leaves almost entirely free.
    ///
    /// Containment rather than equality, because the arrows carry three families that share a key
    /// and are told apart by what is stacked on top: the halves are bare ⌃⌘, the display moves add
    /// ⇧ ("throw it further"), and the Desktop moves add ⌥ ("further still"). ⇧ never reaches
    /// `heldModifiers` at all — it is masked there, since Shift only ever means "backwards" — so
    /// before the Desktop moves existed equality and containment could not be told apart, and
    /// equality was the tighter-looking way to write it. ⌥ is a real held modifier, so they part
    /// company here. The invariant that matters is the anchor, not the absence of qualifiers.
    func testDefaultChordsAllHoldControlCommand() {
        let anchor = CGEventFlags.maskControl.union(.maskCommand)
        for (arrangement, chord) in bound {
            XCTAssertTrue(
                chord.heldModifiers.isSuperset(of: anchor),
                "\(arrangement.rawValue) should be anchored on ⌃⌘")
        }
    }

    /// The qualifier stacking above, asserted directly: bare ⌃⌘ tiles, ⌥ on top moves a Desktop.
    /// Without this the containment test would pass just as happily if every Desktop default
    /// quietly became a bare ⌃⌘ chord and started shadowing a half.
    func testDesktopMovesQualifyTheAnchorWithOption() throws {
        for arrangement in [WindowArrangement.previousDesktop, .nextDesktop] {
            XCTAssertTrue(
                try XCTUnwrap(arrangement.defaultHotkey).heldModifiers.contains(.maskAlternate),
                "\(arrangement.rawValue) should add ⌥ to the anchor")
        }
        XCTAssertFalse(
            try XCTUnwrap(WindowArrangement.leftHalf.defaultHotkey).heldModifiers
                .contains(.maskAlternate))
    }

    /// The shifted display moves must stay distinct from the unshifted halves they share a key with,
    /// or throwing a window to the next display would just tile it right.
    func testDisplayMovesAreDistinctFromTheHalvesTheyShareAKeyWith() throws {
        var tiling = WindowTilingBindings.defaults
        tiling.isEnabled = true
        let half = try XCTUnwrap(WindowArrangement.leftHalf.defaultHotkey)
        let move = try XCTUnwrap(WindowArrangement.previousDisplay.defaultHotkey)
        XCTAssertEqual(half.keyCode, move.keyCode)
        XCTAssertEqual(tiling.arrangement(code: half.keyCode, flags: half.modifiers), .leftHalf)
        XCTAssertEqual(
            tiling.arrangement(code: move.keyCode, flags: move.modifiers), .previousDisplay)
    }

    // MARK: - Thirds

    /// Edges meet to within floating-point noise. The right third is measured back from the area's
    /// trailing edge rather than forward from two widths, so the two meet at a value that differs in
    /// the last bits — a gap of about 2×10⁻¹³ points, which is not a seam anyone can see.
    func testThirdsSpanTheAreaWithoutGaps() {
        XCTAssertEqual(frame(.leftThird)?.minX, area.minX)
        XCTAssertEqual(frame(.leftThird)?.maxX ?? 0, frame(.centerThird)?.minX ?? 0, accuracy: 0.001)
        XCTAssertEqual(frame(.centerThird)?.maxX ?? 0, frame(.rightThird)?.minX ?? 0, accuracy: 0.001)
        XCTAssertEqual(frame(.rightThird)?.maxX, area.maxX)
    }

    func testThirdsAreFullHeight() {
        for arrangement in [WindowArrangement.leftThird, .centerThird, .rightThird] {
            XCTAssertEqual(frame(arrangement)?.height, area.height)
            XCTAssertEqual(frame(arrangement)?.width ?? 0, area.width / 3, accuracy: 0.001)
        }
    }

    /// A third is already a third — pressing it twice must not start resizing it.
    func testThirdsDoNotCycle() {
        for arrangement in [WindowArrangement.leftThird, .centerThird, .rightThird] {
            XCTAssertFalse(arrangement.cycles)
        }
    }

    // MARK: - Display moves

    /// Not computed from the current screen: the caller re-runs them against the destination.
    func testDisplayMovesHaveNoComputedFrame() {
        XCTAssertNil(frame(.previousDisplay))
        XCTAssertNil(frame(.nextDisplay))
    }

    func testOnlyDisplayMovesCarryAStep() {
        XCTAssertEqual(WindowArrangement.previousDisplay.displayStep, -1)
        XCTAssertEqual(WindowArrangement.nextDisplay.displayStep, 1)
        for arrangement in WindowArrangement.allCases
        where arrangement != .previousDisplay && arrangement != .nextDisplay {
            XCTAssertNil(arrangement.displayStep, "\(arrangement.rawValue) is not a display move")
        }
    }

    // MARK: - Rows, and two-thirds

    /// The thirds turned on their side: full width, a third of the height, and the bottom one flush
    /// with the bottom edge rather than two heights down from the top.
    func testRowThirdsSpanTheWidthAndSitFlush() throws {
        let top = try XCTUnwrap(frame(.topThird))
        XCTAssertEqual(top.origin, CGPoint(x: 0, y: 25))
        XCTAssertEqual(top.width, area.width)
        XCTAssertEqual(top.height, area.height / 3, accuracy: 0.001)
        let bottom = try XCTUnwrap(frame(.bottomThird))
        XCTAssertEqual(bottom.maxY, area.maxY)
        XCTAssertEqual(bottom.width, area.width)
        XCTAssertEqual(bottom.height, area.height / 3, accuracy: 0.001)
    }

    func testTwoThirdsTakeTwoThirdsOfTheWidthOnTheRightSide() throws {
        let left = try XCTUnwrap(frame(.leftTwoThirds))
        XCTAssertEqual(left.origin, CGPoint(x: 0, y: 25))
        XCTAssertEqual(left.height, area.height)
        XCTAssertEqual(left.width, area.width * 2 / 3, accuracy: 0.001)
        let right = try XCTUnwrap(frame(.rightTwoThirds))
        XCTAssertEqual(right.maxX, area.maxX)
        XCTAssertEqual(right.width, area.width * 2 / 3, accuracy: 0.001)
    }

    /// A two-thirds tile and the matching third have to add up to the screen, or the pair they exist
    /// to make leaves a stripe of desktop between them.
    func testTwoThirdsAndTheOppositeThirdMeet() throws {
        let left = try XCTUnwrap(frame(.leftTwoThirds))
        let right = try XCTUnwrap(frame(.rightThird))
        XCTAssertEqual(left.maxX, right.minX, accuracy: 0.001)
    }

    // MARK: - Larger and smaller

    /// Growing and shrinking are anchored on the window's own centre, so a press of each returns it
    /// to where it started. Anchored on the origin instead, the window walks across the screen.
    func testGrowingThenShrinkingReturnsTheWindowToItsCentre() throws {
        let grown = try XCTUnwrap(frame(.larger))
        XCTAssertEqual(grown.midX, window.midX, accuracy: 0.001)
        XCTAssertEqual(grown.midY, window.midY, accuracy: 0.001)
        XCTAssertEqual(
            grown.width, window.width + area.width * WindowArrangement.sizeStepFraction,
            accuracy: 0.001)
        let shrunk = WindowArrangement.smaller.frame(in: area, current: grown, fraction: 0.5)
        XCTAssertEqual(shrunk?.width ?? 0, window.width, accuracy: 0.001)
        XCTAssertEqual(shrunk?.height ?? 0, window.height, accuracy: 0.001)
    }

    /// The step is a fraction of the *screen*, not of the window, so it is the same distance however
    /// small the window is — five per cent of a 200pt palette would be ten points, and a chord that
    /// visibly does nothing reads as broken.
    func testTheSizeStepIsMeasuredAgainstTheScreen() throws {
        let small = CGRect(x: 100, y: 100, width: 200, height: 150)
        let grown = try XCTUnwrap(
            WindowArrangement.larger.frame(in: area, current: small, fraction: 0.5))
        XCTAssertEqual(
            grown.width - small.width, area.width * WindowArrangement.sizeStepFraction,
            accuracy: 0.001)
    }

    func testGrowingStopsAtTheScreenAndStaysOnIt() throws {
        let huge = CGRect(x: 0, y: 25, width: 1590, height: 995)
        let grown = try XCTUnwrap(
            WindowArrangement.larger.frame(in: area, current: huge, fraction: 0.5))
        XCTAssertLessThanOrEqual(grown.width, area.width)
        XCTAssertLessThanOrEqual(grown.height, area.height)
        XCTAssertGreaterThanOrEqual(grown.minX, area.minX)
        XCTAssertLessThanOrEqual(grown.maxY, area.maxY)
    }

    /// Shrinking has a floor, so holding the key cannot end at a window too small to grab.
    func testShrinkingRefusesToGoBelowTheFloor() {
        let tiny = CGRect(x: 700, y: 500, width: 130, height: 130)
        XCTAssertNil(
            WindowArrangement.smaller.frame(in: area, current: tiny, fraction: 0.5),
            "a press that would take the window under the floor should do nothing")
    }

    /// "Larger" on a window taller than the usable area — one reaching under the Dock — grows it
    /// across and leaves its height alone, rather than cutting it back to the screen.
    func testLargerNeverShrinksAnAxisTheWindowAlreadyOverflows() throws {
        let tall = CGRect(x: 400, y: 25, width: 800, height: 1100)
        let grown = try XCTUnwrap(
            WindowArrangement.larger.frame(in: area, current: tall, fraction: 0.5))
        XCTAssertEqual(grown.minY, tall.minY)
        XCTAssertEqual(grown.height, tall.height)
        XCTAssertEqual(
            grown.width, tall.width + area.width * WindowArrangement.sizeStepFraction,
            accuracy: 0.001)
    }

    /// The floor is on shrinking. A window that starts under it can still be made larger.
    func testLargerGrowsAWindowStartingUnderTheFloor() throws {
        let tiny = CGRect(x: 700, y: 500, width: 60, height: 40)
        let grown = try XCTUnwrap(
            WindowArrangement.larger.frame(in: area, current: tiny, fraction: 0.5))
        XCTAssertGreaterThan(grown.width, tiny.width)
        XCTAssertGreaterThan(grown.height, tiny.height)
    }

    // MARK: - Nudges

    func testEachNudgeMovesItsOwnWayAndKeepsTheSize() throws {
        for arrangement in WindowArrangement.nudges {
            let moved = try XCTUnwrap(frame(arrangement))
            XCTAssertEqual(moved.size, window.size, "\(arrangement.rawValue) resized the window")
        }
        let dx = area.width * WindowArrangement.sizeStepFraction
        let dy = area.height * WindowArrangement.sizeStepFraction
        XCTAssertEqual(frame(.nudgeRight)?.minX ?? 0, window.minX + dx, accuracy: 0.001)
        XCTAssertEqual(frame(.nudgeLeft)?.minX ?? 0, window.minX - dx, accuracy: 0.001)
        // Top-left origin: up is the smaller y.
        XCTAssertEqual(frame(.nudgeUp)?.minY ?? 0, window.minY - dy, accuracy: 0.001)
        XCTAssertEqual(frame(.nudgeDown)?.minY ?? 0, window.minY + dy, accuracy: 0.001)
    }

    /// A nudge stops at the edge rather than walking the window off the display — a chord pressed
    /// repeatedly and without looking must not be able to lose a window.
    func testANudgeStopsAtTheScreenEdge() throws {
        let atEdge = CGRect(x: 0, y: 25, width: 400, height: 300)
        let pushed = try XCTUnwrap(
            WindowArrangement.nudgeLeft.frame(in: area, current: atEdge, fraction: 0.5))
        XCTAssertEqual(pushed, atEdge)
        let up = try XCTUnwrap(
            WindowArrangement.nudgeUp.frame(in: area, current: atEdge, fraction: 0.5))
        XCTAssertEqual(up, atEdge)
    }

    // MARK: - Focus and swap carry no frame

    /// Both are dispatched before the tiler is reached, and neither has a frame computable from one
    /// screen — focus moves no window, and a swap needs a second window this function never sees.
    func testFocusAndSwapHaveNoComputedFrame() {
        for arrangement in WindowArrangement.focusMoves + WindowArrangement.swaps {
            XCTAssertNil(frame(arrangement), "\(arrangement.rawValue) should compute no frame")
        }
    }

    func testEachDirectionalFamilyStepsAllFourWays() {
        XCTAssertEqual(WindowArrangement.focusLeft.focusStep, .left)
        XCTAssertEqual(WindowArrangement.focusDown.focusStep, .down)
        XCTAssertEqual(WindowArrangement.swapRight.swapStep, .right)
        XCTAssertEqual(WindowArrangement.nudgeUp.nudgeStep, .up)
        // Disjoint: nothing is two of these at once, or the controller's branch order would decide
        // what a chord means.
        for arrangement in WindowArrangement.allCases {
            let kinds = [
                arrangement.focusStep != nil, arrangement.swapStep != nil,
                arrangement.nudgeStep != nil, arrangement.sizeStep != nil,
                arrangement.displayStep != nil, arrangement.desktopStep != nil,
            ].filter { $0 }
            XCTAssertLessThanOrEqual(
                kinds.count, 1, "\(arrangement.rawValue) belongs to two families")
        }
    }

    /// The relative families cannot be a launch arrangement: every one of them is defined against
    /// where the window already is, and a window that has only just appeared is wherever its app put
    /// it — so "a little bigger than that" is not a placement anyone can have meant.
    func testTheRelativeFamiliesAreNotLaunchable() {
        for arrangement in WindowArrangement.nudges + WindowArrangement.swaps
            + [WindowArrangement.larger, .smaller]
        {
            XCTAssertFalse(
                WindowArrangement.launchable.contains(arrangement),
                "\(arrangement.rawValue) should not be offered as a launch arrangement")
        }
        XCTAssertTrue(WindowArrangement.launchable.contains(.leftHalf))
        XCTAssertTrue(WindowArrangement.launchable.contains(.topThird))
    }
}

/// The cross-display carry: the arithmetic behind both the ⌃⇧⌘-←/→ chord and the in-switcher
/// move. It was written out twice, identically, each copy documenting that it had to agree with the
/// other, and neither covered by a test — so the promise that a window thrown either way lands in
/// the same place rested on nobody editing one of them.
final class CarriedFrameTests: XCTestCase {
    /// A 1600x1000 laptop at the origin, and a 1000x800 external to its right.
    private let laptop = CGRect(x: 0, y: 0, width: 1600, height: 1000)
    private let external = CGRect(x: 1600, y: 0, width: 1000, height: 800)

    func testFractionalPositionIsPreserved() {
        // A quarter across and a fifth down, 400x200.
        let window = CGRect(x: 400, y: 200, width: 400, height: 200)
        let moved = WindowTiler.carried(window, from: laptop, to: external)
        XCTAssertEqual(moved.minX, external.minX + 250, accuracy: 0.001)
        XCTAssertEqual(moved.minY, external.minY + 160, accuracy: 0.001)
        XCTAssertEqual(moved.size, window.size)
    }

    /// The retrofit that had already drifted once: without it a window filling a 4K external
    /// arrives on a laptop screen at 4K, pinned top-left with most of it off the bottom and right.
    func testAWindowTooLargeForTheDestinationIsShrunkToFit() {
        let window = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let moved = WindowTiler.carried(window, from: laptop, to: external)
        XCTAssertEqual(moved.size, external.size)
    }

    func testTheResultNeverHangsOffTheDestination() {
        // Hard against the laptop's bottom-right corner.
        let window = CGRect(x: 1200, y: 800, width: 400, height: 200)
        let moved = WindowTiler.carried(window, from: laptop, to: external)
        XCTAssertGreaterThanOrEqual(moved.minX, external.minX)
        XCTAssertGreaterThanOrEqual(moved.minY, external.minY)
        XCTAssertLessThanOrEqual(moved.maxX, external.maxX)
        XCTAssertLessThanOrEqual(moved.maxY, external.maxY)
    }

    /// A zero-width source would divide by zero. It cannot happen with real displays, and the guard
    /// is one line, so it is asserted rather than argued about.
    func testAZeroSizedSourceDoesNotProduceNaN() {
        let empty = CGRect(x: 0, y: 0, width: 0, height: 0)
        let moved = WindowTiler.carried(CGRect(x: 0, y: 0, width: 100, height: 100),
                                        from: empty, to: external)
        XCTAssertEqual(moved.origin, external.origin)
        XCTAssertFalse(moved.minX.isNaN || moved.minY.isNaN)
    }

    /// A round trip is not required to be the identity — the destination can be too small to give
    /// the size back — but between two displays of the same size it must be.
    func testARoundTripBetweenEqualDisplaysIsTheIdentity() {
        let twin = CGRect(x: 1600, y: 0, width: 1600, height: 1000)
        let window = CGRect(x: 400, y: 200, width: 400, height: 200)
        let there = WindowTiler.carried(window, from: laptop, to: twin)
        let back = WindowTiler.carried(there, from: twin, to: laptop)
        XCTAssertEqual(back.minX, window.minX, accuracy: 0.001)
        XCTAssertEqual(back.minY, window.minY, accuracy: 0.001)
        XCTAssertEqual(back.size, window.size)
    }
}

/// The tiler's per-window memory — the restore slot and the width cycle — and the relative display
/// step, as the pure rules `WindowTiler.apply` runs them by. The table itself lives on the tiler's
/// queue and needs a real window; these are the decisions it makes with it.
final class TilingMemoryTests: XCTestCase {
    private let desk = [CGRect(x: 0, y: 25, width: 1600, height: 975)]
    private let original = CGRect(x: 300, y: 200, width: 700, height: 500)
    private let left = CGRect(x: 0, y: 25, width: 800, height: 975)
    private let right = CGRect(x: 800, y: 25, width: 800, height: 975)
    private let full = CGRect(x: 0, y: 25, width: 1600, height: 975)

    private typealias Slot = WindowTiler.RestorePoint

    /// Plays a run of presses against a window at `start`, the way `apply` does: a tile records
    /// and moves the window to its frame, a restore swaps and moves it to the saved frame. Returns
    /// where the window ends up.
    private func play(_ presses: [CGRect?], from start: CGRect) -> CGRect {
        var slot: Slot?
        var window = start
        for press in presses {
            if let tile = press {
                slot = Slot.afterTile(slot, current: window, desk: desk)
                window = tile
                slot?.tiled = [window]
            } else if let saved = slot {
                slot = Slot.afterRestore(saved, current: window, desk: desk)
                window = saved.frame
                slot?.tiled = [window]
            }
        }
        return window
    }

    // MARK: - Restore

    func testRestoreUndoesATile() {
        XCTAssertEqual(play([left, nil], from: original), original)
    }

    func testRestoreTwiceRedoesTheTile() {
        XCTAssertEqual(play([left, nil, nil], from: original), left)
    }

    /// Later tiles do not move the anchor: restore goes back to before any of it started.
    func testRestoreAfterSeveralTilesGoesBackToTheStart() {
        XCTAssertEqual(play([left, right, full, nil], from: original), original)
    }

    /// The reported case. Tile left, restore, maximize — and the next restore brought back the left
    /// half, because the entry the first restore left behind was kept as though it were an anchor.
    func testATileAfterARestoreRecordsWhereTheWindowActuallyIs() {
        XCTAssertEqual(play([left, nil, full, nil], from: original), original)
    }

    /// Undo, redo, then tile somewhere else: the anchor is still the frame from before tiling.
    func testATileAfterARedoKeepsTheAnchor() {
        XCTAssertEqual(play([left, nil, nil, right, nil], from: original), original)
    }

    /// A window moved by hand after a restore is where the next tile starts from, and so where the
    /// restore after it returns.
    func testATileAfterARestoreAndAHandMoveRestoresTheHandMove() {
        let moved = CGRect(x: 500, y: 300, width: 600, height: 400)
        var slot = Slot.afterTile(nil, current: original, desk: desk)
        slot = Slot.afterRestore(slot, current: left, desk: desk)
        slot = Slot.afterTile(slot, current: moved, desk: desk)
        XCTAssertEqual(slot.frame, moved)
        XCTAssertFalse(slot.isRedo)
    }

    func testRestoreFlagsWhatItWritesAsARedoAndTheNextRestoreClearsIt() {
        let anchor = Slot.afterTile(nil, current: original, desk: desk)
        XCTAssertFalse(anchor.isRedo)
        let undone = Slot.afterRestore(anchor, current: left, desk: desk)
        XCTAssertTrue(undone.isRedo)
        XCTAssertEqual(undone.frame, left)
        let redone = Slot.afterRestore(undone, current: original, desk: desk)
        XCTAssertFalse(redone.isRedo)
        XCTAssertEqual(redone.frame, original)
    }

    /// The redo entry carries the undone tile's placement, so the tile a second restore puts back
    /// is still one a display move can re-apply — a right half restored twice used to move to the
    /// next display at its absolute size instead.
    func testARedoEntryCarriesTheUndoneTilesPlacement() {
        var anchor = Slot.afterTile(nil, current: original, desk: desk)
        anchor.tiled = [left]
        anchor.placement = Slot.Placement(arrangement: .leftHalf, fraction: 0.5)
        let undone = Slot.afterRestore(anchor, current: left, desk: desk)
        XCTAssertEqual(undone.placement?.arrangement, .leftHalf)
        // Flipping back to an anchor carries nothing: the frame a redo wrote gets its placement
        // from the write itself, and the anchor frame never had one.
        let redone = Slot.afterRestore(undone, current: original, desk: desk)
        XCTAssertNil(redone.placement)
    }

    /// A window moved by hand since its tile is not at that tile, so the placement describes a
    /// frame the redo entry does not hold and must not ride along.
    func testAHandMovedWindowsRedoEntryCarriesNoPlacement() {
        var anchor = Slot.afterTile(nil, current: original, desk: desk)
        anchor.tiled = [right]
        anchor.placement = Slot.Placement(arrangement: .rightHalf, fraction: 0.5)
        let undone = Slot.afterRestore(anchor, current: left, desk: desk)
        XCTAssertNil(undone.placement)
    }

    // MARK: - Restore chains

    /// A window and its slot, moved the way `apply` moves them: a tile or restore records where
    /// the write left the window, a hand move records nothing.
    private struct Sim {
        var slot: Slot?
        var window: CGRect
        let desk: [CGRect]

        mutating func tile(to frame: CGRect, anchor: CGRect? = nil) {
            slot = Slot.afterTile(slot, current: anchor ?? window, desk: desk)
            window = frame
            slot?.tiled = [frame]
        }

        mutating func restore() {
            guard let saved = slot else { return }
            slot = Slot.afterRestore(saved, current: window, desk: desk)
            window = saved.frame
            slot?.tiled = [window]
        }

        mutating func byHand(to frame: CGRect) { window = frame }

        /// A display move of a window that was at its tile refreshes what is remembered.
        mutating func moveDisplay(to frame: CGRect) {
            if let slot, slot.isAtTile(window) { self.slot?.tiled = [frame] }
            window = frame
        }
    }

    /// Tile, resize by hand, tile again: restore goes back to the hand-made frame, not to the one
    /// from before the first tile.
    func testRestoreAfterAHandMoveBetweenTilesGoesBackToTheHandMove() {
        let manual = CGRect(x: 100, y: 100, width: 640, height: 480)
        var sim = Sim(slot: nil, window: original, desk: desk)
        sim.tile(to: left)
        sim.byHand(to: manual)
        sim.tile(to: right)
        sim.restore()
        XCTAssertEqual(sim.window, manual)
    }

    func testTileThenTileThenRestoreGoesBackToTheOriginal() {
        var sim = Sim(slot: nil, window: original, desk: desk)
        sim.tile(to: left)
        sim.tile(to: right)
        sim.restore()
        XCTAssertEqual(sim.window, original)
    }

    func testRedoThenTileStillRestoresToTheOriginal() {
        var sim = Sim(slot: nil, window: original, desk: desk)
        sim.tile(to: left)
        sim.restore()
        sim.restore()
        XCTAssertEqual(sim.window, left)
        sim.tile(to: right)
        sim.restore()
        XCTAssertEqual(sim.window, original)
    }

    /// Dragged out of the tile and dropped in another zone: the drop is half off the screen, but the
    /// drag started from the tile, so restore still returns to before any of it.
    func testADragSnapFromATileRestoresToTheOriginal() {
        var sim = Sim(slot: nil, window: original, desk: desk)
        sim.tile(to: left)
        sim.tile(to: right, anchor: left)
        sim.restore()
        XCTAssertEqual(sim.window, original)
    }

    /// A window dragged from somewhere free to a zone: the anchor is where it was picked up, not
    /// where the cursor hit the edge.
    func testADragSnapRecordsWhereTheWindowWasPickedUp() {
        let dropped = CGRect(x: -300, y: 400, width: 700, height: 500)
        var sim = Sim(slot: nil, window: dropped, desk: desk)
        sim.tile(to: left, anchor: original)
        sim.restore()
        XCTAssertEqual(sim.window, original)
    }

    /// Un-snap: a tiled window dragged out is resized to the anchor's size mid-drag, then dropped in
    /// a zone. The drop is tiled with the tile as its anchor, so the slot is kept and restore still
    /// goes back to before the first tile — the un-snap never touches the slot.
    func testADragOutOfATileThenIntoAZoneKeepsTheOriginalAnchor() {
        var sim = Sim(slot: nil, window: original, desk: desk)
        sim.tile(to: left)
        let slot = sim.slot
        XCTAssertEqual(slot?.isAtTile(left), true)
        XCTAssertEqual(slot?.isRedo, false)
        // Dragged out, shrunk to the anchor's size and carried to the edge.
        sim.byHand(to: CGRect(origin: CGPoint(x: -200, y: 300), size: original.size))
        sim.tile(to: right, anchor: left)
        XCTAssertEqual(sim.slot?.frame, original)
        sim.restore()
        XCTAssertEqual(sim.window, original)
    }

    /// Dropped in no zone: the window stays at the anchor's size, no longer at its tile, so the next
    /// tile records wherever it was dropped — like any window moved by hand — and un-snap will not
    /// fire again for it (it is not at the tile it was left in).
    func testADragOutOfATileIntoNoZoneIsAnOrdinaryHandMove() {
        var sim = Sim(slot: nil, window: original, desk: desk)
        sim.tile(to: left)
        let dropped = CGRect(origin: CGPoint(x: 500, y: 300), size: original.size)
        sim.byHand(to: dropped)
        XCTAssertEqual(sim.slot?.isAtTile(dropped), false)
        sim.tile(to: right)
        sim.restore()
        XCTAssertEqual(sim.window, dropped)
    }

    // MARK: - Un-snap geometry

    /// A right half picked up at (960, 0), 960 wide, carried 100pt right and 40 down before the
    /// tiler's queue ran; the anchor it came from was 640 wide.
    private let tile = CGRect(x: 960, y: 0, width: 960, height: 1080)

    private func unsnapped(grabX: CGFloat, to size: CGSize) -> CGRect {
        WindowTiler.unsnappedFrame(
            current: tile.offsetBy(dx: 100, dy: 40), pickedUp: tile,
            grab: CGPoint(x: grabX, y: 10), size: size)
    }

    /// Held at its left end, the window keeps its left edge where the cursor took it.
    func testUnsnapHeldAtTheLeftKeepsTheLeftEdge() {
        let frame = unsnapped(grabX: 960, to: CGSize(width: 640, height: 480))
        XCTAssertEqual(frame, CGRect(x: 1060, y: 40, width: 640, height: 480))
    }

    /// Held in the middle, the cursor stays over the middle of the smaller window.
    func testUnsnapHeldInTheMiddleKeepsTheMiddleUnderTheCursor() {
        let frame = unsnapped(grabX: 1440, to: CGSize(width: 640, height: 480))
        XCTAssertEqual(frame.minX, 1060 + 160)
        XCTAssertEqual(frame.midX, tile.midX + 100)
    }

    /// Held at its right end, the window's right end stays under the cursor.
    func testUnsnapHeldAtTheRightKeepsTheRightEdge() {
        let frame = unsnapped(grabX: 1920, to: CGSize(width: 640, height: 480))
        XCTAssertEqual(frame.maxX, tile.maxX + 100)
    }

    /// An anchor wider than the tile grows the window about the same grab fraction.
    func testUnsnapToAWiderAnchorGrowsAboutTheGrab() {
        let wide = CGSize(width: 1440, height: 900)
        let left = unsnapped(grabX: 960, to: wide)
        let middle = unsnapped(grabX: 1440, to: wide)
        let right = unsnapped(grabX: 1920, to: wide)
        XCTAssertEqual(left.minX, 1060)
        XCTAssertEqual(middle.minX, 1060 - 240)
        XCTAssertEqual(right.minX, 1060 - 480)
        XCTAssertEqual(right.maxX, tile.maxX + 100)
        XCTAssertEqual(middle.size, wide)
    }

    /// `y` is the title bar's and never changes; a grab outside the window clamps to its ends.
    func testUnsnapKeepsYAndClampsAGrabOutsideTheWindow() {
        let size = CGSize(width: 640, height: 480)
        XCTAssertEqual(unsnapped(grabX: 1440, to: size).minY, 40)
        XCTAssertEqual(unsnapped(grabX: 0, to: size).minX, unsnapped(grabX: 960, to: size).minX)
        XCTAssertEqual(unsnapped(grabX: 5000, to: size).minX, unsnapped(grabX: 1920, to: size).minX)
    }

    func testANudgeOrSizeStepBetweenTilesKeepsTheAnchor() {
        var sim = Sim(slot: nil, window: original, desk: desk)
        sim.tile(to: left)
        sim.tile(to: left.insetBy(dx: -40, dy: -40))
        sim.restore()
        XCTAssertEqual(sim.window, original)
    }

    func testADisplayMoveOfATiledWindowKeepsTheChain() {
        let onOther = CGRect(x: 1600, y: 0, width: 960, height: 1080)
        var sim = Sim(slot: nil, window: original, desk: desk)
        sim.tile(to: left)
        sim.moveDisplay(to: onOther)
        sim.tile(to: right)
        sim.restore()
        XCTAssertEqual(sim.window, original)
    }

    // MARK: - Re-tiling on a display move

    private let laptop = CGRect(x: 0, y: 25, width: 1512, height: 900)
    private let external = CGRect(x: 1512, y: 0, width: 2560, height: 1400)

    private func tiledSlot(_ arrangement: WindowArrangement, fraction: CGFloat = 0.5, at frame: CGRect)
        -> Slot
    {
        var slot = Slot(frame: original, desk: desk)
        slot.tiled = [frame]
        slot.placement = .init(arrangement: arrangement, fraction: fraction)
        return slot
    }

    func testATiledWindowIsReTiledOnTheOtherDisplay() {
        let rightHalf = CGRect(x: 1512 + 1280, y: 0, width: 1280, height: 1400)
        let slot = tiledSlot(.rightHalf, at: rightHalf)
        let moved = WindowTiler.displayMoveTarget(
            current: rightHalf, from: external, to: laptop, slot: slot, gap: 0)
        XCTAssertEqual(moved, CGRect(x: 756, y: 25, width: 756, height: 900))
    }

    func testAReTiledWindowTakesTheGap() {
        let rightHalf = CGRect(x: 1512 + 1280, y: 0, width: 1280, height: 1400)
        let slot = tiledSlot(.rightHalf, at: rightHalf)
        let moved = WindowTiler.displayMoveTarget(
            current: rightHalf, from: external, to: laptop, slot: slot, gap: 10)
        XCTAssertEqual(moved, CGRect(x: 761, y: 35, width: 741, height: 880))
    }

    func testAReTiledWindowKeepsItsCycleWidth() {
        let wide = CGRect(x: 1512 + 2560 / 3, y: 0, width: 2560 * 2 / 3, height: 1400)
        let slot = tiledSlot(.rightHalf, fraction: 2.0 / 3, at: wide)
        let moved = WindowTiler.displayMoveTarget(
            current: wide, from: external, to: laptop, slot: slot, gap: 0)
        XCTAssertEqual(moved.width, 1008, accuracy: 0.001)
        XCTAssertEqual(moved.maxX, 1512, accuracy: 0.001)
    }

    /// Moved by hand since the tile: the size someone chose is kept, exactly as before.
    func testAWindowMovedSinceItsTileIsCarriedNotReTiled() {
        let rightHalf = CGRect(x: 1512 + 1280, y: 0, width: 1280, height: 1400)
        let slot = tiledSlot(.rightHalf, at: rightHalf)
        let hand = rightHalf.offsetBy(dx: -200, dy: 50)
        XCTAssertEqual(
            WindowTiler.displayMoveTarget(
                current: hand, from: external, to: laptop, slot: slot, gap: 0),
            WindowTiler.carried(hand, from: external, to: laptop))
    }

    func testAWindowWithNoTileOnRecordIsCarried() {
        let window = CGRect(x: 1600, y: 100, width: 800, height: 600)
        XCTAssertEqual(
            WindowTiler.displayMoveTarget(
                current: window, from: external, to: laptop, slot: nil, gap: 0),
            WindowTiler.carried(window, from: external, to: laptop))
    }

    func testOnlyFractionArrangementsAreReTiled() {
        XCTAssertTrue(WindowArrangement.rightHalf.isPureFraction)
        XCTAssertTrue(WindowArrangement.bottomRight.isPureFraction)
        XCTAssertTrue(WindowArrangement.maximize.isPureFraction)
        XCTAssertTrue(WindowArrangement.almostMaximize.isPureFraction)
        XCTAssertFalse(WindowArrangement.center.isPureFraction)
        XCTAssertFalse(WindowArrangement.maximizeHeight.isPureFraction)
        XCTAssertFalse(WindowArrangement.larger.isPureFraction)
        XCTAssertFalse(WindowArrangement.nudgeLeft.isPureFraction)
        XCTAssertFalse(WindowArrangement.growRight.isPureFraction)
        XCTAssertFalse(WindowArrangement.restore.isPureFraction)
    }

    // MARK: - Refused sizes

    private let area = CGRect(x: 0, y: 25, width: 1280, height: 975)

    func testARightThirdWithAMinimumWidthStaysFlushRight() {
        let target = CGRect(x: 853.333, y: 25, width: 426.667, height: 975)
        let actual = CGRect(x: 853.333, y: 25, width: 600, height: 975)
        let origin = WindowTiler.corrected(target: target, actual: actual, area: area, gap: 0)
        XCTAssertEqual(origin?.x ?? 0, 680, accuracy: 0.001)
        XCTAssertEqual(origin?.y ?? 0, 25, accuracy: 0.001)
    }

    func testARightThirdWithAGapKeepsTheGap() {
        let target = CGRect(x: 863.333, y: 35, width: 406.667, height: 955)
        let actual = CGRect(x: 863.333, y: 35, width: 600, height: 955)
        let origin = WindowTiler.corrected(target: target, actual: actual, area: area, gap: 10)
        XCTAssertEqual(origin?.x ?? 0, 670, accuracy: 0.001)
    }

    func testABottomHalfThatCameBackShortStaysOnTheBottom() {
        let target = CGRect(x: 0, y: 512.5, width: 1280, height: 487.5)
        let actual = CGRect(x: 0, y: 512.5, width: 1280, height: 400)
        let origin = WindowTiler.corrected(target: target, actual: actual, area: area, gap: 0)
        XCTAssertEqual(origin?.y ?? 0, 600, accuracy: 0.001)
        XCTAssertEqual(origin?.x ?? 0, 0, accuracy: 0.001)
    }

    func testAMiddleThirdThatCameBackWiderStaysCentred() {
        let target = CGRect(x: 426.667, y: 25, width: 426.667, height: 975)
        let actual = CGRect(x: 426.667, y: 25, width: 600, height: 975)
        let origin = WindowTiler.corrected(target: target, actual: actual, area: area, gap: 0)
        XCTAssertEqual(origin?.x ?? 0, 340, accuracy: 0.001)
    }

    func testAWindowLargerThanTheAreaPinsToTheMinEdge() {
        let target = CGRect(x: 640, y: 25, width: 640, height: 975)
        let actual = CGRect(x: 640, y: 25, width: 1500, height: 975)
        let origin = WindowTiler.corrected(target: target, actual: actual, area: area, gap: 0)
        XCTAssertEqual(origin?.x ?? 1, 0, accuracy: 0.001)
    }

    func testALeftHalfThatCameBackWiderKeepsItsLeftEdge() {
        let target = CGRect(x: 0, y: 25, width: 640, height: 975)
        let actual = CGRect(x: 0, y: 25, width: 700, height: 975)
        XCTAssertNil(WindowTiler.corrected(target: target, actual: actual, area: area, gap: 0))
    }

    /// Electron and Chromium apply writes late: the frame read back is still the old one, and
    /// correcting against it would move a window that is about to land correctly.
    func testALateWriteIsLeftAlone() {
        let target = CGRect(x: 853.333, y: 25, width: 426.667, height: 975)
        let stale = CGRect(x: 200, y: 100, width: 600, height: 400)
        XCTAssertNil(WindowTiler.corrected(target: target, actual: stale, area: area, gap: 0))
    }

    /// The hard case of the late write: the old frame *shares* the target's origin — centre third
    /// to right two-thirds — so the origin check alone could not tell it from a refused size, and
    /// the "correction" put a third of the window off the display once the real write landed.
    /// Only `before` can tell the two apart, which is why `write` passes it.
    func testALateWriteSharingTheTargetsOriginIsLeftAlone() {
        let old = CGRect(x: 426.667, y: 25, width: 426.667, height: 975)  // centre third
        let target = CGRect(x: 426.667, y: 25, width: 853.333, height: 975)  // right two-thirds
        XCTAssertNil(
            WindowTiler.corrected(target: target, actual: old, before: old, area: area, gap: 0))
    }

    /// A genuinely refused size is still corrected when `before` is in hand: the read-back
    /// differs from the pre-write frame, so the write has landed and the short fall is real.
    func testARefusedSizeIsStillCorrectedWithBeforeInHand() {
        let before = CGRect(x: 200, y: 100, width: 600, height: 400)
        let target = CGRect(x: 853.333, y: 25, width: 426.667, height: 975)
        let actual = CGRect(x: 853.333, y: 25, width: 600, height: 975)
        let origin = WindowTiler.corrected(
            target: target, actual: actual, before: before, area: area, gap: 0)
        XCTAssertEqual(origin?.x ?? 0, 680, accuracy: 0.001)
    }

    func testAnExactFitIsLeftAlone() {
        let target = CGRect(x: 853.333, y: 25, width: 426.667, height: 975)
        XCTAssertNil(
            WindowTiler.corrected(
                target: target, actual: target.insetBy(dx: 0.5, dy: 0.5), area: area, gap: 0))
    }

    // MARK: - Starting the cycle on a window already at a half

    func testAWindowAlreadyAtTheHalfStartsTheCycleAtTwoThirds() {
        let half = WindowArrangement.leftHalf.frame(in: area, current: original, fraction: 0.5)!
        XCTAssertEqual(
            WindowTiler.stepMatching(.leftHalf, current: half, area: area, gap: 0), 0)
    }

    func testAWindowAtTwoThirdsOrAThirdIsMatchedToo() {
        let twoThirds = WindowArrangement.rightHalf.frame(
            in: area, current: original, fraction: 2.0 / 3)!
        let third = WindowArrangement.rightHalf.frame(
            in: area, current: original, fraction: 1.0 / 3)!
        XCTAssertEqual(
            WindowTiler.stepMatching(.rightHalf, current: twoThirds, area: area, gap: 0), 1)
        XCTAssertEqual(
            WindowTiler.stepMatching(.rightHalf, current: third, area: area, gap: 0), 2)
    }

    func testTheMatchIsMadeOnTheFrameTheGapProduces() {
        let half = WindowArrangement.leftHalf.frame(in: area, current: original, fraction: 0.5)!
        let gapped = TilingGap.inset(half, in: area, gap: 12)
        XCTAssertEqual(
            WindowTiler.stepMatching(.leftHalf, current: gapped, area: area, gap: 12), 0)
        XCTAssertNil(WindowTiler.stepMatching(.leftHalf, current: half, area: area, gap: 12))
    }

    func testAWindowAnywhereElseStartsTheCycleAtAHalf() {
        XCTAssertNil(WindowTiler.stepMatching(.leftHalf, current: original, area: area, gap: 0))
        let right = WindowArrangement.rightHalf.frame(in: area, current: original, fraction: 0.5)!
        XCTAssertNil(WindowTiler.stepMatching(.leftHalf, current: right, area: area, gap: 0))
    }

    // MARK: - Width cycle

    func testTheCycleContinuesOnAWindowStillWhereItWasLeft() {
        XCTAssertTrue(WindowTiler.continuesCycle(left: [left], current: left))
    }

    /// Hosts round frames; a point or two off is still the same tile.
    func testTheCycleToleratesAHostRoundingTheFrame() {
        XCTAssertTrue(
            WindowTiler.continuesCycle(
                left: [left], current: left.insetBy(dx: 0.5, dy: 0).offsetBy(dx: 1, dy: 0)))
    }

    /// Dragged elsewhere since, the next press is a fresh half rather than the next step.
    func testTheCycleStartsOverOnAWindowThatHasMoved() {
        XCTAssertFalse(
            WindowTiler.continuesCycle(left: [left], current: left.offsetBy(dx: 40, dy: 0)))
        XCTAssertFalse(
            WindowTiler.continuesCycle(
                left: [left], current: CGRect(x: 0, y: 25, width: 700, height: 975)))
    }

    /// The frame written and the frame read back are both accepted — a terminal sizing to its
    /// character cells lands a few points off what was asked.
    func testTheCycleAcceptsEitherTheFrameWrittenOrTheFrameReadBack() {
        let landed = CGRect(x: 0, y: 25, width: 793, height: 970)
        XCTAssertTrue(WindowTiler.continuesCycle(left: [left, landed], current: landed))
        XCTAssertFalse(WindowTiler.continuesCycle(left: [left], current: landed))
    }

    func testNothingRecordedNeverContinues() {
        XCTAssertFalse(WindowTiler.continuesCycle(left: [], current: left))
    }

    // MARK: - Previous and next display

    /// `NSScreen.screens` order is enumeration order, not the desk: here the primary sits in the
    /// middle, the right-hand monitor was enumerated second and the left-hand one third.
    private let primary = CGRect(x: 0, y: 25, width: 1600, height: 975)
    private let rightOfIt = CGRect(x: 1600, y: 0, width: 1920, height: 1080)
    private let leftOfIt = CGRect(x: -2560, y: 0, width: 2560, height: 1440)

    func testNextDisplayGoesRightWhateverTheEnumerationOrder() {
        let areas = [primary, rightOfIt, leftOfIt]
        XCTAssertEqual(WindowTiler.displayStepTarget(from: 0, step: 1, in: areas), 1)
        XCTAssertEqual(WindowTiler.displayStepTarget(from: 2, step: 1, in: areas), 0)
    }

    func testPreviousDisplayGoesLeftWhateverTheEnumerationOrder() {
        let areas = [primary, rightOfIt, leftOfIt]
        XCTAssertEqual(WindowTiler.displayStepTarget(from: 0, step: -1, in: areas), 2)
        XCTAssertEqual(WindowTiler.displayStepTarget(from: 1, step: -1, in: areas), 0)
    }

    func testTheStepWrapsAtBothEnds() {
        let areas = [primary, rightOfIt, leftOfIt]
        XCTAssertEqual(WindowTiler.displayStepTarget(from: 1, step: 1, in: areas), 2)
        XCTAssertEqual(WindowTiler.displayStepTarget(from: 2, step: -1, in: areas), 1)
    }

    /// Displays stacked one above the other share an x; the upper one comes first.
    func testStackedDisplaysStepTopToBottom() {
        let below = CGRect(x: 0, y: 1000, width: 1600, height: 900)
        let areas = [below, primary]
        XCTAssertEqual(WindowTiler.displayStepTarget(from: 1, step: 1, in: areas), 0)
        XCTAssertEqual(WindowTiler.displayStepTarget(from: 0, step: 1, in: areas), 1)
    }

    func testTwoDisplaysAlreadyInOrderBehaveAsBefore() {
        let areas = [primary, rightOfIt]
        XCTAssertEqual(WindowTiler.displayStepTarget(from: 0, step: 1, in: areas), 1)
        XCTAssertEqual(WindowTiler.displayStepTarget(from: 1, step: 1, in: areas), 0)
    }
}

/// Zone detection for drag-to-edge snapping. Screen coordinates here are Cocoa's — bottom-up — so
/// "top" is the maximum y, which is the opposite of everything in the tiling geometry above.
final class DragSnapZoneTests: XCTestCase {
    /// A 1600×1000 display at the origin.
    private let frame = CGRect(x: 0, y: 0, width: 1600, height: 1000)

    private func zone(_ x: CGFloat, _ y: CGFloat) -> WindowArrangement? {
        DragSnap.zone(for: CGPoint(x: x, y: y), in: frame)
    }

    /// The dead ground between the edges and the centre box: most of the screen, and it must stay
    /// dead, or every drop anywhere would tile something.
    func testMostOfTheScreenSnapsToNothing() {
        XCTAssertNil(zone(400, 300))
        XCTAssertNil(zone(1200, 700))
    }

    func testEdgesMapToHalvesAndMaximize() {
        XCTAssertEqual(zone(1, 500), .leftHalf)
        XCTAssertEqual(zone(1599, 500), .rightHalf)
        // Top is maximize, matching the edge-snap gesture every other platform ships.
        XCTAssertEqual(zone(800, 999), .maximize)
        XCTAssertEqual(zone(800, 1), .bottomHalf)
    }

    /// The topmost row of pixels is a real target, not the outside of the screen.
    ///
    /// Cocoa is bottom-up, so that row is `frame.maxY` — and `CGRect.contains` is `minY <= y <
    /// maxY`, which rejects exactly it. Since the cursor *clamps* to that row when it is shoved at
    /// the top of the screen, the three zones people aim at by shoving were the three that could
    /// not be reached.
    func testTheTopRowOfPixelsStillSnaps() {
        XCTAssertEqual(zone(800, 1000), .maximize)
        XCTAssertEqual(zone(1, 1000), .topLeft)
        XCTAssertEqual(zone(1599, 1000), .topRight)
    }

    /// Corners take priority over the edges they sit on, and get a much wider catchment — a 12pt
    /// box at the exact meeting of two edges is not aimable with a window in hand.
    func testCornersWinOverEdges() {
        XCTAssertEqual(zone(1, 999), .topLeft)
        XCTAssertEqual(zone(1599, 999), .topRight)
        XCTAssertEqual(zone(1, 1), .bottomLeft)
        XCTAssertEqual(zone(1599, 1), .bottomRight)
    }

    func testJustInsideTheEdgeStillArms() {
        XCTAssertEqual(zone(11, 500), .leftHalf)
    }

    func testWellInsideTheEdgeDoesNot() {
        XCTAssertNil(zone(40, 500))
    }

    /// A point on no screen at all — between mismatched displays, or off the end — must not snap.
    func testAPointOffEveryScreenSnapsToNothing() {
        XCTAssertNil(DragSnap.zone(for: CGPoint(x: -5000, y: -5000), in: frame))
    }

    // MARK: - Centre zone

    /// A drop aimed at the middle of the screen takes the whole screen.
    func testTheCentreOfTheScreenMaximizes() {
        XCTAssertEqual(DragSnap.zone(for: CGPoint(x: frame.midX, y: frame.midY), in: frame),
                       .maximize)
    }

    /// The box is small on purpose: a window dropped merely *near* the middle is the ordinary case
    /// and must not be taken over.
    func testJustOutsideTheCentreBoxIsNotAZone() {
        let offset = frame.width * 0.125 / 2 + 20
        XCTAssertNil(DragSnap.zone(for: CGPoint(x: frame.midX + offset, y: frame.midY), in: frame))
        let vertical = frame.height * 0.125 / 2 + 20
        XCTAssertNil(DragSnap.zone(for: CGPoint(x: frame.midX, y: frame.midY + vertical), in: frame))
    }

    /// An edge always wins. On a short screen the centre box could otherwise reach a screen edge and
    /// swallow the half it belongs to.
    func testAnEdgeStillWinsOverTheCentre() {
        let squat = CGRect(x: 0, y: 0, width: 400, height: 200)
        XCTAssertEqual(DragSnap.zone(for: CGPoint(x: 2, y: 100), in: squat), .leftHalf)
        XCTAssertEqual(DragSnap.zone(for: CGPoint(x: 200, y: 199), in: squat), .maximize)
    }

    // MARK: - Edge options

    private let topHalf = DragSnap.EdgeOptions(topHalf: true)
    private let thirds = DragSnap.EdgeOptions(bottomThirds: true)
    private let both = DragSnap.EdgeOptions(topHalf: true, bottomThirds: true)

    private func zone(_ x: CGFloat, _ y: CGFloat, _ options: DragSnap.EdgeOptions)
        -> WindowArrangement?
    {
        DragSnap.zone(for: CGPoint(x: x, y: y), in: frame, edges: options)
    }

    /// Both options off is the behaviour from before they existed.
    func testTheDefaultEdgeOptionsChangeNothing() {
        XCTAssertEqual(DragSnap.EdgeOptions(), DragSnap.EdgeOptions(topHalf: false, bottomThirds: false))
        XCTAssertEqual(zone(800, 999, DragSnap.EdgeOptions()), .maximize)
        XCTAssertEqual(zone(800, 1, DragSnap.EdgeOptions()), .bottomHalf)
    }

    func testTheTopEdgeCanTileTheTopHalf() {
        XCTAssertEqual(zone(800, 999, topHalf), .topHalf)
        XCTAssertEqual(zone(800, 1000, topHalf), .topHalf)
        // The bottom is unaffected by the top option.
        XCTAssertEqual(zone(800, 1, topHalf), .bottomHalf)
    }

    func testTheTopOptionLeavesTheCentreBoxAndTheTopCornersAlone() {
        XCTAssertEqual(zone(frame.midX, frame.midY, topHalf), .maximize)
        XCTAssertEqual(zone(1, 999, topHalf), .topLeft)
        XCTAssertEqual(zone(1599, 999, topHalf), .topRight)
        XCTAssertEqual(zone(89, 999, topHalf), .topLeft)
        XCTAssertEqual(zone(91, 999, topHalf), .topHalf)
    }

    func testTheBottomEdgeCanBeSplitIntoThirds() {
        XCTAssertEqual(zone(300, 1, thirds), .leftThird)
        XCTAssertEqual(zone(800, 1, thirds), .centerThird)
        XCTAssertEqual(zone(1300, 1, thirds), .rightThird)
        // The boundaries fall a third of the way across: 1600 / 3 = 533.3.
        XCTAssertEqual(zone(533, 1, thirds), .leftThird)
        XCTAssertEqual(zone(534, 1, thirds), .centerThird)
        XCTAssertEqual(zone(1066, 1, thirds), .centerThird)
        XCTAssertEqual(zone(1067, 1, thirds), .rightThird)
        // The top is unaffected by the bottom option.
        XCTAssertEqual(zone(800, 999, thirds), .maximize)
    }

    func testTheBottomCornersAndSideEdgesStillWinOverThirds() {
        XCTAssertEqual(zone(1, 1, thirds), .bottomLeft)
        XCTAssertEqual(zone(89, 1, thirds), .bottomLeft)
        XCTAssertEqual(zone(91, 1, thirds), .leftThird)
        XCTAssertEqual(zone(1599, 1, thirds), .bottomRight)
        XCTAssertEqual(zone(1, 500, thirds), .leftHalf)
        XCTAssertEqual(zone(1599, 500, thirds), .rightHalf)
    }

    func testBothEdgeOptionsTogether() {
        XCTAssertEqual(zone(800, 999, both), .topHalf)
        XCTAssertEqual(zone(800, 1, both), .centerThird)
        XCTAssertEqual(zone(1, 999, both), .topLeft)
        XCTAssertEqual(zone(1599, 1, both), .bottomRight)
    }

    /// A second display to the right of the first, so its frame has a non-zero origin: the thirds
    /// are measured across *that* display, not across the desk.
    func testThirdsAreMeasuredAcrossTheDisplayTheCursorIsOn() {
        let second = CGRect(x: 1600, y: -200, width: 1200, height: 1000)
        func at(_ x: CGFloat, _ y: CGFloat, _ options: DragSnap.EdgeOptions) -> WindowArrangement? {
            DragSnap.zone(for: CGPoint(x: x, y: y), in: second, edges: options)
        }
        XCTAssertEqual(at(1700 + 100, -199, thirds), .leftThird)
        XCTAssertEqual(at(2200, -199, thirds), .centerThird)
        XCTAssertEqual(at(2700, -199, thirds), .rightThird)
        XCTAssertEqual(at(2799, -199, thirds), .bottomRight)
        XCTAssertEqual(at(2200, 799, topHalf), .topHalf)
        XCTAssertEqual(at(2200, 799, DragSnap.EdgeOptions()), .maximize)
    }

    /// The modifier-drag's move shares the options; its resize takes corners only, so they never
    /// reach it.
    func testTheEdgeOptionsReachAModifierMoveButNotAResize() {
        let move = MouseWindowDrag.snapZones(for: .move)
        let resize = MouseWindowDrag.snapZones(for: .resize)
        XCTAssertEqual(
            DragSnap.zone(for: CGPoint(x: 800, y: 999), in: frame, zones: move, edges: both),
            .topHalf)
        XCTAssertEqual(
            DragSnap.zone(for: CGPoint(x: 800, y: 1), in: frame, zones: move, edges: both),
            .centerThird)
        XCTAssertNil(
            DragSnap.zone(for: CGPoint(x: 800, y: 999), in: frame, zones: resize, edges: both))
        XCTAssertNil(
            DragSnap.zone(for: CGPoint(x: 800, y: 1), in: frame, zones: resize, edges: both))
    }

    // MARK: - Restore points against a desk that has changed

    /// The laptop, plus an external monitor to its right — the desk a restore point gets recorded
    /// on and then loses.
    private let laptopArea = CGRect(x: 0, y: 25, width: 1440, height: 875)
    private let externalArea = CGRect(x: 1440, y: 25, width: 2560, height: 1415)

    /// The ordinary case, and the one that must not change: a saved frame still sitting on a
    /// connected display comes back untouched.
    func testAReachableRestorePointIsUsedExactly() {
        let saved = CGRect(x: 200, y: 100, width: 800, height: 600)
        XCTAssertEqual(
            WindowTiler.reachable(saved, in: [laptopArea, externalArea], fallback: laptopArea),
            saved)
    }

    /// Deliberately hanging off an edge is a placement, not a mistake: as long as the titlebar can
    /// still be grabbed, the frame is left alone rather than tidied onto the screen.
    func testAWindowLeftHangingOffAnEdgeComesBackHangingOffIt() {
        let saved = CGRect(x: 1200, y: 100, width: 800, height: 600)  // spills past the laptop
        XCTAssertEqual(WindowTiler.reachable(saved, in: [laptopArea], fallback: laptopArea), saved)
    }

    /// The bug this exists for: tile a window on the external monitor, unplug it, press restore.
    /// The saved frame names coordinates no display covers, and written as-is the window would land
    /// with no titlebar on screen to drag it back.
    func testARestorePointOnAnUnpluggedDisplayIsBroughtBackOnScreen() {
        let saved = CGRect(x: 2000, y: 100, width: 800, height: 600)
        let restored = WindowTiler.reachable(saved, in: [laptopArea], fallback: laptopArea)
        XCTAssertEqual(restored.size, saved.size, "the size the user chose is kept")
        XCTAssertTrue(
            laptopArea.contains(restored), "and the whole frame is on the display that is left")
    }

    /// A corner of the frame overlapping a display is not the same as being reachable. What has to
    /// be on screen is enough of the strip along the *top* edge to aim a cursor at.
    func testAFrameWithBarelyAnyTitlebarShowingIsBroughtBack() {
        // Overlaps the laptop's bottom-right corner by 40pt — a sliver, and none of it grabbable.
        let saved = CGRect(x: 1400, y: 860, width: 800, height: 600)
        let restored = WindowTiler.reachable(saved, in: [laptopArea], fallback: laptopArea)
        XCTAssertTrue(laptopArea.contains(restored))
    }

    /// A frame overlapping nothing at all falls back to the display the window is on now, rather
    /// than to whichever display happens to be first.
    func testAFrameOverlappingNoDisplayLandsOnTheFallback() {
        let saved = CGRect(x: 5000, y: 5000, width: 800, height: 600)
        let restored = WindowTiler.reachable(
            saved, in: [laptopArea, externalArea], fallback: externalArea)
        XCTAssertTrue(externalArea.contains(restored))
    }

    /// A saved frame bigger than every remaining display is shrunk to fit rather than left
    /// overhanging — the same treatment a saved layout gets.
    func testAnOversizedRestorePointIsShrunkOntoTheDisplay() {
        let saved = CGRect(x: 1440, y: 25, width: 2560, height: 1415)  // the whole external monitor
        let restored = WindowTiler.reachable(saved, in: [laptopArea], fallback: laptopArea)
        XCTAssertEqual(restored, laptopArea)
    }

    /// The rescue is for a desk that changed, not for a placement that looks untidy. An unchanged
    /// desk hands the saved rectangle back verbatim without consulting `reachable` at all — which is
    /// what keeps a window the user deliberately parked mostly off an edge exactly where they put it.
    func testAnUnchangedDeskRestoresTheExactFrame() {
        let desk = [laptopArea, externalArea]
        // Barely any grabbable titlebar: `reachable` would tidy this one back onto the display.
        let saved = CGRect(x: 1400, y: 860, width: 800, height: 600)
        XCTAssertNotEqual(
            WindowTiler.reachable(saved, in: [laptopArea], fallback: laptopArea), saved,
            "precondition: this frame is one the rescue would move")
        XCTAssertEqual(
            WindowTiler.restoreTarget(saved, savedOn: desk, desk: desk, fallback: laptopArea),
            saved)
    }

    /// And when the desk *has* changed, the rescue still runs — the unplugged-monitor case the
    /// restore point would otherwise write to coordinates nothing covers.
    func testAChangedDeskStillRescuesTheFrame() {
        let saved = CGRect(x: 2000, y: 100, width: 800, height: 600)  // on the external
        let restored = WindowTiler.restoreTarget(
            saved, savedOn: [laptopArea, externalArea], desk: [laptopArea], fallback: laptopArea)
        XCTAssertTrue(laptopArea.contains(restored))
    }

    // MARK: - Which display is a window on?

    /// The everyday case, and the one a user would name: the display the window sits inside.
    func testAWindowIsOnTheDisplayItsCentreIsIn() {
        let onExternal = CGRect(x: 2000, y: 300, width: 800, height: 600)
        XCTAssertEqual(
            WindowTiler.homeDisplay(of: onExternal, in: [laptopArea, externalArea]), 1)
        let onLaptop = CGRect(x: 100, y: 100, width: 400, height: 300)
        XCTAssertEqual(
            WindowTiler.homeDisplay(of: onLaptop, in: [laptopArea, externalArea]), 0)
    }

    /// Straddling two monitors, the centre lands in whichever one holds it — and when the centre
    /// falls in the seam, the larger overlap breaks the tie rather than the array order.
    func testAStraddlingWindowGoesToTheDisplayItIsMostlyOn() {
        // Mostly on the external: 100pt on the laptop, 700pt past the boundary at x=1440.
        let mostlyExternal = CGRect(x: 1340, y: 300, width: 800, height: 600)
        XCTAssertEqual(
            WindowTiler.homeDisplay(of: mostlyExternal, in: [laptopArea, externalArea]), 1)
        // Mostly on the laptop: 700pt before the boundary, 100pt past it.
        let mostlyLaptop = CGRect(x: 740, y: 300, width: 800, height: 600)
        XCTAssertEqual(
            WindowTiler.homeDisplay(of: mostlyLaptop, in: [laptopArea, externalArea]), 0)
    }

    /// The regression the shared rule exists for. `max(by:)` keeps the first element when every
    /// comparison is 0 < 0, so a window overlapping nothing used to come back as display 0 — and the
    /// move chord then threw it off a display it had never been on. It is on no display; say so.
    func testAWindowOnNoDisplayAnswersNil() {
        // Entirely inside the menu-bar strip, which no *visible* area covers.
        let inTheMenuBar = CGRect(x: 600, y: 0, width: 200, height: 22)
        XCTAssertNil(WindowTiler.homeDisplay(of: inTheMenuBar, in: [laptopArea, externalArea]))
        // Somewhere no display has ever been.
        let offTheDesk = CGRect(x: 9000, y: 9000, width: 400, height: 300)
        XCTAssertNil(WindowTiler.homeDisplay(of: offTheDesk, in: [laptopArea, externalArea]))
    }

    /// Mirrored displays report the same rectangle. The answer has to be an index into the list the
    /// caller passed, not a rectangle it would have to look back up by equality.
    func testMirroredDisplaysAnswerTheFirstMatchingIndex() {
        XCTAssertEqual(
            WindowTiler.homeDisplay(
                of: CGRect(x: 100, y: 100, width: 400, height: 300),
                in: [laptopArea, laptopArea]),
            0)
    }

    /// No displays at all — every screen asleep, or one mid-reconfiguration.
    func testNoDisplaysAnswersNil() {
        XCTAssertNil(
            WindowTiler.homeDisplay(of: CGRect(x: 100, y: 100, width: 400, height: 300), in: []))
    }

    // MARK: - Is it a window drag?

    /// The origin has to move and the size has to stay put — the pair that tells a window drag from
    /// a text selection (nothing moves) and from a resize (the size changes with it).
    func testOnlyAMoveCountsAsAWindowDrag() {
        let initial = CGRect(x: 100, y: 100, width: 800, height: 600)
        XCTAssertTrue(DragSnap.isMove(from: initial, to: initial.offsetBy(dx: 30, dy: -12)))
        XCTAssertFalse(DragSnap.isMove(from: initial, to: initial))
        let resized = CGRect(x: 100, y: 100, width: 900, height: 600)
        XCTAssertFalse(DragSnap.isMove(from: initial, to: resized))
        // A top-left resize moves the origin *and* changes the size; still not a move.
        let cornerResized = CGRect(x: 80, y: 80, width: 820, height: 620)
        XCTAssertFalse(DragSnap.isMove(from: initial, to: cornerResized))
    }

    // MARK: - The modifier-drag's narrower zones

    private func zone(_ x: CGFloat, _ y: CGFloat, _ action: MouseDragAction) -> WindowArrangement? {
        DragSnap.zone(
            for: CGPoint(x: x, y: y), in: frame, zones: MouseWindowDrag.snapZones(for: action))
    }

    /// A resize dragged to a screen edge means "reach the edge". The edge band used to snap the
    /// window to that half on release and throw the resize away.
    func testAResizeDraggedToAnEdgeDoesNotSnap() {
        XCTAssertNil(zone(1, 500, .resize))
        XCTAssertNil(zone(1599, 500, .resize))
        XCTAssertNil(zone(800, 999, .resize))
        XCTAssertNil(zone(800, 1, .resize))
    }

    /// Nor does a resize carried through the middle of the screen maximize.
    func testAResizeThroughTheCentreDoesNotMaximize() {
        XCTAssertNil(zone(frame.midX, frame.midY, .resize))
    }

    /// A corner still means a quarter, whichever action carried the cursor there.
    func testAResizeIntoACornerStillSnapsToThatQuarter() {
        XCTAssertEqual(zone(1, 999, .resize), .topLeft)
        XCTAssertEqual(zone(1599, 1, .resize), .bottomRight)
    }

    /// A move keeps the edges and corners but not the centre box: the gesture grabs anywhere, so a
    /// window held by its middle and nudged would otherwise maximize.
    func testAModifierMoveKeepsEdgesAndCornersButNotTheCentre() {
        XCTAssertEqual(zone(1, 500, .move), .leftHalf)
        XCTAssertEqual(zone(800, 999, .move), .maximize)
        XCTAssertEqual(zone(1599, 999, .move), .topRight)
        XCTAssertNil(zone(frame.midX, frame.midY, .move))
    }

    /// The titlebar drag is untouched: the default is every zone, centre included.
    func testTheTitlebarDragStillHasTheCentreBox() {
        XCTAssertEqual(
            DragSnap.zone(for: CGPoint(x: frame.midX, y: frame.midY), in: frame, zones: .all),
            .maximize)
    }
}

/// The marker that keeps this app's own synthetic drags out of its own gestures.
final class SyntheticEventTests: XCTestCase {
    private func mouseEvent() -> CGEvent? {
        CGEvent(
            mouseEventSource: nil, mouseType: .leftMouseDragged,
            mouseCursorPosition: CGPoint(x: 10, y: 10), mouseButton: .left)
    }

    func testAnUnmarkedEventIsNotOurs() throws {
        let event = try XCTUnwrap(mouseEvent())
        XCTAssertFalse(SyntheticEvent.isOurs(event), "a plain event must read as the user's")
    }

    func testAMarkedEventIsOurs() throws {
        let event = try XCTUnwrap(mouseEvent())
        SyntheticEvent.mark(event)
        XCTAssertTrue(SyntheticEvent.isOurs(event))
    }

    /// The guard is asked about events that may not exist — `NSEvent.cgEvent` is optional — and must
    /// answer "not ours" rather than trapping, or a monitor would crash on the first odd event.
    func testANilEventIsNotOurs() {
        XCTAssertFalse(SyntheticEvent.isOurs(nil))
    }

    /// Marking must not disturb the event otherwise: it rides in a spare field, and the position and
    /// type the drag depends on have to survive it.
    func testMarkingLeavesTheEventOtherwiseIntact() throws {
        let event = try XCTUnwrap(mouseEvent())
        let before = event.location
        SyntheticEvent.mark(event)
        XCTAssertEqual(event.location, before)
        XCTAssertEqual(event.type, .leftMouseDragged)
    }
}

/// The re-entrancy claim behind the Desktop move.
///
/// Worth its own tests because the bug it replaced was invisible in the gesture and obvious in the
/// invariant: the claim used to be taken *inside* the serial queue, where a second block cannot run
/// until the first has finished and already released it — so it never rejected anything, and holding
/// the chord down walked the window across several Desktops.
final class DesktopMoveClaimTests: XCTestCase {
    override func tearDown() {
        DesktopMover.end()
        super.tearDown()
    }

    func testASecondClaimIsRefusedWhileTheFirstIsHeld() {
        XCTAssertTrue(DesktopMover.beginIfIdle())
        XCTAssertFalse(DesktopMover.beginIfIdle(), "a move already running must refuse the next")
        XCTAssertFalse(DesktopMover.beginIfIdle(), "and keep refusing")
    }

    func testTheClaimIsAvailableAgainOnceReleased() {
        XCTAssertTrue(DesktopMover.beginIfIdle())
        DesktopMover.end()
        XCTAssertTrue(DesktopMover.beginIfIdle(), "a finished move must not block the next one")
    }

    /// A burst arriving from several threads at once — key auto-repeat through the tap is the real
    /// case — must still let exactly one through.
    func testConcurrentClaimsLetExactlyOneThrough() {
        let granted = NSCounter()
        let group = DispatchGroup()
        for _ in 0..<32 {
            DispatchQueue.global().async(group: group) {
                if DesktopMover.beginIfIdle() { granted.increment() }
            }
        }
        group.wait()
        XCTAssertEqual(granted.value, 1, "exactly one of a concurrent burst may claim the gesture")
    }
}

/// Fourths, sixths and ninths, and the layout arithmetic behind tile all and cascade all.
///
/// The area is a second display's: a non-zero origin on both axes, so a cell that forgets to add
/// `minX`/`minY` lands on the wrong monitor and is caught here rather than on a desk.
final class FinerGridTests: XCTestCase {
    private let area = CGRect(x: 1512, y: 30, width: 2400, height: 1200)

    private func frame(_ arrangement: WindowArrangement, in rect: CGRect? = nil) throws -> CGRect {
        try XCTUnwrap(
            arrangement.frame(in: rect ?? area, current: .zero, fraction: 0.5),
            "\(arrangement.rawValue) has no frame")
    }

    private let fourths: [WindowArrangement] = [.firstFourth, .secondFourth, .thirdFourth, .lastFourth]
    private let sixths: [[WindowArrangement]] = [
        [.topLeftSixth, .topCenterSixth, .topRightSixth],
        [.bottomLeftSixth, .bottomCenterSixth, .bottomRightSixth],
    ]
    private let ninths: [[WindowArrangement]] = [
        [.topLeftNinth, .topCenterNinth, .topRightNinth],
        [.middleLeftNinth, .middleCenterNinth, .middleRightNinth],
        [.bottomLeftNinth, .bottomCenterNinth, .bottomRightNinth],
    ]

    func testFourthsAreFullHeightColumnsAcrossTheArea() throws {
        for (index, arrangement) in fourths.enumerated() {
            XCTAssertEqual(
                try frame(arrangement),
                CGRect(x: 1512 + CGFloat(index) * 600, y: 30, width: 600, height: 1200))
        }
    }

    func testThreeFourthsAreFlushWithTheirOwnSide() throws {
        XCTAssertEqual(try frame(.leftThreeFourths), CGRect(x: 1512, y: 30, width: 1800, height: 1200))
        XCTAssertEqual(try frame(.rightThreeFourths), CGRect(x: 2112, y: 30, width: 1800, height: 1200))
        XCTAssertEqual(try frame(.rightThreeFourths).maxX, area.maxX)
    }

    func testSixthsAreThreeColumnsByTwoRows() throws {
        for (row, cells) in sixths.enumerated() {
            for (column, arrangement) in cells.enumerated() {
                XCTAssertEqual(
                    try frame(arrangement),
                    CGRect(
                        x: 1512 + CGFloat(column) * 800, y: 30 + CGFloat(row) * 600,
                        width: 800, height: 600))
            }
        }
    }

    func testNinthsAreThreeColumnsByThreeRows() throws {
        for (row, cells) in ninths.enumerated() {
            for (column, arrangement) in cells.enumerated() {
                XCTAssertEqual(
                    try frame(arrangement),
                    CGRect(
                        x: 1512 + CGFloat(column) * 800, y: 30 + CGFloat(row) * 400,
                        width: 800, height: 400))
            }
        }
    }

    /// An area that does not divide evenly: the trailing cells must still end on the area's edge
    /// rather than a rounding error short of it, and neighbours must meet with no hole.
    func testTrailingCellsLandFlushOnAnAreaThatDoesNotDivide() throws {
        let odd = CGRect(x: 1512.5, y: 30.25, width: 1000.7, height: 700.3)
        let everyCell: [WindowArrangement] =
            fourths + [.rightThreeFourths] + sixths.flatMap { $0 } + ninths.flatMap { $0 }
        for arrangement in everyCell {
            let cell = try frame(arrangement, in: odd)
            XCTAssertTrue(odd.contains(cell.insetBy(dx: 0.001, dy: 0.001)), arrangement.rawValue)
        }
        XCTAssertEqual(try frame(.lastFourth, in: odd).maxX, odd.maxX, accuracy: 0.0001)
        XCTAssertEqual(try frame(.bottomRightSixth, in: odd).maxY, odd.maxY, accuracy: 0.0001)
        XCTAssertEqual(try frame(.bottomRightNinth, in: odd).maxX, odd.maxX, accuracy: 0.0001)
        XCTAssertEqual(try frame(.bottomRightNinth, in: odd).maxY, odd.maxY, accuracy: 0.0001)
        XCTAssertEqual(
            try frame(.secondFourth, in: odd).maxX, try frame(.thirdFourth, in: odd).minX,
            accuracy: 0.0001)
    }

    func testEachFamilyTilesTheAreaExactly() throws {
        for family in [fourths.map { [$0] }, sixths, ninths].map({ $0.flatMap { $0 } }) {
            let total = try family.reduce(CGFloat(0)) { $0 + (try frame($1)).area }
            XCTAssertEqual(total, area.area, accuracy: 0.001)
        }
    }

    /// Interior cells sit between two neighbours on an axis, so the gap reaches them as two halves;
    /// an edge cell takes the whole gap on the screen side. Across a seam the space is one gap.
    func testGapSeamsBetweenInteriorCells() throws {
        let gap: CGFloat = 20
        let left = TilingGap.inset(try frame(.secondFourth), in: area, gap: gap)
        let right = TilingGap.inset(try frame(.thirdFourth), in: area, gap: gap)
        XCTAssertEqual(right.minX - left.maxX, gap, accuracy: 0.001)
        let centre = TilingGap.inset(try frame(.middleCenterNinth), in: area, gap: gap)
        XCTAssertEqual(centre.width, 800 - gap, accuracy: 0.001)
        XCTAssertEqual(centre.height, 400 - gap, accuracy: 0.001)
        let corner = TilingGap.inset(try frame(.topLeftNinth), in: area, gap: gap)
        XCTAssertEqual(corner.minX - area.minX, gap, accuracy: 0.001)
        XCTAssertEqual(corner.minY - area.minY, gap, accuracy: 0.001)
    }

    func testTheNewFractionsAreTilesThatTakeTheGapAndDoNotCycle() {
        let cells = fourths + [.leftThreeFourths, .rightThreeFourths]
            + sixths.flatMap { $0 } + ninths.flatMap { $0 }
        XCTAssertEqual(cells.count, 21)
        for arrangement in cells {
            XCTAssertTrue(arrangement.isPureFraction, arrangement.rawValue)
            XCTAssertTrue(arrangement.takesGap, arrangement.rawValue)
            XCTAssertFalse(arrangement.cycles, arrangement.rawValue)
            XCTAssertTrue(WindowArrangement.launchable.contains(arrangement), arrangement.rawValue)
            XCTAssertNil(arrangement.defaultHotkey, arrangement.rawValue)
        }
    }

    // MARK: - Tile all / cascade all

    func testArrangeAllVerbsAreGatedUnboundAndNeverASinglePlacement() throws {
        for arrangement in [WindowArrangement.tileAll, .cascadeAll] {
            XCTAssertTrue(arrangement.arrangesAll)
            XCTAssertFalse(arrangement.isUngated)
            XCTAssertFalse(arrangement.isPureFraction)
            XCTAssertFalse(arrangement.cycles)
            XCTAssertNil(arrangement.defaultHotkey)
            XCTAssertNil(arrangement.frame(in: area, current: .zero, fraction: 0.5))
            XCTAssertFalse(WindowArrangement.launchable.contains(arrangement))
            XCTAssertTrue(WindowArrangement.tilingArrangements.contains(arrangement))
        }
        XCTAssertFalse(WindowArrangement.cascadeAll.takesGap)
        XCTAssertEqual(WindowArrangement.allCases.filter(\.arrangesAll).count, 2)
    }

    func testGridOfOneIsTheMaximizeFrame() {
        XCTAssertEqual(ArrangeAll.grid(count: 1, in: area, gap: 0), [area])
        let gapped = ArrangeAll.grid(count: 1, in: area, gap: 10)
        XCTAssertEqual(gapped, [TilingGap.inset(area, in: area, gap: 10)])
    }

    func testGridOfTwoIsTwoColumns() {
        XCTAssertEqual(
            ArrangeAll.grid(count: 2, in: area, gap: 0),
            [
                CGRect(x: 1512, y: 30, width: 1200, height: 1200),
                CGRect(x: 2712, y: 30, width: 1200, height: 1200),
            ])
    }

    /// Three windows make two columns and two rows; the lone one in the short row takes its width.
    func testGridOfThreeWidensTheLoneWindowInTheShortRow() {
        XCTAssertEqual(
            ArrangeAll.grid(count: 3, in: area, gap: 0),
            [
                CGRect(x: 1512, y: 30, width: 1200, height: 600),
                CGRect(x: 2712, y: 30, width: 1200, height: 600),
                CGRect(x: 1512, y: 630, width: 2400, height: 600),
            ])
    }

    func testGridOfFiveIsThreeOverTwo() {
        let cells = ArrangeAll.grid(count: 5, in: area, gap: 0)
        XCTAssertEqual(cells.count, 5)
        XCTAssertEqual(cells[0], CGRect(x: 1512, y: 30, width: 800, height: 600))
        XCTAssertEqual(cells[2], CGRect(x: 1512 + 1600, y: 30, width: 800, height: 600))
        XCTAssertEqual(cells[3], CGRect(x: 1512, y: 630, width: 1200, height: 600))
        XCTAssertEqual(cells[4], CGRect(x: 1512 + 1200, y: 630, width: 1200, height: 600))
    }

    func testGridOfTwelveIsFourByThree() {
        let cells = ArrangeAll.grid(count: 12, in: area, gap: 0)
        XCTAssertEqual(Set(cells.map(\.minX)).count, 4)
        XCTAssertEqual(Set(cells.map(\.minY)).count, 3)
        XCTAssertTrue(cells.allSatisfy { $0.size == CGSize(width: 600, height: 400) })
        XCTAssertEqual(cells.map(\.area).reduce(0, +), area.area, accuracy: 0.001)
    }

    /// Z-order in, reading order out: the frontmost window takes the top-left cell and each one
    /// further back the next cell along, row by row.
    func testGridMapsZOrderToReadingOrder() {
        let cells = ArrangeAll.grid(count: 7, in: area, gap: 0)
        let keys = cells.map { [$0.minY, $0.minX] }
        XCTAssertEqual(keys, keys.sorted { ($0[0], $0[1]) < ($1[0], $1[1]) })
        XCTAssertEqual(cells[0].origin, area.origin)
    }

    func testGridCellsNeverOverlapAndStayInsideTheAreaWithAGap() {
        for count in [1, 2, 3, 5, 7, 12] {
            let cells = ArrangeAll.grid(count: count, in: area, gap: 16)
            for (index, cell) in cells.enumerated() {
                XCTAssertTrue(area.contains(cell), "count \(count), cell \(index)")
                for other in cells[(index + 1)...] {
                    XCTAssertTrue(cell.intersection(other).area < 0.001, "count \(count)")
                }
            }
        }
    }

    func testGridWithAGapIsOneGapApartAtSeamsAndAGapFromTheEdge() {
        let cells = ArrangeAll.grid(count: 2, in: area, gap: 20)
        XCTAssertEqual(cells[1].minX - cells[0].maxX, 20, accuracy: 0.001)
        XCTAssertEqual(cells[0].minX - area.minX, 20, accuracy: 0.001)
        XCTAssertEqual(area.maxX - cells[1].maxX, 20, accuracy: 0.001)
    }

    func testGridOfNothingIsNothing() {
        XCTAssertEqual(ArrangeAll.grid(count: 0, in: area, gap: 0), [])
    }

    func testCascadeGivesTheFrontWindowTheLargestOffset() {
        let size = CGSize(width: 800, height: 600)
        let frames = ArrangeAll.cascade(sizes: [size, size, size], in: area)
        XCTAssertEqual(frames[2].origin, area.origin, "the back window takes the corner")
        XCTAssertEqual(frames[1].origin, CGPoint(x: 1512 + 28, y: 30 + 28))
        XCTAssertEqual(frames[0].origin, CGPoint(x: 1512 + 56, y: 30 + 56))
        XCTAssertTrue(frames.allSatisfy { $0.size == size })
    }

    func testCascadeOfOneSitsInTheCornerAtItsOwnSize() {
        let size = CGSize(width: 500, height: 400)
        XCTAssertEqual(ArrangeAll.cascade(sizes: [size], in: area), [CGRect(origin: area.origin, size: size)])
    }

    func testCascadeShrinksWindowsSoTheWholeStackFits() {
        let big = CGSize(width: 2400, height: 1200)
        let frames = ArrangeAll.cascade(sizes: [big, big, big], in: area)
        for frame in frames {
            XCTAssertTrue(area.contains(frame), "\(frame)")
        }
        XCTAssertEqual(frames[0].maxX, area.maxX, accuracy: 0.001)
        XCTAssertEqual(frames[0].maxY, area.maxY, accuracy: 0.001)
        XCTAssertEqual(frames[0].width, 2400 - 56, accuracy: 0.001)
    }

    /// Twelve windows on a short area would step past it: the step closes up instead, so the last
    /// window still has the minimum size to stand in.
    func testCascadeStepShrinksOnAnAxisTooShortForTheStack() {
        let short = CGRect(x: 0, y: 0, width: 1000, height: 300)
        let size = CGSize(width: 600, height: 300)
        let frames = ArrangeAll.cascade(sizes: Array(repeating: size, count: 12), in: short)
        let step = frames[10].minY - frames[11].minY
        XCTAssertEqual(step, (300 - WindowArrangement.minimumSize) / 11, accuracy: 0.001)
        XCTAssertTrue(step > 0 && step < WindowTiler.titlebarHeight)
        for frame in frames {
            XCTAssertTrue(short.contains(frame), "\(frame)")
            XCTAssertGreaterThanOrEqual(frame.height, WindowArrangement.minimumSize - 0.001)
        }
        XCTAssertEqual(frames[0].minX, frames[11].minX + 11 * 28, accuracy: 0.001)
    }

    func testCascadeOfNothingIsNothing() {
        XCTAssertEqual(ArrangeAll.cascade(sizes: [], in: area), [])
    }

    func testTheLimitIsTwelve() {
        XCTAssertEqual(ArrangeAll.limit, 12)
    }

    // MARK: - Which Accessibility window is a window-server entry?

    /// A window somewhere inside `area`, for the tests that need two frames that differ.
    private let window = CGRect(x: 1600, y: 200, width: 800, height: 600)

    /// `AXUIElementCreateApplication` builds an inert handle; the matcher never messages it.
    private func listed(_ id: CGWindowID?, _ frame: CGRect) -> AX.ListedWindow {
        AX.ListedWindow(element: AXUIElementCreateApplication(1), id: id, frame: frame)
    }

    /// Two windows of one app at one frame — both maximized — used to both resolve to the first.
    func testASameFrameSiblingIsResolvedByItsIdNotItsFrame() {
        let windows = [listed(1, area), listed(2, area)]
        XCTAssertEqual(AX.index(of: 2, bounds: area, in: windows), 1)
        XCTAssertEqual(AX.index(of: 1, bounds: area, in: windows), 0)
    }

    func testTheIdWinsOverAnEarlierFrameMatch() {
        let windows = [listed(nil, window), listed(3, area)]
        XCTAssertEqual(AX.index(of: 3, bounds: window, in: windows), 1)
    }

    /// The frame is the fallback for a host whose windows report no id, and within the same
    /// tolerance the bounds match always used.
    func testAWindowWithoutAnIdIsMatchedByFrame() {
        let windows = [listed(nil, window)]
        XCTAssertEqual(AX.index(of: 5, bounds: window.offsetBy(dx: 3, dy: -3), in: windows), 0)
        XCTAssertNil(AX.index(of: 5, bounds: window.offsetBy(dx: 5, dy: 0), in: windows))
    }

    /// A window whose id is known and differs is a different window at that frame, so an entry
    /// that resolves to nothing by id must skip it for an id-less one — or for nothing at all.
    func testAKnownDifferentIdIsNeverMatchedByFrame() {
        XCTAssertEqual(AX.index(of: 7, bounds: area, in: [listed(1, area), listed(nil, area)]), 1)
        XCTAssertNil(AX.index(of: 7, bounds: area, in: [listed(1, area)]))
    }
}

/// A counter that is safe to bump from several queues at once.
private final class NSCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}
