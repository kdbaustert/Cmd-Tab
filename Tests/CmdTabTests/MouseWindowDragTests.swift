import CoreGraphics
import XCTest

@testable import CmdTab

/// The modifier-drag maths: everything the gesture decides before it touches a window.
///
/// Frames are in Accessibility coordinates — top-left origin, y growing downward — so "top" is the
/// lower y, and a drag *down* is a positive height delta.
final class MouseWindowDragTests: XCTestCase {
    private let frame = CGRect(x: 200, y: 100, width: 800, height: 600)

    // MARK: - Move

    func testMoveTranslatesWithoutResizing() {
        let moved = MouseDragGeometry.moved(frame, by: CGSize(width: 40, height: -25))
        XCTAssertEqual(moved, CGRect(x: 240, y: 75, width: 800, height: 600))
        XCTAssertEqual(moved.size, frame.size)
    }

    /// A window may be dragged off-screen and back; nothing here clamps, because the cursor is the
    /// clamp — you cannot drag further than the pointer can go.
    func testMoveDoesNotClamp() {
        let moved = MouseDragGeometry.moved(frame, by: CGSize(width: -5000, height: -5000))
        XCTAssertEqual(moved.origin, CGPoint(x: -4800, y: -4900))
    }

    // MARK: - Corner selection

    func testEachQuadrantPicksItsOwnCorner() {
        let cases: [(CGPoint, ResizeCorner)] = [
            (CGPoint(x: 250, y: 150), .topLeft),
            (CGPoint(x: 950, y: 150), .topRight),
            (CGPoint(x: 250, y: 650), .bottomLeft),
            (CGPoint(x: 950, y: 650), .bottomRight),
        ]
        for (point, expected) in cases {
            XCTAssertEqual(
                MouseDragGeometry.corner(for: point, in: frame), expected,
                "\(point) should resize from \(expected)")
        }
    }

    /// The exact centre has to resolve somewhere; it lands bottom-right, and the only thing that
    /// matters is that it is deterministic rather than depending on a rounding accident.
    func testTheCentreResolvesToOneCorner() {
        let centre = CGPoint(x: frame.midX, y: frame.midY)
        XCTAssertEqual(MouseDragGeometry.corner(for: centre, in: frame), .bottomRight)
    }

    // MARK: - Resize

    func testBottomRightResizeKeepsTheOriginPinned() {
        let resized = MouseDragGeometry.resized(
            frame, corner: .bottomRight, by: CGSize(width: 100, height: 50))
        XCTAssertEqual(resized.origin, frame.origin)
        XCTAssertEqual(resized.size, CGSize(width: 900, height: 650))
    }

    func testTopLeftResizeMovesTheOriginAndKeepsTheFarCornerPinned() {
        let resized = MouseDragGeometry.resized(
            frame, corner: .topLeft, by: CGSize(width: 50, height: 30))
        XCTAssertEqual(resized.origin, CGPoint(x: 250, y: 130))
        XCTAssertEqual(resized.maxX, frame.maxX)
        XCTAssertEqual(resized.maxY, frame.maxY)
    }

    func testTopRightResizePinsTheBottomLeft() {
        let resized = MouseDragGeometry.resized(
            frame, corner: .topRight, by: CGSize(width: -100, height: 40))
        XCTAssertEqual(resized.minX, frame.minX)
        XCTAssertEqual(resized.maxY, frame.maxY)
        XCTAssertEqual(resized.size, CGSize(width: 700, height: 560))
    }

    func testBottomLeftResizePinsTheTopRight() {
        let resized = MouseDragGeometry.resized(
            frame, corner: .bottomLeft, by: CGSize(width: 60, height: -80))
        XCTAssertEqual(resized.maxX, frame.maxX)
        XCTAssertEqual(resized.minY, frame.minY)
        XCTAssertEqual(resized.size, CGSize(width: 740, height: 520))
    }

    /// Dragging a corner past its anchor stops at the minimum instead of inverting the frame — a
    /// negative width is a rect Accessibility accepts and no app can draw.
    func testResizeNeverInvertsTheFrame() {
        for corner in ResizeCorner.allCases {
            let resized = MouseDragGeometry.resized(
                frame, corner: corner, by: CGSize(width: -3000, height: -3000))
            XCTAssertGreaterThanOrEqual(resized.width, MouseDragGeometry.minimumSize.width)
            XCTAssertGreaterThanOrEqual(resized.height, MouseDragGeometry.minimumSize.height)
            let opposite = MouseDragGeometry.resized(
                frame, corner: corner, by: CGSize(width: 3000, height: 3000))
            XCTAssertGreaterThanOrEqual(opposite.width, MouseDragGeometry.minimumSize.width)
            XCTAssertGreaterThanOrEqual(opposite.height, MouseDragGeometry.minimumSize.height)
        }
    }

    /// A window that is *already* smaller than the minimum must not be inflated to reach it.
    ///
    /// The clamp is a "do not cross the anchor" rule, not a size policy. Read as an absolute floor
    /// it moved a window nobody had asked to resize: a 360x40 mini player resized from the top-left
    /// by nothing at all computed `top = min(40 + 0, 40 - 90)` and threw its top edge 50pt upward.
    func testResizeDoesNotInflateAWindowStartingUnderTheMinimum() {
        let small = CGRect(x: 0, y: 40, width: 360, height: 40)
        for corner in ResizeCorner.allCases {
            XCTAssertEqual(
                MouseDragGeometry.resized(small, corner: corner, by: .zero), small,
                "\(corner) moved a window that was not being resized")
        }
        // And it still tracks the cursor from there rather than snapping to the minimum.
        let taller = MouseDragGeometry.resized(
            small, corner: .bottomRight, by: CGSize(width: 0, height: 10))
        XCTAssertEqual(taller.height, 50)
    }

    /// Each axis clamps on its own: squashing the height to nothing must not also freeze the width.
    func testTheAxesClampIndependently() {
        let resized = MouseDragGeometry.resized(
            frame, corner: .bottomRight, by: CGSize(width: 200, height: -3000))
        XCTAssertEqual(resized.width, 1000)
        XCTAssertEqual(resized.height, MouseDragGeometry.minimumSize.height)
    }

    // MARK: - Re-anchoring a refused size

    /// An app with a 500pt minimum, dragged 400pt inward from the left, keeps the origin it was
    /// given and stays 500 wide — so the origin goes back 100pt to keep the right edge where it was.
    func testARefusedWidthFromTheLeftKeepsTheRightEdgePinned() {
        let target = MouseDragGeometry.resized(
            frame, corner: .topLeft, by: CGSize(width: 400, height: 0))
        let actual = CGRect(origin: target.origin, size: CGSize(width: 500, height: 600))
        let origin = MouseDragGeometry.reanchored(target, actual: actual, corner: .topLeft)
        XCTAssertEqual(origin, CGPoint(x: frame.maxX - 500, y: target.minY))
    }

    /// The same refusal on the vertical axis, from a top corner, pins the bottom edge.
    func testARefusedHeightFromTheTopKeepsTheBottomEdgePinned() {
        let target = MouseDragGeometry.resized(
            frame, corner: .topRight, by: CGSize(width: 0, height: 400))
        let actual = CGRect(origin: target.origin, size: CGSize(width: 800, height: 300))
        let origin = MouseDragGeometry.reanchored(target, actual: actual, corner: .topRight)
        XCTAssertEqual(origin, CGPoint(x: target.minX, y: frame.maxY - 300))
    }

    /// Only the dragged axis moves: a top-right corner pins the left edge, so a refused width there
    /// is the right edge falling short, which moving the origin cannot fix.
    func testAPinnedOriginAxisIsLeftAlone() {
        let target = CGRect(x: 200, y: 100, width: 400, height: 600)
        let actual = CGRect(x: 200, y: 100, width: 500, height: 600)
        XCTAssertNil(MouseDragGeometry.reanchored(target, actual: actual, corner: .topRight))
        XCTAssertNil(MouseDragGeometry.reanchored(target, actual: actual, corner: .bottomRight))
    }

    /// A host that has not applied the write yet still reports its old frame, at the old origin.
    /// Correcting against that would move a window that is about to land where it was asked to.
    func testAFrameThatHasNotLandedIsNotCorrected() {
        let target = MouseDragGeometry.resized(
            frame, corner: .topLeft, by: CGSize(width: 50, height: 50))
        XCTAssertNil(MouseDragGeometry.reanchored(target, actual: frame, corner: .topLeft))
    }

    /// A size that came back as asked needs nothing.
    func testAnAcceptedSizeIsNotCorrected() {
        let target = MouseDragGeometry.resized(
            frame, corner: .topLeft, by: CGSize(width: 50, height: 50))
        XCTAssertNil(MouseDragGeometry.reanchored(target, actual: target, corner: .topLeft))
    }

    // MARK: - Modifier matching

    func testDisabledMatchesNothing() {
        let settings = MouseDragSettings(isEnabled: false)
        XCTAssertNil(settings.action(for: [.maskControl, .maskAlternate]))
    }

    func testTheTwoDefaultChordsPickTheirOwnAction() {
        let settings = MouseDragSettings(isEnabled: true)
        XCTAssertEqual(settings.action(for: [.maskControl, .maskAlternate]), .move)
        XCTAssertEqual(settings.action(for: [.maskControl, .maskCommand]), .resize)
    }

    /// Exact match on all four bindable modifiers: a superset is a different chord, or ⌃⌥ would
    /// also fire whenever ⌃⌥⌘ was held and one binding could never be told from the other.
    func testASupersetOrSubsetDoesNotMatch() {
        let settings = MouseDragSettings(isEnabled: true)
        XCTAssertNil(settings.action(for: [.maskControl, .maskAlternate, .maskCommand]))
        XCTAssertNil(settings.action(for: [.maskControl, .maskAlternate, .maskShift]))
        XCTAssertNil(settings.action(for: [.maskControl]))
    }

    func testAnUnmodifiedDragIsNeverOurs() {
        let settings = MouseDragSettings(isEnabled: true)
        XCTAssertNil(settings.action(for: []))
    }

    /// Device flags ride along on real events — a numeric-pad or function bit is set for whole
    /// classes of key — and must not stop a recorded chord matching.
    func testDeviceFlagsAreIgnored() {
        let settings = MouseDragSettings(isEnabled: true)
        let noisy: CGEventFlags = [.maskControl, .maskAlternate, .maskNumericPad, .maskSecondaryFn]
        XCTAssertEqual(settings.action(for: noisy), .move)
    }

    /// A recorded chord can be anything; ⇧ is bindable as a qualifier on top of a real modifier.
    func testAShiftQualifiedChordIsBindableAndMatchesExactly() {
        var settings = MouseDragSettings(isEnabled: true)
        settings.set(ModifierChord([.maskControl, .maskAlternate, .maskShift]), for: .move)
        XCTAssertEqual(settings.action(for: [.maskControl, .maskAlternate, .maskShift]), .move)
        XCTAssertNil(settings.action(for: [.maskControl, .maskAlternate]))
    }

    /// Both rows can be pointed at one chord — swapping the two needs a colliding step — and move
    /// is tested first, so which one fires is fixed rather than incidental.
    func testMoveWinsWhenBothArePointedAtOneChord() {
        var settings = MouseDragSettings(isEnabled: true)
        settings.set(settings.move, for: .resize)
        XCTAssertEqual(settings.action(for: settings.move.flags), .move)
    }

    /// A chord with no ⌃/⌥/⌘ in it can be *stored* but never fires: bound to nothing, or to ⇧
    /// alone, every drag on the machine would become a window drag.
    func testAnUnusableChordNeverFires() {
        var settings = MouseDragSettings(isEnabled: true)
        settings.set(ModifierChord([]), for: .move)
        XCTAssertFalse(settings.move.isUsable)
        XCTAssertNil(settings.action(for: []))

        settings.set(ModifierChord([.maskShift]), for: .move)
        XCTAssertFalse(settings.move.isUsable)
        XCTAssertNil(settings.action(for: [.maskShift]))
    }

    // MARK: - Chords

    func testAChordKeepsOnlyTheFourBindableModifiers() {
        let chord = ModifierChord([.maskControl, .maskNumericPad, .maskSecondaryFn, .maskAlphaShift])
        XCTAssertEqual(chord.flags, CGEventFlags.maskControl)
        XCTAssertEqual(ModifierChord(rawValue: chord.rawValue), chord)
    }

    /// Menu order, the order macOS itself shows a shortcut in.
    func testDisplayStringIsInMenuOrder() {
        let all = ModifierChord([.maskCommand, .maskShift, .maskAlternate, .maskControl])
        XCTAssertEqual(all.displayString, "⌃⌥⇧⌘")
        XCTAssertEqual(ModifierChord([.maskControl, .maskCommand]).displayString, "⌃⌘")
        XCTAssertEqual(ModifierChord([]).displayString, "Not set")
    }

    func testDefaultsAreTheDeclaredActionDefaults() {
        let settings = MouseDragSettings()
        XCTAssertEqual(settings.move, MouseDragAction.move.defaultChord)
        XCTAssertEqual(settings.resize, MouseDragAction.resize.defaultChord)
        XCTAssertTrue(settings.move.isUsable)
        XCTAssertTrue(settings.resize.isUsable)
        XCTAssertNotEqual(settings.move, settings.resize)
    }

    /// The shipped resize chord and the shipped chord for all four tiling halves are the *same*
    /// modifiers, so holding ⌃⌘ to press an arrow arms the pointing gesture as a side effect of
    /// firing the tile. That overlap is what makes standing the gesture down on a claimed keystroke
    /// load-bearing rather than tidy: without it the chord coming up completed a gesture whose
    /// cursor had never left its dot, and a zero offset is `.maximize` — so every half, third and
    /// corner tiled correctly and was then replaced by a full-screen window.
    ///
    /// Two facts, pinned together because the bug needs both: moving either chord off the other
    /// would end the collision, and this test should be the thing that notices.
    func testTheTilingHalvesChordAlsoArmsAMouseGesture() throws {
        let settings = MouseDragSettings(isEnabled: true)
        for arrangement in [WindowArrangement.leftHalf, .rightHalf, .topHalf, .bottomHalf] {
            let chord = try XCTUnwrap(arrangement.defaultHotkey)
            let held = chord.modifiers.intersection(ModifierChord.allowed)
            XCTAssertEqual(
                settings.action(for: held), .resize,
                "\(arrangement.title) no longer shares the resize chord")
        }
        XCTAssertEqual(PointDirection.zone(for: CGSize(width: 0, height: 0)), .maximize)
    }

    /// The keystrokes that hold the resize chord and are **not** this app's, which is the set the
    /// stand-down has to cover and the set a `decision.swallows` gate could never see.
    ///
    /// `SwitcherController.handle` stands the pointing gesture down on every key-down, and this is
    /// the reason it cannot go back to standing down only on a keystroke Cmd-Tab claims. Two shapes
    /// prove it, and both are `.swallows == false`:
    ///
    /// * `.pass` — macOS binds ⌃⌘ combinations of its own (⌃⌘Space is Emoji & Symbols, ⌃⌘F is Enter
    ///   Full Screen, ⌃⌘Q is Lock Screen) and this app claims none of them. Under the old gate the
    ///   gesture stayed armed through one, and the chord coming up maximized whatever the
    ///   cursor was resting on.
    /// * `.tilingInert` — a tiling chord pressed while our own settings window is frontmost, which
    ///   deliberately swallows nothing so the shortcut recorder can see the keystroke. So
    ///   *recording* a ⌃⌘ combination maximized the Settings window the moment the chord came up.
    ///
    /// Pinned as a precondition rather than as an assertion about `handle`, exactly as
    /// `testTheTilingHalvesChordAlsoArmsAMouseGesture` above is: the stand-down itself is one line
    /// inside a `@MainActor` handler behind a live event tap, and what a test can hold still is the
    /// arithmetic that made the narrow gate wrong.
    func testKeystrokesOnTheResizeChordAreOftenNotOursToSwallow() {
        let settings = MouseDragSettings(isEnabled: true)
        let chord = MouseDragAction.resize.defaultChord
        XCTAssertEqual(settings.action(for: chord.flags), .resize, "⌃⌘ still arms the gesture")

        let space = 49  // ⌃⌘Space — Emoji & Symbols
        let unclaimed = TapRouting.idle(
            TapRouting.Event(keyCode: space, flags: chord.flags),
            bindings: TapRouting.Bindings(), isAppActive: false)
        XCTAssertEqual(unclaimed, .pass)
        XCTAssertFalse(unclaimed.swallows, "a system chord we do not claim swallows nothing")

        let left = 123  // ⌃⌘← — Left half, pressed while Settings has focus
        let inert = TapRouting.idle(
            TapRouting.Event(keyCode: left, flags: chord.flags),
            bindings: TapRouting.Bindings(tilingMatch: { _, _ in .leftHalf }), isAppActive: true)
        XCTAssertEqual(inert, .tilingInert(.leftHalf))
        XCTAssertFalse(inert.swallows, "an inert tiling chord swallows nothing either")
    }

    // MARK: - Hold-and-point directions

    /// Staying put is the one "direction" with nowhere to point, and it takes the whole screen.
    func testStayingNearTheAnchorMaximizes() {
        XCTAssertEqual(PointDirection.zone(for: CGSize(width: 0, height: 0)), .maximize)
        XCTAssertEqual(PointDirection.zone(for: CGSize(width: 20, height: -15)), .maximize)
    }

    /// Progress grows with distance, in any direction, and reaches 1 exactly where the offset stops
    /// meaning the whole screen — which is the line a flick has to cross.
    func testProgressCrossesTheDeadZone() {
        let edge = PointDirection.deadZone
        XCTAssertEqual(PointDirection.progress(for: .zero), 0)
        XCTAssertEqual(PointDirection.progress(for: CGSize(width: 0, height: -edge / 2)), 0.5)
        XCTAssertEqual(PointDirection.progress(for: CGSize(width: 27, height: 36)), 45 / edge)
        XCTAssertEqual(PointDirection.progress(for: CGSize(width: -300, height: 0)), 1)
        XCTAssertEqual(PointDirection.progress(for: CGSize(width: edge, height: 0)), 1)
        XCTAssertNotEqual(PointDirection.zone(for: CGSize(width: edge, height: 0)), .maximize)
        XCTAssertEqual(PointDirection.zone(for: CGSize(width: edge - 1, height: 0)), .maximize)
    }

    /// The ring lights the segment centred on each sector, so a pointer aimed straight at a segment
    /// gets that segment's arrangement — the ring and the snap cannot disagree about a direction.
    func testEachRingSegmentFacesTheZoneItLightsFor() throws {
        XCTAssertEqual(PointDirection.headings.count, 8)
        XCTAssertNil(PointDirection.heading(of: .maximize))
        for zone in PointDirection.headings {
            let radians = try XCTUnwrap(PointDirection.heading(of: zone)) * .pi / 180
            let aimed = CGSize(width: 200 * cos(radians), height: 200 * sin(radians))
            XCTAssertEqual(PointDirection.zone(for: aimed), zone, "\(zone)")
        }
        XCTAssertEqual(PointDirection.heading(of: .topHalf), 90)
        XCTAssertEqual(PointDirection.heading(of: .bottomLeft), 225)
    }

    /// The layer is y-up and `frame(in:)` is not: a missed flip swaps the top and bottom zones.
    func testTheScreenIndicatorLightsTheHalfOrQuarterPointedAt() {
        let plate = CGRect(x: 0, y: 0, width: 90, height: 90)
        let screen = PointIndicator.screen.track(in: plate).boundingBox
        func lit(_ zone: WindowArrangement) -> CGRect {
            PointIndicator.screen.lit(zone, in: plate).boundingBox
        }
        XCTAssertEqual(
            lit(.leftHalf),
            CGRect(x: screen.minX, y: screen.minY, width: screen.width / 2, height: screen.height))
        XCTAssertEqual(
            lit(.topHalf),
            CGRect(x: screen.minX, y: screen.midY, width: screen.width, height: screen.height / 2))
        XCTAssertEqual(
            lit(.bottomRight),
            CGRect(
                x: screen.midX, y: screen.minY, width: screen.width / 2, height: screen.height / 2))
    }

    func testEveryIndicatorStaysInsideTheRoundPlate() {
        let plate = CGRect(x: 0, y: 0, width: 90, height: 90)
        let round = CGPath(ellipseIn: plate, transform: nil)
        for indicator in PointIndicator.allCases {
            let shape = indicator.track(in: plate)
            let drawn = indicator.isFilled
                ? shape
                : shape.copy(
                    strokingWithWidth: PointIndicator.lineWidth, lineCap: .round, lineJoin: .round,
                    miterLimit: 10)
            drawn.applyWithBlock { element in
                guard element.pointee.type == .addLineToPoint else { return }
                XCTAssertTrue(round.contains(element.pointee.points[0]), "\(indicator)")
            }
            XCTAssertTrue(plate.insetBy(dx: 4, dy: 4).contains(drawn.boundingBox), "\(indicator)")
        }
    }

    /// A release before arming snaps only when the pointer was thrown past the dead zone. A tap —
    /// the front of every ⌃⌘ keyboard shortcut — must not maximize the window under the pointer.
    func testAFlickSnapsItsDirectionAndATapDoesNothing() {
        let edge = PointDirection.deadZone
        XCTAssertNil(PointDirection.flick(for: .zero))
        XCTAssertNil(PointDirection.flick(for: CGSize(width: edge - 1, height: 0)))
        XCTAssertEqual(PointDirection.flick(for: CGSize(width: -120, height: 0)), .leftHalf)
        XCTAssertEqual(PointDirection.flick(for: CGSize(width: 0, height: 80)), .topHalf)
        XCTAssertEqual(PointDirection.flick(for: CGSize(width: 90, height: -90)), .bottomRight)
    }

    /// Cocoa's y-up space: pointing *up* is a positive height.
    func testTheFourCardinalDirections() {
        XCTAssertEqual(PointDirection.zone(for: CGSize(width: 300, height: 0)), .rightHalf)
        XCTAssertEqual(PointDirection.zone(for: CGSize(width: -300, height: 0)), .leftHalf)
        XCTAssertEqual(PointDirection.zone(for: CGSize(width: 0, height: 300)), .topHalf)
        XCTAssertEqual(PointDirection.zone(for: CGSize(width: 0, height: -300)), .bottomHalf)
    }

    func testTheFourDiagonals() {
        XCTAssertEqual(PointDirection.zone(for: CGSize(width: 200, height: 200)), .topRight)
        XCTAssertEqual(PointDirection.zone(for: CGSize(width: -200, height: 200)), .topLeft)
        XCTAssertEqual(PointDirection.zone(for: CGSize(width: -200, height: -200)), .bottomLeft)
        XCTAssertEqual(PointDirection.zone(for: CGSize(width: 200, height: -200)), .bottomRight)
    }

    /// The sectors meet cleanly: every angle resolves to exactly one zone, and stepping round the
    /// circle passes through all eight in order without a gap or a repeat.
    func testEveryAngleResolvesAndAllEightAreReachable() {
        var seen: [WindowArrangement] = []
        for degrees in stride(from: 0, to: 360, by: 1) {
            let radians = CGFloat(degrees) * .pi / 180
            let zone = PointDirection.zone(
                for: CGSize(width: cos(radians) * 200, height: sin(radians) * 200))
            if seen.last != zone { seen.append(zone) }
        }
        // The walk starts mid-sector for "right", so it reappears at the end of the circle.
        XCTAssertEqual(Set(seen).count, 8)
        XCTAssertFalse(seen.contains(.maximize), "a long offset is never the dead zone")
    }

    /// The dead zone is measured as a radius, not per axis — a diagonal nudge is still a nudge.
    func testTheDeadZoneIsARadius() {
        let justInside = CGSize(width: 30, height: 30)   // 42.4pt
        let justOutside = CGSize(width: 34, height: 34)  // 48.1pt
        XCTAssertEqual(PointDirection.zone(for: justInside), .maximize)
        XCTAssertEqual(PointDirection.zone(for: justOutside), .topRight)
    }

    // MARK: - Hold-and-point chord transitions

    private let ctrl = CGEventFlags.maskControl
    private let ctrlCmd: CGEventFlags = [.maskControl, .maskCommand]
    private let ctrlOpt: CGEventFlags = [.maskControl, .maskAlternate]

    /// Whether a run of modifier states, fed through `PointChord` the way `ModifierTargetHighlight`
    /// does, ends in a snap — with the shipped chords, and the cursor never having moved, so any
    /// snap is the `.maximize` of whatever window the pointer rests on.
    private func snaps(_ sequence: [CGEventFlags]) -> Bool {
        let settings = MouseDragSettings(isEnabled: true)
        var previous: CGEventFlags = []
        var chord: CGEventFlags?
        for held in sequence {
            switch PointChord.step(
                previous: previous, held: held, chord: chord,
                isChord: settings.action(for: held) != nil)
            {
            case .arm, .hold: chord = held
            case .complete: return true
            case .cancel: chord = nil
            case .ignore: break
            }
            previous = held
        }
        return false
    }

    /// The gesture itself: press the chord, let it go, and the window snaps.
    func testPressingAndReleasingTheChordSnaps() {
        XCTAssertTrue(snaps([ctrl, ctrlCmd, ctrl, []]))
        XCTAssertTrue(snaps([ctrl, ctrlOpt, []]))
    }

    /// ⌃⇧⌘← — this app's own display move — pressed ⌃, ⌘, ⇧ and let go in reverse. The ⇧ landing
    /// on an armed ⌃⌘ used to read as the chord coming up and maximized the window under the
    /// pointer, and letting go of the ⇧ landed back on ⌃⌘ and armed a second snap for the ⌘.
    func testAddingAModifierToTheChordNeverSnaps() {
        let shifted = ctrlCmd.union(.maskShift)
        XCTAssertFalse(snaps([ctrl, ctrlCmd, shifted, ctrlCmd, ctrl, []]))
        // ⌃⌥⌘ — the Desktop moves — reached through the move chord.
        XCTAssertFalse(snaps([ctrl, ctrlOpt, ctrlOpt.union(.maskCommand), ctrlOpt, ctrl, []]))
    }

    /// A Hyper key posts its four modifiers one at a time, passing through ⌃⌘ on the way.
    func testAHyperKeyNeverSnaps() {
        let hyper: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
        let cmd = CGEventFlags.maskCommand
        XCTAssertFalse(snaps([cmd, ctrlCmd, ctrlCmd.union(.maskAlternate), hyper, []]))
    }

    func testEachTransitionIsReadTheRightWay() {
        let shifted = ctrlCmd.union(.maskShift)
        XCTAssertEqual(
            PointChord.step(previous: ctrl, held: ctrlCmd, chord: nil, isChord: true), .arm)
        XCTAssertEqual(
            PointChord.step(previous: shifted, held: ctrlCmd, chord: nil, isChord: true),
            .ignore, "landing back on the chord by letting go of something is not a press")
        XCTAssertEqual(
            PointChord.step(previous: ctrlCmd, held: ctrl, chord: ctrlCmd, isChord: false),
            .complete)
        XCTAssertEqual(
            PointChord.step(previous: ctrlCmd, held: shifted, chord: ctrlCmd, isChord: false),
            .cancel)
        // One up and another down in a single event is not a release either.
        XCTAssertEqual(
            PointChord.step(
                previous: ctrlCmd, held: [.maskControl, .maskShift], chord: ctrlCmd,
                isChord: false),
            .cancel)
        XCTAssertEqual(
            PointChord.step(previous: ctrlOpt, held: shifted, chord: ctrlOpt, isChord: true),
            .hold, "moving between two bound chords keeps the gesture")
        XCTAssertEqual(
            PointChord.step(previous: [], held: ctrl, chord: nil, isChord: false), .ignore)
    }
}

/// What a press at a point reaches, against a hand-built window list — front to back, in the window
/// server's top-left space, as `CGWindowListCopyWindowInfo` reports it.
///
/// The rule under test: the first surface that is really there decides. Walking past everything
/// above layer 0 made a floating window invisible to the gestures, which then grabbed, snapped or
/// pressed the window underneath it.
final class WindowHitTestTests: XCTestCase {
    private typealias Surface = WindowHitTest.Surface

    private let point = CGPoint(x: 500, y: 400)
    private let ours: pid_t = 42

    private func surface(
        _ id: CGWindowID, pid: pid_t = 7, layer: Int = 0, alpha: Double = 1,
        bounds: CGRect = CGRect(x: 0, y: 0, width: 1200, height: 900)
    ) -> Surface {
        Surface(id: id, pid: pid, layer: layer, alpha: alpha, bounds: bounds)
    }

    func testTheFrontmostOrdinaryWindowIsTheTarget() {
        let list = [surface(1), surface(2)]
        XCTAssertEqual(WindowHitTest.window(at: point, in: list, passingThrough: ours)?.id, 1)
    }

    /// The reported case: a float-on-top player over the window. The press is the player's, so the
    /// gesture passes rather than grabbing what is underneath.
    func testAFloatingWindowOverTheWindowMeansNoTarget() {
        let list = [surface(9, pid: 8, layer: 3), surface(1)]
        XCTAssertNil(WindowHitTest.window(at: point, in: list, passingThrough: ours))
    }

    /// Our own overlays are click-through, and the outline is drawn over the very window the press
    /// is aimed at — so they are passed through rather than counted.
    func testOurOwnOverlaysArePassedThrough() {
        let list = [surface(9, pid: ours, layer: 3), surface(1)]
        XCTAssertEqual(WindowHitTest.window(at: point, in: list, passingThrough: ours)?.id, 1)
    }

    /// But our own ordinary windows are targets: Settings is grabbed like any other.
    func testOurOwnOrdinaryWindowIsATarget() {
        let list = [surface(5, pid: ours), surface(1)]
        XCTAssertEqual(WindowHitTest.window(at: point, in: list, passingThrough: ours)?.id, 5)
    }

    /// Focus-follows-mouse passes no pid of its own, and there our overlays count as covering.
    func testWithoutAnOwnPIDEveryOverlayCovers() {
        let list = [surface(9, pid: ours, layer: 3), surface(1)]
        XCTAssertNil(WindowHitTest.window(at: point, in: list, passingThrough: nil))
    }

    /// Whole-screen effects at the screen-saver level and above, and fully transparent surfaces,
    /// cover nothing.
    func testScreenSaverLevelAndTransparentSurfacesAreLookedPast() {
        let list = [
            surface(9, pid: 8, layer: WindowHitTest.ceiling),
            surface(8, pid: 8, layer: 3, alpha: 0),
            surface(1),
        ]
        XCTAssertEqual(WindowHitTest.window(at: point, in: list, passingThrough: ours)?.id, 1)
    }

    /// A surface elsewhere on screen does not cover this point.
    func testASurfaceNotUnderThePointIsIgnored() {
        let list = [
            surface(9, pid: 8, layer: 3, bounds: CGRect(x: 0, y: 0, width: 100, height: 100)),
            surface(1),
        ]
        XCTAssertEqual(WindowHitTest.window(at: point, in: list, passingThrough: ours)?.id, 1)
    }

    /// Zero-area phantoms are not windows a click lands on.
    func testAPhantomBackingWindowIsSkipped() {
        let list = [
            surface(9, bounds: CGRect(x: 500, y: 400, width: 1, height: 1)), surface(1),
        ]
        XCTAssertEqual(WindowHitTest.window(at: point, in: list, passingThrough: ours)?.id, 1)
    }

    func testBareDesktopIsNoTarget() {
        XCTAssertNil(WindowHitTest.window(at: point, in: [], passingThrough: ours))
    }

    // What pointing reaches. The hold-and-point gesture has no press to misroute, so it looks
    // past everything above layer 0 to the frontmost ordinary window — the measured refusals were
    // Notification Center's full-screen banner host, Droppy's parked shelf and the menu bar, each
    // sitting over exactly the window the user meant.

    /// The banner host covers the whole display at layer 21 while a notification is up.
    func testPointingLooksPastAFullScreenOverlay() {
        let list = [surface(9, pid: 8, layer: 21), surface(1)]
        XCTAssertNil(WindowHitTest.window(at: point, in: list, passingThrough: ours))
        XCTAssertEqual(WindowHitTest.frontmostWindow(at: point, in: list)?.id, 1)
    }

    /// A shelf parked over the top band of the screen covers only part of it.
    func testPointingLooksPastAPartialOverlay() {
        let shelf = surface(9, pid: 8, layer: 100,
            bounds: CGRect(x: 400, y: 300, width: 900, height: 316))
        XCTAssertEqual(WindowHitTest.frontmostWindow(at: point, in: [shelf, surface(1)])?.id, 1)
    }

    /// Of two ordinary windows, pointing picks the front one, same as a press.
    func testPointingPicksTheFrontmostOrdinaryWindow() {
        XCTAssertEqual(
            WindowHitTest.frontmostWindow(at: point, in: [surface(1), surface(2)])?.id, 1)
    }

    /// Phantoms and fully transparent windows are no more pointable than pressable, and an
    /// overlay over bare desktop still leaves nothing to act on.
    func testPointingSkipsPhantomsAndFindsNothingOverBareDesktop() {
        let list = [
            surface(9, pid: 8, layer: 100),
            surface(8, alpha: 0),
            surface(7, bounds: CGRect(x: 500, y: 400, width: 1, height: 1)),
        ]
        XCTAssertNil(WindowHitTest.frontmostWindow(at: point, in: list))
    }
}

/// Focus-follows-mouse's rest timer: one wake-up in flight, re-armed for whatever is left of the
/// delay when the pointer moved since it was scheduled.
final class FocusRestTimerTests: XCTestCase {
    private let delay: UInt64 = 250_000_000

    func testAPointerStillForTheWholeDelayHasRested() {
        XCTAssertNil(
            FocusFollowsMouse.remainingRest(
                now: 1_000_000_000, lastMove: 700_000_000, delay: delay))
    }

    func testExactlyTheDelayCountsAsRested() {
        XCTAssertNil(
            FocusFollowsMouse.remainingRest(
                now: 950_000_000, lastMove: 700_000_000, delay: delay))
    }

    /// Moved 100ms before the wake-up: 150ms left, so it re-arms for that and no longer.
    func testAMoveSinceSchedulingRearmsForTheRemainder() {
        XCTAssertEqual(
            FocusFollowsMouse.remainingRest(
                now: 1_000_000_000, lastMove: 900_000_000, delay: delay),
            150_000_000)
    }

    /// A move stamped after `now` — two reads racing — waits the full delay, not an underflow.
    func testAMoveAfterNowWaitsTheWholeDelay() {
        XCTAssertEqual(
            FocusFollowsMouse.remainingRest(
                now: 900_000_000, lastMove: 1_000_000_000, delay: delay),
            delay)
    }
}
