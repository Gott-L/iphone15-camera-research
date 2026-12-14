#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
@class AVCapturePhoto, AVCapturePhotoOutput, AVCapturePhotoSettings, AVCaptureVideoPreviewLayer, PHAsset;
@class AVCaptureDevice, AVCaptureDeviceFormat, AVCaptureDeviceInput;

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT BOOL PaletteCinematicFormatSupported(AVCaptureDeviceFormat *format);
FOUNDATION_EXPORT BOOL PaletteCinematicEnabled(AVCaptureDeviceInput *input);
FOUNDATION_EXPORT BOOL PaletteSetCinematicEnabled(AVCaptureDeviceInput *input, BOOL enabled);
FOUNDATION_EXPORT void PaletteSetCinematicFocus(AVCaptureDevice *device, CGPoint point, BOOL fixed);

@interface PaletteThumbnailStyleProbe : NSObject
- (instancetype)initWithLog:(void (^)(NSDictionary<NSString *,id> *))log NS_SWIFT_NAME(init(log:));
- (void)start;
- (void)stop;
- (void)selectStyleAtIndex:(NSUInteger)index NS_SWIFT_NAME(selectStyle(at:));
@property(nonatomic,readonly) NSDictionary<NSString *,id> *report;
@property(nonatomic,readonly,nullable) id contents;
- (CGRect)contentsRectAtIndex:(NSUInteger)index NS_SWIFT_NAME(contentsRect(at:));
@end

@interface PaletteNativeInputProbe : NSObject
+ (NSDictionary<NSString *, id> *)captureReversalFrom:(NSData *)original styled:(NSData *)styled mapSize:(CGSize)size
    orientation:(NSInteger)orientation includeLightMapPreview:(BOOL)includePreview
    neutralField:(nullable NSData *)neutral
    NS_SWIFT_NAME(captureReversal(original:styled:mapSize:orientation:includeLightMapPreview:neutralField:));
+ (NSDictionary<NSString *, id> *)runWithLog:(void (^)(NSDictionary<NSString *, id> *))eventLogger NS_SWIFT_NAME(run(log:));
+ (NSDictionary<NSString *, id> *)renderWithLog:(void (^)(NSDictionary<NSString *, id> *))eventLogger NS_SWIFT_NAME(render(log:));
+ (NSDictionary<NSString *, id> *)verifyStyleDeltaFixture:(NSData *)fixture NS_SWIFT_NAME(verifyStyleDelta(fixture:));
+ (NSDictionary<NSString *, id> *)replayPhotosEditInDirectory:(NSURL *)directory cover:(NSURL *)cover
                                                         live:(BOOL)live hdr:(BOOL)hdr semanticIdentity:(BOOL)identity
    NS_SWIFT_NAME(replayPhotosEdit(directory:cover:live:hdr:semanticIdentity:));
+ (NSDictionary<NSString *, id> *)learnMovieFrameFrom:(CVPixelBufferRef)source styled:(CVPixelBufferRef)styled
    NS_SWIFT_NAME(learnMovieFrame(original:styled:));
@end

@interface PaletteNativeBridge : NSObject
+ (nullable NSString *)visiblePhotoIdentifierInBrowser:(UIViewController *)controller NS_SWIFT_NAME(visiblePhotoIdentifier(in:));
+ (void)showPhotoAtIndex:(NSUInteger)index expected:(PHAsset *)asset browser:(UIViewController *)controller
    NS_SWIFT_NAME(showPhoto(at:expected:in:));
+ (nullable UIViewController *)photoBrowserForAsset:(PHAsset *)asset
                                            library:(PHFetchResult<PHAsset *> *)library
                                              index:(NSUInteger)index
                                             status:(void (^)(NSString *))status NS_SWIFT_NAME(photoBrowser(for:library:index:status:));
+ (NSDictionary<NSString *, id> *)inspectCapabilitiesRequestingStyles:(BOOL)request NS_SWIFT_NAME(inspect(requestingStyles:));
+ (UIViewController *)makeController NS_SWIFT_NAME(makeController());
+ (NSDictionary<NSString *, id> *)diagnoseController:(UIViewController *)controller NS_SWIFT_NAME(diagnose(controller:));
+ (NSDictionary<NSString *, id> *)setAutomaticSession:(BOOL)enabled controller:(UIViewController *)controller NS_SWIFT_NAME(setAutomaticSession(_:controller:));
+ (NSDictionary<NSString *, id> *)requestStylePicker:(UIViewController *)controller NS_SWIFT_NAME(requestStylePicker(controller:));
+ (NSDictionary<NSString *, id> *)inspectHardware NS_SWIFT_NAME(inspectHardware());
+ (void)restoreCapabilities NS_SWIFT_NAME(restoreCapabilities());
@end

@interface PaletteStyleDiagnostics : NSObject
+ (NSDictionary<NSString *,id> *)nightOutput:(AVCapturePhotoOutput *)output device:(AVCaptureDevice *)device enable:(BOOL)enable NS_SWIFT_NAME(nightOutput(_:device:enable:));
+ (void)endNightOutput:(AVCapturePhotoOutput *)output NS_SWIFT_NAME(endNightOutput(_:));
+ (BOOL)submitNight:(AVCapturePhotoSettings *)settings output:(AVCapturePhotoOutput *)output delegate:(id)delegate NS_SWIFT_NAME(submitNight(_:output:delegate:));
+ (NSDictionary<NSString *,id> *)nightHints:(id)resolved NS_SWIFT_NAME(nightHints(_:));
+ (NSInteger)currentPhotoMode:(UIViewController *)controller NS_SWIFT_NAME(currentPhotoMode(_:));
+ (NSDictionary<NSString *,id> *)specialState:(UIViewController *)controller NS_SWIFT_NAME(specialState(_:));
+ (BOOL)setSpecialDelegate:(nullable id)delegate controller:(UIViewController *)controller NS_SWIFT_NAME(setSpecialDelegate(_:in:));
+ (BOOL)switchPanorama:(BOOL)enabled controller:(UIViewController *)controller NS_SWIFT_NAME(switchPanorama(_:in:));
+ (BOOL)triggerSystemPhoto:(UIViewController *)controller NS_SWIFT_NAME(triggerSystemPhoto(_:));
+ (NSDictionary<NSString *, id> *)inspectPhoto:(AVCapturePhoto *)photo NS_SWIFT_NAME(inspect(photo:));
+ (NSDictionary<NSString *, id> *)inspectSample:(CMSampleBufferRef)sample NS_SWIFT_NAME(inspect(sample:));
+ (NSDictionary<NSString *, id> *)inspectController:(UIViewController *)controller NS_SWIFT_NAME(inspect(controller:));
+ (nullable AVCaptureVideoPreviewLayer *)previewForController:(UIViewController *)controller NS_SWIFT_NAME(preview(for:));
+ (nullable NSDictionary<NSString *,id> *)selectedLook:(UIViewController *)controller NS_SWIFT_NAME(selectedLook(in:));
+ (BOOL)stylePickerReadyForController:(UIViewController *)controller NS_SWIFT_NAME(stylePickerReady(for:));
+ (NSInteger)resolvedLivePhotoMode:(UIViewController *)controller NS_SWIFT_NAME(resolvedLivePhotoMode(in:));
+ (NSInteger)resolvedCaptureFlashMode:(UIViewController *)controller NS_SWIFT_NAME(resolvedCaptureFlashMode(in:));
+ (BOOL)portraitEffectSelected:(UIViewController *)controller NS_SWIFT_NAME(portraitEffectSelected(in:));
+ (BOOL)setStillShutterHandler:(nullable BOOL (^)(void))handler
                    controller:(UIViewController *)controller NS_SWIFT_NAME(setStillShutterHandler(_:in:));
+ (NSDictionary<NSString *, id> *)inventory NS_SWIFT_NAME(inventory());
+ (NSDictionary<NSString *, id> *)refreshController:(UIViewController *)controller NS_SWIFT_NAME(refresh(controller:));
+ (void)startTracingController:(UIViewController *)controller NS_SWIFT_NAME(startTracing(controller:));
+ (void)stopTracing NS_SWIFT_NAME(stopTracing());
@end

@interface PaletteDeviceStyleBridge : NSObject
+ (NSDictionary<NSString *, id> *)inspectFactoryWithTone:(float)tone warmth:(float)warmth NS_SWIFT_NAME(inspectFactory(tone:warmth:));
+ (NSDictionary<NSString *, id> *)configureOutput:(AVCapturePhotoOutput *)output enabled:(BOOL)enabled NS_SWIFT_NAME(configure(output:enabled:));
+ (NSDictionary<NSString *, id> *)applyPreview:(AVCaptureVideoPreviewLayer *)layer enabled:(BOOL)enabled tone:(float)tone warmth:(float)warmth NS_SWIFT_NAME(apply(preview:enabled:tone:warmth:));
+ (NSDictionary<NSString *, id> *)applyPhoto:(AVCapturePhotoSettings *)settings tone:(float)tone warmth:(float)warmth NS_SWIFT_NAME(apply(photo:tone:warmth:));
@end

@interface PaletteSoftwareRenderer : NSObject
+ (NSDictionary<NSString *, id> *)inspect NS_SWIFT_NAME(inspect());
+ (NSDictionary<NSString *, id> *)probeNativeProcessorWithLog:(void (^)(NSDictionary<NSString *, id> *))log NS_SWIFT_NAME(probeNativeProcessor(log:));
+ (NSDictionary<NSString *, id> *)probeNativeProcessorPreparing:(BOOL)prepare log:(void (^)(NSDictionary<NSString *, id> *))eventLogger NS_SWIFT_NAME(probeNativeProcessor(preparing:log:));
+ (NSDictionary<NSString *, id> *)syntheticProbe:(NSDictionary<NSString *, NSString *> *)options NS_SWIFT_NAME(syntheticProbe(options:));
- (instancetype)initWithConfiguration:(NSDictionary<NSString *, NSString *> *)options NS_SWIFT_NAME(init(configuration:));
@property (nonatomic, readonly) NSDictionary<NSString *, id> *status;
- (NSDictionary<NSString *, id> *)renderPixelBuffer:(CVPixelBufferRef)input options:(NSDictionary<NSString *, NSString *> *)options NS_SWIFT_NAME(render(pixelBuffer:options:));
- (nullable NSData *)colorCubeWithOptions:(NSDictionary<NSString *, NSString *> *)options
    NS_SWIFT_NAME(colorCube(options:));
@end
NS_ASSUME_NONNULL_END
