import XCTest

@testable import CmdTab

/// Decoding a theme file, whose shape is not under our control: it is shared between machines and
/// read back across app versions, so a field the writing build had and this one does not — or the
/// reverse — must cost that one value rather than the whole theme.
final class ThemeCodingTests: XCTestCase {
    private func decode(_ json: String) throws -> Theme {
        try JSONDecoder().decode(Theme.self, from: Data(json.utf8))
    }

    /// A file written by a *newer* build, carrying a field this one has never heard of. The old
    /// synthesized decoder tolerated this already; the point is that the hand-written one still does.
    func testUnknownFieldsAreIgnored() throws {
        let theme = try decode(
            """
            {"name":"Faded","highlightHex":"#112233","appearance":"dark","material":"sidebar",
             "blurOverride":true,"blurRadius":33,"showNumbers":false,"tileCorner":9,
             "titleFontSize":11,"titleFontName":"Menlo","fade":true,
             "iconSize":50,"iconSpacing":11,"titleSpacing":4,
             "opacity":0.8,"someFutureField":"whatever"}
            """)
        XCTAssertEqual(theme.name, "Faded")
        XCTAssertEqual(theme.titleFontName, "Menlo")
        XCTAssertEqual(theme.blurRadius, 33)
    }

    /// A file written by an *older* build, missing fields this one expects. This is the direction
    /// that used to throw: dropping the required `opacity` field made every theme exported by a new
    /// build unreadable to an old one, and the `try?` at the call site turned that into Import
    /// silently doing nothing.
    func testMissingFieldsFallBackToDefaults() throws {
        // Doubled delimiters: the `"#` in a hex colour would close a single-`#` raw string.
        let theme = try decode(##"{"name":"Sparse","highlightHex":"#ABCDEF"}"##)
        XCTAssertEqual(theme.name, "Sparse")
        XCTAssertEqual(theme.highlightHex, "#ABCDEF")
        // Everything absent takes the built-in default rather than failing the decode.
        XCTAssertEqual(theme.material, PanelMaterial.hud.rawValue)
        XCTAssertEqual(theme.appearance, PanelAppearance.system.rawValue)
        XCTAssertEqual(theme.titleFontName, "")
        XCTAssertEqual(theme.titleFontSize, 10)
        XCTAssertEqual(theme.blurRadius, 20)
        XCTAssertTrue(theme.showNumbers)
        XCTAssertFalse(theme.builtIn)
    }

    /// A field present but of the wrong type is treated as absent, not as a decode failure.
    func testWronglyTypedFieldFallsBackRatherThanThrowing() throws {
        let theme = try decode(#"{"name":"Odd","blurRadius":"twenty","showNumbers":"yes"}"#)
        XCTAssertEqual(theme.name, "Odd")
        XCTAssertEqual(theme.blurRadius, 20)
        XCTAssertTrue(theme.showNumbers)
    }

    /// The three numbers nothing downstream clamps are clamped here, to their sliders' ranges: a
    /// shared file carrying a 400pt title size drew a caption that grew the panel off the screen.
    func testOutOfRangeNumbersAreClampedToTheSliders() throws {
        let huge = try decode(
            #"{"name":"Loud","titleFontSize":400,"tileCorner":900,"blurRadius":1000}"#)
        XCTAssertEqual(huge.titleFontSize, Theme.titleFontSizeRange.upperBound)
        XCTAssertEqual(huge.tileCorner, Theme.tileCornerRange.upperBound)
        XCTAssertEqual(huge.blurRadius, Theme.blurRadiusRange.upperBound)

        let negative = try decode(
            #"{"name":"Quiet","titleFontSize":-20,"tileCorner":-1,"blurRadius":-5}"#)
        XCTAssertEqual(negative.titleFontSize, Theme.titleFontSizeRange.lowerBound)
        XCTAssertEqual(negative.tileCorner, Theme.tileCornerRange.lowerBound)
        XCTAssertEqual(negative.blurRadius, Theme.blurRadiusRange.lowerBound)
    }

    /// The two spacings are clamped to what `AppearanceStore` keeps when the theme is applied. Left
    /// as written, a theme carrying `"iconSpacing": 500` never matched the panel it had just set,
    /// so the picker read "Custom…" and Rename and Delete stayed disabled.
    func testOutOfRangeSpacingIsClampedToWhatThePanelKeeps() throws {
        let wide = try decode(#"{"name":"Wide","iconSpacing":500,"titleSpacing":500}"#)
        XCTAssertEqual(wide.iconSpacing, Double(Metrics.iconSpacingRange.upperBound))
        XCTAssertEqual(wide.titleSpacing, Double(Metrics.titleSpacingRange.upperBound))

        let negative = try decode(#"{"name":"Tight","iconSpacing":-3,"titleSpacing":-3}"#)
        XCTAssertEqual(negative.iconSpacing, Double(Metrics.iconSpacingRange.lowerBound))
        XCTAssertEqual(negative.titleSpacing, Double(Metrics.titleSpacingRange.lowerBound))
    }

    /// Import asks this before decoding, because the decoder itself takes any JSON object: a `{}`
    /// or a `package.json` used to come in as a theme made of the defaults.
    func testAFileWithNoLookFieldIsNotATheme() {
        XCTAssertFalse(Theme.hasLookField(Data("{}".utf8)))
        XCTAssertFalse(Theme.hasLookField(Data(#"{"name":"left-pad","version":"1.3.0"}"#.utf8)))
        XCTAssertFalse(Theme.hasLookField(Data("[1, 2]".utf8)))
        XCTAssertFalse(Theme.hasLookField(Data("not json".utf8)))
        // One field is enough, so a sparse file from an older build still imports.
        let sparse = ##"{"name":"Sparse","highlightHex":"#ABCDEF"}"##
        XCTAssertTrue(Theme.hasLookField(Data(sparse.utf8)))
    }

    /// Every preset has to survive its own clamp, or a built-in theme would stop matching itself.
    @MainActor
    func testThePresetsAreWithinTheClampedRanges() {
        for preset in ThemeStore.presets {
            XCTAssertTrue(Theme.titleFontSizeRange.contains(preset.titleFontSize), preset.name)
            XCTAssertTrue(Theme.tileCornerRange.contains(preset.tileCorner), preset.name)
            XCTAssertTrue(Theme.blurRadiusRange.contains(preset.blurRadius), preset.name)
            XCTAssertTrue(Theme.iconSpacingRange.contains(preset.iconSpacing), preset.name)
            XCTAssertTrue(Theme.titleSpacingRange.contains(preset.titleSpacing), preset.name)
        }
    }

    /// An encode/decode round trip has to be lossless, or saving and reloading would quietly drift.
    func testRoundTripPreservesEveryField() throws {
        let original = Theme(
            name: "Round", highlightHex: "#0A84FF", appearance: "light", material: "window",
            blurOverride: true, blurRadius: 42, showNumbers: false,
            tileCorner: 7, titleFontSize: 13, titleFontName: "Helvetica Neue",
            fade: true, iconSize: 70, iconSpacing: 21, titleSpacing: 5,
            builtIn: false)
        let decoded = try JSONDecoder().decode(
            Theme.self, from: try JSONEncoder().encode(original))
        XCTAssertEqual(decoded, original)
    }

    /// `sameLook` has to see the title font, or changing it would leave the picker claiming the old
    /// theme is still current while the panel no longer looks like it.
    func testSameLookDistinguishesTitleFont() {
        let base = Theme(
            name: "A", highlightHex: "#CDD7DD", appearance: "system", material: "hud",
            blurOverride: false, blurRadius: 20, showNumbers: true,
            tileCorner: 12, titleFontSize: 10, titleFontName: "",
            fade: false, iconSize: 64, iconSpacing: 18, titleSpacing: 2)
        var restyled = base
        restyled.titleFontName = "Menlo"
        XCTAssertFalse(base.sameLook(as: restyled))

        // Name, built-in flag and icon size stay excluded — identity and a user-level preference,
        // not part of the look.
        var renamed = base
        renamed.name = "B"
        renamed.builtIn = true
        renamed.iconSize = 128
        XCTAssertTrue(base.sameLook(as: renamed))
    }

    /// A save or an import under a name that is taken lands beside the existing theme, not on top
    /// of it: the prompt's default is always "My Theme", so a second save with it used to destroy
    /// the first without a word.
    func testUniqueNameStepsPastTakenNames() {
        XCTAssertEqual(ThemeStore.uniqueName("My Theme", among: []), "My Theme")
        XCTAssertEqual(ThemeStore.uniqueName("My Theme", among: ["My Theme"]), "My Theme 2")
        XCTAssertEqual(
            ThemeStore.uniqueName("My Theme", among: ["My Theme", "My Theme 2", "My Theme 3"]),
            "My Theme 4")
        // A gap is filled rather than counted past.
        XCTAssertEqual(
            ThemeStore.uniqueName("My Theme", among: ["My Theme", "My Theme 3"]), "My Theme 2")
    }
}
