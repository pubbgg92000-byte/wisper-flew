#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block` and turns an Objective-C exception raised inside it into an NSError. AVAudioEngine raises exceptions
/// (for example "Failed to create tap due to format mismatch") when the microphone changes underneath it; Swift cannot
/// catch those, and they would otherwise abort the whole app.
BOOL OpenFlowTryObjC(NS_NOESCAPE void (^block)(void), NSError *_Nullable *_Nullable error);

NS_ASSUME_NONNULL_END
