#import "MaxwellExceptions.h"

NSException *_Nullable MXWCaughtException(NS_NOESCAPE void (^block)(void)) {
    @try {
        block();
        return nil;
    } @catch (NSException *exception) {
        return exception;
    }
}
