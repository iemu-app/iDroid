// SPDX-License-Identifier: GPL-2.0-or-later
// Runs the decisions of route p0022's HostCaptureProtocol.h, which
// test_surfaceflinger_host_capture.py extracts from the series beside this file.

#include "HostCaptureProtocol.h"

#include <cstdio>
#include <cstdlib>

using namespace android::hostcapture;

namespace {

int failures = 0;

void check(bool condition, const char* what) {
    if (!condition) {
        std::fprintf(stderr, "FAIL: %s\n", what);
        ++failures;
    }
}

} // namespace

int main() {
    // A sideband stream names a region only with no fd, two ints and the magic.
    const int named[] = {static_cast<int>(kSidebandMagic), 42};
    check(regionOfSideband(0, 2, named) == 42u, "a KHOL stream names its region");
    check(!regionOfSideband(1, 2, named), "a stream with an fd names none");
    check(!regionOfSideband(0, 3, named), "a stream with three ints names none");
    const int other[] = {7, 42};
    check(!regionOfSideband(0, 2, other), "another magic names none");
    check(!regionOfSideband(0, 2, nullptr), "no data names none");

    // A picture is never larger than the display shows it.
    check(pictureSize(1206.f, 2622.f, 1.f) == PictureSize{1206, 2622}, "full size at scale 1");
    check(pictureSize(1206.f, 2622.f, 2.f) == PictureSize{1206, 2622}, "never scaled up");
    check(pictureSize(1206.f, 2622.f, 0.5f) == PictureSize{603, 1311}, "scaled down with the capture");
    check(pictureSize(10.f, 10.f, 0.01f) == PictureSize{1, 1}, "at least one pixel");
    check(pictureSize(20000.f, 10.f, 1.f) == PictureSize{kMaxSide, 10}, "at most kMaxSide");
    check(!pictureSize(0.5f, 10.f, 1.f), "an extent under a pixel has no picture");
    check(pictureSize(100.f, 100.f, 0.f) == PictureSize{100, 100}, "an invalid scale counts as 1");

    // Replies.
    check(validReplyHeader({kReplyMagic, 1, 0, 1}), "a picture with a tile");
    check(validReplyHeader({kReplyMagic, 1, 0, 0}), "a picture without tiles (nothing over the display)");
    check(!validReplyHeader({kReplyMagic, 1, 1, 1}), "no tiles with None");
    check(!validReplyHeader({kReplyMagic, 1, 2, 1}), "no tiles with Unavailable");
    check(!validReplyHeader({kReplyMagic, 1, 3, 0}), "an unknown status");
    check(!validReplyHeader({kReplyMagic, 1, 0, kMaxTiles + 1}), "too many tiles");
    check(!validReplyHeader({kRequestMagic, 1, 0, 0}), "a wrong magic");
    check(validTile({0, 0, 4, 2}, 4, 2), "a tile covering the picture");
    check(validTile({3, 1, 1, 1}, 4, 2), "a tile in the corner");
    check(!validTile({3, 0, 2, 1}, 4, 2), "a tile past the right edge");
    check(!validTile({0, 0, 0, 1}, 4, 2), "an empty tile");
    check(!validTile({0xffffffffu, 0, 2, 1}, 4, 2), "a tile whose x wraps");
    check(tileBytes({0, 0, 8192, 8192}) == 8192ull * 8192 * 4, "tile bytes do not overflow");

    // A mirror asks at most every period, and once at a time.
    const PictureSize size{100, 200};
    MirrorSlot slot;
    check(mirrorShouldAsk(slot, 0, size), "a mirror without a picture asks");
    slot.askedAt = 0;
    check(!mirrorShouldAsk(slot, kMirrorGiveUpNs - 1, size), "not while a request is in flight");
    check(mirrorShouldAsk(slot, kMirrorGiveUpNs, size), "a request unanswered for the give-up time no longer counts");
    slot.askedAt = -1;
    slot.answeredAt = 1'000;
    slot.size = size;
    check(!mirrorShouldAsk(slot, 1'000 + kMirrorPeriodNs - 1, size), "not before the period");
    check(mirrorShouldAsk(slot, 1'000 + kMirrorPeriodNs, size), "after the period");
    check(mirrorShouldAsk(slot, 1'001, PictureSize{50, 100}), "at once for another size");
    check(mirrorNextAsk(slot) == 1'000 + kMirrorPeriodNs, "the next ask is a period after the answer");
    check(kMirrorPeriodNs == 100'000'000, "mirrors ask 10 times a second");
    // A host slower than the period is asked half as often as it can answer.
    slot.roundTrip = 220'000'000;
    check(mirrorInterval(slot) == 440'000'000, "twice the round trip of a slow host");
    check(!mirrorShouldAsk(slot, 1'000 + 439'999'999, size), "not before twice the round trip");
    check(mirrorShouldAsk(slot, 1'000 + 440'000'000, size), "after twice the round trip");
    check(mirrorNextAsk(slot) == 1'000 + 440'000'000, "the next ask waits as long");
    slot.roundTrip = 10'000'000;
    check(mirrorInterval(slot) == kMirrorPeriodNs, "a fast host is asked once a period");

    if (failures == 0) std::puts("host capture protocol: ok");
    return failures == 0 ? EXIT_SUCCESS : EXIT_FAILURE;
}
