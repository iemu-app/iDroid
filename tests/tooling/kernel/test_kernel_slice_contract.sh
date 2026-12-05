#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
LINE_ROOT="$ROOT_DIR/kernel/mainline-6.18"
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/uml-kernel-slices.XXXXXX")
trap 'rm -rf -- "$TEST_ROOT"' EXIT HUP INT TERM

TEST_NAME='kernel slice contract fixture'
. "$(dirname -- "$0")/../support/expect.sh"

# The producer exposes both slices and rejects an unknown one before it reads
# a source.
"$LINE_ROOT/build/build-kernel.sh" --help >"$TEST_ROOT/help.out"
grep -F -- '--slice' "$TEST_ROOT/help.out" >/dev/null &&
	grep -F 'arm64' "$TEST_ROOT/help.out" >/dev/null &&
	grep -F 'x86_64' "$TEST_ROOT/help.out" >/dev/null ||
	fail "build-kernel.sh does not document the slice selector"
grep -F -- '--kernelsu' "$TEST_ROOT/help.out" >/dev/null &&
	grep -F 'config/android-kernelsu.fragment' "$TEST_ROOT/help.out" >/dev/null ||
	fail "build-kernel.sh does not document the KernelSU variant"
expect_diagnostic 'kernel slice must be arm64 or x86_64' \
	"$LINE_ROOT/build/build-kernel.sh" --slice invalid --build "$TEST_ROOT/invalid"

# Exercise the producer's guards in a fixture tree with the line's and the
# slice's source identity, so this policy test needs neither a kernel
# checkout nor a compiler toolchain.
FIXTURE="$TEST_ROOT/fixture"
FIXTURE_LINE="$FIXTURE/kernel/mainline-6.18"
mkdir -p \
	"$FIXTURE/kernel/common/tooling" \
	"$FIXTURE_LINE/build/toolchain" \
	"$FIXTURE_LINE/linux" \
	"$FIXTURE_LINE/slices/x86_64/linux"
cp "$LINE_ROOT/build/build-kernel.sh" "$FIXTURE_LINE/build/build-kernel.sh"
cp "$LINE_ROOT/build/toolchain/darwin.env" "$FIXTURE_LINE/build/toolchain/darwin.env"
cp "$ROOT_DIR/kernel/common/tooling/config-fragments.sh" \
	"$FIXTURE/kernel/common/tooling/config-fragments.sh"
cp "$LINE_ROOT/source.env" "$FIXTURE_LINE/source.env"
cp "$LINE_ROOT/slices/x86_64/source.env" "$FIXTURE_LINE/slices/x86_64/source.env"
BUILD="$FIXTURE_LINE/build/build-kernel.sh"

# Every kernel has 4 KiB pages, so the producer has no page-size option; a
# build that asks for another size is refused, not ignored.
expect_diagnostic 'unknown option: --page-size' env UML_KERNEL_JOBS=1 \
	"$BUILD" --slice x86_64 --build "$TEST_ROOT/build-x86-16k" --page-size 16k

# The Android product exists once, as the arm64 kernel without a lock-checking
# probe, and the producer rejects every other request.
expect_diagnostic 'the android product supports only the arm64 slice' \
	env UML_KERNEL_JOBS=1 "$BUILD" --product android --slice x86_64 \
	--build "$TEST_ROOT/build-android-x86"
expect_diagnostic '--lockdep is not available for the android product' \
	env UML_KERNEL_JOBS=1 "$BUILD" --product android \
	--build "$TEST_ROOT/build-android-lockdep" --lockdep
expect_diagnostic '--product must be linux or android' \
	env UML_KERNEL_JOBS=1 "$BUILD" --product desktop --build "$TEST_ROOT/build-desktop"
# KernelSU is a variant of the Android product only.
expect_diagnostic '--kernelsu is available only for the android product' \
	env UML_KERNEL_JOBS=1 "$BUILD" --build "$TEST_ROOT/build-linux-kernelsu" --kernelsu

# Each slice reads its own submodule, and an uninitialized one (the empty
# directory a clone without --recursive leaves) is named with the command
# that checks it out.
expect_diagnostic \
	'run git submodule update --init kernel/mainline-6.18/linux on a case-sensitive filesystem' \
	env UML_KERNEL_JOBS=1 "$BUILD" --product android --build "$TEST_ROOT/build-android"
expect_diagnostic 'run git submodule update --init kernel/mainline-6.18/slices/x86_64/linux' \
	env UML_KERNEL_JOBS=1 "$BUILD" --slice x86_64 --build "$TEST_ROOT/build-x86_64"

# A checkout is built only when it is clean and has the slice's recorded tree.
CHECKOUT="$TEST_ROOT/linux"
mkdir -p "$CHECKOUT"
git init -q "$CHECKOUT"
printf '%s\n' 'VERSION = 6' > "$CHECKOUT/Makefile"
git -C "$CHECKOUT" add Makefile
git -C "$CHECKOUT" commit -qm 'fixture kernel'
CHECKOUT_TREE=$(git -C "$CHECKOUT" rev-parse 'HEAD^{tree}')
rmdir "$FIXTURE_LINE/linux"
ln -s "$CHECKOUT" "$FIXTURE_LINE/linux"
# Linux must be checked out on a case-sensitive filesystem; where the scratch
# directory is not one, that refusal is the case under test.
: > "$TEST_ROOT/case-probe"
if [ -e "$TEST_ROOT/CASE-PROBE" ]; then
	expect_diagnostic 'is on a case-insensitive filesystem; check it out on a case-sensitive volume' \
		env UML_KERNEL_JOBS=1 "$BUILD" --build "$TEST_ROOT/build-arm64"
	CASE_SENSITIVE=0
else
	expect_diagnostic "arm64 source tree is $CHECKOUT_TREE; kernel/mainline-6.18/source.env records" \
		env UML_KERNEL_JOBS=1 "$BUILD" --build "$TEST_ROOT/build-arm64"
	printf '%s\n' extra > "$CHECKOUT/untracked"
	expect_diagnostic 'kernel source working tree is dirty' \
		env UML_KERNEL_JOBS=1 "$BUILD" --build "$TEST_ROOT/build-arm64"
	rm "$CHECKOUT/untracked"
	CASE_SENSITIVE=1
fi

# The ignored source-location.conf may name another checkout, which takes the
# submodule's place for every slice; it holds one absolute assignment.
CONF="$FIXTURE_LINE/source-location.conf"
if [ "$CASE_SENSITIVE" -eq 1 ]; then
	printf '%s\n' '# another checkout' "UML_KERNEL_SOURCE_DIR=$CHECKOUT" > "$CONF"
	expect_diagnostic "x86_64 source tree is $CHECKOUT_TREE; kernel/mainline-6.18/slices/x86_64/source.env records" \
		env UML_KERNEL_JOBS=1 "$BUILD" --slice x86_64 --build "$TEST_ROOT/build-x86_64"
fi
printf '%s\n' 'UML_KERNEL_SOURCE_DIR=relative/linux' > "$CONF"
expect_diagnostic 'must set UML_KERNEL_SOURCE_DIR to an unquoted absolute path' \
	env UML_KERNEL_JOBS=1 "$BUILD" --build "$TEST_ROOT/build-arm64"
printf '%s\n' "UML_KERNEL_SOURCE_DIR=$CHECKOUT" "UML_KERNEL_SOURCE_DIR=$CHECKOUT" > "$CONF"
expect_diagnostic 'must hold exactly one UML_KERNEL_SOURCE_DIR assignment' \
	env UML_KERNEL_JOBS=1 "$BUILD" --build "$TEST_ROOT/build-arm64"
printf '%s\n' "UML_KERNEL_SOURCE_DIR=$TEST_ROOT/absent" > "$CONF"
expect_diagnostic "configured Linux source is missing: $TEST_ROOT/absent" \
	env UML_KERNEL_JOBS=1 "$BUILD" --build "$TEST_ROOT/build-arm64"

# Every kernel line, slice and product builds as the neutral user and host, so
# the Linux banner names neither the builder's account nor machine.
grep -F 'KBUILD_BUILD_USER=kernarium KBUILD_BUILD_HOST=kernarium' \
	"$LINE_ROOT/build/build-kernel.sh" >/dev/null ||
	fail "build-kernel.sh does not build as the neutral user and host"

printf '%s\n' "kernel slice producer contract passed"
