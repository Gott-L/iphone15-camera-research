#import "PaletteNativeBridge.h"
#import <AVFoundation/AVFoundation.h>
#import <math.h>
#import <string.h>

// Device-supported legacy AVSemanticStyle is used to investigate genuine inputs.
// No capability flags, format gates, shaders or tuning/calibration are replaced.
static NSMethodSignature *PDSMethod(id target, NSString *name, NSUInteger count, const char *result) {
    NSMethodSignature *s = [target methodSignatureForSelector:NSSelectorFromString(name)];
    return s && s.numberOfArguments == count && strcmp(s.methodReturnType,result)==0 ? s : nil;
}
static id PDSRead(id target, NSString *name) {
    NSMethodSignature *s = [target methodSignatureForSelector:NSSelectorFromString(name)];
    if (!s || s.numberOfArguments!=2) return NSNull.null;
    NSInvocation *i=[NSInvocation invocationWithMethodSignature:s];i.target=target;i.selector=NSSelectorFromString(name);[i invoke];
    const char *t=s.methodReturnType;
    if (t[0]=='@') { __unsafe_unretained id value=nil;[i getReturnValue:&value];return value ?: NSNull.null; }
    if (!strcmp(t,"B") || !strcmp(t,"c")) { BOOL b=NO;[i getReturnValue:&b];return @(b); }
    if (!strcmp(t,"f")) { float f=0;[i getReturnValue:&f];return isfinite(f)?@(f):NSNull.null; }
    return NSNull.null;
}
static BOOL PDSParametersMatch(NSDictionary *report,float tone,float warmth) {
    id t=report[@"actualTone"],w=report[@"actualWarmth"];
    return [t isKindOfClass:NSNumber.class] && [w isKindOfClass:NSNumber.class] &&
        fabsf([t floatValue]-tone)<0.00001f && fabsf([w floatValue]-warmth)<0.00001f;
}
static BOOL PDSBool(id target, NSString *name, BOOL value) {
    NSMethodSignature *s=PDSMethod(target,name,3,"v");
    if (!s || (strcmp([s getArgumentTypeAtIndex:2],"B") && strcmp([s getArgumentTypeAtIndex:2],"c"))) return NO;
    NSInvocation *i=[NSInvocation invocationWithMethodSignature:s];i.target=target;i.selector=NSSelectorFromString(name);[i setArgument:&value atIndex:2];[i invoke];return YES;
}
static id PDSStyle(float tone,float warmth,NSMutableDictionary *report) {
    if (!isfinite(tone)||!isfinite(warmth)||fabsf(tone)>1||fabsf(warmth)>1) { report[@"reason"]=@"invalid parameters";return nil; }
    Class cls=NSClassFromString(@"AVSemanticStyle");
    NSString *name=@"semanticStyleWithToneBias:warmthBias:";
    NSMethodSignature *s=PDSMethod(cls,name,4,"@");
    if (!s || strcmp([s getArgumentTypeAtIndex:2],"f") || strcmp([s getArgumentTypeAtIndex:3],"f")) {
        report[@"reason"]=@"native float factory unavailable";return nil;
    }
    NSInvocation *i=[NSInvocation invocationWithMethodSignature:s];i.target=cls;i.selector=NSSelectorFromString(name);
    [i setArgument:&tone atIndex:2];[i setArgument:&warmth atIndex:3];[i invoke];
    __unsafe_unretained id style=nil;[i getReturnValue:&style];
    if (!style) { report[@"reason"]=@"native factory returned nil";return nil; }
    report[@"factoryABIValidated"]=@YES;
    report[@"style"]=@{@"class":NSStringFromClass([style class]),@"tone":PDSRead(style,@"toneBias"),@"warmth":PDSRead(style,@"warmthBias"),@"subject":PDSRead(style,@"subjectBias")};
    return style;
}

@implementation PaletteDeviceStyleBridge
+ (NSDictionary *)inspectFactoryWithTone:(float)tone warmth:(float)warmth {
    NSMutableDictionary *r=[@{@"stage":@"device_style_factory",@"accepted":@NO,@"engine":@"device legacy AVSemanticStyle"} mutableCopy];
    @try { r[@"accepted"]=@(PDSStyle(tone,warmth,r)!=nil); }
    @catch(NSException *e){r[@"exception"]=e.reason ?: e.name;}
    return r;
}
+ (NSDictionary *)configureOutput:(AVCapturePhotoOutput *)output enabled:(BOOL)enabled {
    NSMutableDictionary *r=[@{@"stage":@"device_style_photo_configuration",@"accepted":@NO,@"requested":@(enabled),@"engine":@"device legacy AVSemanticStyle"} mutableCopy];
    @try {
        id supported=PDSRead(output,@"isSemanticStyleRenderingSupported");r[@"supported"]=supported;
        if (enabled && (![supported isKindOfClass:NSNumber.class] || ![supported boolValue])) {r[@"reason"]=@"device output reports unsupported";return r;}
        BOOL called=PDSBool(output,@"setSemanticStyleRenderingEnabled:",enabled);
        id actual=PDSRead(output,@"isSemanticStyleRenderingEnabled");r[@"enabled"]=actual;
        r[@"accepted"]=@(called && [actual isKindOfClass:NSNumber.class] && [actual boolValue]==enabled);
    } @catch(NSException *e){r[@"exception"]=e.reason ?: e.name;}
    return r;
}
+ (NSDictionary *)applyPreview:(AVCaptureVideoPreviewLayer *)layer enabled:(BOOL)enabled tone:(float)tone warmth:(float)warmth {
    NSMutableDictionary *r=[@{@"stage":@"device_style_preview",@"accepted":@NO,@"requested":@(enabled),@"engine":@"device legacy AVSemanticStyle"} mutableCopy];
    @try {
        id supported=PDSRead(layer,@"isSemanticStyleRenderingSupported");r[@"supported"]=supported;
        if (enabled && (![supported isKindOfClass:NSNumber.class] || ![supported boolValue])) {r[@"reason"]=@"device preview reports unsupported";return r;}
        if (!PDSBool(layer,@"setSemanticStyleRenderingEnabled:",enabled)) {r[@"reason"]=@"typed native setter unavailable";return r;}
        if (enabled) {
            id style=PDSStyle(tone,warmth,r);if(!style)return r;
            NSMethodSignature *s=PDSMethod(layer,@"setSemanticStyle:animated:",4,"v");
            if(!s || strcmp([s getArgumentTypeAtIndex:2],"@") || (strcmp([s getArgumentTypeAtIndex:3],"B")&&strcmp([s getArgumentTypeAtIndex:3],"c")))return r;
            NSInvocation *i=[NSInvocation invocationWithMethodSignature:s];i.target=layer;i.selector=NSSelectorFromString(@"setSemanticStyle:animated:");
            BOOL animated=NO;[i setArgument:&style atIndex:2];[i setArgument:&animated atIndex:3];[i invoke];
            id actual=PDSRead(layer,@"semanticStyle");r[@"actualTone"]=PDSRead(actual,@"toneBias");r[@"actualWarmth"]=PDSRead(actual,@"warmthBias");
        }
        id active=PDSRead(layer,@"isSemanticStyleRenderingEnabled");r[@"enabled"]=active;
        r[@"parametersMatch"]=@(!enabled || PDSParametersMatch(r,tone,warmth));
        r[@"accepted"]=@([active isKindOfClass:NSNumber.class] && [active boolValue]==enabled && (!enabled || PDSParametersMatch(r,tone,warmth)));
        r[@"limitation"]=@"Native preview parameters accepted; visible pixel effect must be separately verified";
    } @catch(NSException *e){r[@"exception"]=e.reason ?: e.name;}
    return r;
}
+ (NSDictionary *)applyPhoto:(AVCapturePhotoSettings *)settings tone:(float)tone warmth:(float)warmth {
    NSMutableDictionary *r=[@{@"stage":@"device_style_photo_request",@"accepted":@NO,@"engine":@"device legacy AVSemanticStyle"} mutableCopy];
    @try {
        id style=PDSStyle(tone,warmth,r);if(!style)return r;
        NSMethodSignature *s=PDSMethod(settings,@"setSemanticStyle:",3,"v");
        if(!s || strcmp([s getArgumentTypeAtIndex:2],"@"))return r;
        NSInvocation *i=[NSInvocation invocationWithMethodSignature:s];i.target=settings;i.selector=NSSelectorFromString(@"setSemanticStyle:");[i setArgument:&style atIndex:2];[i invoke];
        id actual=PDSRead(settings,@"semanticStyle");r[@"actualTone"]=PDSRead(actual,@"toneBias");r[@"actualWarmth"]=PDSRead(actual,@"warmthBias");r[@"parametersMatch"]=@(PDSParametersMatch(r,tone,warmth));r[@"accepted"]=@(actual && actual!=NSNull.null && PDSParametersMatch(r,tone,warmth));
    } @catch(NSException *e){r[@"exception"]=e.reason ?: e.name;}
    return r;
}
@end
