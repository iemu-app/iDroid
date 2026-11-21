// SPDX-License-Identifier: GPL-2.0-or-later
//
// The audio-session notifications iOS posts when another app takes the
// session and gives it back, for the Simulator tests of the Apple sink and
// the Apple microphone: from iOS 27 the session's deactivation and the
// resumption recommendation, and before it the interruption notification. The
// Simulator never interrupts a session, so the tests post what an interruption
// would.

#include "ios_session_notifications.hpp"

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

// iOS creates the contexts its notifications carry and offers no initializer,
// so each is a subclass that answers the reads the sink and the
// microphone make.
API_AVAILABLE(ios(27.0))
@interface InterruptionContextDouble : AVAudioSessionInterruptionContext
@end

@implementation InterruptionContextDouble
- (AVAudioSessionInterruptionReason)reason
{
    return AVAudioSessionInterruptionReasonDefault;
}
@end

API_AVAILABLE(ios(27.0))
@interface DeactivationContextDouble : AVAudioSessionDeactivationContext
@property(nonatomic) AVAudioSessionDeactivationSource sourceDouble;
@property(nonatomic, strong) AVAudioSessionInterruptionContext* interruptionDouble;
@end

@implementation DeactivationContextDouble
- (AVAudioSessionDeactivationSource)source
{
    return self.sourceDouble;
}

- (AVAudioSessionInterruptionContext*)interruptionContext
{
    return self.interruptionDouble;
}
@end

API_AVAILABLE(ios(27.0))
@interface ResumptionContextDouble : AVAudioSessionResumptionContext
@property(nonatomic) AVAudioSessionResumptionRecommendation recommendationDouble;
@end

@implementation ResumptionContextDouble
- (AVAudioSessionResumptionRecommendation)recommendation
{
    return self.recommendationDouble;
}
@end

namespace {

template <class Context> Context* make()
{
    return static_cast<Context*>(class_createInstance([Context class], 0));
}

void postRecommendation(bool shouldResume) API_AVAILABLE(ios(27.0))
{
    auto* context = make<ResumptionContextDouble>();
    context.recommendationDouble = shouldResume ?
        AVAudioSessionResumptionRecommendationShouldResume :
        AVAudioSessionResumptionRecommendationShouldNotResume;
    [[NSNotificationCenter defaultCenter]
        postNotificationName:AVAudioSessionResumptionRecommendationNotification
                      object:[AVAudioSession sharedInstance]
                    userInfo:@{
                        AVAudioSessionResumptionContextKey : context
                    }];
}

// Before iOS 27 one notification has both ends of an interruption; only the
// end carries options.
void postInterruption(NSDictionary* userInfo)
{
    [[NSNotificationCenter defaultCenter]
        postNotificationName:AVAudioSessionInterruptionNotification
                      object:[AVAudioSession sharedInstance]
                    userInfo:userInfo];
}

} // namespace

void postDeactivation(
    AVAudioSessionDeactivationSource source, bool interrupted)
{
    auto* context = make<DeactivationContextDouble>();
    context.sourceDouble = source;
    context.interruptionDouble =
        interrupted ? make<InterruptionContextDouble>() : nil;
    [[NSNotificationCenter defaultCenter]
        postNotificationName:AVAudioSessionDidBecomeInactiveNotification
                      object:[AVAudioSession sharedInstance]
                    userInfo:@{
                        AVAudioSessionDeactivationContextKey : context
                    }];
}

void postInterruptionBegan()
{
    if (@available(iOS 27.0, *)) {
        postDeactivation(AVAudioSessionDeactivationSourceSystem, true);
    } else {
        postInterruption(@{
            AVAudioSessionInterruptionTypeKey :
                @(AVAudioSessionInterruptionTypeBegan)
        });
    }
}

void postInterruptionEnded(bool shouldResume)
{
    if (@available(iOS 27.0, *)) {
        postRecommendation(shouldResume);
    } else {
        postInterruption(@{
            AVAudioSessionInterruptionTypeKey :
                @(AVAudioSessionInterruptionTypeEnded),
            AVAudioSessionInterruptionOptionKey :
                @(shouldResume ? AVAudioSessionInterruptionOptionShouldResume : 0)
        });
    }
}
