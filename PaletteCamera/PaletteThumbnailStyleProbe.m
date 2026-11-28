#import "PaletteNativeBridge.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <string.h>

@interface PaletteThumbnailStyleProbe ()
@property(nonatomic,strong) AVCaptureSession *session;
@property(nonatomic,strong) AVCaptureOutput *output;
@property(nonatomic,strong) id currentContents;
@property(nonatomic,strong) NSMutableDictionary *state;
@property(nonatomic,copy) void (^logger)(NSDictionary *);
@property(nonatomic,strong) dispatch_queue_t queue;
@property(nonatomic,strong) NSArray *styles;
@end
@implementation PaletteThumbnailStyleProbe
- (instancetype)initWithLog:(void (^)(NSDictionary *))log {
    if((self=[super init])) { _logger=[log copy];_queue=dispatch_queue_create("local.palette.native-thumbnail",DISPATCH_QUEUE_SERIAL);
        _state=[@{@"stage":@"native_thumbnail_styles",@"contentsReceived":@NO,@"scope":@"Actual native output; original format gates and calibration retained"} mutableCopy]; }
    return self;
}
- (NSDictionary *)report { @synchronized(self){return self.state.copy;} }
- (id)contents { @synchronized(self){return self.currentContents;} }
- (void)recordValue:(id)value forKey:(NSString *)key { @synchronized(self){self.state[key]=value;} }
- (void)emit {if(self.logger)self.logger(self.report);}
- (id)styleWithCast:(NSString *)cast {
    Class cls=NSClassFromString(@"AVCaptureSmartStyle");SEL sel=NSSelectorFromString(@"styleWithCast:intensity:toneBias:colorBias:");
    NSMethodSignature *s=[cls methodSignatureForSelector:sel];
    if(!s || s.numberOfArguments!=6 || strcmp(s.methodReturnType,"@") || strcmp([s getArgumentTypeAtIndex:2],"@"))return nil;
    for(NSUInteger n=3;n<6;n++)if(strcmp([s getArgumentTypeAtIndex:n],"f"))return nil;
    NSInvocation *i=[NSInvocation invocationWithMethodSignature:s];i.target=cls;i.selector=sel;
    float intensity=1,tone=0,color=0;[i setArgument:&cast atIndex:2];[i setArgument:&intensity atIndex:3];[i setArgument:&tone atIndex:4];[i setArgument:&color atIndex:5];[i invoke];
    __unsafe_unretained id result=nil;[i getReturnValue:&result];return result;
}
- (void)start {
    dispatch_async(self.queue,^{
        @try {
            Class cls=NSClassFromString(@"AVCaptureVideoThumbnailOutput");
            if(!cls || ![cls isSubclassOfClass:AVCaptureOutput.class]){[self recordValue:@"native thumbnail output unavailable" forKey:@"reason"];[self emit];return;}
            NSMutableArray *styles=NSMutableArray.new;
            Class styleClass=NSClassFromString(@"AVCaptureSmartStyle");SEL identity=NSSelectorFromString(@"identityStyle");
            NSMethodSignature *factory=[styleClass methodSignatureForSelector:identity];
            if(factory.numberOfArguments==2 && !strcmp(factory.methodReturnType,"@")) {
                id item=((id(*)(id,SEL))objc_msgSend)(styleClass,identity);if(item)[styles addObject:item];
            }
            for(NSString *name in @[@"AVSmartStyleCastTypeWarmAuthentic",@"AVSmartStyleCastTypeCool"]) {
                void *symbol=dlsym(RTLD_DEFAULT,name.UTF8String);
                if(!symbol)continue;
                id cast=(__bridge id)*(void *const *)symbol;
                if(![cast isKindOfClass:NSString.class])continue;
                id item=[self styleWithCast:cast];if(item)[styles addObject:item];
            }
            [self recordValue:@(styles.count) forKey:@"availableStyleCount"];
            if(styles.count!=3){[self recordValue:@"verified native style constants/factory unavailable" forKey:@"reason"];[self emit];return;}
            id output=[[cls alloc] init];
            NSMethodSignature *size=[output methodSignatureForSelector:NSSelectorFromString(@"setThumbnailSize:")];
            NSMethodSignature *set=[output methodSignatureForSelector:NSSelectorFromString(@"setSmartStyles:")];
            NSMethodSignature *delegate=[output methodSignatureForSelector:NSSelectorFromString(@"setThumbnailContentsDelegate:")];
            if(size.numberOfArguments!=3 || strcmp(size.methodReturnType,"v") || strncmp([size getArgumentTypeAtIndex:2],"{CGSize=",8) || set.numberOfArguments!=3 || strcmp(set.methodReturnType,"v") || strcmp([set getArgumentTypeAtIndex:2],"@") || delegate.numberOfArguments!=3 || strcmp(delegate.methodReturnType,"v") || strcmp([delegate getArgumentTypeAtIndex:2],"@")) {
                [self recordValue:@"thumbnail output ABI mismatch" forKey:@"reason"];[self emit];return;
            }
            NSInvocation *inv=[NSInvocation invocationWithMethodSignature:size];inv.target=output;inv.selector=NSSelectorFromString(@"setThumbnailSize:");CGSize thumbnail=CGSizeMake(120,120);[inv setArgument:&thumbnail atIndex:2];[inv invoke];
            self.styles=styles;
            ((void(*)(id,SEL,id))objc_msgSend)(output,NSSelectorFromString(@"setSmartStyles:"),@[styles[0]]);
            [self recordValue:@1 forKey:@"requestedStyleCount"];
            [self recordValue:@0 forKey:@"selectedStyleIndex"];
            [self recordValue:@"Full source rectangle; style pixel effect remains unverified" forKey:@"displayMode"];
            ((void(*)(id,SEL,id))objc_msgSend)(output,NSSelectorFromString(@"setThumbnailContentsDelegate:"),self);
            AVCaptureDevice *device=[AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera mediaType:AVMediaTypeVideo position:AVCaptureDevicePositionBack];
            NSError *error=nil;AVCaptureDeviceInput *input=[AVCaptureDeviceInput deviceInputWithDevice:device error:&error];
            AVCaptureSession *session=AVCaptureSession.new;session.sessionPreset=AVCaptureSessionPresetPhoto;
            if(!input || ![session canAddInput:input]){[self recordValue:error.localizedDescription ?: @"input unavailable" forKey:@"reason"];[self emit];return;}
            [session addInput:input];
            if(![session canAddOutput:output]){[self recordValue:@"session rejects native output" forKey:@"reason"];[self emit];return;}
            [session addOutput:output];self.session=session;self.output=output;
            [session startRunning];[self recordValue:@(session.running) forKey:@"running"];
            SEL gate=NSSelectorFromString(@"isSmartStyleRenderingSupported");NSMethodSignature *g=[device.activeFormat methodSignatureForSelector:gate];
            if(g.numberOfArguments==2 && (!strcmp(g.methodReturnType,"B") || !strcmp(g.methodReturnType,"c")))[self recordValue:@(((BOOL(*)(id,SEL))objc_msgSend)(device.activeFormat,gate)) forKey:@"originalFormatSupport"];
            [self emit];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,60*NSEC_PER_SEC),self.queue,^{[self stopOnQueue];});
        } @catch(NSException *e) {[self recordValue:e.reason ?: e.name forKey:@"exception"];[self emit];[self stopOnQueue];}
    });
}
- (void)videoThumbnailOutput:(id)output willBeginRenderingThumbnailsWithContents:(id)contents {
    @synchronized(self) {self.currentContents=contents;[self recordValue:@(contents!=nil) forKey:@"contentsReceived"];[self recordValue:contents ? NSStringFromClass([contents class]) : @"nil" forKey:@"contentsClass"];}
    [self emit];
}
- (void)videoThumbnailOutputWillEndRenderingThumbnails:(id)output { @synchronized(self){[self recordValue:@YES forKey:@"contentsEnded"];}[self emit]; }
- (CGRect)contentsRectAtIndex:(NSUInteger)index {
    // The filter atlas helper does not establish a Smart Styles atlas layout.
    // Request one style and show its entire returned surface for valid A/B tests.
    return index==0 ? CGRectMake(0,0,1,1) : CGRectZero;
}
- (void)selectStyleAtIndex:(NSUInteger)index {
    dispatch_async(self.queue,^{
        @try {
            if(index>=self.styles.count || !self.session.running || !self.output)return;
            [self.session beginConfiguration];
            @try {((void(*)(id,SEL,id))objc_msgSend)(self.output,NSSelectorFromString(@"setSmartStyles:"),@[self.styles[index]]);}
            @finally {[self.session commitConfiguration];}
            [self recordValue:@(index) forKey:@"selectedStyleIndex"];
            SEL getter=NSSelectorFromString(@"smartStyles");NSMethodSignature *s=[self.output methodSignatureForSelector:getter];
            if(s.numberOfArguments==2 && !strcmp(s.methodReturnType,"@")) {
                id readback=((id(*)(id,SEL))objc_msgSend)(self.output,getter);
                if([readback isKindOfClass:NSArray.class])[self recordValue:@([readback count]) forKey:@"readbackStyleCount"];
            }
            [self emit];
        } @catch(NSException *e){[self recordValue:e.reason ?: e.name forKey:@"exception"];[self emit];}
    });
}
- (void)stopOnQueue {if(self.session.running)[self.session stopRunning];if(self.output && self.session)[self.session removeOutput:self.output];self.output=nil;self.session=nil;self.styles=nil;@synchronized(self){[self recordValue:@NO forKey:@"running"];[self recordValue:@YES forKey:@"finished"];}[self emit];}
- (void)stop {dispatch_async(self.queue,^{[self stopOnQueue];});}
@end
