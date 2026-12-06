#import "PaletteNativeBridge.h"
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <string.h>
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>

// Public AVFoundation selectors introduced in iOS 26. The older CI SDK can
// compile the typed declarations, and only a supporting runtime receives them.
#if __IPHONE_OS_VERSION_MAX_ALLOWED < 260000
@interface AVCaptureDeviceFormat (PaletteCinematicSDK)
@property(nonatomic, readonly, getter=isCinematicVideoCaptureSupported) BOOL cinematicVideoCaptureSupported;
@end
@interface AVCaptureDeviceInput (PaletteCinematicSDK)
@property(nonatomic, readonly, getter=isCinematicVideoCaptureSupported) BOOL cinematicVideoCaptureSupported;
@property(nonatomic, getter=isCinematicVideoCaptureEnabled) BOOL cinematicVideoCaptureEnabled;
@end
typedef NS_ENUM(NSInteger, AVCaptureCinematicVideoFocusMode) {
    AVCaptureCinematicVideoFocusModeStrong = 1,
    AVCaptureCinematicVideoFocusModeWeak = 2
};
@interface AVCaptureDevice (PaletteCinematicSDK)
- (void)setCinematicVideoFixedFocusAtPoint:(CGPoint)point focusMode:(AVCaptureCinematicVideoFocusMode)mode;
- (void)setCinematicVideoTrackingFocusAtPoint:(CGPoint)point focusMode:(AVCaptureCinematicVideoFocusMode)mode;
@end
#endif

BOOL PaletteCinematicFormatSupported(AVCaptureDeviceFormat *format) {
    if (@available(iOS 26.0, *)) {
        return [format respondsToSelector:@selector(isCinematicVideoCaptureSupported)] && format.isCinematicVideoCaptureSupported;
    }
    return NO;
}

BOOL PaletteCinematicEnabled(AVCaptureDeviceInput *input) {
    if (@available(iOS 26.0, *)) {
        return [input respondsToSelector:@selector(isCinematicVideoCaptureEnabled)] && input.isCinematicVideoCaptureEnabled;
    }
    return NO;
}

BOOL PaletteSetCinematicEnabled(AVCaptureDeviceInput *input, BOOL enabled) {
    if (@available(iOS 26.0, *)) {
        if (![input respondsToSelector:@selector(setCinematicVideoCaptureEnabled:)]) return NO;
        if (enabled && (![input respondsToSelector:@selector(isCinematicVideoCaptureSupported)] ||
                        !input.isCinematicVideoCaptureSupported)) return NO;
        input.cinematicVideoCaptureEnabled = enabled;
        return PaletteCinematicEnabled(input) == enabled;
    }
    return NO;
}

void PaletteSetCinematicFocus(AVCaptureDevice *device, CGPoint point, BOOL fixed) {
    if (@available(iOS 26.0, *)) {
        if (fixed && [device respondsToSelector:@selector(setCinematicVideoFixedFocusAtPoint:focusMode:)]) {
            [device setCinematicVideoFixedFocusAtPoint:point focusMode:AVCaptureCinematicVideoFocusModeStrong];
        } else if (!fixed && [device respondsToSelector:@selector(setCinematicVideoTrackingFocusAtPoint:focusMode:)]) {
            [device setCinematicVideoTrackingFocusAtPoint:point focusMode:AVCaptureCinematicVideoFocusModeWeak];
        }
    }
}

// Research adapter: loads the framework already present on this iPhone.
// It never changes MobileGestalt, CFPreferences domains, system files or entitlements.
static id PaletteCapabilities;
static NSMutableDictionary<NSString *, id> *PaletteOriginalFlags;
static NSString *PaletteLoadError;

// Fixed getter allowlist at the call sites below. Validate ABI before dispatch.
static id PaletteUIObject(id target, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    NSMethodSignature *signature = [target methodSignatureForSelector:selector];
    if (!signature || signature.numberOfArguments != 2 || signature.methodReturnType[0] != '@') { return nil; }
    return ((id (*)(id, SEL))objc_msgSend)(target, selector);
}
static BOOL PaletteUIVoid(id target, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    NSMethodSignature *signature = [target methodSignatureForSelector:selector];
    if (!signature || signature.numberOfArguments != 2 || strcmp(signature.methodReturnType, "v") != 0) { return NO; }
    ((void (*)(id, SEL))objc_msgSend)(target, selector);
    return YES;
}

// Supply the authorized library in the same chronological order as Camera's filmstrip.
@protocol PaletteOneUpConstruction <NSObject>
+ (id)dataSourceWithAssets:(NSArray<PHAsset *> *)assets;
- (instancetype)initWithPhotosDataSource:(id)source;
- (id)_browsingSessionCreateIfNeeded:(BOOL)create;
- (id)assetReferenceAtIndexPath:(NSIndexPath *)indexPath;
- (void)setCurrentAssetReference:(id)reference;
- (instancetype)initWithBrowsingSession:(id)session;
@end

@protocol PaletteImageFactory <NSObject>
+ (BOOL)validateNamespace:(NSString *)value;
- (void)setDefaultNamespace:(NSString *)value;
@end

static BOOL PaletteBrowserMethod(id object, SEL action, char result, char argument) {
    NSMethodSignature *signature = [object methodSignatureForSelector:action];
    if (!signature || signature.numberOfArguments != 3 || signature.methodReturnType[0] != result) return NO;
    char type = [signature getArgumentTypeAtIndex:2][0];
    return type == argument || (argument == 'B' && type == 'c');
}

// The signing tool can append a component that is valid in a bundle ID but
// invalid in an image-processing identifier. Configure only this app's factory.
static BOOL PaletteConfigureImageNamespace(void) {
    Class<PaletteImageFactory> identifiers = NSClassFromString(@"NUIdentifier");
    id<PaletteImageFactory> factory = PaletteUIObject(NSClassFromString(@"NUFactory"), @"sharedFactory");
    SEL validate = @selector(validateNamespace:);
    if (!PaletteBrowserMethod(identifiers, validate, 'B', '@') &&
        !PaletteBrowserMethod(identifiers, validate, 'c', '@')) return NO;
    NSString *current = PaletteUIObject(factory, @"defaultNamespace");
    if (current && [identifiers validateNamespace:current]) return YES;
    NSString *appNamespace = @"local.palettecamera.prototype";
    if (![identifiers validateNamespace:appNamespace] ||
        !PaletteBrowserMethod(factory, @selector(setDefaultNamespace:), 'v', '@')) return NO;
    [factory setDefaultNamespace:appNamespace];
    return [PaletteUIObject(identifiers, @"defaultNamespace") isEqual:appNamespace];
}

@implementation PaletteNativeBridge
+ (NSString *)visiblePhotoIdentifierInBrowser:(UIViewController *)controller {
    id session = PaletteUIObject(controller, @"browsingSession");
    id model = PaletteUIObject(session, @"viewModel");
    id asset = PaletteUIObject(PaletteUIObject(model, @"currentAssetReference"), @"asset");
    return PaletteUIObject(asset, @"localIdentifier");
}
+ (void)showPhotoAtIndex:(NSUInteger)index expected:(PHAsset *)asset browser:(UIViewController *)controller {
    id session = PaletteUIObject(controller, @"browsingSession");
    id<PaletteOneUpConstruction> model = PaletteUIObject(session, @"viewModel");
    id<PaletteOneUpConstruction> source = PaletteUIObject(PaletteUIObject(session, @"dataSourceManager"), @"assetsDataSource");
    if (!PaletteBrowserMethod(source, @selector(assetReferenceAtIndexPath:), '@', '@') ||
        !PaletteBrowserMethod(model, @selector(setCurrentAssetReference:), 'v', '@')) return;
    @try {
        id reference = [source assetReferenceAtIndexPath:[NSIndexPath indexPathForItem:index inSection:0]];
        if ([PaletteUIObject(PaletteUIObject(reference, @"asset"), @"localIdentifier") isEqual:asset.localIdentifier])
            [model setCurrentAssetReference:reference];
    } @catch (NSException *exception) { /* The native source may have invalidated an asset during a library change. */ }
}
+ (UIViewController *)photoBrowserForAsset:(PHAsset *)asset library:(PHFetchResult<PHAsset *> *)library
                                    index:(NSUInteger)index status:(void (^)(NSString *))status {
    if (index >= library.count || ![library[index].localIdentifier isEqual:asset.localIdentifier] ||
        !NSThread.isMainThread) { status(@"missingAsset"); return nil; }
    @try {
        if (!NSClassFromString(@"PUOneUpViewController")) {
            NSBundle *bundle = [NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/PhotosUIPrivate.framework"];
            [bundle loadAndReturnError:nil];
        }
        Class factory = NSClassFromString(@"PXPhotoKitAssetsDataSource");
        Class helperClass = NSClassFromString(@"PUOneUpPresentationHelper");
        Class viewerClass = NSClassFromString(@"PUOneUpViewController");
        if (!PaletteConfigureImageNamespace()) { status(@"editorNamespaceUnavailable"); return nil; }
        if (!PaletteBrowserMethod(factory, @selector(dataSourceWithAssets:), '@', '@') ||
            ![viewerClass isSubclassOfClass:UIViewController.class]) { status(@"frameworkUnavailable"); return nil; }
        NSArray *items = [library objectsAtIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, library.count)]];
        id wrapped = [(Class<PaletteOneUpConstruction>)factory dataSourceWithAssets:items];
        id source = PaletteUIObject(wrapped, @"photosDataSource");
        id<PaletteOneUpConstruction> helper = [helperClass alloc];
        if (!source || !PaletteBrowserMethod(helper, @selector(initWithPhotosDataSource:), '@', '@')) {
            status(@"dataSourceUnavailable"); return nil;
        }
        helper = [helper initWithPhotosDataSource:source];
        if (!PaletteBrowserMethod(helper, @selector(_browsingSessionCreateIfNeeded:), '@', 'B')) {
            status(@"sessionUnavailable"); return nil;
        }
        id session = [helper _browsingSessionCreateIfNeeded:YES];
        id model = PaletteUIObject(session, @"viewModel");
        id<PaletteOneUpConstruction> assets = PaletteUIObject(PaletteUIObject(session, @"dataSourceManager"), @"assetsDataSource");
        if (!PaletteBrowserMethod(assets, @selector(assetReferenceAtIndexPath:), '@', '@') ||
            !PaletteBrowserMethod(model, @selector(setCurrentAssetReference:), 'v', '@')) {
            status(@"assetReferencesUnavailable"); return nil;
        }
        id ref = [assets assetReferenceAtIndexPath:[NSIndexPath indexPathForItem:index inSection:0]];
        id selected = PaletteUIObject(ref, @"asset");
        if (![PaletteUIObject(selected, @"localIdentifier") isEqual:asset.localIdentifier]) {
            status(@"selectionMismatch"); return nil;
        }
        [(id<PaletteOneUpConstruction>)model setCurrentAssetReference:ref];
        id<PaletteOneUpConstruction> viewer = [viewerClass alloc];
        if (!PaletteBrowserMethod(viewer, @selector(initWithBrowsingSession:), '@', '@')) {
            status(@"viewerUnavailable"); return nil;
        }
        UIViewController *controller = (UIViewController *)[viewer initWithBrowsingSession:session];
        status(controller ? @"matchedAsset" : @"viewerUnavailable");
        return controller;
    } @catch (NSException *exception) {
        status(exception.name);
        return nil;
    }
}
+ (NSDictionary *)setAutomaticSession:(BOOL)enabled controller:(UIViewController *)controller {
    @try {
        SEL setter = NSSelectorFromString(@"setAutomaticallyManagesCameraSession:");
        Method method = class_getInstanceMethod(controller.class, setter);
        char argument[8] = {0};
        if (method) { method_getArgumentType(method, 2, argument, sizeof(argument)); }
        if (!method || method_getNumberOfArguments(method) != 3 ||
            (strcmp(argument, "B") != 0 && strcmp(argument, "c") != 0)) {
            return @{@"action": @"automaticSession", @"result": @"typed setter unavailable"};
        }
        id before = [controller valueForKey:@"automaticallyManagesCameraSession"];
        ((void (*)(id, SEL, BOOL))objc_msgSend)(controller, setter, enabled);
        return @{@"action": @"automaticSession", @"before": before ?: NSNull.null,
            @"after": [controller valueForKey:@"automaticallyManagesCameraSession"] ?: NSNull.null,
            @"limitation": @"Setter return does not establish a running capture session"};
    } @catch (NSException *exception) { return @{@"exception": exception.reason ?: exception.name}; }
}

+ (NSDictionary *)requestStylePicker:(UIViewController *)controller {
    @try {
        if (!controller.isViewLoaded) { return @{@"result": @"view not loaded"}; }
        // iOS 26's SwiftUI Chrome does not place CAMFullscreenViewfinder in the
        // visible UIView tree. Use the native configurator's own expansion action.
        id viewfinder = PaletteUIObject(controller, @"viewfinderViewController");
        id chrome = PaletteUIObject(viewfinder, @"chromeConfigurator");
        if (PaletteUIVoid(chrome, @"showSmartStyleExpanded")) {
            return @{@"result":@"native style expansion requested", @"path":@"chromeConfigurator.showSmartStyleExpanded",
                @"limitation":@"Native UI action returned; visibility and rendered pixels still require observation"};
        }
        id fullscreen = PaletteUIObject(viewfinder, @"_fullscreenViewfinder");
        if (PaletteUIVoid(fullscreen, @"_showSmartStylePicker")) {
            return @{@"result":@"native style expansion requested", @"path":@"viewfinder._fullscreenViewfinder._showSmartStylePicker",
                @"limitation":@"Native UI action returned; visibility and rendered pixels still require observation"};
        }
        NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:controller.view];
        NSUInteger visited = 0;
        while (queue.count && visited++ < 500) {
            UIView *view = queue.firstObject;
            [queue removeObjectAtIndex:0];
            SEL selector = NSSelectorFromString(@"_showSmartStylePicker");
            Method method = class_getInstanceMethod(view.class, selector);
            char returnType[8] = {0};
            if (method) { method_getReturnType(method, returnType, sizeof(returnType)); }
            if ([NSStringFromClass(view.class) isEqualToString:@"CAMFullscreenViewfinder"] &&
                method && method_getNumberOfArguments(method) == 2 && strcmp(returnType, "v") == 0) {
                ((void (*)(id, SEL))objc_msgSend)(view, selector);
                return @{@"result": @"picker method returned", @"class": NSStringFromClass(view.class),
                    @"limitation": @"Visible palette and rendered style require separate observation"};
            }
            [queue addObjectsFromArray:view.subviews];
        }
        return @{@"result": @"verified view/selector combination not found"};
    } @catch (NSException *exception) { return @{@"exception": exception.reason ?: exception.name}; }
}

+ (NSDictionary *)inspectHardware {
    // Public discovery only: no lockForConfiguration, format changes, calibration
    // replacements, camera session start, or capability-bit changes.
    AVCaptureDeviceDiscoverySession *discovery = [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:
        @[AVCaptureDeviceTypeBuiltInWideAngleCamera, AVCaptureDeviceTypeBuiltInUltraWideCamera,
          AVCaptureDeviceTypeBuiltInDualWideCamera, AVCaptureDeviceTypeBuiltInTrueDepthCamera]
        mediaType:AVMediaTypeVideo position:AVCaptureDevicePositionUnspecified];
    NSMutableArray *devices = [NSMutableArray array];
    for (AVCaptureDevice *device in discovery.devices) {
        NSMutableArray *constituents = [NSMutableArray array];
        for (AVCaptureDevice *part in device.constituentDevices) { [constituents addObject:part.deviceType]; }
        NSUInteger spatialFormats = 0;
        BOOL spatialPropertyAvailable = NO;
        for (AVCaptureDeviceFormat *format in device.formats) {
            SEL getter = NSSelectorFromString(@"isSpatialVideoCaptureSupported");
            Method method = class_getInstanceMethod(format.class, getter);
            char type[8] = {0};
            if (method) { method_getReturnType(method, type, sizeof(type)); }
            if (method && method_getNumberOfArguments(method) == 2 && (strcmp(type, "B") == 0 || strcmp(type, "c") == 0)) {
                spatialPropertyAvailable = YES;
                if (((BOOL (*)(id, SEL))objc_msgSend)(format, getter)) { spatialFormats++; }
            }
        }
        [devices addObject:@{@"deviceType": device.deviceType, @"position": @(device.position),
            @"virtual": @(device.isVirtualDevice), @"constituents": constituents,
            @"focusPointSupported": @(device.focusPointOfInterestSupported),
            @"autoFocusSupported": @([device isFocusModeSupported:AVCaptureFocusModeAutoFocus]),
            @"continuousAutoFocusSupported": @([device isFocusModeSupported:AVCaptureFocusModeContinuousAutoFocus]),
            @"minimumFocusDistanceMillimeters": @(device.minimumFocusDistance),
            @"formatCount": @(device.formats.count), @"spatialFormatGetterAvailable": @(spatialPropertyAvailable),
            @"spatialVideoSupportedFormatCount": @(spatialFormats)}];
    }
    return @{@"stage": @"read_only_public_camera_inventory", @"devices": devices,
        @"multiCamSupported": @(AVCaptureMultiCamSession.isMultiCamSupported),
        @"limitation": @"Discovery is not a spatial capture, macro or autofocus success test"};
}

+ (NSDictionary *)viewTree:(UIView *)view depth:(NSUInteger)depth budget:(NSUInteger *)budget {
    if (!view || depth > 8 || *budget == 0) { return @{}; }
    (*budget)--;
    NSMutableDictionary *node = [@{@"class": NSStringFromClass(view.class),
        @"frame": NSStringFromCGRect(view.frame), @"bounds": NSStringFromCGRect(view.bounds),
        @"hidden": @(view.hidden), @"alpha": @(view.alpha), @"inWindow": @(view.window != nil),
        @"layerClass": NSStringFromClass(view.layer.class)} mutableCopy];
    NSMutableArray *children = [NSMutableArray array];
    for (UIView *child in view.subviews) {
        if (*budget == 0) { break; }
        [children addObject:[self viewTree:child depth:depth + 1 budget:budget]];
    }
    node[@"children"] = children;
    return node;
}

+ (NSDictionary<NSString *, id> *)diagnoseController:(UIViewController *)controller {
    NSAssert(NSThread.isMainThread, @"UI diagnostics require the main thread");
    NSMutableDictionary *report = [@{@"stage": @"native_host_snapshot",
        @"controllerClass": NSStringFromClass(controller.class),
        @"viewLoaded": @(controller.isViewLoaded),
        @"childControllerCount": @(controller.childViewControllers.count),
        @"mainThread": @(NSThread.isMainThread)} mutableCopy];
    @try {
        NSMutableDictionary *properties = [NSMutableDictionary dictionary];
        for (NSString *key in @[@"automaticallyManagesCameraSession", @"captureMode", @"captureDevice"]) {
            if ([controller respondsToSelector:NSSelectorFromString(key)]) {
                id value = [controller valueForKey:key];
                if ([value isKindOfClass:NSNumber.class]) { properties[key] = value; }
            }
        }
        for (NSString *key in @[@"captureController", @"viewfinderViewController"]) {
            if ([controller respondsToSelector:NSSelectorFromString(key)]) {
                id value = [controller valueForKey:key];
                properties[[key stringByAppendingString:@"Class"]] = value ? NSStringFromClass([value class]) : @"nil";
                if ([key isEqualToString:@"captureController"] && value) {
                    NSMutableDictionary *state = [NSMutableDictionary dictionary];
                    for (NSString *getter in @[@"_didCompleteInitialConfiguration", @"isCaptureAvailable",
                        @"_isFailedConfigurationPreventingCapture", @"isConfigurationAvailable", @"isPreviewDisabled",
                        @"isInterrupted", @"activePrimaryConstituentDeviceType", @"preferredPrimaryConstituentDeviceType"]) {
                        if ([value respondsToSelector:NSSelectorFromString(getter)]) {
                            id scalar = [value valueForKey:getter];
                            if ([scalar isKindOfClass:NSNumber.class]) { state[getter] = scalar; }
                        }
                    }
                    if ([value respondsToSelector:NSSelectorFromString(@"videoPreviewLayer")]) {
                        id layer = [value valueForKey:@"videoPreviewLayer"];
                        if ([layer isKindOfClass:AVCaptureVideoPreviewLayer.class]) {
                            AVCaptureSession *session = ((AVCaptureVideoPreviewLayer *)layer).session;
                            state[@"previewSessionPresent"] = @(session != nil);
                            if (session) {
                                state[@"previewSessionRunning"] = @(session.isRunning);
                                state[@"previewSessionInterrupted"] = @(session.isInterrupted);
                                NSMutableArray *inputs = [NSMutableArray array];
                                for (AVCaptureInput *input in session.inputs) {
                                    if ([input isKindOfClass:AVCaptureDeviceInput.class]) {
                                        AVCaptureDevice *device = ((AVCaptureDeviceInput *)input).device;
                                        if ([device hasMediaType:AVMediaTypeVideo]) {
                                            [inputs addObject:@{@"deviceType": device.deviceType, @"position": @(device.position),
                                                @"virtual": @(device.isVirtualDevice), @"zoom": @(device.videoZoomFactor)}];
                                        }
                                    }
                                }
                                state[@"videoInputs"] = inputs;
                            }
                        }
                    }
                    properties[@"captureState"] = state;
                }
                if ([value isKindOfClass:UIViewController.class]) {
                    UIViewController *child = value;
                    properties[[key stringByAppendingString:@"ViewLoaded"]] = @(child.isViewLoaded);
                    if (child.isViewLoaded) { properties[[key stringByAppendingString:@"Frame"]] = NSStringFromCGRect(child.view.frame); }
                }
            }
        }
        report[@"properties"] = properties;
        if (controller.isViewLoaded) {
            NSUInteger budget = 180;
            report[@"viewTree"] = [self viewTree:controller.view depth:0 budget:&budget];
        }
        NSMutableArray *windows = [NSMutableArray array];
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) { continue; }
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                [windows addObject:@{@"class": NSStringFromClass(window.class), @"frame": NSStringFromCGRect(window.frame),
                    @"hidden": @(window.hidden), @"alpha": @(window.alpha), @"level": @(window.windowLevel),
                    @"key": @(window.isKeyWindow), @"rootClass": window.rootViewController ? NSStringFromClass(window.rootViewController.class) : @"nil",
                    @"sceneActivationState": @(scene.activationState)}];
            }
        }
        report[@"windows"] = windows;
    } @catch (NSException *exception) {
        report[@"exception"] = @{@"name": exception.name ?: @"unknown", @"reason": exception.reason ?: @"unknown"};
    }
    // No labels, user text, images, photo metadata or device identifiers are collected.
    return report;
}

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
