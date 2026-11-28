#import <Foundation/Foundation.h>
#import "PythonRuntimeBridge.h"

NS_ASSUME_NONNULL_BEGIN
/// Cancellation is cooperative. The execution lane stays occupied until ios_system returns.
@interface CommandExecution : NSObject
+ (NSArray<NSString *> *)availableCommands;
- (void)cancel;
- (NSDictionary<NSString *, id> *)run:(NSString *)command directory:(NSURL *)directory timeout:(double)timeout NS_SWIFT_NAME(run(command:directory:timeout:));
- (NSDictionary<NSString *, id> *)run:(NSString *)command
                            directory:(NSURL *)directory
                              timeout:(double)timeout
                          hostInvoker:(nullable ActellHostInvoker)hostInvoker
                   availableHostTools:(nullable NSArray<NSString *> *)availableHostTools
    NS_SWIFT_NAME(run(command:directory:timeout:hostInvoker:availableHostTools:));
@end
NS_ASSUME_NONNULL_END
