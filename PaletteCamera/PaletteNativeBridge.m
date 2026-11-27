#import "PaletteNativeBridge.h"
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <string.h>

// Research adapter: loads the framework already present on this iPhone.
// It never changes MobileGestalt, CFPreferences domains, system files or entitlements.
static id PaletteCapabilities;
static NSMutableDictionary<NSString *, id> *PaletteOriginalFlags;
static NSString *PaletteLoadError;

@implementation PaletteNativeBridge
+ (BOOL)loadCameraFramework {
    static void *handle;
    if (!handle) {
        handle = dlopen("/System/Library/PrivateFrameworks/CameraUI.framework/CameraUI", RTLD_LAZY | RTLD_LOCAL);
        if (!handle) {
            const char *message = dlerror();
            PaletteLoadError = message ? @(message) : @"CameraUI load failed";
        }
    }
    return handle != NULL;
}

+ (NSDictionary<NSString *, id> *)inspectCapabilitiesRequestingStyles:(BOOL)request {
    NSMutableDictionary *report = [@{@"scope": @"This app process only; no system preference or capability-cache writes",
        @"requestedStyles": @(request), @"os": NSProcessInfo.processInfo.operatingSystemVersionString} mutableCopy];
    if (![self loadCameraFramework]) { report[@"error"] = PaletteLoadError ?: @"Framework unavailable"; return report; }
    @try {
        Class cls = NSClassFromString(@"CAMCaptureCapabilities");
        SEL factory = NSSelectorFromString(@"capabilities");
        if (!cls || ![cls respondsToSelector:factory]) { report[@"error"] = @"Capability factory unavailable"; return report; }
        PaletteCapabilities = ((id (*)(id, SEL))objc_msgSend)(cls, factory);
        if (!PaletteCapabilities) { report[@"error"] = @"Capability factory returned nil"; return report; }
        if (!PaletteOriginalFlags) { PaletteOriginalFlags = [NSMutableDictionary dictionary]; }
        // 23C55 initWithHostProcess: assigns support=0xf and version=1 in its
        // Smart Style branch. These are requested values derived from code,
        // not claimed iPhone 16 runtime observations or hardware capabilities.
        NSDictionary<NSString *, NSNumber *> *requestedValues = @{@"smartStylesSupported": @YES,
            @"allowSystemSmartStylesInPicker": @YES, @"smartStylesShowExtraControls": @YES,
            @"semanticStylesSupport": @15, @"semanticStylesVersion": @1};
        NSArray<NSString *> *styleKeys = @[@"semanticStylesSupport", @"semanticStylesVersion", @"smartStylesSupported",
            @"allowSystemSmartStylesInPicker", @"smartStylesShowExtraControls"];
        NSMutableDictionary *before = [NSMutableDictionary dictionary];
        for (NSString *key in styleKeys) {
            if (![PaletteCapabilities respondsToSelector:NSSelectorFromString(key)]) { continue; }
            id value = [PaletteCapabilities valueForKey:key];
            if (value) { before[key] = value; if (!PaletteOriginalFlags[key]) { PaletteOriginalFlags[key] = value; } }
        }
        report[@"before"] = before;
        NSMutableArray *changes = [NSMutableArray array];
        for (NSString *key in styleKeys) {
            // Backing ivar and BOOL encoding must match the statically inspected interface.
            Ivar ivar = class_getInstanceVariable(cls, [[@"_" stringByAppendingString:key] UTF8String]);
            const char *encoding = ivar ? ivar_getTypeEncoding(ivar) : NULL;
            BOOL expectedType = encoding && (strcmp(encoding, "B") == 0 || strcmp(encoding, "c") == 0);
            if ([key isEqualToString:@"semanticStylesSupport"]) { expectedType = encoding && strcmp(encoding, "Q") == 0; }
            if ([key isEqualToString:@"semanticStylesVersion"]) { expectedType = encoding && strcmp(encoding, "q") == 0; }
            if (!expectedType || !PaletteOriginalFlags[key]) { continue; }
            [PaletteCapabilities setValue:request ? requestedValues[key] : PaletteOriginalFlags[key] forKey:key];
            if (request) { [changes addObject:key]; }
        }
        report[@"processLocalFlagsRequested"] = changes;
        NSMutableDictionary *after = [NSMutableDictionary dictionary];
        NSArray<NSString *> *keys = [styleKeys arrayByAddingObjectsFromArray:@[@"smartStylesOnboardingSupported", @"_smartStylesAdditionalSystemStyleSupport",
            @"backNightModeSupported", @"backPortraitModeSupported", @"cinematicModeSupported", @"spatialModeSupported"]];
        for (NSString *key in keys) {
            if ([PaletteCapabilities respondsToSelector:NSSelectorFromString(key)]) {
                id value = [PaletteCapabilities valueForKey:key];
                if ([value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSString.class]) { after[key] = value; }
            }
        }
        report[@"after"] = after;
        Class controller = NSClassFromString(@"CAMCameraViewController");
        NSMutableDictionary *methods = [NSMutableDictionary dictionary];
        for (NSString *name in @[@"initWithNibName:bundle:", @"initWithOverrides:usingEmulationMode:",
             @"_commonCAMCameraViewControllerInitializationWithOverrides:usingEmulationMode:initialLayoutStyle:privateOptions:"]) {
            Method method = class_getInstanceMethod(controller, NSSelectorFromString(name));
            if (method) { methods[name] = @(method_getTypeEncoding(method)); }
        }
        report[@"controllerMethods"] = methods;
        report[@"limitation"] = @"Flags and class presence do not prove live rendering or capture success";
    } @catch (NSException *exception) {
        report[@"exception"] = @{@"name": exception.name ?: @"unknown", @"reason": exception.reason ?: @"unknown"};
    }
    return report;
}

+ (UIViewController *)makeController {
    NSString *error = nil;
    @try {
        if ([self loadCameraFramework]) {
            Class cls = NSClassFromString(@"CAMCameraViewController");
            if (cls && [cls isSubclassOfClass:UIViewController.class]) {
                // Exact initializer observed in 23C55: native overrides=nil, emulation=0,
                // device-selected layout, privateOptions=0. No transplanted binary.
                UIViewController *controller = [[cls alloc] initWithNibName:nil bundle:nil];
                if (controller) { return controller; }
            }
            error = @"Native camera controller unavailable";
        } else { error = PaletteLoadError; }
    } @catch (NSException *exception) {
        error = [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason];
    }
    UIViewController *fallback = [UIViewController new];
    fallback.view.backgroundColor = UIColor.blackColor;
    UILabel *label = [UILabel new];
    label.text = error ?: @"Native controller initialization failed";
    label.numberOfLines = 0;
    label.textColor = UIColor.whiteColor;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [fallback.view addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:fallback.view.leadingAnchor constant:24],
        [label.trailingAnchor constraintEqualToAnchor:fallback.view.trailingAnchor constant:-24],
        [label.centerYAnchor constraintEqualToAnchor:fallback.view.centerYAnchor]]];
    return fallback;
}

+ (void)restoreCapabilities {
    for (NSString *key in PaletteOriginalFlags) {
        @try { [PaletteCapabilities setValue:PaletteOriginalFlags[key] forKey:key]; }
        @catch (__unused NSException *exception) { }
    }
}
@end
