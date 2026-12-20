import AppKit
import SwiftUI
import XCTest

@testable import CmdTab

@MainActor
final class FontPopUpTests: XCTestCase {
    private var font = ""
    private var host: NSView?

    private func makeButton(families: [String]) throws -> NSPopUpButton {
        let selection = Binding(get: { self.font }, set: { self.font = $0 })
        let host = NSHostingView(rootView: FontPopUp(selection: selection, families: families))
        host.frame = CGRect(x: 0, y: 0, width: 190, height: 30)
        host.layoutSubtreeIfNeeded()
        self.host = host
        return try XCTUnwrap(Self.popUp(in: host))
    }

    private static func popUp(in view: NSView) -> NSPopUpButton? {
        (view as? NSPopUpButton) ?? view.subviews.lazy.compactMap(popUp(in:)).first
    }

    private func open(_ button: NSPopUpButton) throws {
        let menu = try XCTUnwrap(button.menu)
        menu.delegate?.menuNeedsUpdate?(menu)
    }

    /// The point of the type: 305 families cost nothing until somebody opens the menu.
    func testHoldsOnlyTheFontInUseUntilOpened() throws {
        font = "Menlo"
        let button = try makeButton(families: ["Courier", "Helvetica", "Menlo"])
        XCTAssertEqual(button.itemTitles, ["Menlo"])
        XCTAssertEqual(button.titleOfSelectedItem, "Menlo")
    }

    func testOpeningListsEveryFamilyAndKeepsTheSelection() throws {
        font = "Helvetica"
        let button = try makeButton(families: ["Courier", "Helvetica", "Menlo"])
        try open(button)
        XCTAssertEqual(
            button.itemArray.compactMap { $0.representedObject as? String },
            ["", "Courier", "Helvetica", "Menlo"])
        XCTAssertTrue(button.itemArray[1].isSeparatorItem)
        XCTAssertEqual(button.titleOfSelectedItem, "Helvetica")
        XCTAssertEqual(button.itemArray.filter { $0.state == .on }.map(\.title), ["Helvetica"])
    }

    func testPickingWritesTheFamilyAndSystemWritesEmpty() throws {
        let button = try makeButton(families: ["Courier", "Menlo"])
        try open(button)
        button.selectItem(withTitle: "Menlo")
        button.sendAction(button.action, to: button.target)
        XCTAssertEqual(font, "Menlo")
        button.selectItem(at: 0)
        button.sendAction(button.action, to: button.target)
        XCTAssertEqual(font, "")
    }

    /// A font that has been uninstalled since it was picked is in the setting but not in the list.
    func testAFontThatIsGoneStaysSelectedWhenOpened() throws {
        font = "Gone Sans"
        let button = try makeButton(families: ["Courier", "Menlo"])
        try open(button)
        XCTAssertEqual(button.titleOfSelectedItem, "Gone Sans")
    }
}
