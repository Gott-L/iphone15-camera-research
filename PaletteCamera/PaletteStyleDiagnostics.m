#import "PaletteNativeBridge.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <math.h>
#import <string.h>
#import <dlfcn.h>

// Read only selectors are compile-time allowlists in callers below. No selector,
// address, code or arbitrary preference is accepted from USB commands.
static id PaletteRead(id object, NSString *name) {
    if (!object) { return NSNull.null; }
    @try {
        SEL selector = NSSelectorFromString(name);
        NSMethodSignature *signature = [object methodSignatureForSelector:selector];
        if (!signature || signature.numberOfArguments != 2) { return NSNull.null; }
        NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
        invocation.target = object;
        invocation.selector = selector;
        const char *type = signature.methodReturnType;
        if (!strchr("@BcCiIsSlLqQfd", type[0])) { return NSNull.null; }
        [invocation invoke];
        if (type[0] == '@') { __unsafe_unretained id value = nil; [invocation getReturnValue:&value]; return value ?: NSNull.null; }
#define PALETTE_NUMBER(code, kind) case code: { kind value = 0; [invocation getReturnValue:&value]; return @(value); }
        switch (type[0]) {
            PALETTE_NUMBER('B', BOOL) PALETTE_NUMBER('c', char) PALETTE_NUMBER('C', unsigned char)
            PALETTE_NUMBER('i', int) PALETTE_NUMBER('I', unsigned int)
            PALETTE_NUMBER('s', short) PALETTE_NUMBER('S', unsigned short)
            PALETTE_NUMBER('l', long) PALETTE_NUMBER('L', unsigned long)
            PALETTE_NUMBER('q', long long) PALETTE_NUMBER('Q', unsigned long long)
            case 'f': { float value = 0; [invocation getReturnValue:&value]; return isfinite(value) ? @(value) : NSNull.null; }
            case 'd': { double value = 0; [invocation getReturnValue:&value]; return isfinite(value) ? @(value) : NSNull.null; }
            default: return NSNull.null;
        }
#undef PALETTE_NUMBER
    } @catch (NSException *exception) { return @{@"exception": exception.name ?: @"unknown"}; }
}

static NSDictionary *PaletteScalars(id object, NSArray<NSString *> *keys) {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (NSString *name in keys) {
        id value = PaletteRead(object, name);
        if ([value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSString.class] || value == NSNull.null) {
            result[name] = value;
        }
    }
    return result;
}

static NSDictionary *PaletteStyle(id object) {
    if (!object || object == NSNull.null) { return @{@"present": @NO}; }
    NSMutableDictionary *result = [PaletteScalars(object, @[@"presetType", @"castType", @"cast", @"castIntensity",
        @"intensity", @"toneBias", @"colorBias", @"version"]) mutableCopy];
    result[@"class"] = NSStringFromClass([object class]);
    result[@"present"] = @YES;
    return result;
}

static BOOL PaletteVoidMethod(id object, SEL selector, NSUInteger args) {
    NSMethodSignature *signature = [object methodSignatureForSelector:selector];
    return signature && signature.numberOfArguments == args && strcmp(signature.methodReturnType, "v") == 0;
}

// CameraUI may finish panorama persistence without a still-photo delegate
// callback. Observe delivery only on our own viewfinder, forwarding the exact
// original invocation, and accept files only inside the app's container.
static char PalettePanoClientKey;
static IMP PaletteOriginalPanoLocal;
static void PalettePanoLocal(id vf, SEL command, id request, id result, NSError *error) {
    id client = objc_getAssociatedObject(vf, &PalettePanoClientKey);
    SEL receive = NSSelectorFromString(@"paletteDidFinishPanoramaAtURL:error:");
    @try {
        if ([client respondsToSelector:receive]) {
            id url = PaletteRead(result, @"persistenceURL");
            ((void(*)(id,SEL,id,id))objc_msgSend)(client,receive,
                !error && [url isKindOfClass:NSURL.class] ? url : nil,error);
        }
    } @catch (__unused NSException *exception) {}
    ((void(*)(id,SEL,id,id,id))PaletteOriginalPanoLocal)(vf,command,request,result,error);
}
static void PaletteObservePano(id vf, id client) {
    Class cls = NSClassFromString(@"CAMViewfinderViewController");
    if (!cls || ![vf isKindOfClass:cls] || !NSThread.isMainThread) return;
    if (!client) { objc_setAssociatedObject(vf,&PalettePanoClientKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC); return; }
    SEL s = NSSelectorFromString(@"panoramaRequestDidCompleteLocalPersistence:withResponse:error:");
    Method method = class_getInstanceMethod(cls,s);
    NSMethodSignature *sig = [vf methodSignatureForSelector:s];
    if (!method || !PaletteVoidMethod(vf,s,5) ||
        [vf methodForSelector:s] != method_getImplementation(method)) return;
    for (NSUInteger i=2;i<5;i++) if (*[sig getArgumentTypeAtIndex:i] != '@') return;
    if (!PaletteOriginalPanoLocal) {
        PaletteOriginalPanoLocal = method_getImplementation(method);
        method_setImplementation(method,(IMP)PalettePanoLocal);
    }
    if (method_getImplementation(method) == (IMP)PalettePanoLocal)
        objc_setAssociatedObject(vf,&PalettePanoClientKey,client,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static char PaletteStillShutterHandlerKey;
static IMP PaletteOriginalStillShutter;

static BOOL PaletteCaptureStill(id viewfinder, SEL selector) {
    BOOL (^handler)(void) = objc_getAssociatedObject(viewfinder, &PaletteStillShutterHandlerKey);
    if (NSThread.isMainThread && handler && handler()) return YES;
    return ((BOOL (*)(id, SEL))PaletteOriginalStillShutter)(viewfinder, selector);
}

static __weak id PaletteTraceViewfinder;
static __weak id PaletteTraceCapture;
static __weak id PaletteTraceSession;
static IMP PaletteOriginalViewfinder;
static IMP PaletteOriginalCapture;
static IMP PaletteOriginalSession;
static BOOL PaletteTracing;
static NSUInteger PaletteTraceCount;
static NSDictionary *PaletteTraceInstallation;

static void PaletteTraceEvent(NSString *method, id style) {
    @synchronized(PaletteStyleDiagnostics.class) {
        if (!PaletteTracing || PaletteTraceCount >= 240) { return; }
        PaletteTraceCount++;
        NSDictionary *event = @{@"stage": @"native_style_call", @"method": method,
            @"argument": PaletteStyle(style), @"eventNumber": @(PaletteTraceCount),
            @"timestamp": [NSISO8601DateFormatter.new stringFromDate:NSDate.date],
            @"appBuild": [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"unknown"};
        static dispatch_queue_t queue;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ queue = dispatch_queue_create("local.palette.style-trace", DISPATCH_QUEUE_SERIAL); });
        dispatch_async(queue, ^{
            NSURL *directory = [[NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject
                URLByAppendingPathComponent:@"NativeCameraLab" isDirectory:YES];
            [NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:nil];
            NSData *data = [NSJSONSerialization dataWithJSONObject:event options:NSJSONWritingSortedKeys error:nil];
            [data writeToURL:[directory URLByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingString:@".json"]]
                options:NSDataWritingAtomic error:nil];
        });
    }
}

static void PaletteViewfinderUpdate(id object, SEL selector) {
    IMP original = PaletteOriginalViewfinder;
    if (object == PaletteTraceViewfinder) { PaletteTraceEvent(@"_updateSmartStyleOnSession", nil); }
    ((void (*)(id, SEL))original)(object, selector);
}
static void PaletteCaptureUpdate(id object, SEL selector, id style) {
    IMP original = PaletteOriginalCapture;
    if (object == PaletteTraceCapture) { PaletteTraceEvent(@"changeToSmartStyle:", style); }
    ((void (*)(id, SEL, id))original)(object, selector, style);
}
static void PaletteSessionUpdate(id object, SEL selector, id style) {
    IMP original = PaletteOriginalSession;
    if (object == PaletteTraceSession) { PaletteTraceEvent(@"setSmartStyle:", style); }
    ((void (*)(id, SEL, id))original)(object, selector, style);
}

// Keys/types/lengths only: never log scene pixels, location, EXIF values or identities.
static NSDictionary *PaletteInputSummary(id value) {
    NSMutableArray *fields = NSMutableArray.new;
    NSArray *matches = @[@"GlobalToneCurve", @"SmartStyle", @"SemanticStyle", @"LinearMetadata", @"LTM", @"Gain", @"PersonMask", @"SkinMask", @"SkyMask", @"Brightness", @"FaceBasedGlobalExposureBoost"];
    __block NSUInteger visited = 0;
    __block void (^scan)(id, NSString *, NSUInteger);
    scan = ^(id current, NSString *prefix, NSUInteger depth) {
        if (![current isKindOfClass:NSDictionary.class] || depth > 5 || visited >= 2048) { return; }
        for (id key in current) {
            if (visited++ >= 2048) { break; }
            if (![key isKindOfClass:NSString.class]) { continue; }
            id item = current[key];
            NSString *path = [prefix stringByAppendingString:key];
            BOOL matched = NO;
            for (NSString *fragment in matches) { if ([key rangeOfString:fragment options:NSCaseInsensitiveSearch].location != NSNotFound) { matched = YES; break; } }
            if (matched && fields.count < 128) {
                NSMutableDictionary *entry = [@{@"path":path, @"class":NSStringFromClass([item class])} mutableCopy];
                if ([item isKindOfClass:NSData.class]) { entry[@"bytes"] = @([item length]); }
                if ([item isKindOfClass:NSArray.class] || [item isKindOfClass:NSDictionary.class]) { entry[@"count"] = @([item count]); }
                [fields addObject:entry];
            }
            scan(item, [path stringByAppendingString:@"/"], depth + 1);
        }
    };
    scan(value, @"", 0);
    scan = nil; // Release recursive block cycle.
    return @{@"present":@([value isKindOfClass:NSDictionary.class]), @"fields":fields, @"visited":@(visited)};
}

// CameraUI's captureDigitalFlashModeForNightMode: maps Off / Min / Max to 0 / 1 / 2.
// This SPI is optional. Do not change capability reports or enable unadvertised modes.
static BOOL PaletteNightSet(id target, NSString *name, NSInteger value, BOOL boolean) {
    SEL sel = NSSelectorFromString(name);
    NSMethodSignature *sig = [target methodSignatureForSelector:sel];
    if (!sig || sig.numberOfArguments != 3 || sig.methodReturnType[0] != 'v' ||
        [sig getArgumentTypeAtIndex:2][0] != (boolean ? 'B' : 'q')) return NO;
    if (boolean) ((void (*)(id,SEL,BOOL))objc_msgSend)(target,sel,(BOOL)value);
    else ((void (*)(id,SEL,NSInteger))objc_msgSend)(target,sel,value);
    return YES;
}

static NSInteger PaletteAdvertisedNight(id output) {
    id modes = PaletteRead(output,@"supportedDigitalFlashModes");
    if (![modes isKindOfClass:NSArray.class] || ![modes containsObject:@0]) return 0;
    return [modes containsObject:@2] ? 2 : ([modes containsObject:@1] ? 1 : 0);
}

@implementation PaletteStyleDiagnostics
+ (NSDictionary *)nightOutput:(AVCapturePhotoOutput *)output device:(AVCaptureDevice *)device enable:(BOOL)enable {
    NSMutableDictionary *r = [NSMutableDictionary dictionary];
    @try {
        id format = PaletteRead(device.activeFormat,@"isDigitalFlashSupported");
        r[@"format"] = [format isEqual:@YES] ? @YES : @NO;
        NSInteger requested = PaletteAdvertisedNight(output);
        r[@"advertised"] = @(requested);
        id previous = PaletteRead(output,@"isDigitalFlashCaptureEnabled");
        r[@"previous"] = @([previous isEqual:@YES]);
        if (enable && device.position == AVCaptureDevicePositionBack && requested &&
            [format isEqual:@YES] && [previous isEqual:@NO]) {
            PaletteNightSet(output,@"setDigitalFlashCaptureEnabled:",1,YES);
        }
        BOOL enabled = [PaletteRead(output,@"isDigitalFlashCaptureEnabled") isEqual:@YES];
        r[@"enabled"] = @(enabled);
        r[@"ready"] = @(enabled && requested && [format isEqual:@YES]);
        [r addEntriesFromDictionary:PaletteScalars(output,@[@"digitalFlashStatus"])];
        id times = PaletteRead(output,@"digitalFlashExposureTimes");
        if ([times isKindOfClass:NSDictionary.class]) {
            NSMutableDictionary *values = [NSMutableDictionary dictionary];
            for (id key in times) {
                id time = times[key];
                if ([time isKindOfClass:NSNumber.class] && isfinite([time doubleValue]))
                    values[[key description]] = time;
                else if ([time isKindOfClass:NSValue.class] && !strcmp([time objCType],@encode(CMTime))) {
                    double seconds = CMTimeGetSeconds([time CMTimeValue]);
                    if (isfinite(seconds)) values[[key description]] = @(seconds);
                }
            }
            r[@"times"] = values;
        }
    } @catch (NSException *e) {r[@"exception"] = e.name;}
    return r;
}
+ (void)endNightOutput:(AVCapturePhotoOutput *)output {
    @try { PaletteNightSet(output,@"setDigitalFlashCaptureEnabled:",0,YES); }
    @catch (NSException *e) { }
}
+ (BOOL)submitNight:(AVCapturePhotoSettings *)settings output:(AVCapturePhotoOutput *)output delegate:(id)delegate {
    @try {
        NSInteger mode = PaletteAdvertisedNight(output);
        if (!mode || ![PaletteRead(output,@"isDigitalFlashCaptureEnabled") isEqual:@YES] ||
            settings.flashMode != AVCaptureFlashModeOff || settings.livePhotoMovieFileURL || settings.rawPhotoPixelFormatType ||
            !PaletteNightSet(settings,@"setDigitalFlashMode:",mode,NO) ||
            ![PaletteRead(settings,@"digitalFlashMode") isEqual:@(mode)]) return NO;
        [output capturePhotoWithSettings:settings delegate:delegate];
        return YES;
    } @catch (NSException *e) {return NO;}
}
+ (NSDictionary *)nightHints:(id)resolved {
    return PaletteScalars(resolved,@[@"digitalFlashUserInterfaceHints",@"isFlashEnabled",@"isHDREnabled"]);
}

// Fixed operations on this app's embedded CameraUI controller only. The 23C55
// viewfinder compares the graph's mode to 3 for the panorama overlay.
+ (NSInteger)currentPhotoMode:(UIViewController *)controller {
    id mode = PaletteRead(controller, @"captureMode");
    return [mode isKindOfClass:NSNumber.class] ? [mode integerValue] : -1;
}

+ (NSDictionary *)specialState:(UIViewController *)controller {
    id vf = PaletteRead(controller, @"viewfinderViewController");
    NSMutableDictionary *r = [PaletteScalars(controller, @[@"captureMode", @"captureDevice",
        @"persistenceBehavior", @"isCapturingPhoto", @"livePhotoMode"]) mutableCopy];
    [r addEntriesFromDictionary:PaletteScalars(vf, @[@"configuredCaptureMode", @"_resolvedNightMode",
        @"_resolvedNightModeControlMode", @"_isNightModeActiveForCurrentSettings", @"_isNightModeCaptureUIVisible"])];
    id caps = PaletteRead(NSClassFromString(@"CAMCaptureCapabilities"), @"capabilities");
    [r addEntriesFromDictionary:PaletteScalars(caps, @[@"hostProcess", @"isBackPanoramaSupported", @"isBackNightModeSupported", @"isFrontNightModeSupported", @"isNightModeSupported"])];
    id modes = PaletteRead(vf, @"_supportedCaptureModes");
    if ([modes isKindOfClass:NSOrderedSet.class]) modes = [modes array];
    if ([modes isKindOfClass:NSSet.class]) modes = [modes allObjects];
    if ([modes isKindOfClass:NSArray.class]) {
        NSMutableArray *values = [NSMutableArray array];
        for (id item in modes) if ([item isKindOfClass:NSNumber.class]) [values addObject:item];
        r[@"supportedModes"] = values;
    }
    r[@"panoLocalReceiver"] = @(objc_getAssociatedObject(vf,&PalettePanoClientKey) != nil);
    id bar = PaletteRead(vf, @"_panoramaViewController");
    if ([bar isKindOfClass:UIViewController.class]) {
        UIView *v = [bar viewIfLoaded];
        r[@"panoramaOverlay"] = @(v.window != nil && !v.hidden && v.alpha > 0);
    }
    id delegate = PaletteRead(controller, @"captureDelegate");
    r[@"receiver"] = delegate == NSNull.null ? @"none" : NSStringFromClass([delegate class]);
    return r;
}

+ (BOOL)setSpecialDelegate:(id)delegate controller:(UIViewController *)controller {
    @try {
        SEL selector = NSSelectorFromString(@"setCaptureDelegate:");
        id old = PaletteRead(controller, @"captureDelegate");
        if (old == delegate) return YES;
        if ((delegate && old != NSNull.null) || !PaletteVoidMethod(controller, selector, 3) ||
            *[[controller methodSignatureForSelector:selector] getArgumentTypeAtIndex:2] != '@') return NO;
        // Request a local resource returned to the embedding client. The
        // default behavior in this configuration delivered no photo.
        SEL save = NSSelectorFromString(@"setPersistenceBehavior:");
        if (!PaletteVoidMethod(controller,save,3) ||
            *[[controller methodSignatureForSelector:save] getArgumentTypeAtIndex:2] != 'Q') return NO;
        ((void(*)(id,SEL,id))objc_msgSend)(controller,selector,delegate);
        ((void(*)(id,SEL,NSUInteger))objc_msgSend)(controller,save,delegate ? 1 : 0);
        PaletteObservePano(PaletteRead(controller, @"viewfinderViewController"),delegate);
        return PaletteRead(controller, @"captureDelegate") == (delegate ?: NSNull.null) &&
            [PaletteRead(controller, @"persistenceBehavior") isEqual:(delegate ? @1 : @0)];
    } @catch (__unused NSException *e) { return NO; }
}

+ (BOOL)switchPanorama:(BOOL)enabled controller:(UIViewController *)controller {
    @try {
        NSDictionary *state = [self specialState:controller];
        if (enabled && (![state[@"isBackPanoramaSupported"] isEqual:@YES] ||
            ([state[@"supportedModes"] count] && ![state[@"supportedModes"] containsObject:@3]))) return NO;
        SEL s = NSSelectorFromString(@"configureForCaptureMode:captureDevice:");
        NSMethodSignature *sig = [controller methodSignatureForSelector:s];
        if (!PaletteVoidMethod(controller,s,4) || *[sig getArgumentTypeAtIndex:2] != 'q' ||
            *[sig getArgumentTypeAtIndex:3] != 'q') return NO;
        NSNumber *device = state[@"captureDevice"];
        if (![device isKindOfClass:NSNumber.class]) return NO;
        ((void(*)(id,SEL,NSInteger,NSInteger))objc_msgSend)(controller,s,enabled ? 3 : 0,device.integerValue);
        return YES;
    } @catch (__unused NSException *e) { return NO; }
}

+ (BOOL)triggerSystemPhoto:(UIViewController *)controller {
    @try {
        if ([PaletteRead(controller, @"captureMode") isEqual:@3]) {
            id vf = PaletteRead(controller, @"viewfinderViewController");
            SEL down = NSSelectorFromString(@"accessoryShutterButtonPressed");
            SEL up = NSSelectorFromString(@"accessoryShutterButtonReleased");
            if (!PaletteVoidMethod(vf,down,2) || !PaletteVoidMethod(vf,up,2)) return NO;
            ((void(*)(id,SEL))objc_msgSend)(vf,down);
            ((void(*)(id,SEL))objc_msgSend)(vf,up);
            return YES;
        }
        SEL s = NSSelectorFromString(@"capturePhoto");
        NSMethodSignature *sig = [controller methodSignatureForSelector:s];
        if (sig.numberOfArguments != 2 || !strchr("Bc", *sig.methodReturnType)) return NO;
        return ((BOOL(*)(id,SEL))objc_msgSend)(controller,s);
    } @catch (__unused NSException *e) { return NO; }
}

+ (NSDictionary *)inspectPhoto:(AVCapturePhoto *)photo {
    id privateMetadata = PaletteRead(photo, @"privateClientMetadata");
    BOOL privatePresent = privateMetadata && privateMetadata != NSNull.null;
    // AVCapturePhotoPrivateClientMetadata is an object, not NSDictionary. An
    // unsupported summary must not be reported as absence of that object.
    NSDictionary *privateReport = @{@"present":@(privatePresent),
        @"class":privatePresent ? NSStringFromClass([privateMetadata class]) : @"nil",
        @"inferenceAttachments":PaletteInputSummary(PaletteRead(privateMetadata, @"inferenceAttachments")),
        @"detectedObjectInfo":PaletteInputSummary(PaletteRead(privateMetadata, @"detectedObjectInfo"))};
    id internal = PaletteRead(photo, @"internal");
    id rawMetadata = nil;
    if ([NSStringFromClass([internal class]) isEqualToString:@"AVCapturePhotoInternal"]) {
        Ivar ivar = class_getInstanceVariable([internal class], "metadata");
        const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
        if (type && type[0] == '@') { rawMetadata = object_getIvar(internal, ivar); }
    }
    NSMutableArray *mattes = NSMutableArray.new;
    for (AVSemanticSegmentationMatteType type in @[AVSemanticSegmentationMatteTypeSkin, AVSemanticSegmentationMatteTypeHair, AVSemanticSegmentationMatteTypeTeeth, AVSemanticSegmentationMatteTypeGlasses]) {
        AVSemanticSegmentationMatte *matte = [photo semanticSegmentationMatteForType:type];
        if (matte) { [mattes addObject:@{@"type":type,@"width":@(CVPixelBufferGetWidth(matte.mattingImage)),@"height":@(CVPixelBufferGetHeight(matte.mattingImage))}]; }
    }
    CVPixelBufferRef pixel=photo.pixelBuffer;
    NSDictionary *pixelMetadata=pixel ? PaletteInputSummary(CFBridgingRelease(CVBufferCopyAttachments(pixel,kCVAttachmentMode_ShouldPropagate))) : @{};
    NSDictionary *pixelLocalMetadata=pixel ? PaletteInputSummary(CFBridgingRelease(CVBufferCopyAttachments(pixel,kCVAttachmentMode_ShouldNotPropagate))) : @{};
    return @{@"pixelMetadata":pixelMetadata, @"pixelNonPropagatingMetadata":pixelLocalMetadata, @"stage":@"native_photo_input", @"captureID":[@(photo.resolvedSettings.uniqueID) stringValue],
        @"semanticMattes":mattes, @"publicMetadata":PaletteInputSummary(photo.metadata), @"privateMetadata":privateReport, @"internalMetadata":PaletteInputSummary(rawMetadata),
        @"hasPixelBuffer":@(photo.pixelBuffer != NULL), @"hasPreviewPixelBuffer":@(photo.previewPixelBuffer != NULL),
        @"hasDepth":@(photo.depthData != nil), @"hasPortraitMatte":@(photo.portraitEffectsMatte != nil),
        @"scope":@"Actual capture metadata only; no donor auxiliaries, metadata values or image pixels exported"};
}

+ (NSDictionary *)inspectSample:(CMSampleBufferRef)sample {
    NSMutableDictionary *media = NSMutableDictionary.new;
    BOOL matchingOS = [NSProcessInfo.processInfo.operatingSystemVersionString containsString:@"23C55"];
    CFTypeRef attached = CMGetAttachment(sample, CFSTR("AttachedMedia"), NULL);
    NSDictionary *dictionary = attached && CFGetTypeID(attached)==CFDictionaryGetTypeID() ? (__bridge NSDictionary *)attached : nil;
    NSMutableArray *observedKeys=NSMutableArray.new;
    for (id key in dictionary) { if([key isKindOfClass:NSString.class] && [key length]<=160 && observedKeys.count<128)[observedKeys addObject:key]; }
    for (NSString *suffix in @[@"LTMThumbnail", @"PreLTMThumbnail", @"SmartStyleStreamingUnstyledThumbnail", @"SmartStyleStreamingLinearThumbnail", @"SmartStyleStreamingLearnedCoefficients", @"HumanFullBodiesMask", @"HumanSkinsMask", @"SkyMask", @"PostColorProcessingThumbnail", @"WeightSegmentMap"]) {
        id object = dictionary[suffix];
        const void *item = object ? (__bridge CFTypeRef)object : NULL;
        NSMutableDictionary *entry = [@{@"keyResolved":@YES, @"present":@(item!=NULL),
            @"resolution":@"literal dictionary key; negative applies only to this sample attachment"} mutableCopy];
        if (item) {
            CFTypeID type = CFGetTypeID(item);
            CVPixelBufferRef pixel = NULL;
            entry[@"typeID"] = @(type);
            if (type == CMSampleBufferGetTypeID()) { pixel = CMSampleBufferGetImageBuffer((CMSampleBufferRef)item); }
            if (type == CVPixelBufferGetTypeID()) { pixel = (CVPixelBufferRef)item; }
            if (pixel) { entry[@"width"] = @(CVPixelBufferGetWidth(pixel)); entry[@"height"] = @(CVPixelBufferGetHeight(pixel)); entry[@"pixelFormat"] = @(CVPixelBufferGetPixelFormatType(pixel)); }
            if (type == CFDataGetTypeID()) { entry[@"bytes"] = @(CFDataGetLength(item)); }
            if (type == CFDictionaryGetTypeID()) { entry[@"metadata"] = PaletteInputSummary((__bridge id)item); }
        }
        media[suffix] = entry;
    }
    return @{@"stage":@"native_attached_media_input", @"matchingStaticEvidence":@(matchingOS),
        @"readMethod":@"CMGetAttachment AttachedMedia dictionary", @"attachedMediaDictionaryPresent":@(dictionary!=nil),
        @"observedKeys":observedKeys, @"media":media,
        @"sampleMetadata":PaletteInputSummary(CFBridgingRelease(CMCopyDictionaryOfAttachments(kCFAllocatorDefault,sample,kCMAttachmentMode_ShouldPropagate))),
        @"pixelMetadata":CMSampleBufferGetImageBuffer(sample) ? PaletteInputSummary(CFBridgingRelease(CVBufferCopyAttachments(CMSampleBufferGetImageBuffer(sample),kCVAttachmentMode_ShouldPropagate))) : @{},
        @"limitation":@"This sample's attachments only; absence here is not absence inside ISP"};
}

+ (AVCaptureVideoPreviewLayer *)previewForController:(UIViewController *)controller {
    id layer = PaletteRead(PaletteRead(controller, @"captureController"), @"videoPreviewLayer");
    return [layer isKindOfClass:AVCaptureVideoPreviewLayer.class] ? layer : nil;
}

+ (BOOL)setStillShutterHandler:(BOOL (^)(void))handler controller:(UIViewController *)controller {
    id viewfinder = PaletteRead(controller, @"viewfinderViewController");
    Class cls = NSClassFromString(@"CAMViewfinderViewController");
    if (!cls || ![viewfinder isKindOfClass:cls]) return NO;
    if (!handler) {
        objc_setAssociatedObject(viewfinder, &PaletteStillShutterHandlerKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
        return YES;
    }
    // The native controller has already resolved photo mode and countdown at this point.
    SEL selector = NSSelectorFromString(@"_captureStillImageWithCurrentSettings");
    Method method = class_getInstanceMethod(cls, selector);
    NSMethodSignature *signature = [viewfinder methodSignatureForSelector:selector];
    if (!method || signature.numberOfArguments != 2 ||
        strcmp(signature.methodReturnType, @encode(BOOL)) != 0 ||
        [viewfinder methodForSelector:selector] != method_getImplementation(method)) return NO;
    if (!PaletteOriginalStillShutter) {
        PaletteOriginalStillShutter = method_getImplementation(method);
        method_setImplementation(method, (IMP)PaletteCaptureStill);
    }
    if (method_getImplementation(method) != (IMP)PaletteCaptureStill) return NO;
    objc_setAssociatedObject(viewfinder, &PaletteStillShutterHandlerKey, handler, OBJC_ASSOCIATION_COPY_NONATOMIC);
    return YES;
}

+ (NSDictionary *)selectedLook:(UIViewController *)controller {
    id style = PaletteRead(PaletteRead(controller, @"viewfinderViewController"), @"_currentSmartStyle");
    NSDictionary *values = PaletteStyle(style);
    NSNumber *cast = values[@"castType"];
    if (![cast isKindOfClass:NSNumber.class]) return nil;
    Class cls = NSClassFromString(@"CAMCaptureConversions");
    SEL selector = NSSelectorFromString(@"AVSmartStyleCastTypeForCEKCastType:");
    NSMethodSignature *sig = [cls methodSignatureForSelector:selector];
    if (sig.numberOfArguments == 3 && sig.methodReturnType[0] == '@' &&
        strchr("qQ", [sig getArgumentTypeAtIndex:2][0])) {
        @try {
            id name = ((id (*)(id,SEL,NSInteger))objc_msgSend)(cls,selector,cast.integerValue);
            for (NSString *key in @[@"Standard",@"WarmAuthentic",@"GoldWarm",@"Cool",@"Colorful",@"StarkBW",@"LongGray",@"Earthy",@"Neutral",@"BlushWarm",@"BrightPop",@"CloudCover",@"DreamyHues",@"TanWarm",@"UrbanCool"]) {
                NSString *symbol = [@"AVSmartStyleCastType" stringByAppendingString:key];
                void *address = dlsym(RTLD_DEFAULT,symbol.UTF8String);
                NSString * __unsafe_unretained *constant = (NSString * __unsafe_unretained *)address;
                if ((constant && [*constant isEqual:name]) ||
                    ([name isKindOfClass:NSString.class] && [name caseInsensitiveCompare:key] == NSOrderedSame)) {
                    NSMutableDictionary *result = values.mutableCopy;
                    result[@"name"] = key;
                    return result;
                }
            }
        } @catch (__unused NSException *exception) {}
    }
    // Some iOS 26 CameraUI casts do not have matching exported AVFoundation names.
    // Keep this fallback limited to the observed CEK cast and preset pairs.
    NSNumber *preset = values[@"presetType"];
    NSString *fallback = nil;
    if ([cast isEqual:@0] && [preset isEqual:@1]) fallback = @"Standard";
    if ([cast isEqual:@6] && [preset isEqual:@7]) fallback = @"Neutral";
    if (fallback) {
        NSMutableDictionary *result = values.mutableCopy;
        result[@"name"] = fallback;
        return result;
    }
    return nil;
}

+ (BOOL)stylePickerReadyForController:(UIViewController *)controller {
    id viewfinder = PaletteRead(controller, @"viewfinderViewController");
    id completed = PaletteRead(viewfinder, @"_completedInitialConfiguration");
    id configuring = PaletteRead(viewfinder, @"_isReconfiguring");
    id pending = PaletteRead(viewfinder, @"_hasInFlightConfiguration");
    return [completed isEqual:@YES] && [configuring isEqual:@NO] && [pending isEqual:@NO];
}

+ (NSInteger)resolvedLivePhotoMode:(UIViewController *)controller {
    id viewfinder = PaletteRead(controller, @"viewfinderViewController");
    id value = PaletteRead(viewfinder, @"_resolvedLivePhotoMode");
    return [value isKindOfClass:NSNumber.class] ? [value integerValue] : -1;
}

+ (BOOL)portraitEffectSelected:(UIViewController *)controller {
    id viewfinder = PaletteRead(controller, @"viewfinderViewController");
    if ([PaletteRead(viewfinder, @"_shouldUsePhotoModePortraitEffect") isEqual:@YES]) return YES;
    id preview = PaletteRead(viewfinder, @"_previewViewController");
    return [PaletteRead(preview, @"_isPortraitEffectActive") isEqual:@YES];
}

+ (NSInteger)resolvedCaptureFlashMode:(UIViewController *)controller {
    id viewfinder = PaletteRead(controller, @"viewfinderViewController");
    id mode = PaletteRead(viewfinder, @"_resolvedFlashMode");
    if (![mode isKindOfClass:NSNumber.class]) return -1;
    Class cls = NSClassFromString(@"CAMCaptureConversions");
    SEL convert = NSSelectorFromString(@"captureFlashModeForFlashMode:");
    NSMethodSignature *signature = [cls methodSignatureForSelector:convert];
    if (!signature || signature.numberOfArguments != 3 ||
        strcmp(signature.methodReturnType, @encode(NSInteger)) != 0 ||
        strcmp([signature getArgumentTypeAtIndex:2], @encode(NSInteger)) != 0) return -1;
    NSInteger value = ((NSInteger (*)(id,SEL,NSInteger))objc_msgSend)(cls, convert, [mode integerValue]);
    return (value == AVCaptureFlashModeOn || value == AVCaptureFlashModeOff || value == AVCaptureFlashModeAuto) ? value : -1;
}

+ (NSDictionary *)inspectController:(UIViewController *)controller {
    id viewfinder = PaletteRead(controller, @"viewfinderViewController");
    id capture = PaletteRead(controller, @"captureController");
    id layer = PaletteRead(capture, @"videoPreviewLayer");
    AVCaptureSession *session = [layer isKindOfClass:AVCaptureVideoPreviewLayer.class] ? ((AVCaptureVideoPreviewLayer *)layer).session : nil;
    NSMutableDictionary *report = [@{@"stage": @"native_style_pipeline",
        @"viewfinderGates": PaletteScalars(viewfinder, @[@"_isReconfiguring", @"_hasInFlightConfiguration", @"_completedInitialConfiguration",
            @"_currentSemanticStyleSupport", @"_selectedSemanticStyleIndex", @"_smartStyleSystemStyleIndex"]),
        @"currentUIStyle": PaletteStyle(PaletteRead(viewfinder, @"_currentSmartStyle")),
        @"styleForPreview": PaletteStyle(PaletteRead(viewfinder, @"_semanticStyleForPreview")),
        @"styleForCapture": PaletteStyle(PaletteRead(viewfinder, @"_semanticStyleForCapture")),
        @"sessionGates": PaletteScalars(session, @[@"_getSmartStyleRenderingSupported", @"smartStyleRenderingEnabled",
            @"smartStyleControlMode", @"isApplicationOptedOutByDefaultToSmartStyles", @"isBeingConfigured"]),
        @"requestedSessionStyle": PaletteStyle(PaletteRead(session, @"smartStyle")),
        @"activeSessionStyle": PaletteStyle(PaletteRead(session, @"activeSmartStyle"))} mutableCopy];
    NSMutableArray *inputs = [NSMutableArray array];
    for (AVCaptureInput *input in session.inputs) {
        if (![input isKindOfClass:AVCaptureDeviceInput.class]) { continue; }
        AVCaptureDevice *device = ((AVCaptureDeviceInput *)input).device;
        if (![device hasMediaType:AVMediaTypeVideo]) { continue; }
        CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription);
        [inputs addObject:@{@"deviceType": device.deviceType, @"virtual": @(device.isVirtualDevice), @"zoom": @(device.videoZoomFactor),
            @"formatWidth": @(size.width), @"formatHeight": @(size.height),
            @"formatGates": PaletteScalars(device.activeFormat, @[@"isSmartStyleRenderingSupported", @"isSemanticStyleRenderingSupported", @"isPhotoFormat"]),
            @"deviceGates": PaletteScalars(device, @[@"imageControlMode"])}];
    }
    report[@"inputs"] = inputs;
    report[@"sessionRuntimeClass"] = session ? NSStringFromClass(object_getClass(session)) : @"nil";
    @synchronized(self) {
        report[@"traceInstallation"] = PaletteTraceInstallation ?: @{};
        report[@"tracingEnabled"] = @(PaletteTracing);
    }
    report[@"limitation"] = @"Getter values and trace calls are not proof of rendered pixel changes";
    return report;
}

+ (NSDictionary *)inventory {
    AVCaptureDeviceDiscoverySession *discovery = [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:
        @[AVCaptureDeviceTypeBuiltInWideAngleCamera, AVCaptureDeviceTypeBuiltInUltraWideCamera, AVCaptureDeviceTypeBuiltInDualWideCamera]
        mediaType:AVMediaTypeVideo position:AVCaptureDevicePositionUnspecified];
    NSMutableArray *devices = [NSMutableArray array];
    for (AVCaptureDevice *device in discovery.devices) {
        NSUInteger supported = 0, semantic = 0, readable = 0;
        NSMutableArray *examples = [NSMutableArray array];
        for (AVCaptureDeviceFormat *format in device.formats) {
            id smart = PaletteRead(format, @"isSmartStyleRenderingSupported");
            id old = PaletteRead(format, @"isSemanticStyleRenderingSupported");
            if ([smart isKindOfClass:NSNumber.class]) {
                readable++;
                if ([smart boolValue]) {
                    supported++;
                    if (examples.count < 12) {
                        CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
                        [examples addObject:@{@"width": @(size.width), @"height": @(size.height)}];
                    }
                }
            }
            if ([old isKindOfClass:NSNumber.class] && [old boolValue]) { semantic++; }
        }
        [devices addObject:@{@"deviceType": device.deviceType, @"position": @(device.position), @"virtual": @(device.isVirtualDevice),
            @"formatCount": @(device.formats.count), @"smartStyleGetterReadableCount": @(readable),
            @"smartStyleSupportedFormatCount": @(supported), @"semanticStyleSupportedFormatCount": @(semantic),
            @"supportedExamples": examples}];
    }
    return @{@"stage": @"style_format_inventory", @"devices": devices,
        @"scope": @"Read only; no format overrides or forced capability bits"};
}

+ (NSDictionary *)refreshController:(UIViewController *)controller {
    id viewfinder = PaletteRead(controller, @"viewfinderViewController");
    SEL selector = NSSelectorFromString(@"_updateSmartStyleOnSession");
    if (!PaletteVoidMethod(viewfinder, selector, 2)) { return @{@"result": @"typed update method unavailable"}; }
    @try {
        ((void (*)(id, SEL))objc_msgSend)(viewfinder, selector);
        return @{@"stage": @"native_style_sync", @"result": @"native update requested; original format gates retained"};
    } @catch (NSException *exception) { return @{@"exception": exception.reason ?: exception.name}; }
}

+ (void)startTracingController:(UIViewController *)controller {
    [self stopTracing];
    PaletteTraceViewfinder = PaletteRead(controller, @"viewfinderViewController");
    PaletteTraceCapture = PaletteRead(controller, @"captureController");
    id layer = PaletteRead(PaletteTraceCapture, @"videoPreviewLayer");
    PaletteTraceSession = [layer isKindOfClass:AVCaptureVideoPreviewLayer.class] ? ((AVCaptureVideoPreviewLayer *)layer).session : nil;
    struct { const char *className; const char *method; IMP hook; IMP *original; NSUInteger arguments; } hooks[] = {
        {"CAMViewfinderViewController", "_updateSmartStyleOnSession", (IMP)PaletteViewfinderUpdate, &PaletteOriginalViewfinder, 2},
        {"CUCaptureController", "changeToSmartStyle:", (IMP)PaletteCaptureUpdate, &PaletteOriginalCapture, 3},
        {"AVCaptureSession", "setSmartStyle:", (IMP)PaletteSessionUpdate, &PaletteOriginalSession, 3}};
    NSMutableDictionary *installation = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < 3; i++) {
        Class cls = NSClassFromString(@(hooks[i].className));
        SEL selector = NSSelectorFromString(@(hooks[i].method));
        Method method = class_getInstanceMethod(cls, selector);
        NSMethodSignature *signature = method ? [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)] : nil;
        installation[@(hooks[i].method)] = @{@"installed": @NO,
            @"encoding": method ? @(method_getTypeEncoding(method)) : @"missing"};
        if (!signature || signature.numberOfArguments != hooks[i].arguments || strcmp(signature.methodReturnType, "v") != 0) { continue; }
        if (hooks[i].arguments == 3 && strcmp([signature getArgumentTypeAtIndex:2], "@") != 0) { continue; }
        *hooks[i].original = method_getImplementation(method);
        method_setImplementation(method, hooks[i].hook);
        installation[@(hooks[i].method)] = @{@"installed": @YES, @"encoding": @(method_getTypeEncoding(method))};
    }
    @synchronized(self) { PaletteTraceInstallation = installation; PaletteTraceCount = 0; PaletteTracing = YES; }
}

+ (void)stopTracing {
    @synchronized(self) { PaletteTracing = NO; }
    struct { const char *className; const char *method; IMP hook; IMP original; } hooks[] = {
        {"CAMViewfinderViewController", "_updateSmartStyleOnSession", (IMP)PaletteViewfinderUpdate, PaletteOriginalViewfinder},
        {"CUCaptureController", "changeToSmartStyle:", (IMP)PaletteCaptureUpdate, PaletteOriginalCapture},
        {"AVCaptureSession", "setSmartStyle:", (IMP)PaletteSessionUpdate, PaletteOriginalSession}};
    for (NSUInteger i = 0; i < 3; i++) {
        Method method = class_getInstanceMethod(NSClassFromString(@(hooks[i].className)), NSSelectorFromString(@(hooks[i].method)));
        if (method && hooks[i].original && method_getImplementation(method) == hooks[i].hook) { method_setImplementation(method, hooks[i].original); }
    }
}
@end
