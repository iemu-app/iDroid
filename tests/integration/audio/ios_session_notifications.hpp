// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#import <AVFAudio/AVFAudio.h>

// What iOS 27 posts when the session becomes inactive: for the app's own
// deactivation, or for the system's, which carries an interruption context
// when another app caused it.
void postDeactivation(AVAudioSessionDeactivationSource source, bool interrupted)
    API_AVAILABLE(ios(27.0));

// Another app takes the session: iOS 27 deactivates it with an interruption
// context, and an earlier iOS posts the interruption's beginning.
void postInterruptionBegan();

// What iOS posts when the interrupter lets go, with the system's advice on
// resuming: iOS 27 its resumption recommendation, and an earlier iOS the
// interruption's end.
void postInterruptionEnded(bool shouldResume);
