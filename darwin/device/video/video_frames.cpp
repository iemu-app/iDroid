// SPDX-License-Identifier: GPL-2.0-or-later

#include "video_frames.hpp"

#include "video_decoder.hpp"

namespace uml::video {

void setVideoFramesObserver(VideoFramesObserver observer, void* context) noexcept
{
    uml::platform::setVideoFrameObserver(observer, context);
}

void keepVideoFrameImages(bool keep) noexcept
{
    uml::platform::keepVideoFrameImages(keep);
}

} // namespace uml::video
