#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Builds AndariumWebViewProbe.apk from the SDK tools in an Android source tree's prebuilts (aapt2, a JDK, R8's D8,
# zipalign, apksigner), the tree's prebuilt AndroidX WebKit library and the AOSP test key. It reads the tree and
# writes only below OUTPUT_DIR, so it needs no Soong run and leaves nothing in a product output. The APK is signed
# with the AOSP test key, never with a release key, and the script checks the package name and the signer of what it
# built.
#
# Usage: build-apk.sh ANDROID_ROOT OUTPUT_DIR
set -euo pipefail
export LC_ALL=C
HERE=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
ROOT=${1:?the Android source tree (its prebuilts are the SDK)}
OUT=${2:?the output directory (outside the source tree)}
ROOT=$(CDPATH= cd -- "$ROOT" && pwd)
mkdir -p "$OUT"
OUT=$(CDPATH= cd -- "$OUT" && pwd)
case "$OUT/" in "$ROOT"/*) echo "the output directory must be outside the source tree" >&2; exit 2 ;; esac

TOOLS=$ROOT/prebuilts/sdk/tools/linux
JDK=$ROOT/prebuilts/jdk/jdk21/linux-x86/bin
ANDROID_JAR=$ROOT/prebuilts/sdk/current/public/android.jar
D8=$ROOT/prebuilts/r8/r8.jar
KEYDIR=$ROOT/build/make/target/product/security
M2=$ROOT/prebuilts/sdk/current/androidx/m2repository/androidx
# The newest AndroidX WebKit the tree carries; applications bundle it, and so does the probe.
WEBKIT_AAR=$(ls "$M2"/webkit/webkit/*/webkit-*.aar 2>/dev/null | sort -V | tail -n 1)
ANNOTATION_JAR=$(ls "$M2"/annotation/annotation-jvm/*/annotation-jvm-*[0-9].jar 2>/dev/null | sort -V | tail -n 1)
for f in "$TOOLS/bin/aapt2" "$TOOLS/bin/zipalign" "$TOOLS/lib/apksigner.jar" "$JDK/javac" "$JDK/java" "$ANDROID_JAR" "$D8" \
	"$KEYDIR/testkey.pk8" "$KEYDIR/testkey.x509.pem" "$WEBKIT_AAR" "$ANNOTATION_JAR"; do
	[ -n "$f" ] && [ -e "$f" ] || { echo "missing ${f:-the AndroidX WebKit or annotation library}" >&2; exit 2; }
done

work=$(mktemp -d "$OUT/.work.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/classes" "$work/dex"
unzip -q -p "$WEBKIT_AAR" classes.jar > "$work/webkit.jar"
"$JDK/javac" -source 11 -target 11 -Xlint:all,-options,-classfile -cp "$ANDROID_JAR:$work/webkit.jar:$ANNOTATION_JAR" \
	-d "$work/classes" $(find "$HERE/app/src" -name '*.java' | LC_ALL=C sort)
# AndroidX WebKit names a few classes of other AndroidX libraries on paths the probe never takes.
"$JDK/java" -cp "$D8" com.android.tools.r8.D8 --lib "$ANDROID_JAR" --min-api 33 --release --output "$work/dex" \
	$(find "$work/classes" -name '*.class' | LC_ALL=C sort) "$work/webkit.jar" 2> "$work/d8.log" ||
	{ cat "$work/d8.log" >&2; exit 1; }
grep -v -e '^Warning' -e 'Missing class' -e '^$' "$work/d8.log" >&2 || true
# The manifest names no SDK levels; the levels come from here.
"$TOOLS/bin/aapt2" link --manifest "$HERE/app/AndroidManifest.xml" -I "$ANDROID_JAR" -A "$HERE/app/assets" \
	--min-sdk-version 33 --target-sdk-version 36 -o "$work/AndariumWebViewProbe.unsigned.apk"
(CDPATH= cd -- "$work/dex" && zip -q "$work/AndariumWebViewProbe.unsigned.apk" classes*.dex)
"$TOOLS/bin/zipalign" -f -p 4 "$work/AndariumWebViewProbe.unsigned.apk" "$work/aligned.apk"
"$JDK/java" -jar "$TOOLS/lib/apksigner.jar" sign --key "$KEYDIR/testkey.pk8" --cert "$KEYDIR/testkey.x509.pem" \
	--out "$OUT/AndariumWebViewProbe.apk" "$work/aligned.apk"
rm -f "$OUT/AndariumWebViewProbe.apk.idsig"

want=$(openssl x509 -in "$KEYDIR/testkey.x509.pem" -outform DER | sha256sum | cut -d' ' -f1)
"$TOOLS/bin/aapt2" dump badging "$OUT/AndariumWebViewProbe.apk" | grep -q "^package: name='org.example.andarium.webviewprobe'" ||
	{ echo "AndariumWebViewProbe.apk is not the package org.example.andarium.webviewprobe" >&2; exit 3; }
got=$("$JDK/java" -jar "$TOOLS/lib/apksigner.jar" verify --print-certs "$OUT/AndariumWebViewProbe.apk" |
	sed -n 's/^Signer #1 certificate SHA-256 digest: //p')
[ "$got" = "$want" ] || { echo "AndariumWebViewProbe.apk is not signed with the AOSP test key ($got, expected $want)" >&2; exit 3; }
echo "AndariumWebViewProbe.apk: package org.example.andarium.webviewprobe, signed by the AOSP test key $want"
(CDPATH= cd -- "$OUT" && sha256sum AndariumWebViewProbe.apk)
