// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <cstdint>

namespace uml::video {

/* Receives each picture the device's decoders decode, as its stream shows it,
 * on the decoding thread: the platform's own surface (a CVPixelBuffer on Apple
 * platforms), valid for the call, the part of it the picture covers, the
 * decoder it came from and the stream's timestamp. One observer exists per
 * process; it must return promptly and must not set an observer. While none
 * is set, a decoder keeps no surface past its copy. */
using VideoFramesObserver = void (*)(void* context, std::uint64_t stream,
    const void* image, std::uint32_t x, std::uint32_t y, std::uint32_t width,
    std::uint32_t height, std::uint64_t timestamp);

void setVideoFramesObserver(VideoFramesObserver observer, void* context) noexcept;

/* Whether the decoders keep each picture's surface for the GPU, which shows
 * the guest's video layers itself (VideoPictureIndex's hostShows). */
void keepVideoFrameImages(bool keep) noexcept;

} // namespace uml::video
