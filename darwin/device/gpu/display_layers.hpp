// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "display.hpp"

#include <cstdint>

namespace uml::gpu {

/* Receives, on the thread that draws the display, the display layers of the
 * frame about to be shown: the regions the guest left transparent for the
 * application to fill with views of its own, in the guest display's pixels,
 * lowest first. The first frame without layers after one with them arrives
 * with a count of 0. The call comes before the frame is shown and, while there
 * are layers, in the Core Animation transaction that shows it, so the views it
 * moves move with the frame. It must return promptly and must not set an
 * observer. One observer exists per process: a guest has one display. */
using DisplayLayersObserver = void (*)(
    void* context, const DisplayLayer* layers, std::uint32_t count);

void setDisplayLayersObserver(
    DisplayLayersObserver observer, void* context) noexcept;

/* The opacity, 0 to 255, of the last frame drawn with display layers at guest
 * display pixel (x, y): 0 where the guest left the pixel for the view beneath.
 * -1 when no such frame is drawn or the pixel lies outside it. It is called on
 * the thread that draws the display and waits for a copy of the one pixel. */
[[nodiscard]] int displayAlphaAt(std::int32_t x, std::int32_t y) noexcept;

} // namespace uml::gpu
