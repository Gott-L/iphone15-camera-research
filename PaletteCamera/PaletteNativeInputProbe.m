#import "PaletteNativeBridge.h"
#import <ImageIO/ImageIO.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CommonCrypto/CommonDigest.h>
#import <math.h>
#import <string.h>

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

static NSDictionary *PNIDecode(NSDictionary *component) {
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
        }
    }
    if (session) { VTDecompressionSessionInvalidate(session); CFRelease(session); }
    if (decoded.image) CVPixelBufferRelease(decoded.image);
    if (sample) CFRelease(sample);
    if (block) CFRelease(block);
    if (format) CFRelease(format);
    return result;
}

@implementation PaletteNativeInputProbe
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
            NSDictionary *entry = PNIDecode(component);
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
