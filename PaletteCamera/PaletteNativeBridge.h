#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN
@interface PaletteNativeBridge : NSObject
+ (NSDictionary<NSString *, id> *)inspectCapabilitiesRequestingStyles:(BOOL)request NS_SWIFT_NAME(inspect(requestingStyles:));
+ (UIViewController *)makeController NS_SWIFT_NAME(makeController());
+ (NSDictionary<NSString *, id> *)diagnoseController:(UIViewController *)controller NS_SWIFT_NAME(diagnose(controller:));
+ (NSDictionary<NSString *, id> *)setAutomaticSession:(BOOL)enabled controller:(UIViewController *)controller NS_SWIFT_NAME(setAutomaticSession(_:controller:));
+ (NSDictionary<NSString *, id> *)requestStylePicker:(UIViewController *)controller NS_SWIFT_NAME(requestStylePicker(controller:));
+ (NSDictionary<NSString *, id> *)inspectHardware NS_SWIFT_NAME(inspectHardware());
+ (void)restoreCapabilities NS_SWIFT_NAME(restoreCapabilities());
@end

@interface PaletteStyleDiagnostics : NSObject
+ (NSDictionary<NSString *, id> *)inspectController:(UIViewController *)controller NS_SWIFT_NAME(inspect(controller:));
+ (NSDictionary<NSString *, id> *)inventory NS_SWIFT_NAME(inventory());
+ (NSDictionary<NSString *, id> *)refreshController:(UIViewController *)controller NS_SWIFT_NAME(refresh(controller:));
+ (void)startTracingController:(UIViewController *)controller NS_SWIFT_NAME(startTracing(controller:));
+ (void)stopTracing NS_SWIFT_NAME(stopTracing());
@end
NS_ASSUME_NONNULL_END
