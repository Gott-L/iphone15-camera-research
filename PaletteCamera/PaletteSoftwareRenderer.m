#import "PaletteNativeBridge.h"
#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <simd/simd.h>
#import <dlfcn.h>
#import <math.h>
#import <QuartzCore/QuartzCore.h>
#import <limits.h>
#import <string.h>
#import <stdlib.h>

// Adapter declarations describe verified ABI only; private classes are resolved
// from the target's installed framework, never linked/copied from another phone.
@protocol PaletteCMIProxy <NSObject>
- (instancetype)initWithOptionalMetalCommandQueue:(id<MTLCommandQueue>)queue;
@property (nonatomic) NSUInteger maxInputStylesCount;
@property (nonatomic, strong) NSArray *inputStyles;
@property (nonatomic) CVPixelBufferRef inputPixelBuffer;
@property (nonatomic) CVPixelBufferRef outputPixelBuffer;
@property (nonatomic, strong) NSDictionary *inputMetadata;
- (int)setup;
- (int)prepareToProcess:(unsigned int)type;
- (int)process;
- (int)finishProcessing;
@end
@protocol PaletteCMIStyle <NSObject>
- (instancetype)initWithCastType:(NSString *)cast castIntensity:(float)intensity toneBias:(float)tone colorBias:(float)color;
@end

// The target system's actual SmartStyleV1 video processor, distinct from the
// earlier proxy/CCM experiments. Setup and optional native preparation only;
// no image is supplied and process is never called by these probes.
@protocol PaletteNativeSmartStyleProcessor <NSObject>
+ (id)getDefaultProcessorConfigurationForStreaming;
- (instancetype)initWithOptionalMetalCommandQueue:(id<MTLCommandQueue>)queue;
- (void)setConfiguration:(id)configuration;
- (id)configuration;
- (int)setup;
- (int)prepareToProcess:(unsigned int)type;
@end

static void *PaletteCMIHandle;
static BOOL PaletteLoadCMI(void) {
    if (!PaletteCMIHandle) { PaletteCMIHandle = dlopen("/System/Library/PrivateFrameworks/CMImaging.framework/CMImaging", RTLD_LAZY | RTLD_LOCAL); }
    return PaletteCMIHandle != NULL;
}
static NSDictionary *PaletteConfiguration(NSDictionary<NSString *, NSString *> *options) {
    NSArray *casts = @[@"Standard", @"WarmAuthentic", @"GoldWarm", @"Cool", @"Colorful", @"StarkBW", @"LongGray", @"Earthy", @"Neutral", @"BlushWarm", @"BrightPop", @"CloudCover", @"DreamyHues", @"TanWarm", @"UrbanCool"];
    NSString *cast = [casts containsObject:options[@"cast"]] ? options[@"cast"] : @"WarmAuthentic";
    NSString *engine = [options[@"engine"] isEqualToString:@"prior"] ? @"prior" : @"proxy";
    NSMutableDictionary *value = [@{@"cast": cast, @"engine": engine} mutableCopy];
    for (NSString *key in @[@"tone", @"color", @"intensity"]) {
        double number = options[key] ? options[key].doubleValue : ([key isEqualToString:@"intensity"] ? 1 : 0);
        if (!isfinite(number)) { number = 0; }
        value[key] = @(fmax([key isEqualToString:@"intensity"] ? 0 : -1, fmin(1, number)));
    }
    return value;
}
static NSString *PaletteCast(NSString *name) {
    NSString *symbolName = [@"CMISmartStyleCastType" stringByAppendingString:name];
    void *address = dlsym(PaletteCMIHandle, symbolName.UTF8String);
    if (!address) { return nil; }
    id value = *((id __unsafe_unretained *)address);
    return [value isKindOfClass:NSString.class] ? value : nil;
}
static NSMethodSignature *PaletteSignature(Class cls, NSString *selector, BOOL classMethod) {
    Method method = classMethod ? class_getClassMethod(cls, NSSelectorFromString(selector)) : class_getInstanceMethod(cls, NSSelectorFromString(selector));
    return method ? [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)] : nil;
}
static BOOL PaletteMethod(Class cls, NSString *name, const char *result, NSUInteger count) {
    NSMethodSignature *sig = PaletteSignature(cls, name, NO);
    return sig && sig.numberOfArguments == count && strcmp(sig.methodReturnType, result) == 0;
}
static BOOL PalettePriorABI(void) {
#if !defined(__arm64__)
    return NO; // The observed SIMD return ABI was verified for arm64/arm64e only.
#else
    Class cls = NSClassFromString(@"CMISmartStyleCCMPriorGenerator");
    Method method = class_getClassMethod(cls, NSSelectorFromString(@"calculatePriorCCMforCast:tone:color:intensity:priorStrength:"));
    if (!method || method_getNumberOfArguments(method) != 7) { return NO; }
    char type[256] = {0};
    method_getReturnType(method, type, sizeof(type));
    // Foundation's invocation parser need not support SIMD return encodings.
    // Match the compiler's ABI exactly, then use a typed native function call.
    if (strcmp(type, @encode(matrix_float3x3)) != 0 || sizeof(matrix_float3x3) != 48) { return NO; }
    method_getArgumentType(method, 2, type, sizeof(type));
    if (type[0] != '@') { return NO; }
    for (NSUInteger i = 3; i < 7; i++) { method_getArgumentType(method, (unsigned int)i, type, sizeof(type)); if (strcmp(type, "f") != 0) { return NO; } }
    return YES;
#endif
}
static CVPixelBufferRef PaletteBuffer(size_t width, size_t height) {
    CVPixelBufferRef buffer = NULL;
    NSDictionary *attributes = @{(id)kCVPixelBufferMetalCompatibilityKey: @YES, (id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    if (CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)attributes, &buffer) != kCVReturnSuccess) { return NULL; }
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, kCVAttachmentMode_ShouldPropagate);
    return buffer;
}
static NSData *PalettePixels(CVPixelBufferRef buffer) {
    if (CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) { return nil; }
    NSMutableData *data = [NSMutableData dataWithCapacity:CVPixelBufferGetWidth(buffer) * CVPixelBufferGetHeight(buffer) * 4];
    const uint8_t *base = CVPixelBufferGetBaseAddress(buffer);
    for (size_t y = 0; y < CVPixelBufferGetHeight(buffer); y++) {
        [data appendBytes:base + y * CVPixelBufferGetBytesPerRow(buffer) length:CVPixelBufferGetWidth(buffer) * 4];
    }
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    return data;
}
static NSString *PaletteSHA(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *string = [NSMutableString string];
    for (NSUInteger i = 0; i < sizeof(digest); i++) { [string appendFormat:@"%02x", digest[i]]; }
    return string;
}

static uint8_t PaletteEncodeSRGB(double linear) {
    double encoded = linear <= 0.0031308 ? linear * 12.92 : 1.055 * pow(linear, 1.0 / 2.4) - 0.055;
    return (uint8_t)lround(encoded * 255.0);
}

static float PaletteDecodeSRGB(uint8_t byte) {
    float encoded = byte / 255.0f;
    return encoded <= 0.04045f ? encoded / 12.92f : powf((encoded + 0.055f) / 1.055f, 2.4f);
}

@implementation PaletteSoftwareRenderer {
    id<PaletteCMIProxy> _proxy;
    id<MTLCommandQueue> _commandQueue;
    CIContext *_context;
    NSDictionary *_status;
    NSString *_engine;
}
+ (NSDictionary<NSString *, id> *)probeNativeProcessorWithLog:(void (^)(NSDictionary<NSString *, id> *))eventLogger {
    return [self probeNativeProcessorPreparing:NO log:eventLogger];
}
+ (NSDictionary<NSString *, id> *)probeNativeProcessorPreparing:(BOOL)prepare log:(void (^)(NSDictionary<NSString *, id> *))eventLogger {
    NSString *runID = NSUUID.UUID.UUIDString;
    NSMutableDictionary *result = [@{@"stage": @"native_processor_result", @"runID": runID,
        @"setupResourcesVerified": @NO, @"renderingTested": @NO, @"released": @NO, @"ispSession": @"nil",
        @"prepareRequested": @(prepare), @"prepareTested": @NO, @"prepareResourcesVerified": @NO,
        @"configurationPath": @"native nonaccelerated streaming"} mutableCopy];
    void (^step)(NSString *) = ^(NSString *name) {
        result[@"lastStep"] = name;
        eventLogger(@{@"stage": @"native_processor_step", @"runID": runID, @"step": name});
    };
    @try {
        step(@"load_system_bundle");
        NSBundle *bundle = [NSBundle bundleWithPath:@"/System/Library/VideoProcessors/SmartStyleV1.bundle"];
        NSError *error = nil;
        BOOL loaded = bundle && (bundle.isLoaded || [bundle loadAndReturnError:&error]);
        result[@"bundleLoaded"] = @(loaded);
        if (!loaded) {
            result[@"reason"] = error.localizedDescription ?: @"System bundle unavailable";
            return result;
        }
        step(@"validate_runtime_ABI");
        Class utilities = [bundle classNamed:@"CMISmartStyleProcessorUtilitiesV1"];
        NSMutableDictionary *thumbnailMethods = [NSMutableDictionary dictionary];
        for (NSString *name in @[@"createIdentityTransformCoefficients:",
                @"_computeLinearThumbnailValidRegion:",
                @"createLinearThumbnailFromMetadata:postLTMThumbnailPixelBuffer:cameraInfo:applyGDC:cropToPreLTMBounds:toPixelBuffer:",
                @"createLinearThumbnailFromMetadata:preLTMThumbnailPixelBuffer:postLTMThumbnailPixelBuffer:cameraInfo:applyGDC:cropToPreLTMBounds:toPixelBuffer:"]) {
            Method method = class_getInstanceMethod(utilities, NSSelectorFromString(name));
            thumbnailMethods[name] = method ? @(method_getTypeEncoding(method)) : @"missing";
        }
        result[@"linearThumbnailMethods"] = thumbnailMethods;
        Class cls = [bundle classNamed:@"CMISmartStyleProcessorV1"];
        if (!cls || ![[NSBundle bundleForClass:cls].bundlePath isEqualToString:bundle.bundlePath]) {
            result[@"reason"] = @"Expected processor class not resolved from system bundle";
            return result;
        }
        NSMutableDictionary *methods = [NSMutableDictionary dictionary];
        NSArray *selectors = @[@"initWithOptionalMetalCommandQueue:", @"getDefaultProcessorConfigurationForStreaming", @"setConfiguration:", @"configuration", @"setup"];
        BOOL valid = YES;
        for (NSString *name in selectors) {
            BOOL classMethod = [name isEqualToString:@"getDefaultProcessorConfigurationForStreaming"];
            Method method = classMethod ? class_getClassMethod(cls, NSSelectorFromString(name)) : class_getInstanceMethod(cls, NSSelectorFromString(name));
            methods[name] = method ? @(method_getTypeEncoding(method)) : @"missing";
            NSMethodSignature *signature = PaletteSignature(cls, name, classMethod);
            BOOL takesObject = [name hasSuffix:@":"];
            const char *returnType = [name isEqualToString:@"setup"] ? "i" : ([name isEqualToString:@"setConfiguration:"] ? "v" : "@");
            valid &= signature && signature.numberOfArguments == (takesObject ? 3 : 2) && strcmp(signature.methodReturnType, returnType) == 0;
            if (takesObject) { valid &= signature && signature.numberOfArguments == 3 && [signature getArgumentTypeAtIndex:2][0] == '@'; }
        }
        result[@"methods"] = methods;
        if (prepare) {
            NSMethodSignature *signature = PaletteSignature(cls, @"prepareToProcess:", NO);
            Method method = class_getInstanceMethod(cls, @selector(prepareToProcess:));
            methods[@"prepareToProcess:"] = method ? @(method_getTypeEncoding(method)) : @"missing";
            valid &= signature && signature.numberOfArguments == 3 && strcmp(signature.methodReturnType, "i") == 0;
            if (signature && signature.numberOfArguments == 3) {
                valid &= strcmp([signature getArgumentTypeAtIndex:2], "I") == 0;
            }
        }
        result[@"abiValidated"] = @(valid);
        if (!valid) { result[@"reason"] = @"Unexpected runtime method signatures"; return result; }
        step(@"create_metal_queue");
        id<MTLCommandQueue> queue = [MTLCreateSystemDefaultDevice() newCommandQueue];
        if (!queue) { result[@"reason"] = @"Metal command queue unavailable"; return result; }
        step(@"initialize_without_isp_session");
        __attribute__((objc_precise_lifetime)) id<PaletteNativeSmartStyleProcessor> processor = [(id<PaletteNativeSmartStyleProcessor>)[cls alloc] initWithOptionalMetalCommandQueue:queue];
        result[@"initialized"] = @(processor != nil);
        if (!processor) { result[@"reason"] = @"Native initializer returned nil"; return result; }
        step(@"get_native_streaming_configuration");
        id configuration = [(Class<PaletteNativeSmartStyleProcessor>)cls getDefaultProcessorConfigurationForStreaming];
        if (!configuration) { result[@"reason"] = @"Native default configuration returned nil"; return result; }
        result[@"configurationClass"] = NSStringFromClass([configuration class]);
        step(@"assign_configuration");
        [processor setConfiguration:configuration];
        result[@"configurationAssigned"] = @([processor configuration] != nil);
        if (![processor configuration]) { result[@"reason"] = @"Configuration was not retained"; return result; }
        step(@"native_setup");
        int status = [processor setup];
        result[@"setupStatus"] = @(status);
        step(@"verify_setup_resources");
        NSMutableDictionary *resources = [NSMutableDictionary dictionary];
        BOOL present = YES;
        for (NSString *name in @[@"_metalContext", @"_cmImagingAllocator", @"_metalCommandQueue", @"_styleEngineProcessor"]) {
            Ivar ivar = class_getInstanceVariable(cls, name.UTF8String);
            const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
            id object = type && type[0] == '@' ? object_getIvar(processor, ivar) : nil;
            resources[name] = object ? NSStringFromClass([object class]) : @"missing or nil";
            present &= object != nil;
        }
        result[@"resources"] = resources;
        result[@"setupResourcesVerified"] = @(status == 0 && present);
        result[@"reason"] = status == 0 && present ? @"Native setup resources present; prepare/process not tested" : @"Native setup or resource check incomplete";
        // Log before releasing the instance; its native dealloc performs cleanup.
        NSMutableDictionary *checkpoint = [result mutableCopy];
        checkpoint[@"stage"] = @"native_processor_setup_checkpoint";
        eventLogger(checkpoint);
        if (prepare && status == 0 && present) {
            // CMCapture BWSmartStyleRenderingProcessorController.prepare uses
            // type 13 at 0x1ad3f7454 (D37 / 23C55), not a guessed enum value.
            result[@"processingType"] = @13;
            step(@"native_prepare_type_13");
            CFTimeInterval started = CACurrentMediaTime();
            int prepareStatus = [processor prepareToProcess:13];
            result[@"prepareMilliseconds"] = @((CACurrentMediaTime() - started) * 1000);
            result[@"prepareStatus"] = @(prepareStatus);
            result[@"prepareTested"] = @YES;
            step(@"verify_prepare_resources");
            NSMutableDictionary *preparedResources = [NSMutableDictionary dictionary];
            BOOL allPrepared = YES;
            for (NSString *name in @[@"_utilities", @"_smartStylePixelBufferRenderer", @"_subjectRelightingStage", @"_styleEngineProcessor"]) {
                Ivar ivar = class_getInstanceVariable(cls, name.UTF8String);
                const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
                id object = type && type[0] == '@' ? object_getIvar(processor, ivar) : nil;
                preparedResources[name] = object ? NSStringFromClass([object class]) : @"missing or nil";
                allPrepared &= object != nil;
            }
            result[@"prepareResources"] = preparedResources;
            result[@"prepareResourcesVerified"] = @(prepareStatus == 0 && allPrepared);
            result[@"reason"] = prepareStatus == 0 && allPrepared
                ? @"Native preparation completed; no image input or process call tested"
                : @"Native prepare failed or required prepared resources missing";
            NSMutableDictionary *preparedCheckpoint = [result mutableCopy];
            preparedCheckpoint[@"stage"] = @"native_processor_prepare_checkpoint";
            eventLogger(preparedCheckpoint);
        }
        step(@"release_processor");
        processor = nil;
        result[@"released"] = @YES;
    } @catch (NSException *exception) {
        result[@"exception"] = exception.name;
        result[@"reason"] = exception.reason ?: @"Native Objective-C exception";
    }
    return result;
}
+ (NSDictionary *)inspect {
    BOOL loaded = PaletteLoadCMI();
    NSMutableDictionary *methods = [NSMutableDictionary dictionary];
    Class proxy = NSClassFromString(@"CMISmartStyleProxyRendererV1");
    for (NSString *name in @[@"initWithOptionalMetalCommandQueue:", @"setup", @"prepareToProcess:", @"process", @"finishProcessing", @"setInputPixelBuffer:", @"setOutputPixelBuffer:"]) {
        Method method = class_getInstanceMethod(proxy, NSSelectorFromString(name));
        methods[name] = method ? @(method_getTypeEncoding(method)) : @"missing";
    }
    Method prior = class_getClassMethod(NSClassFromString(@"CMISmartStyleCCMPriorGenerator"), NSSelectorFromString(@"calculatePriorCCMforCast:tone:color:intensity:priorStrength:"));
    return @{@"stage": @"software_renderer_interfaces", @"frameworkLoaded": @(loaded), @"proxyMethods": methods,
        @"priorMethod": prior ? @(method_getTypeEncoding(prior)) : @"missing", @"priorABIValidated": @(loaded && PalettePriorABI()),
        @"metalAvailable": @(MTLCreateSystemDefaultDevice() != nil),
        @"scope": @"Existing target framework only; presence does not establish pixel rendering"};
}
- (instancetype)initWithConfiguration:(NSDictionary<NSString *, NSString *> *)options {
    self = [super init];
    if (!self) { return nil; }
    NSDictionary *configuration = PaletteConfiguration(options);
    _engine = configuration[@"engine"];
    _status = @{@"ready": @NO, @"reason": @"not initialized"};
    @try {
        if (!PaletteLoadCMI()) { _status = @{@"ready": @NO, @"reason": @"CMImaging unavailable"}; return self; }
        CGColorSpaceRef linear = CGColorSpaceCreateWithName(kCGColorSpaceLinearSRGB);
        CGColorSpaceRef display = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        _context = [CIContext contextWithOptions:@{kCIContextWorkingColorSpace: (__bridge id)linear, kCIContextOutputColorSpace: (__bridge id)display}];
        CGColorSpaceRelease(linear); CGColorSpaceRelease(display);
        if ([_engine isEqualToString:@"prior"]) {
            _status = @{@"ready": @(PalettePriorABI()), @"engine": _engine,
                @"scope": @"Native prior CCM coefficients, applied with Core Image; partial color mapping only"};
            return self;
        }
        Class cls = NSClassFromString(@"CMISmartStyleProxyRendererV1");
        Class style = NSClassFromString(@"CMISmartStyleV1");
        NSMethodSignature *init = PaletteSignature(cls, @"initWithOptionalMetalCommandQueue:", NO);
        NSMethodSignature *styleInit = PaletteSignature(style, @"initWithCastType:castIntensity:toneBias:colorBias:", NO);
        BOOL valid = init && init.numberOfArguments == 3 && init.methodReturnType[0] == '@' && [init getArgumentTypeAtIndex:2][0] == '@';
        valid &= styleInit && styleInit.numberOfArguments == 6 && styleInit.methodReturnType[0] == '@';
        if (styleInit && styleInit.numberOfArguments == 6) {
            valid &= [styleInit getArgumentTypeAtIndex:2][0] == '@';
            for (NSUInteger i = 3; i < 6; i++) { valid &= strcmp([styleInit getArgumentTypeAtIndex:i], "f") == 0; }
        }
        for (NSString *method in @[@"setup", @"process", @"finishProcessing"]) { valid &= PaletteMethod(cls, method, "i", 2); }
        NSMethodSignature *prepare = PaletteSignature(cls, @"prepareToProcess:", NO);
        valid &= prepare && prepare.numberOfArguments == 3 && strcmp(prepare.methodReturnType, "i") == 0 && strchr("iI", [prepare getArgumentTypeAtIndex:2][0]);
        for (NSString *method in @[@"setInputPixelBuffer:", @"setOutputPixelBuffer:"]) {
            NSMethodSignature *signature = PaletteSignature(cls, method, NO);
            valid &= signature && signature.numberOfArguments == 3 && strcmp(signature.methodReturnType, "v") == 0 && [signature getArgumentTypeAtIndex:2][0] == '^';
        }
        if (!valid) { _status = @{@"ready": @NO, @"reason": @"native ABI differs; no call attempted"}; return self; }
        _commandQueue = [MTLCreateSystemDefaultDevice() newCommandQueue];
        id<PaletteCMIProxy> allocated = [cls alloc];
        _proxy = [allocated initWithOptionalMetalCommandQueue:_commandQueue];
        if (!_proxy) { _status = @{@"ready": @NO, @"reason": @"native proxy initialization returned nil"}; return self; }
        _proxy.maxInputStylesCount = 1;
        double started = CACurrentMediaTime();
        int setup = [_proxy setup];
        int prepareCode = setup == 0 ? [_proxy prepareToProcess:2] : INT_MIN;
        _status = @{@"ready": @(setup == 0 && prepareCode == 0), @"engine": _engine, @"setupCode": @(setup),
            @"prepareCode": @(prepareCode), @"setupSeconds": @(CACurrentMediaTime() - started), @"processingType": @2,
            @"scope": @"Native proxy color-priors branch; not the full sensor/ISP Smart Style pipeline"};
    } @catch (NSException *exception) { _status = @{@"ready": @NO, @"exception": exception.name ?: @"unknown", @"reason": exception.reason ?: @"unknown"}; }
    return self;
}
- (NSDictionary *)status { return _status; }
- (NSData *)colorCubeWithOptions:(NSDictionary<NSString *, NSString *> *)options {
    if (![_status[@"ready"] boolValue] || !_proxy) { return nil; }
    NSDictionary *configuration = PaletteConfiguration(options);
    NSString *cast = PaletteCast(configuration[@"cast"]);
    if (!cast) { return nil; }
    const NSUInteger side = 17, width = 128, height = 40, count = side * side * side;
    CVPixelBufferRef input = PaletteBuffer(width, height);
    CVPixelBufferRef output = PaletteBuffer(width, height);
    if (!input || !output) {
        if (input) { CVPixelBufferRelease(input); }
        if (output) { CVPixelBufferRelease(output); }
        return nil;
    }
    NSData *result = nil;
    @try {
        if (CVPixelBufferLockBaseAddress(input, 0) != kCVReturnSuccess) { return nil; }
        uint8_t *base = CVPixelBufferGetBaseAddress(input);
        size_t stride = CVPixelBufferGetBytesPerRow(input);
        for (NSUInteger i = 0; i < width * height; i++) {
            NSUInteger sample = MIN(i, count - 1);
            uint8_t *pixel = base + (i / width) * stride + (i % width) * 4;
            pixel[0] = PaletteEncodeSRGB((double)(sample / (side * side)) / (side - 1));
            pixel[1] = PaletteEncodeSRGB((double)((sample / side) % side) / (side - 1));
            pixel[2] = PaletteEncodeSRGB((double)(sample % side) / (side - 1));
            pixel[3] = 255;
        }
        CVPixelBufferUnlockBaseAddress(input, 0);
        id<PaletteCMIStyle> allocated = [NSClassFromString(@"CMISmartStyleV1") alloc];
        id style = [allocated initWithCastType:cast castIntensity:[configuration[@"intensity"] floatValue]
            toneBias:[configuration[@"tone"] floatValue] colorBias:[configuration[@"color"] floatValue]];
        if (!style) { return nil; }
        _proxy.inputStyles = @[style];
        _proxy.inputPixelBuffer = input;
        _proxy.outputPixelBuffer = output;
        _proxy.inputMetadata = @{};
        int process = [_proxy process];
        int finish = [_proxy finishProcessing];
        if (process != 0 || finish != 0) { return nil; }
        NSData *samples = PalettePixels(output);
        if (samples.length < count * 4) { return nil; }
        const uint8_t *rgb = samples.bytes;
        NSMutableData *cube = [NSMutableData dataWithLength:count * 4 * sizeof(float)];
        float *rgba = cube.mutableBytes;
        uint8_t low = 255, high = 0;
        for (NSUInteger i = 0; i < count; i++) {
            rgba[i*4] = PaletteDecodeSRGB(rgb[i*4+2]);
            rgba[i*4+1] = PaletteDecodeSRGB(rgb[i*4+1]);
            rgba[i*4+2] = PaletteDecodeSRGB(rgb[i*4]);
            rgba[i*4+3] = 1.0f;
            low = MIN(low, rgb[i*4+1]);
            high = MAX(high, rgb[i*4+1]);
        }
        if (high - low >= 16) { result = cube; }
    } @catch (__unused NSException *exception) {
        result = nil;
    } @finally {
        _proxy.inputPixelBuffer = NULL;
        _proxy.outputPixelBuffer = NULL;
        CVPixelBufferRelease(input);
        CVPixelBufferRelease(output);
    }
    return result;
}
- (NSDictionary *)renderPixelBuffer:(CVPixelBufferRef)input options:(NSDictionary<NSString *, NSString *> *)options {
    NSMutableDictionary *report = [@{@"stage": @"software_renderer_frame", @"configuration": PaletteConfiguration(options), @"initialization": _status} mutableCopy];
    if (![_status[@"ready"] boolValue] || !input) { report[@"result"] = @"not ready"; return @{@"report": report}; }
    if (CVPixelBufferGetPixelFormatType(input) != kCVPixelFormatType_32BGRA || CVPixelBufferGetWidth(input) > 1280 || CVPixelBufferGetHeight(input) > 1280) {
        report[@"result"] = @"requires bounded BGRA input"; return @{@"report": report};
    }
    NSDictionary *configuration = PaletteConfiguration(options);
    NSString *cast = PaletteCast(configuration[@"cast"]);
    if (!cast) { report[@"result"] = @"verified system cast constant unavailable"; return @{@"report": report}; }
    CVPixelBufferRef output = PaletteBuffer(CVPixelBufferGetWidth(input), CVPixelBufferGetHeight(input));
    if (!output) { report[@"result"] = @"output allocation failed"; return @{@"report": report}; }
    CVPixelBufferLockBaseAddress(output, 0);
    uint8_t *base = CVPixelBufferGetBaseAddress(output);
    for (size_t y = 0; y < CVPixelBufferGetHeight(output); y++) {
        uint8_t *row = base + y * CVPixelBufferGetBytesPerRow(output);
        for (size_t x = 0; x < CVPixelBufferGetWidth(output); x++) { row[x*4]=31; row[x*4+1]=73; row[x*4+2]=143; row[x*4+3]=255; }
    }
    CVPixelBufferUnlockBaseAddress(output, 0);
    NSDictionary *answer;
    @try {
        double started = CACurrentMediaTime();
        if ([_engine isEqualToString:@"prior"]) {
            Class generator = NSClassFromString(@"CMISmartStyleCCMPriorGenerator");
            SEL selector = NSSelectorFromString(@"calculatePriorCCMforCast:tone:color:intensity:priorStrength:");
            matrix_float3x3 matrix = ((matrix_float3x3 (*)(id, SEL, NSString *, float, float, float, float))objc_msgSend)
                (generator, selector, cast, [configuration[@"tone"] floatValue], [configuration[@"color"] floatValue], [configuration[@"intensity"] floatValue], 1.0f);
            NSMutableArray *coefficients = [NSMutableArray array];
            for (NSUInteger row=0; row<3; row++) { for (NSUInteger col=0; col<3; col++) {
                float v = matrix.columns[col][row];
                if (!isfinite(v) || fabsf(v) > 32) { @throw [NSException exceptionWithName:@"InvalidNativeMatrix" reason:@"Non-finite or unbounded coefficient" userInfo:nil]; }
                [coefficients addObject:@(v)];
            } }
            report[@"nativeMatrixRows"] = coefficients;
            CIImage *image = [CIImage imageWithCVPixelBuffer:input];
            CIFilter *filter = [CIFilter filterWithName:@"CIColorMatrix"];
            [filter setValue:image forKey:kCIInputImageKey];
            for (NSUInteger row=0; row<3; row++) {
                [filter setValue:[CIVector vectorWithX:matrix.columns[0][row] Y:matrix.columns[1][row] Z:matrix.columns[2][row] W:0]
                    forKey:@[@"inputRVector", @"inputGVector", @"inputBVector"][row]];
            }
            [_context render:filter.outputImage toCVPixelBuffer:output];
            report[@"processCode"] = @0;
            report[@"limitation"] = @"Apple prior CCM plus Core Image, not complete Photographic Styles 2 rendering";
        } else {
            id<PaletteCMIStyle> allocated = [NSClassFromString(@"CMISmartStyleV1") alloc];
            id style = [allocated initWithCastType:cast castIntensity:[configuration[@"intensity"] floatValue]
                toneBias:[configuration[@"tone"] floatValue] colorBias:[configuration[@"color"] floatValue]];
            _proxy.inputStyles = @[style];
            _proxy.inputPixelBuffer = input;
            _proxy.outputPixelBuffer = output;
            _proxy.inputMetadata = @{};
            int process = [_proxy process];
            int finish = [_proxy finishProcessing];
            report[@"processCode"] = @(process); report[@"finishCode"] = @(finish);
            if (process != 0 || finish != 0) { report[@"result"] = @"native renderer rejected input"; CVPixelBufferRelease(output); return @{@"report": report}; }
            report[@"limitation"] = @"Native proxy color-priors branch; scene statistics, semantic adaptation and sensor pipeline equivalence unverified";
        }
        report[@"processingSeconds"] = @(CACurrentMediaTime() - started);
        NSData *original = PalettePixels(input), *rendered = PalettePixels(output);
        if (!original || !rendered || original.length == 0 || original.length != rendered.length) {
            report[@"result"] = @"pixel readback failed"; CVPixelBufferRelease(output); return @{@"report": report};
        }
        NSUInteger changed = 0, sentinel = 0;
        double absolute = 0;
        const uint8_t *a = original.bytes, *b = rendered.bytes;
        for (NSUInteger i=0; i<rendered.length; i+=4) {
            if (b[i]==31 && b[i+1]==73 && b[i+2]==143) { sentinel++; }
            for (NSUInteger c=0; c<3; c++) { int d = abs((int)a[i+c]-(int)b[i+c]); absolute += d; if(d) { changed++; } }
        }
        report[@"inputSHA256"] = PaletteSHA(original); report[@"outputSHA256"] = PaletteSHA(rendered);
        report[@"meanAbsoluteRGBDifference"] = @(absolute / (rendered.length / 4 * 3));
        report[@"changedRGBChannelFraction"] = @((double)changed / (rendered.length / 4 * 3));
        report[@"unwrittenSentinelPixelFraction"] = @((double)sentinel / (rendered.length / 4));
        BOOL wrote = sentinel < rendered.length / 4 / 20;
        report[@"pixelsWritten"] = @(wrote);
        report[@"result"] = wrote ? @"pixels returned; compare controls before claiming style response" : @"output appears unwritten";
        CGImageRef cg = [_context createCGImage:[CIImage imageWithCVPixelBuffer:output] fromRect:CGRectMake(0, 0, CVPixelBufferGetWidth(output), CVPixelBufferGetHeight(output))];
        UIImage *image = cg ? [UIImage imageWithCGImage:cg] : nil;
        if (cg) { CGImageRelease(cg); }
        answer = image && wrote ? @{@"report": report, @"image": image} : @{@"report": report};
    } @catch (NSException *exception) {
        report[@"result"] = @"native exception"; report[@"exception"] = exception.name ?: @"unknown"; report[@"reason"] = exception.reason ?: @"unknown";
        answer = @{@"report": report};
    }
    CVPixelBufferRelease(output);
    return answer;
}
+ (NSDictionary *)syntheticProbe:(NSDictionary<NSString *, NSString *> *)options {
    PaletteSoftwareRenderer *renderer = [[self alloc] initWithConfiguration:options];
    CVPixelBufferRef input = PaletteBuffer(256, 256);
    if (!input) { return @{@"stage": @"software_synthetic_probe", @"result": @"input allocation failed"}; }
    CVPixelBufferLockBaseAddress(input, 0);
    uint8_t *base = CVPixelBufferGetBaseAddress(input);
    for (size_t y=0; y<256; y++) { for (size_t x=0; x<256; x++) {
        uint8_t *pixel = base + y*CVPixelBufferGetBytesPerRow(input) + x*4;
        pixel[0] = (uint8_t)x; pixel[1] = (uint8_t)y; pixel[2] = (uint8_t)((x/32)*31); pixel[3] = 255;
    } }
    CVPixelBufferUnlockBaseAddress(input, 0);
    NSMutableArray *runs = [NSMutableArray array];
    NSString *runID = NSUUID.UUID.UUIDString;
    NSURL *directory = [[[NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject
        URLByAppendingPathComponent:@"SoftwareRendererLab" isDirectory:YES] URLByAppendingPathComponent:runID isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:NULL];
    NSArray *tests = @[@{@"cast":@"Standard", @"tone":@"0", @"color":@"0", @"intensity":@"0"},
        @{@"cast":@"WarmAuthentic", @"tone":@"-0.8", @"color":@"0.8", @"intensity":@"1"},
        @{@"cast":@"Cool", @"tone":@"0.8", @"color":@"-0.8", @"intensity":@"1"},
        @{@"cast":@"StarkBW", @"tone":@"0", @"color":@"0", @"intensity":@"1"}];
    for (NSUInteger i=0; i<tests.count; i++) {
        NSMutableDictionary *configuration = [options mutableCopy]; [configuration addEntriesFromDictionary:tests[i]];
        NSDictionary *result = [renderer renderPixelBuffer:input options:configuration];
        NSMutableDictionary *record = [result[@"report"] mutableCopy];
        UIImage *image = result[@"image"];
        if (image) { NSString *name = [NSString stringWithFormat:@"synthetic-%lu.png", (unsigned long)i];
            [UIImagePNGRepresentation(image) writeToURL:[directory URLByAppendingPathComponent:name] atomically:YES]; record[@"syntheticOutput"] = name; }
        [runs addObject:record];
    }
    CVPixelBufferRelease(input);
    NSDictionary *report = @{@"stage": @"software_synthetic_probe", @"runID": runID, @"engine": PaletteConfiguration(options)[@"engine"],
        @"initialization": renderer.status, @"runs": runs, @"scope": @"Generated 256x256 chart only; no camera, user photos or Photos writes"};
    [[NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:NULL]
        writeToURL:[directory URLByAppendingPathComponent:@"report.json"] atomically:YES];
    return report;
}
@end
