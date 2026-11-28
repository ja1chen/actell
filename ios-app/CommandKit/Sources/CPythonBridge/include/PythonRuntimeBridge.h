#import <Foundation/Foundation.h>
#include <stdio.h>

NS_ASSUME_NONNULL_BEGIN

/// Thread-safe cooperative cancellation token shared across C, Objective-C, and Swift host calls.
@interface ActellCancellationToken : NSObject
@property(atomic, readonly) BOOL isCancelled;
- (void)cancel;
- (NSUUID *)addCancellationHandler:(void (^)(void))handler;
- (void)removeCancellationHandler:(NSUUID *)identifier;
@end

/// Host bridge callback invoked by `actell` CLI or embedded Python virtual subprocess routing.
/// Expected keys in returned dictionary:
/// - @"exitCode": NSNumber (int)
/// - @"stdout": NSString
/// - @"stderr": NSString
/// - @"timedOut": NSNumber (BOOL)
/// - @"cancelled": NSNumber (BOOL)
typedef NSDictionary<NSString *, id> * _Nonnull (^ActellHostInvoker)(
    NSString *tool,
    NSString *payloadJSON,
    double timeoutSeconds,
    ActellCancellationToken *cancellation
);

/// Process lifetime interpreter on one OS thread. Calls serialize and wait for
/// actual completion. Cancellation is cooperative, never a hard thread kill.
@interface ActellPythonRuntime : NSObject
+ (instancetype)shared;
- (int)runArguments:(NSArray<NSString *> *)arguments
              input:(FILE *)input output:(FILE *)output error:(FILE *)error
          directory:(NSString *)directory
       cancellation:(ActellCancellationToken *)cancellation
        hostInvoker:(nullable ActellHostInvoker)hostInvoker
 availableHostTools:(nullable NSArray<NSString *> *)availableHostTools;
@end

NS_ASSUME_NONNULL_END
