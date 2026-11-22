#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Package an ahead-of-time translation pack (darwin/cpu/arm64/aot) for the
# iOS device as TranslationPack.xcframework, which an application embeds with
# embed-device-framework.sh --optional and the runtime opens from its
# Frameworks directory.
#
# usage: package-ios-translation-pack.sh PACK.kaot [OUTPUT_DIRECTORY]
#
# PACK.kaot is what uml-aot-translate wrote for the guest release the
# application carries. The framework's one image holds it as its text, under
# the symbol uml_aot_pack; it has a device slice alone, since only a device
# runtime runs packs, and OUTPUT_DIRECTORY defaults to the runtime frameworks'
# (.build/kernarium-xcframeworks).
set -eu

fail()
{
	printf '%s\n' "package-ios-translation-pack.sh: $*" >&2
	exit 1
}

[ "$#" -ge 1 ] && [ "$#" -le 2 ] ||
	fail "usage: package-ios-translation-pack.sh PACK.kaot [OUTPUT_DIRECTORY]"
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
PACK=$(CDPATH= cd -- "$(dirname -- "$1")" && pwd)/$(basename -- "$1")
OUTPUT=${2:-$ROOT/.build/kernarium-xcframeworks}
[ -f "$PACK" ] || fail "no pack at $PACK"
case "$PACK" in
*'"'* | *'\'*) fail "the pack's path must not hold a quote or a backslash" ;;
esac

WORK=$(mktemp -d "${TMPDIR:-/tmp}/translation-pack.XXXXXX")
trap 'rm -rf "$WORK"' EXIT HUP INT TERM
FRAMEWORK=$WORK/TranslationPack.framework
mkdir -p "$FRAMEWORK"
cat > "$WORK/pack.S" <<EOF
	.section __TEXT,__text,regular,pure_instructions
	.globl _uml_aot_pack
	.p2align 4
_uml_aot_pack:
	.incbin "$PACK"
EOF
xcrun --sdk iphoneos clang -target arm64-apple-ios26.0 -dynamiclib \
	-install_name @rpath/TranslationPack.framework/TranslationPack \
	-o "$FRAMEWORK/TranslationPack" "$WORK/pack.S" 2>"$WORK/link.log" || {
	cat "$WORK/link.log" >&2
	fail "the pack did not link"
}
cat > "$FRAMEWORK/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>TranslationPack</string>
	<key>CFBundleIdentifier</key>
	<string>org.linux-um-darwin.TranslationPack</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>TranslationPack</string>
	<key>CFBundlePackageType</key>
	<string>FMWK</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>MinimumOSVersion</key>
	<string>26.0</string>
</dict>
</plist>
EOF
# An archive carries every embedded framework's symbols; the pack's are its
# one symbol.
dsymutil "$FRAMEWORK/TranslationPack" -o "$WORK/TranslationPack.framework.dSYM" ||
	fail "no debug symbols for the pack"
mkdir -p "$OUTPUT"
rm -rf "$OUTPUT/TranslationPack.xcframework"
xcodebuild -create-xcframework -framework "$FRAMEWORK" \
	-debug-symbols "$WORK/TranslationPack.framework.dSYM" \
	-output "$OUTPUT/TranslationPack.xcframework" >/dev/null ||
	fail "xcodebuild did not make the XCFramework"
printf '%s\n' "packaged $OUTPUT/TranslationPack.xcframework"
