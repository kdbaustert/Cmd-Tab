#!/bin/bash
# Builds, signs and (optionally) notarises Cmd-Tab.app for distribution.
#
# `build.sh` signs with a self-signed certificate, which is right for this machine and useless
# anywhere else: Gatekeeper refuses it, and the first launch on someone else's Mac is a dialog
# saying the app is damaged. Fixing that properly needs a Developer ID Application certificate, the
# hardened runtime, a secure timestamp, and a trip through Apple's Notary Service — which in turn
# needs a paid Apple Developer Program membership.
#
# `--adhoc` is the path that needs none of that: it produces a real, versioned, appcast-published
# release, ad-hoc signed rather than Developer-ID signed and never submitted to Apple. Gatekeeper
# still flags the download (an ad-hoc signature carries no team identity for it to trust), so the
# first launch needs right-click → Open, or `xattr -cr` on the .app — that one extra step is the
# entire cost of skipping notarisation. Sparkle's own update signing (the EdDSA key below) is
# unrelated to Apple's program and works identically either way.
#
# Usage:
#   ./release.sh                          build + Developer ID sign + verify
#   ./release.sh --notarize               ... and submit to Apple, then staple
#   ./release.sh --adhoc                  build + ad-hoc sign, no Developer ID, no notarisation
#   VERSION=1.2.0 BUILD=34 ./release.sh   stamp a version into the bundle and Resources/Info.plist
#
# Environment:
#   CODESIGN_IDENTITY  Signing identity. Defaults to the sole "Developer ID Application" in the
#                      keychain; set this when several teams' certificates are installed. Ignored
#                      with --adhoc, which always signs ad-hoc.
#   NOTARY_PROFILE     Name of a stored notarytool credential profile. Create once with:
#                        xcrun notarytool store-credentials "Cmd-Tab" \
#                          --apple-id you@example.com --team-id TEAMID --password <app-specific>
set -euo pipefail

cd "$(dirname "$0")"
APP="build/Cmd-Tab.app"
ZIP="build/Cmd-Tab.zip"
NOTARIZE=0
ADHOC=0
case "${1:-}" in
    --notarize) NOTARIZE=1 ;;
    --adhoc) ADHOC=1 ;;
    "") ;;
    *)
        echo "==> ERROR: unknown argument '$1' (expected --notarize, --adhoc, or nothing)" >&2
        exit 1
        ;;
esac

# ---------------------------------------------------------------- identity

if [[ "$ADHOC" == "1" ]]; then
    IDENTITY="-"
    echo "==> Ad-hoc release: no Developer ID, no notarisation. Gatekeeper will flag the download —"
    echo "    docs/DOCUMENTATION.md's 'Ad-hoc releases' section has the one-line workaround for users."
else

# Matched on the certificate's common name rather than a hash, so the script keeps working when the
# certificate is renewed — the name is stable, the hash is not.
IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
    FOUND=$(security find-identity -v -p codesigning \
        | grep "Developer ID Application" \
        | sed -E 's/.*"(.*)".*/\1/' || true)
    COUNT=$(printf '%s' "$FOUND" | grep -c . || true)
    if [[ "$COUNT" -gt 1 ]]; then
        echo "==> ERROR: several Developer ID certificates found; pick one with CODESIGN_IDENTITY:" >&2
        # Indented with `sed` rather than by word-splitting `$FOUND` into `printf`: a common name
        # contains spaces ("Developer ID Application: Name (TEAMID)"), so splitting on IFS would
        # print one word per line instead of one certificate per line.
        printf '%s\n' "$FOUND" | sed 's/^/      /' >&2
        exit 1
    fi
    IDENTITY="$FOUND"
fi

if [[ -z "$IDENTITY" ]]; then
    cat >&2 <<'EOF'
==> ERROR: no "Developer ID Application" certificate in the keychain.

    This is the only certificate Gatekeeper accepts for an app distributed outside the App Store,
    and it requires a paid Apple Developer Program membership. To get one:

      1. developer.apple.com/account → Certificates, Identifiers & Profiles → Certificates → +
      2. Choose "Developer ID Application", upload a CSR from Keychain Access
         (Keychain Access → Certificate Assistant → Request a Certificate From a Certificate
          Authority → "Saved to disk"), download the .cer and double-click it.
      3. Confirm it landed:  security find-identity -v -p codesigning

    Until then, ./build.sh --install is the way to run this app on this machine: it signs with the
    local "Cmd-Tab Local" certificate, which keeps the Accessibility grant stable across rebuilds
    but is trusted by nothing else.

    To publish a release anyway, without a Developer ID: ./release.sh --adhoc
EOF
    exit 1
fi

fi # ADHOC

echo "==> Release identity: $IDENTITY"

# ---------------------------------------------------------------- build + sign

# Hardened runtime and timestamp come from HARDENED=1; UNIVERSAL=1 builds both slices so the
# download runs on Intel as well as Apple Silicon. Both see build.sh. The hardened runtime and a
# secure timestamp are notarisation requirements, not signing requirements — an ad-hoc signature
# gains nothing from either, and a timestamp specifically needs a signing service ad-hoc has none
# of, so --adhoc skips both.
HARDENED=1
[[ "$ADHOC" == "1" ]] && HARDENED=0

# The release's version is written into the tracked Info.plist as well as the built bundle, so the
# tree records what was last shipped. Stamped into the bundle alone, it never reached the source:
# every `./build.sh --install` build reported the template's 0.1.0 (1), which read as a stale install
# next to the GitHub release. The edit is left uncommitted, for the maintainer to commit with the
# release.
#
# A text substitution, not PlistBuddy: PlistBuddy re-serialises the whole file, sorting its keys and
# dropping every comment in it — and those comments are where the plist says why each key is set.
stamp_template() {
    local key="$1" value="$2"
    KEY="$key" VALUE="$value" perl -0pi -e \
        's{(<key>\Q$ENV{KEY}\E</key>\s*<string>)[^<]*(</string>)}{$1$ENV{VALUE}$2}' \
        Resources/Info.plist
    if [[ "$(/usr/libexec/PlistBuddy -c "Print :$key" Resources/Info.plist)" != "$value" ]]; then
        echo "==> ERROR: could not stamp $key=$value into Resources/Info.plist" >&2
        exit 1
    fi
}
[[ -n "${VERSION:-}" ]] && stamp_template CFBundleShortVersionString "$VERSION"
[[ -n "${BUILD:-}" ]] && stamp_template CFBundleVersion "$BUILD"

CODESIGN_IDENTITY="$IDENTITY" HARDENED="$HARDENED" RELEASE=1 UNIVERSAL=1 ./build.sh

# ---------------------------------------------------------------- verify

echo "==> Verifying signature"
# --strict is what catches the mistakes that pass a plain verify and fail notarisation: a nested
# item signed by someone else, a resource added after signing, a broken seal. Still worth running
# ad-hoc — it catches the same nested-signature ordering mistakes, just with nothing to submit
# afterwards.
codesign --verify --strict --verbose=2 "$APP"
codesign --display --verbose=4 "$APP" 2>&1 \
    | grep -E "Authority|TeamIdentifier|Timestamp|Runtime Version|Identifier" || true

# The requirement Accessibility and Screen Recording grants are keyed to. Worth printing on every
# release: change the certificate and every user re-grants both permissions, with no warning from
# anywhere else that it is about to happen.
echo "==> Designated requirement"
codesign --display --requirements - "$APP" 2>&1 | tail -n +2

# ---------------------------------------------------------------- notarise

if [[ "$ADHOC" == "1" ]]; then
    echo "==> Built and ad-hoc signed: $APP"
    echo "    Not notarised — there is no Developer ID account to submit under. Gatekeeper will"
    echo "    quarantine the download; the workaround for users is right-click → Open, or"
    echo "    xattr -cr on the .app. See docs/DOCUMENTATION.md § 'Ad-hoc releases'."
    # ditto, not zip: keeps symlinks and extended attributes intact, same reason as the notarised
    # path — and it means a later Developer ID release can reuse the same packaging step.
    echo "==> Packaging"
    rm -f "$ZIP"
    ditto -c -k --keepParent "$APP" "$ZIP"
elif [[ "$NOTARIZE" != "1" ]]; then
    echo "==> Built and signed: $APP"
    echo "    Not notarised. Gatekeeper will refuse it on another Mac until it is —"
    echo "    re-run as: ./release.sh --notarize   (needs NOTARY_PROFILE)"
    exit 0
fi

if [[ "$ADHOC" != "1" ]] && [[ "$NOTARIZE" == "1" ]]; then

if [[ -z "${NOTARY_PROFILE:-}" ]]; then
    echo "==> ERROR: NOTARY_PROFILE is not set; store credentials once with:" >&2
    echo "      xcrun notarytool store-credentials \"Cmd-Tab\" \\" >&2
    echo "        --apple-id you@example.com --team-id TEAMID --password <app-specific-password>" >&2
    exit 1
fi

# ditto, not zip: the Notary Service needs the bundle's symlinks and extended attributes intact, and
# a plain `zip` flattens both, which fails the submission with an unhelpful error.
echo "==> Packaging for notarisation"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

echo "==> Submitting to Apple (this takes a few minutes)"
xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait

# Stapling puts the ticket inside the bundle, so the app launches on a Mac that is offline or
# cannot reach Apple. Without it Gatekeeper has to phone home on first launch.
echo "==> Stapling"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"

# The real test: what Gatekeeper says about the bundle as a user would receive it.
echo "==> Gatekeeper assessment"
spctl --assess --type exec --verbose=4 "$APP"

# Re-zipped after stapling — the ticket lives in the bundle, so a zip made before stapling does not
# carry it and the download would still phone home.
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
echo "==> Notarised and stapled: $ZIP"

fi # notarize

# ---------------------------------------------------------------- appcast

# The step that turns a built zip — notarised or ad-hoc — into an update anyone receives. Without
# it a release is a file on GitHub that existing installs know nothing about, which is exactly the
# state this app was in before Sparkle.
#
# `generate_appcast` reads every archive in the directory it is given, signs each with the EdDSA
# private key from the login keychain, and writes an appcast.xml listing them. The key is the same
# one whose public half is baked into Info.plist as SUPublicEDKey: if they ever disagree, every
# client silently rejects every update, which is the failure mode worth being loud about.
RELEASES="build/releases"
APPCAST="$RELEASES/appcast.xml"
# Rebuilt on every run and holding exactly two things — see "Generating appcast" below.
STAGING="build/appcast-staging"
GENERATE_APPCAST="$(find .build/artifacts -type f -name generate_appcast -perm -u+x -print -quit || true)"

if [[ -z "$GENERATE_APPCAST" ]]; then
    echo "==> WARNING: generate_appcast not found; run 'swift package resolve'." >&2
    echo "    The zip is built, but no appcast entry was produced for it." >&2
    exit 0
fi

# Named with the version, because generate_appcast reads the version *out of each bundle* but uses
# the filename to tell archives apart — two releases both called Cmd-Tab.zip are one entry that
# changes underneath the feed.
STAMPED_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
ARCHIVE="Cmd-Tab-$STAMPED_VERSION.zip"
mkdir -p "$RELEASES"
cp "$ZIP" "$RELEASES/$ARCHIVE"

# Carried forward from the published feed when there is one, so the history of older versions
# survives. A regenerated appcast that listed only this release would strand anyone more than one
# version behind — Sparkle offers the newest item its client can run, and an item it cannot see is
# an update it will never take.
#
# A failed fetch stops the release. It used to fall through with nothing but curl's own one line,
# and generate_appcast, finding no feed to extend, wrote one listing this release alone — which
# the publish step then put over the real one. The first release is the one case with nothing to
# fetch, and it says so by leaving APPCAST_URL unset.
#
# The published feed replaces a copy already at $APPCAST. That copy is whatever the last run on
# this machine wrote, so a release cut anywhere else since then is missing from it, and a feed
# built on it would be published without that release. The fetch lands in a second file first, so
# one that fails leaves the copy as it was.
if [[ -n "${APPCAST_URL:-}" ]]; then
    echo "==> Fetching the published appcast to append to"
    if ! curl -fsSL "$APPCAST_URL" -o "$APPCAST.fetched"; then
        rm -f "$APPCAST.fetched"
        echo "==> ERROR: could not fetch the published appcast from $APPCAST_URL" >&2
        echo "    Generating without it would publish a feed that lists only this release." >&2
        echo "    To build on the copy at $APPCAST instead, or for the very first" >&2
        echo "    release, unset APPCAST_URL." >&2
        exit 1
    fi
    mv "$APPCAST.fetched" "$APPCAST"
fi

# generate_appcast is shown this release's archive and the feed so far, and nothing else.
#
# Everything it can see an archive for, it rewrites — and it builds every enclosure URL from the one
# prefix below, which names *this* release. With older zips lying beside the new one in
# $RELEASES, every older item was re-pointed at this release's tag, where its zip does not exist
# (measured: the 0.4.0-beta item rewritten to .../download/v0.5.0-beta/Cmd-Tab-0.4.0-beta.zip). The
# same older archives were also what it built delta updates against, each referenced under this
# release's URL and none of them ever uploaded. Seeing a single archive, it adds or updates this
# release's item and leaves every older one exactly as it was published. `--maximum-deltas 0`
# states the no-deltas rule outright rather than leaving it to what happens to be in the folder:
# the only assets a release uploads are its zip and the feed.
rm -rf "$STAGING"
mkdir -p "$STAGING"
cp "$RELEASES/$ARCHIVE" "$STAGING/"
if [[ -f "$APPCAST" ]]; then
    cp "$APPCAST" "$STAGING/appcast.xml"
fi

# generate_appcast is called bare, so it signs with the keychain's default Sparkle account. That is
# where this app's key lives, and it is also where a key imported for any other app lands. Signing
# with that one goes through without complaint, so the key is checked against the SUPublicEDKey the
# bundle ships before anything is signed.
GENERATE_KEYS="$(dirname "$GENERATE_APPCAST")/generate_keys"
EXPECTED_KEY="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$APP/Contents/Info.plist")"
SIGNING_KEY="$("$GENERATE_KEYS" -p || true)"
if [[ "$SIGNING_KEY" != "$EXPECTED_KEY" ]]; then
    echo "==> ERROR: the Sparkle key in the keychain is not the one this app ships." >&2
    echo "    Info.plist: $EXPECTED_KEY" >&2
    echo "    keychain:   ${SIGNING_KEY:-none found}" >&2
    exit 1
fi

echo "==> Generating appcast"
# The prefix each <enclosure url> is built from. GitHub serves release assets from a stable path, so
# an entry written today still resolves after the next release moves the "latest" pointer.
DOWNLOAD_PREFIX="${DOWNLOAD_URL_PREFIX:-https://github.com/kdbaustert/Cmd-Tab/releases/download/v$STAMPED_VERSION/}"
"$GENERATE_APPCAST" \
    --download-url-prefix "$DOWNLOAD_PREFIX" \
    --maximum-versions 0 \
    --maximum-deltas 0 \
    "$STAGING"
cp "$STAGING/appcast.xml" "$APPCAST"

echo "==> Appcast written: $APPCAST"
echo
echo "    Publish by uploading $RELEASES/$ARCHIVE to the v$STAMPED_VERSION"
echo "    GitHub release, and $APPCAST to the branch GitHub Pages serves."
