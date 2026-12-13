#import "PaletteNativeBridge.h"
#import <ImageIO/ImageIO.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CommonCrypto/CommonDigest.h>
#import <math.h>
#import <string.h>
#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <stdatomic.h>
#import <QuartzCore/QuartzCore.h>

static NSString *PNISHA(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *text = [NSMutableString string];
    for (NSUInteger i = 0; i < sizeof(digest); i++) [text appendFormat:@"%02x", digest[i]];
    return text;
}

typedef struct { CVPixelBufferRef image; OSStatus status; } PNIDecoded;
static void PNIOutput(void *refcon, void *source, OSStatus status, VTDecodeInfoFlags flags,
                      CVImageBufferRef image, CMTime pts, CMTime duration) {
    PNIDecoded *decoded = refcon;
    decoded->status = status;
    if (image && !decoded->image) decoded->image = CVPixelBufferRetain(image);
}

static NSDictionary *PNIPixelDescription(CVPixelBufferRef image) {
    NSMutableDictionary *result = [@{@"width": @(CVPixelBufferGetWidth(image)),
        @"height": @(CVPixelBufferGetHeight(image)), @"pixelFormat": @(CVPixelBufferGetPixelFormatType(image)),
        @"planeCount": @(CVPixelBufferGetPlaneCount(image))} mutableCopy];
    NSMutableDictionary *color = [NSMutableDictionary dictionary];
    for (NSString *key in @[(id)kCVImageBufferColorPrimariesKey, (id)kCVImageBufferTransferFunctionKey,
                           (id)kCVImageBufferYCbCrMatrixKey]) {
        CFTypeRef value = CVBufferCopyAttachment(image, (__bridge CFStringRef)key, NULL);
        if (value) {
            id object = CFBridgingRelease(value);
            if ([object isKindOfClass:NSString.class] || [object isKindOfClass:NSNumber.class]) color[key] = object;
        }
    }
    result[@"colorAttachments"] = color;
    CVReturn locked = CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    result[@"lockStatus"] = @(locked);
    if (locked == kCVReturnSuccess) {
        NSMutableArray *planes = [NSMutableArray array];
        size_t count = CVPixelBufferGetPlaneCount(image);
        for (size_t plane = 0; plane < MAX(count, 1); plane++) {
            size_t width = count ? CVPixelBufferGetWidthOfPlane(image, plane) : CVPixelBufferGetWidth(image);
            size_t height = count ? CVPixelBufferGetHeightOfPlane(image, plane) : CVPixelBufferGetHeight(image);
            size_t stride = count ? CVPixelBufferGetBytesPerRowOfPlane(image, plane) : CVPixelBufferGetBytesPerRow(image);
            const void *base = count ? CVPixelBufferGetBaseAddressOfPlane(image, plane) : CVPixelBufferGetBaseAddress(image);
            NSMutableDictionary *p = [@{@"width": @(width), @"height": @(height), @"bytesPerRow": @(stride)} mutableCopy];
            if (base && stride && height <= (64 * 1024 * 1024) / stride) {
                // Hash decoder storage only; never write image planes to disk.
                NSData *bytes = [NSData dataWithBytesNoCopy:(void *)base length:height * stride freeWhenDone:NO];
                p[@"storageSHA256"] = PNISHA(bytes);
            }
            [planes addObject:p];
        }
        result[@"planes"] = planes;
        CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    }
    return result;
}

static NSDictionary *PNIDecode(NSDictionary *component, CVPixelBufferRef *output) {
    if (output) *output = NULL;
    NSMutableDictionary *result = [@{@"role": component[@"role"] ?: @"unknown", @"decoded": @NO,
        @"itemID": component[@"itemID"] ?: @0} mutableCopy];
    NSData *hvcc = component[@"hvcC"], *encoded = component[@"encodedSample"];
    if (![hvcc isKindOfClass:NSData.class] || ![encoded isKindOfClass:NSData.class] || hvcc.length < 23 || encoded.length == 0 || encoded.length > 1024 * 1024) {
        result[@"reason"] = @"Invalid bounded HEVC fixture"; return result;
    }
    if (![PNISHA(hvcc) isEqual:component[@"hvcCSHA256"]] || ![PNISHA(encoded) isEqual:component[@"sampleSHA256"]]) {
        result[@"reason"] = @"HEVC component hash mismatch"; return result;
    }
    result[@"sampleSHA256"] = component[@"sampleSHA256"];
    const uint8_t *config = hvcc.bytes;
    int lengthSize = (config[21] & 3) + 1;
    const uint8_t *parameterPointers[64]; size_t parameterSizes[64]; size_t parameterCount = 0;
    NSUInteger cursor = 23;
    BOOL valid = config[0] == 1 && lengthSize != 3;
    for (NSUInteger array = 0; valid && array < config[22]; array++) {
        if (cursor + 3 > hvcc.length) { valid = NO; break; }
        uint8_t type = config[cursor++] & 0x3f;
        NSUInteger nals = ((NSUInteger)config[cursor] << 8) | config[cursor + 1]; cursor += 2;
        for (NSUInteger n = 0; n < nals; n++) {
            if (cursor + 2 > hvcc.length) { valid = NO; break; }
            NSUInteger size = ((NSUInteger)config[cursor] << 8) | config[cursor + 1]; cursor += 2;
            if (!size || size > hvcc.length - cursor) { valid = NO; break; }
            if (type == 32 || type == 33 || type == 34) {
                if (parameterCount == 64) { valid = NO; break; }
                parameterPointers[parameterCount] = config + cursor;
                parameterSizes[parameterCount++] = size;
            }
            cursor += size;
        }
    }
    if (!valid || parameterCount < 3 || cursor != hvcc.length) {
        result[@"reason"] = @"Invalid HEVC parameter arrays"; return result;
    }
    const uint8_t *sampleBytes = encoded.bytes;
    cursor = 0;
    while (cursor < encoded.length) {
        if (encoded.length - cursor < lengthSize) { valid = NO; break; }
        NSUInteger size = 0;
        for (int n = 0; n < lengthSize; n++) size = (size << 8) | sampleBytes[cursor++];
        if (size < 2 || size > encoded.length - cursor) { valid = NO; break; }
        cursor += size;
    }
    if (!valid) { result[@"reason"] = @"Invalid HEVC sample NAL boundaries"; return result; }
    CMVideoFormatDescriptionRef format = NULL;
    CMBlockBufferRef block = NULL;
    CMSampleBufferRef sample = NULL;
    VTDecompressionSessionRef session = NULL;
    PNIDecoded decoded = {NULL, -1};
    OSStatus status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(kCFAllocatorDefault,
        parameterCount, parameterPointers, parameterSizes, lengthSize, NULL, &format);
    result[@"formatStatus"] = @(status);
    if (status == noErr) {
        VTDecompressionOutputCallbackRecord callback = {PNIOutput, &decoded};
        // Let Apple's decoder choose its native output format. Do not request
        // RGB conversion or assign guessed color-space/linear attachments.
        status = VTDecompressionSessionCreate(kCFAllocatorDefault, format, NULL, NULL, &callback, &session);
        result[@"sessionStatus"] = @(status);
    }
    if (status == noErr) {
        status = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, encoded.length,
            kCFAllocatorDefault, NULL, 0, encoded.length, 0, &block);
        if (status == noErr) status = CMBlockBufferReplaceDataBytes(encoded.bytes, block, 0, encoded.length);
        result[@"blockStatus"] = @(status);
    }
    if (status == noErr) {
        size_t size = encoded.length;
        CMSampleTimingInfo timing = {CMTimeMake(1, 30), kCMTimeZero, kCMTimeInvalid};
        status = CMSampleBufferCreateReady(kCFAllocatorDefault, block, format, 1, 1, &timing, 1, &size, &sample);
        result[@"sampleStatus"] = @(status);
    }
    if (status == noErr) {
        VTDecodeInfoFlags flags = 0;
        status = VTDecompressionSessionDecodeFrame(session, sample, 0, NULL, &flags);
        result[@"decodeStatus"] = @(status);
        result[@"finishStatus"] = @(VTDecompressionSessionFinishDelayedFrames(session));
        result[@"waitStatus"] = @(VTDecompressionSessionWaitForAsynchronousFrames(session));
        result[@"callbackStatus"] = @(decoded.status);
        if (status == noErr && decoded.status == noErr && decoded.image) {
            result[@"pixelBuffer"] = PNIPixelDescription(decoded.image);
            BOOL dimensionsMatch = CVPixelBufferGetWidth(decoded.image) == [component[@"width"] unsignedIntegerValue]
                && CVPixelBufferGetHeight(decoded.image) == [component[@"height"] unsignedIntegerValue];
            result[@"dimensionsMatch"] = @(dimensionsMatch);
            result[@"decoded"] = @(dimensionsMatch);
            if (output && dimensionsMatch) *output = CVPixelBufferRetain(decoded.image);
        }
    }
    if (session) { VTDecompressionSessionInvalidate(session); CFRelease(session); }
    if (decoded.image) CVPixelBufferRelease(decoded.image);
    if (sample) CFRelease(sample);
    if (block) CFRelease(block);
    if (format) CFRelease(format);
    return result;
}

static IMP PNIMetalOriginal, PNIEngineOriginal;
static atomic_uint PNIMetalCalls, PNIEngineCalls, PNINativeFailures;
static int PNIMetalTrace(id object, SEL selector) {
    atomic_fetch_add(&PNIMetalCalls, 1);
    int status = ((int (*)(id, SEL))PNIMetalOriginal)(object, selector);
    if (status) atomic_fetch_add(&PNINativeFailures, 1);
    return status;
}
static int PNIEngineTrace(id object, SEL selector) {
    atomic_fetch_add(&PNIEngineCalls, 1);
    int status = ((int (*)(id, SEL))PNIEngineOriginal)(object, selector);
    if (status) atomic_fetch_add(&PNINativeFailures, 1);
    return status;
}
static BOOL PNITraceABI(Method method) {
    if (!method || method_getNumberOfArguments(method) != 2) return NO;
    char type[32]; method_getReturnType(method, type, sizeof(type));
    return strcmp(type, "i") == 0;
}
static CIImage *PNIScaled(CIImage *image, CGRect target) {
    CGRect extent = image.extent;
    if (CGRectIsEmpty(extent) || CGRectIsInfinite(extent)) return nil;
    image = [image imageByApplyingTransform:CGAffineTransformMakeTranslation(-extent.origin.x, -extent.origin.y)];
    return [image imageByApplyingTransform:CGAffineTransformMakeScale(target.size.width / extent.size.width, target.size.height / extent.size.height)];
}

// Native type 5 = learn | apply. Type 13 additionally generates its own target.
// Here the target comes from the separately traced Apple PhotoImaging renderer.
@protocol PNIFullProcessor <NSObject>
+ (id)getDefaultProcessorConfigurationForStreaming;
- (id)initWithOptionalMetalCommandQueue:(id<MTLCommandQueue>)queue;
- (void)setConfiguration:(id)configuration;
- (void)setInputOutput:(id)inputOutput;
- (int)setup;
- (int)prepareToProcess:(unsigned)type;
- (int)process;
- (int)finishProcessing;
@end
@protocol PNIFullInputOutput <NSObject>
- (void)setInputSmartStyle:(id)style;
- (void)setInputUnstyledPixelBuffer:(CVPixelBufferRef)buffer;
- (void)setInputUnstyledThumbnailPixelBuffer:(CVPixelBufferRef)buffer;
- (void)setInputLearningTargetPixelBuffer:(CVPixelBufferRef)buffer;
- (void)setInputLearningTargetThumbnailPixelBuffer:(CVPixelBufferRef)buffer;
- (void)setOutputStyledPixelBuffer:(CVPixelBufferRef)buffer;
@end
@protocol PNINativeCurveConverter <NSObject>
+ (NSData *)globalToneCurveDataFromCaptureMetadata:(NSData *)data error:(out NSError **)error;
@end

static BOOL PNIMethodABI(Class cls, NSString *name, BOOL classMethod, const char *returns, NSArray<NSString *> *arguments) {
    Method method = classMethod ? class_getClassMethod(cls, NSSelectorFromString(name)) : class_getInstanceMethod(cls, NSSelectorFromString(name));
    NSMethodSignature *sig = method ? [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)] : nil;
    if (!sig || sig.numberOfArguments != 2 + arguments.count || strcmp(sig.methodReturnType, returns)) return NO;
    for (NSUInteger i = 0; i < arguments.count; i++) if (strcmp([sig getArgumentTypeAtIndex:i+2], arguments[i].UTF8String)) return NO;
    return YES;
}
static CVPixelBufferRef PNIRGBABuffer(NSData *rgba) {
    if (rgba && rgba.length != 1024 * 768 * 4) return NULL;
    CVPixelBufferRef buffer = NULL;
    NSDictionary *attributes = @{(id)kCVPixelBufferMetalCompatibilityKey:@YES, (id)kCVPixelBufferIOSurfacePropertiesKey:@{}};
    if (CVPixelBufferCreate(NULL, 1024, 768, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)attributes, &buffer)) return NULL;
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, kCVAttachmentMode_ShouldPropagate);
    if (CVPixelBufferLockBaseAddress(buffer, 0)) { CVPixelBufferRelease(buffer); return NULL; }
    const uint8_t *src = rgba.bytes;
    uint8_t *base = CVPixelBufferGetBaseAddress(buffer);
    for (size_t y = 0; y < 768; y++) {
        uint8_t *row = base + y * CVPixelBufferGetBytesPerRow(buffer);
        for (size_t x = 0; x < 1024; x++) {
            if (!src) { memset(row+x*4, 0xa5, 4); continue; }
            size_t i = (y*1024+x)*4;
            row[x*4] = src[i+2]; row[x*4+1] = src[i+1]; row[x*4+2] = src[i]; row[x*4+3] = src[i+3];
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    return buffer;
}
static NSData *PNIReadRGBA(CVPixelBufferRef buffer) {
    if (!buffer || CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly)) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:1024*768*4];
    uint8_t *out = data.mutableBytes;
    const uint8_t *base = CVPixelBufferGetBaseAddress(buffer);
    for (size_t y=0; y<768; y++) {
        const uint8_t *row = base+y*CVPixelBufferGetBytesPerRow(buffer);
        for (size_t x=0; x<1024; x++) {
            size_t i=(y*1024+x)*4;
            out[i]=row[x*4+2]; out[i+1]=row[x*4+1]; out[i+2]=row[x*4]; out[i+3]=row[x*4+3];
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    return data;
}
static BOOL PNISaveRGBA(NSData *data, NSURL *url, CGColorSpaceRef space) {
    if (data.length != 1024*768*4) return NO;
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
    CGImageRef image = CGImageCreate(1024, 768, 8, 32, 4096, space, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big, provider, NULL, false, kCGRenderingIntentDefault);
    CGImageDestinationRef destination = image ? CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL) : NULL;
    if (destination) CGImageDestinationAddImage(destination, image, NULL);
    BOOL saved = destination && CGImageDestinationFinalize(destination);
    if (destination) CFRelease(destination);
    if (image) CGImageRelease(image);
    if (provider) CGDataProviderRelease(provider);
    return saved;
}
static NSDictionary *PNIFullEngine(NSData *source, NSData *target, id style, NSData **rendered) {
    NSMutableDictionary *report = [@{@"verified":@NO, @"processingType":@5,
        @"scope":@"Native bundle learn/apply using an independently rendered Apple target; source primary may already be styled"} mutableCopy];
    CVPixelBufferRef input = NULL, goal = NULL, output = NULL;
    __attribute__((objc_precise_lifetime)) id<PNIFullProcessor> processor = nil;
    @try {
        NSBundle *bundle = [NSBundle bundleWithPath:@"/System/Library/VideoProcessors/SmartStyleV1.bundle"];
        NSError *error = nil;
        if (!bundle || (!bundle.isLoaded && ![bundle loadAndReturnError:&error])) { report[@"reason"] = error.localizedDescription ?: @"Bundle load failed"; return report; }
        Class cls = [bundle classNamed:@"CMISmartStyleProcessorV1"];
        Class ioClass = [bundle classNamed:@"CMISmartStyleProcessorInputOutputV1"];
        BOOL abi = cls && ioClass && [[NSBundle bundleForClass:cls].bundlePath isEqual:bundle.bundlePath];
        abi &= PNIMethodABI(cls, @"getDefaultProcessorConfigurationForStreaming", YES, "@", @[]);
        abi &= PNIMethodABI(cls, @"initWithOptionalMetalCommandQueue:", NO, "@", @[@"@"]);
        for (NSString *name in @[@"setConfiguration:", @"setInputOutput:"]) abi &= PNIMethodABI(cls, name, NO, "v", @[@"@"]);
        for (NSString *name in @[@"setup", @"process", @"finishProcessing"]) abi &= PNIMethodABI(cls, name, NO, "i", @[]);
        abi &= PNIMethodABI(cls, @"prepareToProcess:", NO, "i", @[@"I"]);
        abi &= PNIMethodABI(ioClass, @"setInputSmartStyle:", NO, "v", @[@"@"]);
        for (NSString *name in @[@"setInputUnstyledPixelBuffer:", @"setInputUnstyledThumbnailPixelBuffer:", @"setInputLearningTargetPixelBuffer:", @"setInputLearningTargetThumbnailPixelBuffer:", @"setOutputStyledPixelBuffer:"]) {
            abi &= PNIMethodABI(ioClass, name, NO, "v", @[@(@encode(CVPixelBufferRef))]);
        }
        report[@"abiValidated"] = @(abi);
        if (!abi) { report[@"reason"] = @"Unexpected native bundle input/output ABI"; return report; }
        input = PNIRGBABuffer(source); goal = PNIRGBABuffer(target); output = PNIRGBABuffer(nil);
        if (!input || !goal || !output) { report[@"reason"] = @"Native BGRA buffer allocation failed"; return report; }
        id<MTLCommandQueue> queue = [MTLCreateSystemDefaultDevice() newCommandQueue];
        processor = [(id<PNIFullProcessor>)[cls alloc] initWithOptionalMetalCommandQueue:queue];
        if (!processor || !queue) { report[@"reason"] = @"Native processor initializer failed"; return report; }
        [processor setConfiguration:[(Class<PNIFullProcessor>)cls getDefaultProcessorConfigurationForStreaming]];
        int setup = [processor setup]; report[@"setupStatus"] = @(setup);
        if (setup) return report;
        int prepare = [processor prepareToProcess:5]; report[@"prepareStatus"] = @(prepare);
        if (prepare) return report;
        NSMutableDictionary *flags = [NSMutableDictionary dictionary];
        for (NSString *name in @[@"_shouldGenerateTarget", @"_shouldLearn", @"_shouldApply", @"_shouldIntegrate"]) {
            Ivar ivar = class_getInstanceVariable(cls, name.UTF8String);
            if (!ivar || strcmp(ivar_getTypeEncoding(ivar), "B")) { report[@"reason"] = @"Unknown native processing flag ABI"; return report; }
            const uint8_t *bytes = (const uint8_t *)(__bridge void *)processor;
            flags[name] = @(*(const BOOL *)(bytes + ivar_getOffset(ivar)));
        }
        report[@"nativeFlags"] = flags;
        if ([flags[@"_shouldGenerateTarget"] boolValue] || ![flags[@"_shouldLearn"] boolValue] || ![flags[@"_shouldApply"] boolValue]) {
            report[@"reason"] = @"Native processing type did not select external-target learn/apply"; return report;
        }
        id<PNIFullInputOutput> io = [[ioClass alloc] init];
        [io setInputSmartStyle:style];
        [io setInputUnstyledPixelBuffer:input]; [io setInputUnstyledThumbnailPixelBuffer:input];
        // A supplied thumbnail must exactly match the native engine's size.
        // Passing only the full target invokes Apple's own downscaling branch.
        [io setInputLearningTargetPixelBuffer:goal]; [io setInputLearningTargetThumbnailPixelBuffer:NULL];
        [io setOutputStyledPixelBuffer:output]; [processor setInputOutput:io];
        unsigned before = atomic_load(&PNIEngineCalls);
        int status = [processor process]; report[@"processStatus"] = @(status);
        report[@"engineCalls"] = @(atomic_load(&PNIEngineCalls) - before);
        int finish = [processor finishProcessing]; report[@"finishStatus"] = @(finish);
        NSData *data = PNIReadRGBA(output);
        size_t sentinel = 0; uint8_t minimum = 255, maximum = 0;
        const uint8_t *p = data.bytes;
        for (size_t i=0; i<data.length; i+=4) {
            sentinel += p[i]==0xa5 && p[i+1]==0xa5 && p[i+2]==0xa5 && p[i+3]==0xa5;
            for (size_t c=0; c<3; c++) { minimum=MIN(minimum,p[i+c]); maximum=MAX(maximum,p[i+c]); }
        }
        report[@"sentinelPixels"] = @(sentinel); report[@"minimumRGB"] = @(minimum); report[@"maximumRGB"] = @(maximum);
        report[@"pixelSHA256"] = data ? PNISHA(data) : @"missing";
        BOOL verified = !status && !finish && [report[@"engineCalls"] unsignedIntValue] > 0 && data.length==1024*768*4 && !sentinel && maximum>minimum;
        report[@"verified"] = @(verified);
        if (verified && rendered) *rendered = data;
    } @catch (NSException *exception) {
        report[@"exception"] = exception.name; report[@"reason"] = exception.reason ?: @"Native bundle exception";
    } @finally {
        processor = nil;
        if (input) CVPixelBufferRelease(input);
        if (goal) CVPixelBufferRelease(goal);
        if (output) CVPixelBufferRelease(output);
    }
    return report;
}


// The ABI below was checked against CMImaging in iOS 26.2 (23C55).
@interface NSObject (PaletteStyleDeltaABI)
- (instancetype)initWithOptionalMetalCommandQueue:(id<MTLCommandQueue>)queue useCase:(NSInteger)useCase
                                     processingType:(NSInteger)type optionalExternalMemoryResource:(id)resource;
+ (id)configurationForUseCase:(NSInteger)useCase;
+ (CGSize)coefficientPixelBufferSizeForConfiguration:(id)configuration float16:(BOOL)half;
- (int)setCoefficientsPixelBufferPixelFormat:(OSType)format;
- (int)learnTransformFrom:(CVPixelBufferRef)from to:(CVPixelBufferRef)to
       outputCoefficients:(CVPixelBufferRef)coefficients outputIntegratedCoefficients:(id __autoreleasing *)integrated;
- (int)computeDeltaMapForSourcePixelBuffer:(CVPixelBufferRef)original targetPixelBuffer:(CVPixelBufferRef)styled
                            coefficients:(CVPixelBufferRef)coefficients outputDeltaMapPixelBuffer:(CVPixelBufferRef)delta;
- (int)computeOriginalUnstyledPixelBufferFrom:(CVPixelBufferRef)styled inputDeltaMapPixelBuffer:(CVPixelBufferRef)delta
                inputCoefficientsPixelBuffer:(CVPixelBufferRef)coefficients outputUnstyledPixelBuffer:(CVPixelBufferRef)output;
@end

@interface NSObject (PalettePhotoStyleABI)
+ (NSDictionary *)_reverseImageConfiguration_0_1;
+ (NSDictionary *)_reverseImageConfiguration_0_1_alt;
+ (NSDictionary *)_reverseImageTuningParameters_0_1;
+ (NSDictionary *)_reverseVideoConfiguration_0_10;
+ (NSDictionary *)_reverseVideoConfiguration_0_10_alt;
+ (NSDictionary *)_reverseVideoTuningParameters_0_10;
- (instancetype)initWithConfigurationDictionary:(NSDictionary *)dictionary;
- (CGSize)coefficientTextureSize;
- (CGSize)thumbnailSize;
+ (id)sRGBColorSpace;
+ (id)displayP3ColorSpace;
+ (CIImage *)learnStyleFromInputThumbnail:(CIImage *)input targetThumbnail:(CIImage *)target colorSpace:(id)space
                           configuration:(NSDictionary *)config tuningParameters:(NSDictionary *)tuning error:(NSError **)error;
+ (CIImage *)applyStyle:(CIImage *)coefficients toImage:(CIImage *)input thumbnail:(CIImage *)thumbnail
                 target:(CIImage *)target deltaMap:(CIImage *)delta colorSpace:(id)space configuration:(NSDictionary *)config
       tuningParameters:(NSDictionary *)tuning noiseModel:(id)noise error:(NSError **)error;
@end

// PhotoImaging and NeutrinoCore signatures checked against the device's 23C55 firmware.
@interface NSObject (PalettePhotosReplayABI)
+ (id)sharedFactory;
+ (BOOL)validateNamespace:(NSString *)name;
- (NSString *)defaultNamespace;
- (void)setDefaultNamespace:(NSString *)name;
+ (id)deserializeCompositionFromData:(NSData *)data formatIdentifier:(NSString *)identifier
                      formatVersion:(NSString *)version error:(NSError **)error;
+ (id)newCompositionControllerWithComposition:(id)composition;
+ (id)imageSourceWithURL:(NSURL *)url type:(NSString *)type useEmbeddedPreview:(BOOL)usePreview;
+ (id)videoSourceWithURL:(NSURL *)url;
+ (id)livePhotoSourceWithPhotoSource:(id)photo videoSource:(id)video;
+ (id)imageRenderRequestWithComposition:(id)composition fitInSize:(CGSize)size wideGamut:(BOOL)wideGamut;
+ (CGImageRef)newCGImageFromImageBuffer:(id)buffer CF_RETURNS_RETAINED;
- (void)setSource:(id)source mediaType:(NSInteger)mediaType;
- (id)composition;
- (id)submitGenericSynchronous:(NSError **)error;
- (id)buffer;
- (id)result:(NSError **)error;
- (void)setEnableHDR:(BOOL)hdr;
- (void)exportImageToURL:(NSURL *)url composition:(id)composition options:(id)options
                completion:(void (^)(id response))completion;
@end

typedef CIImage *(*PNIReverseApplyIMP)(id, SEL, CIImage *, CIImage *, CIImage *, CIImage *, CIImage *,
                                      id, NSDictionary *, NSDictionary *, id, NSError **);
static PNIReverseApplyIMP PNIOriginalReverseApply;
static NSMutableDictionary *PNIActiveReverseTrace;
static NSDictionary<NSString *, NSDictionary *> *PNIFilterTraceHooks;

static NSDictionary<NSString *, NSString *> *PNITraceFilters(void) {
    return @{@"PISemanticStyleFilter":@"semantic",
             @"NUHDRApplyToneMapFilter":@"tone-map",
             @"NUHDRApplyGainMapFilter":@"gain-map",
             @"NUToneTransferFilter":@"tone-transfer"};
}

static CIImage *PNIFilterOutputTrace(CIFilter *filter, SEL selector) {
    NSDictionary *hook = nil;
    @synchronized (PaletteNativeInputProbe.class) {
        for (Class type = object_getClass(filter); type && !hook; type = class_getSuperclass(type)) {
            hook = PNIFilterTraceHooks[NSStringFromClass(type)];
        }
    }
    if (!hook) return nil;
    IMP original = (IMP)[hook[@"implementation"] pointerValue];
    NSString *tag = hook[@"tag"];
    CIImage *input = [filter.inputKeys containsObject:kCIInputImageKey] ? [filter valueForKey:kCIInputImageKey] : nil;
    BOOL semantic = [tag isEqual:@"semantic"];
    BOOL identity = NO;
    if (semantic && input) {
        @synchronized (PaletteNativeInputProbe.class) {
            identity = [PNIActiveReverseTrace[@"semanticIdentity"] boolValue];
        }
    }
    CIImage *output = identity ? input : ((CIImage *(*)(id, SEL))original)(filter, selector);
    if (!input || !output) return output;
    @synchronized (PaletteNativeInputProbe.class) {
        NSMutableDictionary *trace = PNIActiveReverseTrace;
        NSMutableDictionary *filters = trace[@"filters"];
        NSMutableDictionary *stage = filters[tag] ?: [NSMutableDictionary dictionary];
        NSUInteger calls = [stage[@"calls"] unsignedIntegerValue];
        stage[@"calls"] = @(calls + 1);
        filters[tag] = stage;
        NSString *outName = [NSString stringWithFormat:@"%@-output.png", tag];
        if (trace && !trace[outName] && (semantic ||
            (input.extent.size.width >= 512 && input.extent.size.height >= 512))) {
            trace[[NSString stringWithFormat:@"%@-input.png", tag]] = input;
            trace[outName] = output;
            stage[@"inputSize"] = @[@(input.extent.size.width), @(input.extent.size.height)];
            if (semantic) {
                stage[@"identityApplied"] = @(identity);
                for (NSString *key in @[@"inputCast", @"inputIntensity", @"inputToneBias", @"inputColorBias",
                                        @"brightnessValue", @"baseGain", @"inputBaselineExposure",
                                        @"inputSRLCurveParameter", @"faceBasedGlobalExposureBoostRatio"]) {
                    if (![filter respondsToSelector:NSSelectorFromString(key)]) continue;
                    id value = [filter valueForKey:key];
                    if ([value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSString.class]) stage[key] = value;
                }
            }
        }
    }
    return output;
}

static CIImage *PNIReverseApplyTrace(id object, SEL selector, CIImage *coefficients, CIImage *input,
                                    CIImage *thumbnail, CIImage *target, CIImage *delta, id space,
                                    NSDictionary *config, NSDictionary *tuning, id noise, NSError **error) {
    CIImage *output = PNIOriginalReverseApply(object, selector, coefficients, input, thumbnail,
                                              target, delta, space, config, tuning, noise, error);
    if (!target && output) {
        @synchronized (PaletteNativeInputProbe.class) {
            NSMutableDictionary *trace = PNIActiveReverseTrace;
            NSUInteger calls = [trace[@"calls"] unsignedIntegerValue];
            trace[@"calls"] = @(calls + 1);
            if (trace && input && calls > 0) {
                trace[@"reverse-last-input.png"] = input;
                trace[@"reverse-last-output.png"] = output;
                trace[@"reverse-last-thumbnail.png"] = thumbnail;
                trace[@"reverse-last-delta.png"] = delta;
                trace[@"lastInputSize"] = @[@(input.extent.size.width), @(input.extent.size.height)];
            }
            if (trace && !trace[@"reverse-output.png"] && input) {
                trace[@"reverse-input.png"] = input;
                trace[@"reverse-thumbnail.png"] = thumbnail;
                trace[@"reverse-delta.png"] = delta;
                trace[@"reverse-output.png"] = output;
                trace[@"colorSpace"] = [space description] ?: @"";
                trace[@"inputSize"] = @[@(input.extent.size.width), @(input.extent.size.height)];
            }
        }
    }
    return output;
}

static id PNITracePreview(id request, NSError **error, NSMutableDictionary *trace) {
    Class processor = NSClassFromString(@"_NUStyleTransferApplyProcessor");
    SEL selector = @selector(applyStyle:toImage:thumbnail:target:deltaMap:colorSpace:configuration:tuningParameters:noiseModel:error:);
    Method method = class_getClassMethod(processor, selector);
    char resultType[8] = {0};
    if (method) method_getReturnType(method, resultType, sizeof(resultType));
    BOOL traceActive = NO;
    if (method && resultType[0] == '@' && method_getNumberOfArguments(method) == 12) {
        @synchronized (PaletteNativeInputProbe.class) {
            if (!PNIActiveReverseTrace) {
                PNIOriginalReverseApply = (PNIReverseApplyIMP)method_getImplementation(method);
                PNIActiveReverseTrace = trace;
                method_setImplementation(method, (IMP)PNIReverseApplyTrace);
                NSDictionary *candidates = PNITraceFilters();
                NSMutableDictionary *hooks = [NSMutableDictionary dictionary];
                for (NSString *name in candidates) {
                    Class filter = NSClassFromString(name);
                    Method output = class_getInstanceMethod(filter, @selector(outputImage));
                    char type[8] = {0};
                    if (output) method_getReturnType(output, type, sizeof(type));
                    if (!output || type[0] != '@' || method_getNumberOfArguments(output) != 2) continue;
                    IMP implementation = method_getImplementation(output);
                    hooks[name] = @{@"method":[NSValue valueWithPointer:output],
                                    @"implementation":[NSValue valueWithPointer:(const void *)implementation],
                                    @"tag":candidates[name]};
                }
                PNIFilterTraceHooks = [hooks copy];
                trace[@"filters"] = [NSMutableDictionary dictionary];
                trace[@"filterHooks"] = hooks.allKeys;
                for (NSDictionary *hook in hooks.allValues) {
                    method_setImplementation([hook[@"method"] pointerValue], (IMP)PNIFilterOutputTrace);
                }
                traceActive = YES;
            }
        }
    }
    trace[@"attached"] = @(traceActive);
    @try {
        return [request submitGenericSynchronous:error];
    } @finally {
        if (traceActive) {
            @synchronized (PaletteNativeInputProbe.class) {
                method_setImplementation(method, (IMP)PNIOriginalReverseApply);
                for (NSDictionary *hook in PNIFilterTraceHooks.allValues) {
                    method_setImplementation([hook[@"method"] pointerValue], (IMP)[hook[@"implementation"] pointerValue]);
                }
                PNIActiveReverseTrace = nil;
            }
        }
    }
}

static void PNIWriteReverseTrace(NSMutableDictionary *trace, NSURL *directory) {
    if (![trace[@"calls"] unsignedIntegerValue] && ![trace[@"filters"] count]) return;
    CIContext *context = [CIContext contextWithOptions:@{kCIContextCacheIntermediates:@NO}];
    CGColorSpaceRef sRGB = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    NSMutableArray *written = [NSMutableArray array];
    NSMutableArray *names = [@[@"reverse-input.png", @"reverse-thumbnail.png", @"reverse-delta.png", @"reverse-output.png",
                              @"reverse-last-input.png", @"reverse-last-output.png",
                              @"reverse-last-thumbnail.png", @"reverse-last-delta.png"] mutableCopy];
    for (NSString *tag in PNITraceFilters().allValues) {
        [names addObject:[NSString stringWithFormat:@"%@-input.png", tag]];
        [names addObject:[NSString stringWithFormat:@"%@-output.png", tag]];
    }
    for (NSString *name in names) {
        CIImage *image = trace[name];
        [trace removeObjectForKey:name];
        if (!sRGB || !image) continue;
        CGRect extent = image.extent;
        if (CGRectIsInfinite(extent) || CGRectIsEmpty(extent)) continue;
        CGFloat scale = MIN(1, 1280 / MAX(extent.size.width, extent.size.height));
        CGRect frame = CGRectMake(0, 0, round(extent.size.width * scale), round(extent.size.height * scale));
        CIImage *scaled = [PNIScaled(image, frame) imageByCroppingToRect:frame];
        NSData *data = [context PNGRepresentationOfImage:scaled format:kCIFormatRGBA8 colorSpace:sRGB options:@{}];
        if ([data writeToURL:[directory URLByAppendingPathComponent:name] options:NSDataWritingAtomic error:NULL])
            [written addObject:name];
    }
    trace[@"images"] = written;
    if (sRGB) CGColorSpaceRelease(sRGB);
}

static NSDictionary *PNIPhotosReplay(NSURL *directory, NSURL *cover, BOOL live, BOOL hdr, BOOL semanticIdentity) {
    static void *framework;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        framework = dlopen("/System/Library/PrivateFrameworks/PhotoImaging.framework/PhotoImaging", RTLD_LAZY | RTLD_LOCAL);
    });
    Class serializer = NSClassFromString(@"PICompositionSerializer");
    Class helper = NSClassFromString(@"PIPhotoEditHelper");
    Class exporterClass = NSClassFromString(@"PICompositionExporter");
    Class optionsClass = NSClassFromString(@"PICompositionExporterImageOptions");
    Class factoryClass = NSClassFromString(@"NUFactory");
    Class identifierClass = NSClassFromString(@"NUIdentifier");
    if (!framework || ![serializer respondsToSelector:@selector(deserializeCompositionFromData:formatIdentifier:formatVersion:error:)] ||
        ![helper respondsToSelector:@selector(newCompositionControllerWithComposition:)] ||
        ![helper respondsToSelector:@selector(imageSourceWithURL:type:useEmbeddedPreview:)] ||
        ![exporterClass instancesRespondToSelector:@selector(exportImageToURL:composition:options:completion:)] ||
        ![optionsClass instancesRespondToSelector:@selector(setEnableHDR:)])
        return @{@"reason": @"Photos composition or exporter unavailable"};

    NSError *error = nil;
    NSData *container = [NSData dataWithContentsOfURL:[directory URLByAppendingPathComponent:@"adjustment.data"]
                                             options:NSDataReadingMappedIfSafe error:&error];
    if (container.length == 0 || container.length > 64 * 1024)
        return @{@"reason": error.localizedDescription ?: @"Unexpected adjustment record size"};
    id record = [NSPropertyListSerialization propertyListWithData:container options:NSPropertyListImmutable format:NULL error:&error];
    if (![record isKindOfClass:NSDictionary.class] ||
        ![record[@"adjustmentEditorBundleID"] isEqual:@"com.apple.mobileslideshow"] ||
        ![record[@"adjustmentFormatIdentifier"] isEqual:@"com.apple.photo"] ||
        ![record[@"adjustmentFormatVersion"] isKindOfClass:NSString.class] ||
        ![record[@"adjustmentData"] isKindOfClass:NSData.class])
        return @{@"reason": error.localizedDescription ?: @"Expected an Apple Photos adjustment"};

    if (![factoryClass respondsToSelector:@selector(sharedFactory)] ||
        ![identifierClass respondsToSelector:@selector(validateNamespace:)])
        return @{@"reason": @"Photos factory validation unavailable"};
    id factory = [factoryClass sharedFactory];
    if (![factory respondsToSelector:@selector(defaultNamespace)] ||
        ![factory respondsToSelector:@selector(setDefaultNamespace:)])
        return @{@"reason": @"Photos factory namespace unavailable"};
    NSString *currentNamespace = [factory defaultNamespace];
    BOOL adjustedNamespace = !currentNamespace.length || ![identifierClass validateNamespace:currentNamespace];
    if (adjustedNamespace) {
        // Sideloadly may append a component beginning with a digit. Keep the app's
        // own namespace for schema registration, and keep the OS assertion enabled.
        NSString *labNamespace = @"local.palettecamera.a16lab";
        if (![identifierClass validateNamespace:labNamespace])
            return @{@"reason": @"The Photos runtime rejected the lab namespace"};
        [factory setDefaultNamespace:labNamespace];
    }

    id composition = [serializer deserializeCompositionFromData:record[@"adjustmentData"]
        formatIdentifier:record[@"adjustmentFormatIdentifier"] formatVersion:record[@"adjustmentFormatVersion"] error:&error];
    if (!composition) return @{@"reason": error.localizedDescription ?: @"Photos could not read the composition"};
    id controller = [helper newCompositionControllerWithComposition:composition];
    id source = [helper imageSourceWithURL:cover type:@"public.heic" useEmbeddedPreview:NO];
    if (live && source) {
        if (![helper respondsToSelector:@selector(videoSourceWithURL:)] ||
            ![helper respondsToSelector:@selector(livePhotoSourceWithPhotoSource:videoSource:)])
            return @{@"reason": @"Photos Live source methods unavailable"};
        id video = [helper videoSourceWithURL:[directory URLByAppendingPathComponent:@"original.mov"]];
        source = video ? [helper livePhotoSourceWithPhotoSource:source videoSource:video] : nil;
    }
    if (!source || ![controller respondsToSelector:@selector(setSource:mediaType:)] ||
        ![controller respondsToSelector:@selector(composition)])
        return @{@"reason": @"Photos could not create the source or controller"};
    // NUSchema on 23C55 maps Image to 1 and LivePhoto to 3.
    [controller setSource:source mediaType:live ? 3 : 1];
    composition = [controller composition];
    if (!composition) return @{@"reason": @"Photos could not bind the source"};

    NSMutableDictionary *result = [@{@"source":live ? @"live" : @"still", @"hdr":@(hdr),
                                     @"factoryNamespaceAdjusted":@(adjustedNamespace)} mutableCopy];
    if ([helper respondsToSelector:@selector(imageRenderRequestWithComposition:fitInSize:wideGamut:)] &&
        [helper respondsToSelector:@selector(newCGImageFromImageBuffer:)]) {
        id request = [helper imageRenderRequestWithComposition:composition fitInSize:CGSizeMake(1280, 1280) wideGamut:YES];
        NSError *previewError = nil;
        NSMutableDictionary *trace = [@{@"semanticIdentity":@(semanticIdentity)} mutableCopy];
        id output = [request respondsToSelector:@selector(submitGenericSynchronous:)]
            ? PNITracePreview(request, &previewError, trace) : nil;
        PNIWriteReverseTrace(trace, directory);
        result[@"reverseTrace"] = trace;
        id buffer = [output respondsToSelector:@selector(buffer)] ? [output buffer] : nil;
        CGImageRef rendered = buffer ? [helper newCGImageFromImageBuffer:buffer] : NULL;
        if (request) result[@"previewRequestClass"] = NSStringFromClass([request class]);
        if (output) result[@"previewResultClass"] = NSStringFromClass([output class]);
        if (rendered) {
            NSURL *url = [directory URLByAppendingPathComponent:@"preview.png"];
            CGImageDestinationRef destination = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL);
            if (destination) {
                CGImageDestinationAddImage(destination, rendered, NULL);
                result[@"previewWritten"] = @(CGImageDestinationFinalize(destination));
                CFRelease(destination);
            }
            CGImageRelease(rendered);
        }
        if (![result[@"previewWritten"] boolValue])
            result[@"previewReason"] = previewError.localizedDescription ?: @"No preview image was exported";
    }

    id options = [[optionsClass alloc] init];
    [options setEnableHDR:hdr];
    id exporter = [[exporterClass alloc] init];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block id response;
    [exporter exportImageToURL:[directory URLByAppendingPathComponent:@"replayed.heic"]
        composition:composition options:options completion:^(id value) {
            response = value;
            dispatch_semaphore_signal(done);
        }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC))) {
        result[@"exportReason"] = @"Photos exporter did not complete";
    } else {
        NSError *exportError = nil;
        id output = [response respondsToSelector:@selector(result:)] ? [response result:&exportError] : nil;
        if (output) result[@"exportResult"] = NSStringFromClass([output class]);
        else result[@"exportReason"] = exportError.localizedDescription ?: @"No Photos export result";
    }
    return result;
}

static NSMutableData *PNIComponents(CIContext *context, CIImage *image, CGSize size, CGColorSpaceRef space) {
    size_t w = size.width, h = size.height;
    CGRect rect = (CGRect){CGPointZero, size};
    NSMutableData *data = [NSMutableData dataWithLength:w*h*8];
    [context render:PNIScaled(image, rect) toBitmap:data.mutableBytes rowBytes:w*8 bounds:rect
             format:kCIFormatRGBA16 colorSpace:space];
    return data;
}

static NSData *PNICaptureLightMapPreview(CIContext *context, NSData *pixels, CGSize size, CGColorSpaceRef space) {
    const CGFloat gridSide = 32;
    CIImage *image = [CIImage imageWithBitmapData:pixels bytesPerRow:(size_t)size.width*8 size:size
                                        format:kCIFormatRGBA16 colorSpace:space];
    CIImage *scaled = [image imageByApplyingFilter:@"CILanczosScaleTransform" withInputParameters:@{
        kCIInputScaleKey:@(gridSide / size.height), @"inputAspectRatio":@(size.height / size.width)
    }];
    if (!scaled || fabs(scaled.extent.size.width - gridSide) > 0.01 ||
                   fabs(scaled.extent.size.height - gridSide) > 0.01) return nil;
    scaled = [scaled imageByApplyingTransform:CGAffineTransformMakeTranslation(-scaled.extent.origin.x, -scaled.extent.origin.y)];
    scaled = [scaled imageByCroppingToRect:CGRectMake(0, 0, gridSide, gridSide)];
    CGColorSpaceRef sRGB = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!sRGB) return nil;
    @try {
        return [context PNGRepresentationOfImage:scaled format:kCIFormatRGBA8 colorSpace:sRGB options:@{}];
    } @finally {
        CGColorSpaceRelease(sRGB);
    }
}

static CIImage *PNIResidualMap(CIContext *context, CIImage *source, CIImage *predicted,
                               CGRect bounds, CGColorSpaceRef display, CGColorSpaceRef linear,
                               NSData **lightMapPreview) {
    CGFloat scale = MIN(1.0, 1280.0 / MAX(bounds.size.width, bounds.size.height));
    CGSize size = CGSizeMake(round(bounds.size.width*scale), round(bounds.size.height*scale));
    NSMutableData *base = PNIComponents(context, source, size, display);
    NSData *other = PNIComponents(context, predicted, size, display);
    if (lightMapPreview) {
        @try {
            *lightMapPreview = PNICaptureLightMapPreview(context, base, size, display);
        } @catch (NSException *exception) {
            *lightMapPreview = nil;
        }
    }
    uint16_t *output = base.mutableBytes;
    const uint16_t *prediction = other.bytes;
    for (size_t p = 0; p < base.length / sizeof(uint16_t); p += 4) {
        for (size_t c = p; c < p+3; ++c)
            output[c] = (uint16_t)((65536 + (int32_t)output[c] - (int32_t)prediction[c]) / 2);
        output[p+3] = UINT16_MAX;
    }
    CIImage *map = [CIImage imageWithBitmapData:base bytesPerRow:(size_t)size.width*8 size:size
                                        format:kCIFormatRGBA16 colorSpace:linear];
    return PNIScaled(map, bounds);
}

static double PNIComparisonError(NSData *left, NSData *right) {
    const uint16_t *a = left.bytes, *b = right.bytes;
    double error = 0;
    size_t count = left.length / sizeof(uint16_t);
    for (size_t p=0; p<count; p+=4)
        for (size_t c=p; c<p+3; ++c) error += abs((int)a[c] - (int)b[c]);
    return error / (count*0.75*257.0);
}

// Compare and export exactly the coefficient texture layout that Photos reads from HEIF field 1.
static NSDictionary *PNIPhotoReverse(NSDictionary *inputs) {
    static void *framework;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        framework = dlopen("/System/Library/PrivateFrameworks/NeutrinoCore.framework/NeutrinoCore", RTLD_LAZY | RTLD_LOCAL);
    });
    Class node = NSClassFromString(@"NUStyleTransferReverseNode");
    Class descriptor = NSClassFromString(@"_NUStyleEngineConfiguration");
    Class spaces = NSClassFromString(@"NUColorSpace");
    Class learner = NSClassFromString(@"_NUStyleTransferLearnProcessor");
    Class apply = NSClassFromString(@"_NUStyleTransferApplyProcessor");
    if (!framework || ![node respondsToSelector:@selector(_reverseImageConfiguration_0_1)] ||
        ![node respondsToSelector:@selector(_reverseImageConfiguration_0_1_alt)] ||
        ![node respondsToSelector:@selector(_reverseImageTuningParameters_0_1)] ||
        ![descriptor instancesRespondToSelector:@selector(initWithConfigurationDictionary:)] ||
        ![descriptor instancesRespondToSelector:@selector(coefficientTextureSize)] ||
        ![descriptor instancesRespondToSelector:@selector(thumbnailSize)] ||
        ![spaces respondsToSelector:@selector(sRGBColorSpace)] ||
        ![learner respondsToSelector:@selector(learnStyleFromInputThumbnail:targetThumbnail:colorSpace:configuration:tuningParameters:error:)] ||
        ![apply respondsToSelector:@selector(applyStyle:toImage:thumbnail:target:deltaMap:colorSpace:configuration:tuningParameters:noiseModel:error:)])
        return @{@"reason":@"Photos still processing interfaces unavailable"};
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    @try {
        BOOL capture = [inputs[@"capture"] boolValue];
        BOOL video = [inputs[@"experiment"] isEqual:@"photosVideoReverse16"];
        BOOL frame = video && [inputs[@"cameraFrame"] boolValue];
        NSMutableDictionary *images = [NSMutableDictionary dictionary];
        NSArray *roles = (capture || frame) ? @[@"originalImage", @"styledImage"] :
            @[@"originalImage", @"styledImage", @"referenceThumbnail", @"encodedDelta"];
        for (NSString *role in roles) {
            if (frame && [inputs[role] isKindOfClass:CIImage.class]) {
                images[role] = inputs[role];
                continue;
            }
            NSData *data = inputs[role];
            if (![data isKindOfClass:NSData.class] || data.length == 0) return @{@"reason":@"Missing photo component", @"role":role};
            CIImage *image = [CIImage imageWithData:data options:@{kCIImageApplyOrientationProperty:@YES}];
            CGFloat edgeLimit = capture && inputs[@"storedCoefficients"] ? 16384 : 8192;
            if (!image || CGRectIsEmpty(image.extent) || image.extent.size.width > edgeLimit ||
                image.extent.size.height > edgeLimit || image.extent.size.width * image.extent.size.height > 68000000)
                return @{@"reason":@"Invalid photo component", @"role":role};
            images[role] = image;
        }
        CIImage *original = images[@"originalImage"], *styled = images[@"styledImage"];
        CGRect bounds = styled.extent;
        if (!CGRectEqualToRect(original.extent, bounds)) return @{@"reason":@"Original and styled extents differ"};
        int orientation = [inputs[@"orientation"] intValue];
        if (capture) {
            CGSize size = [inputs[@"mapSize"] CGSizeValue];
            if (orientation >= 5) size = CGSizeMake(size.height, size.width);
            if (size.width < 2 || size.height < 2 || size.width > 8192 || size.height > 8192 ||
                fabs(size.width / size.height - bounds.size.width / bounds.size.height) > 0.003)
                return @{@"reason":@"Delta map and encoded primary orientations differ"};
            bounds = (CGRect){CGPointZero, size};
            original = PNIScaled(original, bounds);
            styled = PNIScaled(styled, bounds);
        }
        NSMutableDictionary *config = [(bounds.size.height > bounds.size.width ? [node _reverseImageConfiguration_0_1_alt] :
            [node _reverseImageConfiguration_0_1]) mutableCopy];
        NSDictionary *tuning = [node _reverseImageTuningParameters_0_1];
        if (video) {
            if (![node respondsToSelector:@selector(_reverseVideoConfiguration_0_10)] ||
                ![node respondsToSelector:@selector(_reverseVideoConfiguration_0_10_alt)] ||
                ![node respondsToSelector:@selector(_reverseVideoTuningParameters_0_10)])
                return @{@"reason":@"Video reversal configuration unavailable"};
            config = [(bounds.size.height > bounds.size.width ? [node _reverseVideoConfiguration_0_10_alt] :
                       [node _reverseVideoConfiguration_0_10]) mutableCopy];
            tuning = [node _reverseVideoTuningParameters_0_10];
        }
        config[@"useFloat16"] = @YES;
        id description = [[descriptor alloc] initWithConfigurationDictionary:config];
        CGSize grid = [description coefficientTextureSize], thumb = [description thumbnailSize];
        result[@"grid"] = @[@(grid.width), @(grid.height)];
        result[@"thumbnailSize"] = @[@(thumb.width), @(thumb.height)];
        NSData *existing = inputs[@"storedCoefficients"];
        if (!description || !tuning || grid.width < 1 || grid.height < 1 || grid.width > 1024 || grid.height > 1024 ||
            thumb.width < 1 || thumb.height < 1 || thumb.width > 2048 || thumb.height > 2048 ||
            (!capture && !(video && [inputs[@"learn"] boolValue]) &&
             (![existing isKindOfClass:NSData.class] || existing.length != (size_t)grid.width * (size_t)grid.height * 2))) {
            result[@"reason"] = @"Stored coefficient length and Photos configuration must match";
            return result;
        }
        CGColorSpaceRef linear = CGColorSpaceCreateWithName(kCGColorSpaceLinearDisplayP3);
        CGColorSpaceRef rgb = CGColorSpaceCreateWithName(capture ? kCGColorSpaceDisplayP3 : kCGColorSpaceSRGB);
        @try {
            static CIContext *filmContext;
            static dispatch_once_t filmOnce;
            if (frame) dispatch_once(&filmOnce, ^{
                filmContext = [CIContext contextWithMTLDevice:MTLCreateSystemDefaultDevice() options:@{kCIContextCacheIntermediates:@NO}];
            });
            CIContext *context = frame ? filmContext : [CIContext contextWithMTLDevice:MTLCreateSystemDefaultDevice()
                options:capture ? @{kCIContextWorkingColorSpace:(__bridge id)linear, kCIContextCacheIntermediates:@NO} : @{}];
            id space = capture ? [spaces displayP3ColorSpace] : [spaces sRGBColorSpace];
            CGRect small = (CGRect){CGPointZero, thumb};
            CIImage *thumbStyled = PNIScaled(styled, small), *thumbOriginal = PNIScaled(original, small);
            CIImage *reference = capture || frame ? thumbStyled : PNIScaled(images[@"referenceThumbnail"], small);
            CIImage *delta;
            if (capture || frame) {
                float gray[4] = {0.5f, 0.5f, 0.5f, 1.0f};
                CIImage *pixel = [CIImage imageWithBitmapData:[NSData dataWithBytes:gray length:sizeof(gray)]
                    bytesPerRow:sizeof(gray) size:CGSizeMake(1,1) format:kCIFormatRGBAf colorSpace:linear];
                delta = [[pixel imageByClampingToExtent] imageByCroppingToRect:bounds];
            } else {
                delta = PNIScaled(images[@"encodedDelta"], bounds);
            }
            NSError *error = nil;
            NSData *coefficients = existing;
            if (capture && existing) {
                if (![existing isKindOfClass:NSData.class] || existing.length != (size_t)grid.width*(size_t)grid.height*2)
                    return @{@"reason":@"Unexpected neutral coefficient dimensions"};
                result[@"exportCoefficients"] = existing;
            } else if ([inputs[@"learn"] boolValue]) {
                CIImage *learned = [learner learnStyleFromInputThumbnail:thumbStyled targetThumbnail:thumbOriginal
                    colorSpace:space configuration:config tuningParameters:tuning error:&error];
                if (!learned || !CGSizeEqualToSize(learned.extent.size, grid)) {
                    result[@"reason"] = error.localizedDescription ?: @"Photos coefficient learning failed"; return result;
                }
                size_t componentSize = frame ? sizeof(float) : 2;
                NSMutableData *data = [NSMutableData dataWithLength:(size_t)grid.width * (size_t)grid.height * componentSize];
                CIRenderDestination *destination = [[CIRenderDestination alloc] initWithBitmapData:data.mutableBytes
                    width:(size_t)grid.width height:(size_t)grid.height bytesPerRow:(size_t)grid.width * componentSize
                    format:(frame ? kCIFormatRf : kCIFormatRh)];
                destination.colorSpace = nil;
                destination.flipped = YES;
                CIRenderTask *task = [context startTaskToRender:learned toDestination:destination error:&error];
                if (!task || ![task waitUntilCompletedAndReturnError:&error]) {
                    result[@"reason"] = error.localizedDescription ?: @"Photos coefficient render failed"; return result;
                }
                result[@"exportCoefficients"] = data;
                if (frame) {
                    if (data.length != 2304) return @{@"reason":@"Unexpected video coefficient grid"};
                    const float *values = data.bytes;
                    for (size_t i = 0; i < data.length/sizeof(float); i++)
                        if (!isfinite(values[i])) return @{@"reason":@"Invalid video coefficients"};
                    return result;
                }
                coefficients = data;
            }
            CIImage *texture = [CIImage imageWithBitmapData:coefficients bytesPerRow:(size_t)grid.width * 2
                size:grid format:kCIFormatRh colorSpace:nil];
            CIImage *restored = [apply applyStyle:texture toImage:styled thumbnail:reference target:nil deltaMap:delta
                colorSpace:space configuration:config tuningParameters:tuning noiseModel:nil error:&error];
            if (!restored) { result[@"reason"] = error.localizedDescription ?: @"Photos reverse returned no image"; return result; }
            if (capture) {
                // The reverse kernel adds twice the centered residual to perceptual RGB.
                NSData * __autoreleasing lightMapPreview = nil;
                CIImage *map = PNIResidualMap(context, original, [restored imageByCroppingToRect:bounds], bounds, rgb, linear,
                    [inputs[@"includeLightMapPreview"] boolValue] ? &lightMapPreview : NULL);
                if (orientation > 1) {
                    int inverse = orientation == 6 ? 8 : (orientation == 8 ? 6 : orientation);
                    map = [map imageByApplyingOrientation:inverse];
                }
                NSData *encoded = [context HEIF10RepresentationOfImage:map colorSpace:linear
                    options:@{(__bridge NSString *)kCGImageDestinationLossyCompressionQuality:@0.98} error:&error];
                if (!encoded) { result[@"reason"] = error.localizedDescription ?: @"10-bit delta encoding failed"; return result; }
                CIImage *readback = [CIImage imageWithData:encoded options:@{kCIImageApplyOrientationProperty:@NO}];
                if (readback && orientation > 1) readback = [readback imageByApplyingOrientation:orientation];
                if (!readback) { result[@"reason"] = @"Cannot decode newly encoded delta"; return result; }
                CIImage *check = [apply applyStyle:texture toImage:styled thumbnail:reference target:nil
                    deltaMap:PNIScaled(readback, bounds) colorSpace:space configuration:config tuningParameters:tuning
                    noiseModel:nil error:&error];
                if (!check) { result[@"reason"] = @"Cannot verify stored delta against this exposure"; return result; }
                CGSize checkSize = CGSizeMake(96, MAX(1, round(96*bounds.size.height/bounds.size.width)));
                NSData *referenceRGB = PNIComponents(context, original, checkSize, rgb);
                double before = PNIComparisonError(referenceRGB, PNIComponents(context, styled, checkSize, rgb));
                double after = PNIComparisonError(referenceRGB, PNIComponents(context, [check imageByCroppingToRect:bounds], checkSize, rgb));
                result[@"sourceErrorRGB8"] = @(before);
                result[@"reversalErrorRGB8"] = @(after);
                if (after > before+1.0 || after > 8.0) {
                    result[@"reason"] = @"Encoded reversal did not recover the camera image"; return result;
                }
                result[@"deltaHEIF"] = encoded;
                if (lightMapPreview) result[@"lightMapPreview"] = lightMapPreview;
                return result;
            }
            NSData *output = [context PNGRepresentationOfImage:[restored imageByCroppingToRect:bounds] format:kCIFormatRGBA8
                colorSpace:rgb options:@{}];
            if (!output) { result[@"reason"] = @"Photos reverse image did not render"; return result; }
            result[@"exportImage"] = output;
            result[@"coefficientSHA256"] = PNISHA(coefficients);
            result[@"outputSHA256"] = PNISHA(output);
        } @finally {
            if (rgb) CGColorSpaceRelease(rgb);
            if (linear) CGColorSpaceRelease(linear);
        }
    } @catch (NSException *exception) { result[@"reason"] = exception.reason ?: exception.name; }
    return result;
}

static CVPixelBufferRef PNIStyleBuffer(size_t width, size_t height, OSType format) {
    NSDictionary *attrs = @{(id)kCVPixelBufferMetalCompatibilityKey:@YES, (id)kCVPixelBufferIOSurfacePropertiesKey:@{}};
    CVPixelBufferRef result = NULL;
    CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, (__bridge CFDictionaryRef)attrs, &result);
    return result;
}

static BOOL PNILoadNV12(CVPixelBufferRef buffer, NSData *data) {
    if (!buffer || ![data isKindOfClass:NSData.class] || CVPixelBufferGetPlaneCount(buffer) != 2) return NO;
    size_t width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer);
    if (data.length != width * height * 3 / 2 || CVPixelBufferLockBaseAddress(buffer, 0)) return NO;
    for (size_t plane = 0; plane < 2; plane++) {
        const uint8_t *src = (const uint8_t *)data.bytes + (plane ? width * height : 0);
        uint8_t *dst = CVPixelBufferGetBaseAddressOfPlane(buffer, plane);
        size_t stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane);
        for (size_t y = 0; y < CVPixelBufferGetHeightOfPlane(buffer, plane); y++) {
            memcpy(dst + y * stride, src + y * width, width);
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    return YES;
}

static NSArray *PNINV12Error(CVPixelBufferRef buffer, NSData *reference) {
    if (CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly)) return @[];
    size_t w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer);
    const uint8_t *target = reference.bytes;
    uint64_t errors[3] = {0, 0, 0};
    for (size_t plane = 0; plane < 2; plane++) {
        const uint8_t *pixels = CVPixelBufferGetBaseAddressOfPlane(buffer, plane);
        size_t stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane);
        for (size_t y = 0; y < CVPixelBufferGetHeightOfPlane(buffer, plane); y++) {
            for (size_t x = 0; x < w; x++) {
                size_t channel = plane ? 1 + x % 2 : 0;
                errors[channel] += abs((int)*target++ - (int)pixels[y * stride + x]);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    return @[@(errors[0] / (double)(w * h)), @(errors[1] / (double)(w * h / 4)), @(errors[2] / (double)(w * h / 4))];
}

@implementation PaletteNativeInputProbe
+ (NSDictionary<NSString *, id> *)replayPhotosEditInDirectory:(NSURL *)directory cover:(NSURL *)cover
                                                         live:(BOOL)live hdr:(BOOL)hdr semanticIdentity:(BOOL)identity {
    @try {
        return PNIPhotosReplay(directory, cover, live, hdr, identity);
    } @catch (NSException *exception) {
        return @{@"reason": exception.reason ?: @"Photos replay raised an exception"};
    }
}

+ (NSDictionary<NSString *, id> *)captureReversalFrom:(NSData *)original styled:(NSData *)styled mapSize:(CGSize)size
                                        orientation:(NSInteger)orientation includeLightMapPreview:(BOOL)includePreview
                                        neutralField:(NSData *)neutral {
    NSMutableDictionary *input = [@{@"capture":@YES, @"learn":@YES, @"mapSize":[NSValue valueWithCGSize:size],
        @"orientation":@(orientation), @"includeLightMapPreview":@(includePreview),
        @"originalImage":original, @"styledImage":styled} mutableCopy];
    if (neutral) input[@"storedCoefficients"] = neutral;
    return PNIPhotoReverse(input);
}
+ (NSDictionary<NSString *, id> *)learnMovieFrameFrom:(CVPixelBufferRef)source styled:(CVPixelBufferRef)styled {
    @autoreleasepool {
        return PNIPhotoReverse(@{@"experiment":@"photosVideoReverse16", @"cameraFrame":@YES, @"learn":@YES,
            @"originalImage":[CIImage imageWithCVPixelBuffer:source], @"styledImage":[CIImage imageWithCVPixelBuffer:styled]});
    }
}
+ (NSDictionary<NSString *, id> *)verifyStyleDeltaFixture:(NSData *)fixture {
    NSDictionary *inputs = [NSPropertyListSerialization propertyListWithData:fixture options:0 format:NULL error:NULL];
    if ([inputs isKindOfClass:NSDictionary.class] && ([inputs[@"experiment"] isEqual:@"photosStillReverse"] ||
        [inputs[@"experiment"] isEqual:@"photosVideoReverse16"]))
        return PNIPhotoReverse(inputs);
    if (![inputs isKindOfClass:NSDictionary.class] ||
        ![inputs[@"width"] isKindOfClass:NSNumber.class] || ![inputs[@"height"] isKindOfClass:NSNumber.class]) {
        return @{@"reason":@"Invalid style delta fixture"};
    }
    size_t width = [inputs[@"width"] unsignedIntegerValue], height = [inputs[@"height"] unsignedIntegerValue];
    if (width < 128 || width > 1280 || height < 128 || height > 1280 || width % 4 || height % 4) {
        return @{@"reason":@"Invalid style delta frame dimensions"};
    }
    static void *handle;
    if (!handle) handle = dlopen("/System/Library/PrivateFrameworks/CMImaging.framework/CMImaging", RTLD_LAZY | RTLD_LOCAL);
    Class utilities = NSClassFromString(@"CMISmartStyleUtilitiesV1");
    Class settings = NSClassFromString(@"CMIStyleEngineCommonSettings");
    Class processor = NSClassFromString(@"CMIStyleEngineProcessor");
    id<MTLCommandQueue> queue = [MTLCreateSystemDefaultDevice() newCommandQueue];
    if (!handle || !queue || ![settings respondsToSelector:@selector(configurationForUseCase:)] ||
        ![processor respondsToSelector:@selector(coefficientPixelBufferSizeForConfiguration:float16:)] ||
        ![utilities instancesRespondToSelector:@selector(initWithOptionalMetalCommandQueue:useCase:processingType:optionalExternalMemoryResource:)] ||
        ![utilities instancesRespondToSelector:@selector(setCoefficientsPixelBufferPixelFormat:)] ||
        ![utilities instancesRespondToSelector:@selector(learnTransformFrom:to:outputCoefficients:outputIntegratedCoefficients:)] ||
        ![utilities instancesRespondToSelector:@selector(computeDeltaMapForSourcePixelBuffer:targetPixelBuffer:coefficients:outputDeltaMapPixelBuffer:)] ||
        ![utilities instancesRespondToSelector:@selector(computeOriginalUnstyledPixelBufferFrom:inputDeltaMapPixelBuffer:inputCoefficientsPixelBuffer:outputUnstyledPixelBuffer:)]) {
        return @{@"reason":@"CMImaging style delta interface unavailable"};
    }
    OSType pixels = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    CVPixelBufferRef original = PNIStyleBuffer(width, height, pixels);
    CVPixelBufferRef styled = PNIStyleBuffer(width, height, pixels);
    CVPixelBufferRef restored = PNIStyleBuffer(width, height, pixels);
    CVPixelBufferRef delta = PNIStyleBuffer(width, height, pixels);
    // Utility use case 0 selects engine configuration 6 for still photographs.
    const NSInteger stillUseCase = 0, stillConfig = 6;
    NSMutableDictionary *result = [@{@"width":@(width), @"height":@(height), @"useCase":@(stillUseCase)} mutableCopy];
    id config = [settings configurationForUseCase:stillConfig];
    CGSize grid = config ? [processor coefficientPixelBufferSizeForConfiguration:config float16:YES] : CGSizeZero;
    CVPixelBufferRef coefficients = NULL;
    const OSType half = kCVPixelFormatType_OneComponent16Half;
    if (grid.width >= 1 && grid.width <= 512 && grid.height >= 1 && grid.height <= 512) {
        coefficients = PNIStyleBuffer((size_t)grid.width, (size_t)grid.height, half);
    }
    @try {
        if (!restored || !delta || !coefficients || !PNILoadNV12(original, inputs[@"original"]) ||
            !PNILoadNV12(styled, inputs[@"styled"])) {
            result[@"reason"] = @"Failed to allocate or populate style buffers";
            return result;
        }
        CVBufferPropagateAttachments(original, restored);
        CVBufferPropagateAttachments(original, delta);
        result[@"coefficientGrid"] = @[@(grid.width), @(grid.height)];
        result[@"styledYCbCrError"] = PNINV12Error(styled, inputs[@"original"]);
        id learner = [[utilities alloc] initWithOptionalMetalCommandQueue:queue useCase:stillUseCase processingType:1 optionalExternalMemoryResource:nil];
        id reverser = [[utilities alloc] initWithOptionalMetalCommandQueue:queue useCase:stillUseCase processingType:0 optionalExternalMemoryResource:nil];
        if (!learner || !reverser) { result[@"reason"] = @"Style utilities did not initialize"; return result; }
        int learnFormat = [learner setCoefficientsPixelBufferPixelFormat:half];
        int reverseFormat = [reverser setCoefficientsPixelBufferPixelFormat:half];
        result[@"coefficientFormatStatus"] = @[@(learnFormat), @(reverseFormat)];
        if (learnFormat || reverseFormat) return result;
        int learned = [learner learnTransformFrom:styled to:original outputCoefficients:coefficients outputIntegratedCoefficients:NULL];
        result[@"learnStatus"] = @(learned);
        if (learned) return result;
        int computed = [reverser computeDeltaMapForSourcePixelBuffer:original targetPixelBuffer:styled coefficients:coefficients outputDeltaMapPixelBuffer:delta];
        result[@"deltaStatus"] = @(computed);
        if (computed) return result;
        result[@"delta"] = PNIPixelDescription(delta);
        int reversed = [reverser computeOriginalUnstyledPixelBufferFrom:styled inputDeltaMapPixelBuffer:delta
                                            inputCoefficientsPixelBuffer:coefficients outputUnstyledPixelBuffer:restored];
        result[@"reverseStatus"] = @(reversed);
        if (!reversed) result[@"restoredYCbCrError"] = PNINV12Error(restored, inputs[@"original"]);
    } @catch (NSException *exception) {
        result[@"reason"] = exception.reason ?: exception.name;
    } @finally {
        if (original) CVPixelBufferRelease(original);
        if (styled) CVPixelBufferRelease(styled);
        if (restored) CVPixelBufferRelease(restored);
        if (delta) CVPixelBufferRelease(delta);
        if (coefficients) CVPixelBufferRelease(coefficients);
    }
    return result;
}

+ (NSDictionary<NSString *, id> *)renderWithLog:(void (^)(NSDictionary<NSString *, id> *))eventLogger {
    NSString *runID = NSUUID.UUID.UUIDString;
    NSMutableDictionary *result = [@{@"stage": @"native_render_result", @"runID": runID,
        @"nativeRenderVerified": @NO, @"linearInterpretationVerified": @NO, @"liveCaptureVerified": @NO,
        @"scope": @"Offline native PhotoImaging style-engine diagnostic; SDR output, original primary may already contain a style"} mutableCopy];
    void (^step)(NSString *) = ^(NSString *name) {
        result[@"lastStep"] = name;
        eventLogger(@{@"stage": @"native_render_step", @"runID": runID, @"step": name});
    };
    CVPixelBufferRef buffers[4] = {NULL, NULL, NULL, NULL};
    Method metalMethod = NULL, engineMethod = NULL;
    BOOL tracing = NO;
    CGColorSpaceRef linearP3 = NULL, outputSpace = NULL;
    @try {
        step(@"validate_fixed_render_inputs");
        NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject URLByAppendingPathComponent:@"NativeInputLab"];
        NSData *source = [NSData dataWithContentsOfURL:[root URLByAppendingPathComponent:@"reference.heic"]];
        NSData *fixtureData = [NSData dataWithContentsOfURL:[root URLByAppendingPathComponent:@"fixture.plist"]];
        if (source.length != 1121480 || fixtureData.length != 126204 ||
            ![PNISHA(source) isEqual:@"fd31ada6e66c3176fb3acf7e5639459c5ad2cfff88ce69e9b09d081a6d3d6a5e"] ||
            ![PNISHA(fixtureData) isEqual:@"663e443060282604f6768c67d3262406d7d8203ccd95c560fb28d15466d514cd"]) {
            result[@"reason"] = @"Fixed render fixture unavailable or changed"; return result;
        }
        NSDictionary *fixture = [NSPropertyListSerialization propertyListWithData:fixtureData options:0 format:NULL error:NULL];
        NSDictionary *styles = [NSPropertyListSerialization propertyListWithData:fixture[@"stylesData"] options:0 format:NULL error:NULL];
        result[@"sourceSHA256"] = PNISHA(source);
        result[@"stylesSHA256"] = PNISHA(fixture[@"stylesData"]);
        step(@"decode_original_auxiliaries_for_render");
        NSMutableDictionary *images = [NSMutableDictionary dictionary];
        NSArray *components = fixture[@"components"];
        if (components.count != 4) { result[@"reason"] = @"Expected four source auxiliaries"; return result; }
        for (NSUInteger i = 0; i < 4; i++) {
            NSDictionary *decoded = PNIDecode(components[i], &buffers[i]);
            if (!buffers[i] || ![decoded[@"decoded"] boolValue]) {
                result[@"reason"] = @"A genuine auxiliary failed to decode"; result[@"failedComponent"] = decoded; return result;
            }
            images[components[i][@"role"]] = [CIImage imageWithCVPixelBuffer:buffers[i] options:@{kCIImageColorSpace: NSNull.null}];
        }
        step(@"load_native_photoimaging");
        static void *photoHandle, *imagingHandle;
        if (!photoHandle) photoHandle = dlopen("/System/Library/PrivateFrameworks/PhotoImaging.framework/PhotoImaging", RTLD_LAZY | RTLD_LOCAL);
        if (!imagingHandle) imagingHandle = dlopen("/System/Library/PrivateFrameworks/CMImaging.framework/CMImaging", RTLD_LAZY | RTLD_LOCAL);
        Class filterClass = NSClassFromString(@"PISemanticStyleFilter");
        if (!photoHandle || !imagingHandle || ![filterClass isSubclassOfClass:CIFilter.class]) {
            result[@"reason"] = @"Native PhotoImaging semantic filter unavailable"; return result;
        }
        NSMutableDictionary *signatures = [NSMutableDictionary dictionary];
        NSArray *objectKeys = @[@"inputImage", @"inputSubjectMatteImage", @"inputSkinMatteImage", @"inputSkyMatteImage", @"inputLinearThumbnailImage", @"inputGainMapImage", @"inputCast", @"inputSceneType", @"inputStatistics", @"inputExtendedStatistics", @"inputTRCData", @"inputSRLCurveParameter", @"inputLightMapData", @"inputLinearLightMapData", @"inputLightMapWidth", @"inputLightMapHeight", @"brightnessValue", @"baseGain", @"faceBasedGlobalExposureBoostRatio"];
        BOOL abi = YES;
        for (NSString *key in [objectKeys arrayByAddingObjectsFromArray:@[@"inputToneBias", @"inputColorBias", @"inputIntensity", @"inputBaselineExposure", @"useStyleEngine"]]) {
            NSString *setter = [NSString stringWithFormat:@"set%@%@:", [[key substringToIndex:1] uppercaseString], [key substringFromIndex:1]];
            Method method = class_getInstanceMethod(filterClass, NSSelectorFromString(setter));
            signatures[setter] = method ? @(method_getTypeEncoding(method)) : @"missing";
            NSMethodSignature *signature = method ? [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)] : nil;
            const char *expected = [key isEqual:@"useStyleEngine"] ? "B" : ([objectKeys containsObject:key] ? "@" : "d");
            abi &= signature && signature.numberOfArguments == 3 && strcmp(signature.methodReturnType, "v") == 0;
            if (signature && signature.numberOfArguments == 3) abi &= strcmp([signature getArgumentTypeAtIndex:2], expected) == 0;
        }
        result[@"filterMethods"] = signatures;
        metalMethod = class_getInstanceMethod(NSClassFromString(@"CMISmartStyleMetalRendererV1"), @selector(process));
        engineMethod = class_getInstanceMethod(NSClassFromString(@"CMIStyleEngineProcessor"), @selector(process));
        result[@"traceABIValidated"] = @(PNITraceABI(metalMethod) && PNITraceABI(engineMethod));
        if (!abi || !PNITraceABI(metalMethod) || !PNITraceABI(engineMethod)) {
            result[@"reason"] = @"Unexpected native filter or process ABI; no rendering attempted"; return result;
        }
        step(@"convert_capture_curve_with_native_neutrino");
        Class converter = NSClassFromString(@"_NUSemanticStyleProperties");
        Method curveMethod = class_getClassMethod(converter, @selector(globalToneCurveDataFromCaptureMetadata:error:));
        result[@"nativeCurveConverterClassPresent"] = @(converter != Nil);
        result[@"nativeCurveConverterMethod"] = curveMethod ? @(method_getTypeEncoding(curveMethod)) : @"missing";
        BOOL curveABI = PNIMethodABI(converter, @"globalToneCurveDataFromCaptureMetadata:error:", YES, "@", @[@"@", @"o^@"]);
        result[@"nativeCurveConversionABI"] = @(curveABI);
        if (!curveABI) { result[@"reason"] = @"Native capture-to-render curve conversion unavailable"; return result; }
        NSData *storedCurve = styles[@"3"];
        NSError *curveError = nil;
        NSData *renderCurve = [(Class<PNINativeCurveConverter>)converter globalToneCurveDataFromCaptureMetadata:storedCurve error:&curveError];
        if (renderCurve.length != 256 * sizeof(float) || curveError) {
            result[@"reason"] = curveError.localizedDescription ?: @"Unexpected native float curve length"; return result;
        }
        float curveMinimum = INFINITY, curveMaximum = -INFINITY;
        for (NSUInteger i=0; i<256; i++) {
            float value; memcpy(&value, (const uint8_t *)renderCurve.bytes + i*sizeof(float), sizeof(float));
            if (!isfinite(value)) { result[@"reason"] = @"Nonfinite native curve output"; return result; }
            curveMinimum = MIN(curveMinimum,value); curveMaximum = MAX(curveMaximum,value);
        }
        result[@"nativeCurveConversion"] = @{@"sourceSHA256":PNISHA(storedCurve), @"sourceBytes":@(storedCurve.length),
            @"outputSHA256":PNISHA(renderCurve), @"outputBytes":@(renderCurve.length), @"floatSamples":@256,
            @"minimum":@(curveMinimum), @"maximum":@(curveMaximum), @"sourceWasModified":@NO,
            @"evidence":@"NeutrinoCore 0x1c08a1de4 converts capture uint16 to linear float32; PhotoImaging curveImageWithData 0x1c7f6d2f0-0x1c7f6d394 consumes Rf"};
        linearP3 = CGColorSpaceCreateWithName(kCGColorSpaceLinearDisplayP3);
        outputSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CIContext *context = [CIContext contextWithMTLDevice:MTLCreateSystemDefaultDevice()
            options:@{kCIContextWorkingColorSpace: (__bridge id)linearP3, kCIContextOutputColorSpace: (__bridge id)outputSpace}];
        CIImage *primary = [CIImage imageWithData:source options:@{kCIImageApplyOrientationProperty: @NO}];
        result[@"primaryExtent"] = NSStringFromCGRect(primary.extent);
        if (!primary || fabs(primary.extent.size.width / primary.extent.size.height - 4.0 / 3.0) > 0.001) {
            result[@"reason"] = @"Unexpected primary orientation/aspect; refusing to misalign source masks"; return result;
        }
        CGRect bounds = CGRectMake(0, 0, 1024, 768);
        primary = PNIScaled(primary, bounds);
        NSMutableData *originalPixels = [NSMutableData dataWithLength:1024*768*4];
        [context render:primary toBitmap:originalPixels.mutableBytes rowBytes:4096 bounds:bounds format:kCIFormatRGBA8 colorSpace:outputSpace];
        NSURL *renderRoot = [[root URLByDeletingLastPathComponent] URLByAppendingPathComponent:[@"NativeRenderLab/" stringByAppendingString:runID] isDirectory:YES];
        NSError *directoryError = nil;
        if (![[NSFileManager defaultManager] createDirectoryAtURL:renderRoot withIntermediateDirectories:YES attributes:nil error:&directoryError]) {
            result[@"reason"] = directoryError.localizedDescription; return result;
        }
        result[@"outputDirectory"] = [@"NativeRenderLab/" stringByAppendingString:runID];
        result[@"originalPNGWritten"] = @(PNISaveRGBA(originalPixels, [renderRoot URLByAppendingPathComponent:@"original.png"], outputSpace));
        result[@"pipeline"] = @"PISemanticStyleFilter -> CMISmartStyleMetalRendererV1 -> native target -> CMISmartStyleProcessorV1 type 5 -> CMIStyleEngineProcessor learn/apply";
        result[@"photoPathUsesSeparateEngine"] = @NO;
        result[@"photoPathEvidence"] = @"D37 PISemanticStyleRenderer prepareProcessor 0x1c7f68270-0x1c7f68544 constructs only CMISmartStyleMetalRendererV1";
        result[@"nativeTypeEvidence"] = @"D37 CMISmartStyleProcessorV1 prepareToProcess 0x15d0-0x15f8: 8 generates target, 1 learns, 2 integrates, 4 applies";
        NSDictionary *encoding = styles[@"i"];
        double gain = [encoding[@"Gain"] doubleValue];
        double rangeMin = [encoding[@"OriginalRangeMin"] doubleValue], rangeMax = [encoding[@"OriginalRangeMax"] doubleValue];
        if (!isfinite(gain) || gain <= 0 || !isfinite(rangeMin) || !isfinite(rangeMax) || rangeMax <= rangeMin) {
            result[@"reason"] = @"Missing genuine encoded-linear range/gain"; return result;
        }
        result[@"linearEncodingMetadata"] = encoding;
        result[@"linearPreprocessingEvidence"] = @"D37 PISemanticStyleRenderNode 0x1c7ee2fd0-0x1c7ee3218: optional CIAppleLogToLinear, divide by Gain, clamp original range, linear-P3 matching";
        result[@"gainMapMode"] = @"Native SDR render-node black map, matching 0x1c7ee36a0-0x1c7ee3704; HDR equivalence untested";
        PNIMetalOriginal = method_setImplementation(metalMethod, (IMP)PNIMetalTrace);
        PNIEngineOriginal = method_setImplementation(engineMethod, (IMP)PNIEngineTrace);
        tracing = YES;
        NSMutableArray *variants = [NSMutableArray array];
        BOOL anyVerified = NO;
        for (NSString *variant in @[@"storedLinear", @"appleLogInverse"]) {
            step([@"render_" stringByAppendingString:variant]);
            CIImage *linear = images[@"linearThumbnail"];
            BOOL inverse = [variant isEqual:@"appleLogInverse"];
            if (inverse) linear = [linear imageByApplyingFilter:@"CIAppleLogToLinear"];
            if (!linear) { [variants addObject:@{@"variant": variant, @"reason": @"Native linear decoder filter unavailable"}]; continue; }
            if (inverse) {
            linear = [linear imageByApplyingFilter:@"CIColorMatrix" withInputParameters:@{
                @"inputRVector": [CIVector vectorWithX:1/gain Y:0 Z:0 W:0],
                @"inputGVector": [CIVector vectorWithX:0 Y:1/gain Z:0 W:0],
                @"inputBVector": [CIVector vectorWithX:0 Y:0 Z:1/gain W:0],
                @"inputAVector": [CIVector vectorWithX:0 Y:0 Z:0 W:1]}];
            linear = [linear imageByApplyingFilter:@"CIColorClamp" withInputParameters:@{
                @"inputMinComponents": [CIVector vectorWithX:rangeMin Y:rangeMin Z:rangeMin W:0],
                @"inputMaxComponents": [CIVector vectorWithX:rangeMax Y:rangeMax Z:rangeMax W:1]}];
            }
            linear = [linear imageByColorMatchingColorSpaceToWorkingSpace:linearP3];
            NSMutableArray *runs = [NSMutableArray array]; NSMutableArray<NSData *> *pixels = [NSMutableArray array];
            BOOL allNative = YES;
            for (NSUInteger index = 0; index < 3; index++) {
                @autoreleasepool {
                    BOOL altered = index == 1;
                    CIFilter *filter = [[filterClass alloc] init];
                    NSDictionary *values = @{@"inputImage": primary,
                        @"inputSubjectMatteImage": PNIScaled(images[@"personMatte"], bounds),
                        @"inputSkinMatteImage": PNIScaled(images[@"skinMatte"], bounds),
                        @"inputSkyMatteImage": PNIScaled(images[@"skyMatte"], bounds),
                        @"inputLinearThumbnailImage": PNIScaled(linear, bounds),
                        @"inputGainMapImage": [[CIImage imageWithColor:CIColor.blackColor] imageByCroppingToRect:bounds],
                        @"inputSceneType": styles[@"5"], @"inputStatistics": styles[@"6"], @"inputExtendedStatistics": styles[@"7"],
                        @"inputBaselineExposure": styles[@"4"], @"inputTRCData": renderCurve,
                        @"inputLightMapData": styles[@"c"], @"inputLinearLightMapData": styles[@"d"],
                        @"inputLightMapWidth": styles[@"e"], @"inputLightMapHeight": styles[@"f"],
                        @"baseGain": styles[@"h"], @"faceBasedGlobalExposureBoostRatio": styles[@"j"],
                        @"inputToneBias": altered ? @0.75 : @0, @"inputColorBias": altered ? @-0.75 : @0,
                        @"inputIntensity": @1, @"useStyleEngine": @YES};
                    for (NSString *key in values) [filter setValue:values[key] forKey:key];
                    void *castPointer = dlsym(imagingHandle, altered ? "CMISmartStyleCastTypeWarmAuthentic" : "CMISmartStyleCastTypeStandard");
                    NSString *cast = castPointer ? *((id __unsafe_unretained *)castPointer) : nil;
                    if (!cast) { result[@"reason"] = @"Native cast constant missing"; return result; }
                    [filter setValue:cast forKey:@"inputCast"];
                    if (styles[@"8"]) [filter setValue:styles[@"8"] forKey:@"inputSRLCurveParameter"];
                    [context clearCaches];
                    atomic_store(&PNIMetalCalls, 0); atomic_store(&PNIEngineCalls, 0); atomic_store(&PNINativeFailures, 0);
                    CFTimeInterval started = CACurrentMediaTime();
                    CIImage *output = filter.outputImage;
                    NSMutableData *data = [NSMutableData dataWithLength:1024 * 768 * 4];
                    memset(data.mutableBytes, 0xa5, data.length);
                    if (output) [context render:output toBitmap:data.mutableBytes rowBytes:1024 * 4 bounds:bounds format:kCIFormatRGBA8 colorSpace:outputSpace];
                    unsigned metal = atomic_load(&PNIMetalCalls);
                    NSString *targetName = [NSString stringWithFormat:@"%@-target-%lu.png", variant, (unsigned long)index];
                    BOOL targetSaved = PNISaveRGBA(data, [renderRoot URLByAppendingPathComponent:targetName], outputSpace);
                    NSString *targetSHA = PNISHA(data);
                    Class styleClass = NSClassFromString(@"CMISmartStyleV1");
                    id style = [[styleClass alloc] init];
                    [style setValue:cast forKey:@"castType"];
                    [style setValue:(altered ? @0.75 : @0) forKey:@"toneBias"];
                    [style setValue:(altered ? @-0.75 : @0) forKey:@"colorBias"];
                    [style setValue:@1 forKey:@"castIntensity"];
                    step([NSString stringWithFormat:@"native_bundle_learn_apply_%@_%lu", variant, (unsigned long)index]);
                    NSData *enginePixels = nil;
                    NSDictionary *engineReport = PNIFullEngine(originalPixels, data, style, &enginePixels);
                    NSString *engineName = [NSString stringWithFormat:@"%@-engine-%lu.png", variant, (unsigned long)index];
                    BOOL engineSaved = enginePixels && PNISaveRGBA(enginePixels, [renderRoot URLByAppendingPathComponent:engineName], outputSpace);
                    if (enginePixels) data = [enginePixels mutableCopy];
                    unsigned engine = atomic_load(&PNIEngineCalls), failures = atomic_load(&PNINativeFailures);
                    uint8_t minimum = 255, maximum = 0; size_t sentinel = 0;
                    const uint8_t *b = data.bytes;
                    for (NSUInteger p = 0; p < data.length; p += 4) {
                        for (NSUInteger c = 0; c < 3; c++) { minimum = MIN(minimum, b[p+c]); maximum = MAX(maximum, b[p+c]); }
                        sentinel += b[p] == 0xa5 && b[p+1] == 0xa5 && b[p+2] == 0xa5 && b[p+3] == 0xa5;
                    }
                    BOOL verified = output && metal > 0 && engine > 0 && [engineReport[@"verified"] boolValue] && engineSaved && targetSaved && failures == 0 && maximum > minimum && sentinel == 0;
                    NSDictionary *record = @{@"variant": variant, @"index": @(index), @"tone": altered ? @0.75 : @0,
                        @"color": altered ? @-0.75 : @0, @"cast": cast, @"useStyleEngine": [filter valueForKey:@"useStyleEngine"],
                        @"milliseconds": @((CACurrentMediaTime() - started) * 1000), @"metalProcessCalls": @(metal),
                        @"styleEngineProcessCalls": @(engine), @"nativeFailures": @(failures), @"pixelSHA256": PNISHA(data),
                        @"minimumRGB": @(minimum), @"maximumRGB": @(maximum), @"sentinelPixels": @(sentinel), @"verified": @(verified),
                        @"nativeEngine": engineReport, @"nativeTargetPixelSHA256": targetSHA,
                        @"targetPNG": targetName, @"targetPNGWritten": @(targetSaved), @"enginePNG": engineName, @"enginePNGWritten": @(engineSaved)};
                    allNative &= verified; [runs addObject:record]; [pixels addObject:data];
                    eventLogger(@{@"stage": @"native_render_output", @"runID": runID, @"output": record});
                }
            }
            size_t changed = 0, repeatedChanged = 0; double absolute = 0, repeatedAbsolute = 0;
            if (pixels.count == 3) {
                const uint8_t *a = pixels[0].bytes, *b = pixels[1].bytes;
                const uint8_t *repeat = pixels[2].bytes;
                for (NSUInteger p = 0; p < pixels[0].length; p += 4) {
                    BOOL differs = NO, repeatedDiffers = NO;
                    for (NSUInteger c = 0; c < 3; c++) {
                        int delta = abs((int)a[p+c] - (int)b[p+c]); absolute += delta; differs |= delta != 0;
                        int control = abs((int)a[p+c] - (int)repeat[p+c]); repeatedAbsolute += control; repeatedDiffers |= control != 0;
                    }
                    changed += differs;
                    repeatedChanged += repeatedDiffers;
                }
            }
            double mean = absolute / (1024.0 * 768 * 3), noise = repeatedAbsolute / (1024.0 * 768 * 3);
            BOOL verified = allNative && pixels.count == 3 && changed > 1024 * 768 / 100 && mean > MAX(0.25, noise * 3 + 0.05);
            anyVerified |= verified;
            [variants addObject:@{@"variant": variant, @"outputs": runs, @"changedPixels": @(changed),
                @"meanAbsoluteRGBDifference": @(mean), @"repeatedBaselineMeanAbsoluteDifference": @(noise),
                @"repeatedBaselineChangedPixels": @(repeatedChanged), @"nativeParameterResponseVerified": @(verified)}];
        }
        result[@"variants"] = variants;
        result[@"nativeRenderVerified"] = @(anyVerified);
        result[@"reason"] = anyVerified ? @"Observed separate native target rendering and bundle learn/apply with real pixel differences; linear variant correctness, HDR, original-style reversal and live capture remain unverified"
            : @"Native rendering or parameter-response evidence incomplete; inspect trace counts and output records";
    } @catch (NSException *exception) {
        result[@"exception"] = exception.name; result[@"reason"] = exception.reason ?: @"Native render exception";
    } @finally {
        if (tracing) { method_setImplementation(metalMethod, PNIMetalOriginal); method_setImplementation(engineMethod, PNIEngineOriginal); }
        result[@"traceRestored"] = @YES;
        for (NSUInteger i = 0; i < 4; i++) if (buffers[i]) CVPixelBufferRelease(buffers[i]);
        if (linearP3) CGColorSpaceRelease(linearP3);
        if (outputSpace) CGColorSpaceRelease(outputSpace);
    }
    return result;
}
+ (NSDictionary<NSString *, id> *)runWithLog:(void (^)(NSDictionary<NSString *, id> *))eventLogger {
    NSString *runID = NSUUID.UUID.UUIDString;
    NSMutableDictionary *result = [@{@"stage": @"native_input_result", @"runID": runID,
        @"inputDecodingVerified": @NO, @"renderingTested": @NO, @"linearInterpretationVerified": @NO,
        @"scope": @"Unmodified reference HEIC and auxiliary decoding; no native style process call"} mutableCopy];
    void (^step)(NSString *) = ^(NSString *name) {
        result[@"lastStep"] = name;
        eventLogger(@{@"stage": @"native_input_step", @"runID": runID, @"step": name});
    };
    @try {
        step(@"validate_reference_files");
        NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject URLByAppendingPathComponent:@"NativeInputLab" isDirectory:YES];
        NSData *sourceData = [NSData dataWithContentsOfURL:[root URLByAppendingPathComponent:@"reference.heic"] options:NSDataReadingMappedIfSafe error:NULL];
        NSData *fixtureData = [NSData dataWithContentsOfURL:[root URLByAppendingPathComponent:@"fixture.plist"] options:NSDataReadingMappedIfSafe error:NULL];
        if (sourceData.length != 1121480 || fixtureData.length != 126204) {
            result[@"reason"] = @"Reference fixture not installed; transfer the fixed files through USB"; return result;
        }
        result[@"sourceSHA256"] = PNISHA(sourceData); result[@"fixtureSHA256"] = PNISHA(fixtureData);
        if (![result[@"sourceSHA256"] isEqual:@"fd31ada6e66c3176fb3acf7e5639459c5ad2cfff88ce69e9b09d081a6d3d6a5e"] ||
            ![result[@"fixtureSHA256"] isEqual:@"663e443060282604f6768c67d3262406d7d8203ccd95c560fb28d15466d514cd"]) {
            result[@"reason"] = @"Fixed fixture hash mismatch; no decoding attempted"; return result;
        }
        NSDictionary *fixture = [NSPropertyListSerialization propertyListWithData:fixtureData options:NSPropertyListImmutable format:NULL error:NULL];
        NSDictionary *styles = [NSPropertyListSerialization propertyListWithData:fixture[@"stylesData"] options:NSPropertyListImmutable format:NULL error:NULL];
        if (![fixture isKindOfClass:NSDictionary.class] || ![styles isKindOfClass:NSDictionary.class]) {
            result[@"reason"] = @"Native style record unavailable"; return result;
        }
        step(@"inspect_original_style_metadata");
        NSData *curve = styles[@"3"];
        uint16_t curveCount = 0;
        if ([curve isKindOfClass:NSData.class] && curve.length >= 2) { memcpy(&curveCount, curve.bytes, 2); curveCount = CFSwapInt16LittleToHost(curveCount); }
        result[@"metadata"] = @{@"stylesSHA256": PNISHA(fixture[@"stylesData"]), @"curveSHA256": PNISHA(curve),
            @"curveBytes": @(curve.length), @"curveCount": @(curveCount),
            @"storedLinearBaseGain": styles[@"h"] ?: NSNull.null,
            @"storedBaselineExposure": styles[@"4"] ?: NSNull.null,
            @"linearEncodingMetadata": styles[@"i"] ?: @{}, @"curveWasModified": @NO};
        BOOL curveValid = curveCount == 257 && curve.length == 2 + curveCount * 2;
        result[@"curveStructureVerified"] = @(curveValid);
        step(@"inspect_imageio_auxiliary_decoding");
        CGImageSourceRef imageSource = CGImageSourceCreateWithData((__bridge CFDataRef)sourceData, NULL);
        if (imageSource) {
            NSMutableArray *imageIO = [NSMutableArray array];
            for (NSDictionary *component in fixture[@"components"]) {
                NSString *uri = component[@"auxURI"];
                CFDictionaryRef raw = CGImageSourceCopyAuxiliaryDataInfoAtIndex(imageSource, 0, (__bridge CFStringRef)uri);
                NSMutableDictionary *entry = [@{@"role": component[@"role"], @"available": @(raw != NULL)} mutableCopy];
                if (raw) {
                    NSDictionary *aux = CFBridgingRelease(raw);
                    id data = aux[(id)kCGImageAuxiliaryDataInfoData];
                    if ([data isKindOfClass:NSData.class]) entry[@"dataBytes"] = @([data length]);
                    id description = aux[(id)kCGImageAuxiliaryDataInfoDataDescription];
                    if ([description isKindOfClass:NSDictionary.class]) {
                        NSMutableDictionary *dimensions = [NSMutableDictionary dictionary];
                        for (NSString *key in @[@"Width", @"Height", @"BytesPerRow", @"PixelFormat"]) {
                            if ([description[key] isKindOfClass:NSNumber.class]) dimensions[key] = description[key];
                        }
                        entry[@"description"] = dimensions;
                    }
                }
                [imageIO addObject:entry];
            }
            result[@"imageIOAuxiliaries"] = imageIO;
            CFRelease(imageSource);
        }
        NSMutableArray *decoded = [NSMutableArray array]; BOOL allDecoded = YES;
        for (NSDictionary *component in fixture[@"components"]) {
            step([@"decode_" stringByAppendingString:component[@"role"]]);
            NSDictionary *entry = PNIDecode(component, NULL);
            allDecoded &= [entry[@"decoded"] boolValue];
            [decoded addObject:entry];
            eventLogger(@{@"stage": @"native_input_component", @"runID": runID, @"component": entry});
        }
        result[@"components"] = decoded;
        result[@"inputDecodingVerified"] = @(allDecoded && decoded.count == 4 && curveValid);
        result[@"reason"] = allDecoded && curveValid ? @"Native auxiliary decoding completed; encoded-linear interpretation and style rendering still unverified"
            : @"One or more native input decodes or metadata checks failed";
    } @catch (NSException *exception) {
        result[@"exception"] = exception.name; result[@"reason"] = exception.reason ?: @"Native input exception";
    }
    return result;
}
@end
