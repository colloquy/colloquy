#!/bin/sh
#
# Builds Colloquy for Mac as a native Apple Silicon (arm64) application.
#
# The workspace declares its framework dependencies implicitly (via "Link Binary"
# file references) rather than as explicit target dependencies, so a single
# xcodebuild invocation of the aggregate scheme races: Chat Core and
# XMPPFramework try to link CocoaAsyncSocket/TCMPortMapper/etc. before those
# schemes have produced a binary. Building the dependency schemes first, into a
# shared derived data directory, gives the aggregate a populated products dir.
#
# Usage: Tools/build-mac-arm64.sh [Release|Debug]

set -eu

CONFIGURATION="${1:-Release}"
ARCH="${ARCH:-arm64}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED_DATA="$ROOT/build/DD"

# The repo may be checked out on a machine whose xcode-select points at the
# Command Line Tools, which cannot build .xcodeproj targets.
if [ -z "${DEVELOPER_DIR:-}" ] && ! xcode-select -p | grep -q "\.app"; then
	export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

cd "$ROOT"

build_scheme() {
	printf '==> %s\n' "$1"
	xcodebuild \
		-workspace Colloquy.xcworkspace \
		-scheme "$1" \
		-configuration "$CONFIGURATION" \
		-destination 'generic/platform=macOS' \
		-derivedDataPath "$DERIVED_DATA" \
		ARCHS="$ARCH" \
		ONLY_ACTIVE_ARCH=NO \
		CODE_SIGN_IDENTITY=- \
		CODE_SIGN_STYLE=Manual \
		DEVELOPMENT_TEAM= \
		PROVISIONING_PROFILE_SPECIFIER= \
		build
}

# Dependency order matters: each of these must produce a linkable binary before
# the scheme that consumes it runs.
build_scheme 'KissXML (macOS)'
build_scheme 'libidn (macOS)'
build_scheme 'CocoaLumberjack'
build_scheme 'Mac Framework'          # CocoaAsyncSocket
build_scheme 'TCMPortMapper'
build_scheme 'MASPreferences'
build_scheme 'Sparkle'
build_scheme 'XMPPFramework (macOS)'
build_scheme 'Colloquy (Aggregate)'

APP="$DERIVED_DATA/Build/Products/$CONFIGURATION/Colloquy.app"

printf '\n==> Verifying architecture\n'
find "$APP" -type f -perm +111 | while read -r binary; do
	case "$(file "$binary")" in
		*Mach-O*)
			archs="$(lipo -info "$binary" | sed 's/.*: //')"
			case "$archs" in
				*"$ARCH"*) ;;
				*) printf 'ERROR: %s is %s\n' "$binary" "$archs" >&2; exit 1 ;;
			esac
			;;
	esac
done

printf '==> Verifying signature\n'
codesign --verify --strict --deep "$APP"

printf '\nBuilt %s (%s)\n' "$APP" "$ARCH"
