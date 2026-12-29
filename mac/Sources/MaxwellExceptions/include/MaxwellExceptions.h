#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// MXWCaughtException runs block and returns the Objective-C exception it raised, or nil when it
/// raised none. Swift cannot catch such an exception, so one raised by AVFoundation would end
/// Maxwell. AudioBridge runs the calls that raise through it.
NSException *_Nullable MXWCaughtException(NS_NOESCAPE void (^block)(void));

NS_ASSUME_NONNULL_END
