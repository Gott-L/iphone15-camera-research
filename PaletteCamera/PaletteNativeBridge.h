#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN
@interface PaletteNativeBridge : NSObject
+ (NSDictionary<NSString *, id> *)inspectCapabilitiesRequestingStyles:(BOOL)request NS_SWIFT_NAME(inspect(requestingStyles:));
+ (UIViewController *)makeController NS_SWIFT_NAME(makeController());
+ (void)restoreCapabilities NS_SWIFT_NAME(restoreCapabilities());
@end
NS_ASSUME_NONNULL_END
