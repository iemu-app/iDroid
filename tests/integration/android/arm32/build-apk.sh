#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Builds the 32-bit ARM probes from an Android source tree: AndariumArm32Probe.apk, whose only native library is
# armeabi-v7a, and AndariumArm32ExecProbe.apk, whose only native library (arm64-v8a) is the static AArch32 program
# arm32exec, also written as a plain file. It uses the tree's prebuilts (Clang, the Vulkan headers, aapt2, a JDK,
# R8's D8, zipalign, apksigner), the NDK sysroot of its Soong output (out/soong/ndk/sysroot) and the AOSP test key.
# It reads the tree and writes only below OUTPUT_DIR. The APKs are signed with the AOSP test key, never with a
# release key, and the script checks the ELF headers of both binaries and the package name, native code and signer
# of each APK.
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
# The newest Clang the tree carries.
LLVM=$(ls -d "$ROOT"/prebuilts/clang/host/linux-x86/clang-r[0-9]* 2>/dev/null | sort -V | tail -n 1)/bin
SYSROOT=$ROOT/out/soong/ndk/sysroot
ARMLIB=$SYSROOT/usr/lib/arm-linux-androideabi
VULKAN=$ROOT/external/vulkan-headers/include
API=33
for f in "$TOOLS/bin/aapt2" "$TOOLS/bin/zipalign" "$TOOLS/lib/apksigner.jar" "$JDK/javac" "$JDK/java" "$ANDROID_JAR" \
	"$D8" "$KEYDIR/testkey.pk8" "$KEYDIR/testkey.x509.pem" "$LLVM/clang" "$LLVM/llvm-readelf" \
	"$ARMLIB/$API/libvulkan.so" "$ARMLIB/current/crtbegin_so.o" "$VULKAN/vulkan/vulkan.h"; do
	[ -e "$f" ] || { echo "missing $f" >&2; exit 2; }
done

work=$(mktemp -d "$OUT/.work.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/probe/lib/armeabi-v7a" "$work/exec/lib/arm64-v8a"
CC=("$LLVM/clang" "--target=armv7a-linux-androideabi$API" "--sysroot=$SYSROOT" -std=c++20 -fno-exceptions -fno-rtti -O2
	-Wall -Wextra -Werror)

# The JNI library as the NDK builds one for armeabi-v7a: Thumb-2, softfp, NEON. The sysroot keeps its CRT objects
# only under current/. Its Vulkan structures name only the fields they set; the rest are zero.
"${CC[@]}" -Wno-missing-field-initializers -fPIC -shared -ffp-contract=off -isystem "$VULKAN" -B "$ARMLIB/current" \
	-Wl,-soname,libarm32probe.so -Wl,--no-undefined -o "$work/probe/lib/armeabi-v7a/libarm32probe.so" \
	"$HERE/probe/native/arm32probe.cpp" -llog -lEGL -lGLESv2 -lvulkan
# The static program: A32 code, no C library, its own entry point.
"${CC[@]}" -marm -mfpu=neon -ffreestanding -fno-builtin -nostdlib -static -fno-pic -fno-stack-protector \
	-fno-unwind-tables -fno-asynchronous-unwind-tables -o "$OUT/arm32exec" "$HERE/exec/native/arm32exec.cpp"
cp "$OUT/arm32exec" "$work/exec/lib/arm64-v8a/libarm32exec.so"

# ELF32, ARM, of the type asked for, with the flags of EABI version 5 and the soft-float ABI (EF_ARM_ABI_FLOAT_SOFT,
# not EF_ARM_ABI_FLOAT_HARD): softfp.
check_elf() {
	local header flags
	header=$("$LLVM/llvm-readelf" -h "$1")
	flags=$(sed -n 's/^ *Flags: *\(0x[0-9a-f]*\).*/\1/p' <<<"$header")
	grep -Eq '^ *Class: +ELF32$' <<<"$header" && grep -Eq '^ *Machine: +ARM$' <<<"$header" &&
		grep -Eq "^ *Type: +$2 " <<<"$header" && (( ${flags:-0} >> 24 == 5 && (flags & 0x600) == 0x200 )) ||
		{ echo "$1 is not an ELF32 ARM EABI5 soft-float $2 file" >&2; echo "$header" >&2; exit 3; }
}
check_elf "$work/probe/lib/armeabi-v7a/libarm32probe.so" DYN
check_elf "$OUT/arm32exec" EXEC
if "$LLVM/llvm-readelf" -lW "$OUT/arm32exec" | grep -Eq '^ *(INTERP|DYNAMIC) '; then
	echo "arm32exec is not statically linked" >&2; exit 3
fi

want=$(openssl x509 -in "$KEYDIR/testkey.x509.pem" -outform DER | sha256sum | cut -d' ' -f1)
# build_apk DIR NAME PACKAGE ABI: the app in $HERE/DIR, with the native libraries staged in $work/DIR.
build_apk() {
	local dir=$1 name=$2 package=$3 abi=$4 got
	mkdir "$work/$dir/classes" "$work/$dir/dex"
	"$JDK/javac" -source 11 -target 11 -Xlint:all,-options -cp "$ANDROID_JAR" -d "$work/$dir/classes" \
		$(find "$HERE/$dir/src" -name '*.java' | LC_ALL=C sort)
	"$JDK/java" -cp "$D8" com.android.tools.r8.D8 --lib "$ANDROID_JAR" --min-api $API --release \
		--output "$work/$dir/dex" $(find "$work/$dir/classes" -name '*.class' | LC_ALL=C sort)
	# The manifest names no SDK levels; the levels come from here.
	"$TOOLS/bin/aapt2" link --manifest "$HERE/$dir/AndroidManifest.xml" -I "$ANDROID_JAR" \
		--min-sdk-version $API --target-sdk-version 36 -o "$work/$name.unsigned.apk"
	(CDPATH= cd -- "$work/$dir/dex" && zip -q "$work/$name.unsigned.apk" classes.dex)
	(CDPATH= cd -- "$work/$dir" && zip -q -r "$work/$name.unsigned.apk" lib)
	"$TOOLS/bin/zipalign" -f -p 4 "$work/$name.unsigned.apk" "$work/$name.aligned.apk"
	"$JDK/java" -jar "$TOOLS/lib/apksigner.jar" sign --key "$KEYDIR/testkey.pk8" --cert "$KEYDIR/testkey.x509.pem" \
		--out "$OUT/$name.apk" "$work/$name.aligned.apk"
	rm -f "$OUT/$name.apk.idsig"

	"$TOOLS/bin/aapt2" dump badging "$OUT/$name.apk" > "$work/$name.badging"
	grep -q "^package: name='$package'" "$work/$name.badging" ||
		{ echo "$name.apk is not the package $package" >&2; exit 3; }
	grep -qx "native-code: '$abi'" "$work/$name.badging" ||
		{ echo "$name.apk does not have $abi as its only native code" >&2; exit 3; }
	got=$("$JDK/java" -jar "$TOOLS/lib/apksigner.jar" verify --print-certs "$OUT/$name.apk" |
		sed -n 's/^Signer #1 certificate SHA-256 digest: //p')
	[ "$got" = "$want" ] || { echo "$name.apk is not signed with the AOSP test key ($got, expected $want)" >&2; exit 3; }
	echo "$name.apk: package $package, native code $abi, signed by the AOSP test key $want"
}
build_apk probe AndariumArm32Probe org.example.andarium.arm32probe armeabi-v7a
build_apk exec AndariumArm32ExecProbe org.example.andarium.arm32exec arm64-v8a
(CDPATH= cd -- "$OUT" && sha256sum AndariumArm32Probe.apk AndariumArm32ExecProbe.apk arm32exec)
