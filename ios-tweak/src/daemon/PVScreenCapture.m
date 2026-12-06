// ios-tweak/src/daemon/PVScreenCapture.m
#import "PVScreenCapture.h"
#import "../common/PVProtocol.h"
#import <ImageIO/ImageIO.h>
#import <dlfcn.h>
#import <math.h>

typedef struct __IOSurface *PVIOSurfaceRef;
typedef PVIOSurfaceRef (*PV_IOSurfaceCreate)(CFDictionaryRef properties);
typedef kern_return_t (*PV_IOSurfaceLock)(PVIOSurfaceRef buffer, uint32_t options, uint32_t *seed);
typedef kern_return_t (*PV_IOSurfaceUnlock)(PVIOSurfaceRef buffer, uint32_t options, uint32_t *seed);
typedef void *(*PV_IOSurfaceGetBaseAddress)(PVIOSurfaceRef buffer);
typedef size_t (*PV_IOSurfaceGetBytesPerRow)(PVIOSurfaceRef buffer);
typedef size_t (*PV_IOSurfaceGetAllocSize)(PVIOSurfaceRef buffer);
typedef size_t (*PV_IOSurfaceAlignProperty)(CFStringRef property, size_t value);

// Note: First parameter is kern_return_t by value (0 for main display), NOT a pointer.
typedef void (*PV_CARenderServerRenderDisplay)(kern_return_t a, CFStringRef displayName, PVIOSurfaceRef surface, int32_t x, int32_t y);
typedef CFIndex (*PV_CARenderServerGetDirtyFrameCount)(void *ctx);
typedef CFTypeRef (*PV_MGCopyAnswer)(CFStringRef key);

static PV_IOSurfaceCreate fn_IOSurfaceCreate = NULL;
static PV_IOSurfaceLock fn_IOSurfaceLock = NULL;
static PV_IOSurfaceUnlock fn_IOSurfaceUnlock = NULL;
static PV_IOSurfaceGetBaseAddress fn_IOSurfaceGetBaseAddress = NULL;
static PV_IOSurfaceGetBytesPerRow fn_IOSurfaceGetBytesPerRow = NULL;
static PV_IOSurfaceGetAllocSize fn_IOSurfaceGetAllocSize = NULL;
static PV_IOSurfaceAlignProperty fn_IOSurfaceAlignProperty = NULL;
static PV_CARenderServerRenderDisplay fn_CARenderServerRenderDisplay = NULL;
static PV_CARenderServerGetDirtyFrameCount fn_CARenderServerGetDirtyFrameCount = NULL;
static PV_MGCopyAnswer fn_MGCopyAnswer = NULL;
static CFStringRef *sym_kIOSurfaceBytesPerRow = NULL;

@interface PVScreenCapture ()
@property (nonatomic, assign) PVIOSurfaceRef surface;
@property (nonatomic, assign) NSInteger surfaceW;
@property (nonatomic, assign) NSInteger surfaceH;
@property (nonatomic, assign) NSInteger nativeWidth;
@property (nonatomic, assign) NSInteger nativeHeight;
@property (nonatomic, assign) CFIndex lastDirtyCount;
@property (nonatomic, strong) NSData *cachedJPEG;
@property (nonatomic, assign) uint16_t cachedW;
@property (nonatomic, assign) uint16_t cachedH;
@property (nonatomic, strong) NSLock *captureLock;
@end

@implementation PVScreenCapture

+ (void)loadSymbols {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *ioSurf = dlopen("/System/Library/Frameworks/IOSurface.framework/IOSurface", RTLD_LAZY);
        if (!ioSurf) ioSurf = dlopen("/System/Library/PrivateFrameworks/IOSurface.framework/IOSurface", RTLD_LAZY);
        if (ioSurf) {
            fn_IOSurfaceCreate = (PV_IOSurfaceCreate)dlsym(ioSurf, "IOSurfaceCreate");
            fn_IOSurfaceLock = (PV_IOSurfaceLock)dlsym(ioSurf, "IOSurfaceLock");
            fn_IOSurfaceUnlock = (PV_IOSurfaceUnlock)dlsym(ioSurf, "IOSurfaceUnlock");
            fn_IOSurfaceGetBaseAddress = (PV_IOSurfaceGetBaseAddress)dlsym(ioSurf, "IOSurfaceGetBaseAddress");
            fn_IOSurfaceGetBytesPerRow = (PV_IOSurfaceGetBytesPerRow)dlsym(ioSurf, "IOSurfaceGetBytesPerRow");
            fn_IOSurfaceGetAllocSize = (PV_IOSurfaceGetAllocSize)dlsym(ioSurf, "IOSurfaceGetAllocSize");
            fn_IOSurfaceAlignProperty = (PV_IOSurfaceAlignProperty)dlsym(ioSurf, "IOSurfaceAlignProperty");
            sym_kIOSurfaceBytesPerRow = (CFStringRef *)dlsym(ioSurf, "kIOSurfaceBytesPerRow");
        }

        void *qc = dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_LAZY);
        if (qc) {
            fn_CARenderServerRenderDisplay = (PV_CARenderServerRenderDisplay)dlsym(qc, "CARenderServerRenderDisplay");
            fn_CARenderServerGetDirtyFrameCount = (PV_CARenderServerGetDirtyFrameCount)dlsym(qc, "CARenderServerGetDirtyFrameCount");
        }

        void *mg = dlopen("/usr/lib/libMobileGestalt.dylib", RTLD_LAZY);
        if (mg) {
            fn_MGCopyAnswer = (PV_MGCopyAnswer)dlsym(mg, "MGCopyAnswer");
        }
    });
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [PVScreenCapture loadSymbols];
        _captureLock = [NSLock new];
        _scale = 0.5;
        _jpegQuality = 0.65;
        _targetFPS = 30;
        _nativeWidth = 1170;
        _nativeHeight = 2532;
        _lastDirtyCount = -1;
        [self detectScreenResolution];
    }
    return self;
}

- (void)dealloc {
    if (_surface) {
        CFRelease(_surface);
        _surface = NULL;
    }
}

- (void)detectScreenResolution {
    if (!fn_MGCopyAnswer) return;
    CFTypeRef wRef = fn_MGCopyAnswer(CFSTR("main-screen-width"));
    CFTypeRef hRef = fn_MGCopyAnswer(CFSTR("main-screen-height"));
    if (wRef && CFGetTypeID(wRef) == CFNumberGetTypeID()) {
        NSInteger w = [(__bridge NSNumber *)wRef integerValue];
        if (w > 0) _nativeWidth = w;
    }
    if (hRef && CFGetTypeID(hRef) == CFNumberGetTypeID()) {
        NSInteger h = [(__bridge NSNumber *)hRef integerValue];
        if (h > 0) _nativeHeight = h;
    }
    if (wRef) CFRelease(wRef);
    if (hRef) CFRelease(hRef);
}

- (BOOL)ensureNativeSurface {
    if (!fn_IOSurfaceCreate) return NO;
    NSInteger w = _nativeWidth;
    NSInteger h = _nativeHeight;
    if (_surface && _surfaceW == w && _surfaceH == h) return YES;

    if (_surface) {
        CFRelease(_surface);
        _surface = NULL;
    }

    NSInteger bytesPerElement = 4;
    size_t rawRow = (size_t)(w * bytesPerElement);
    size_t bytesPerRow = (fn_IOSurfaceAlignProperty && sym_kIOSurfaceBytesPerRow)
        ? fn_IOSurfaceAlignProperty(*sym_kIOSurfaceBytesPerRow, rawRow)
        : ((rawRow + 63) & ~63);
    size_t allocSize = bytesPerRow * (size_t)h;

    NSMutableDictionary *props = [@{
        @"IOSurfaceWidth": @(w),
        @"IOSurfaceHeight": @(h),
        @"IOSurfaceBytesPerElement": @(bytesPerElement),
        @"IOSurfaceBytesPerRow": @(bytesPerRow),
        @"IOSurfaceAllocSize": @(allocSize),
        @"IOSurfacePixelFormat": @(0x42475241) // 'BGRA'
    } mutableCopy];

    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (cs) {
        CFPropertyListRef csPlist = CGColorSpaceCopyPropertyList(cs);
        if (csPlist) {
            props[@"IOSurfaceColorSpace"] = CFBridgingRelease(csPlist);
        }
        CGColorSpaceRelease(cs);
    }

    _surface = fn_IOSurfaceCreate((__bridge CFDictionaryRef)props);
    if (_surface) {
        _surfaceW = w;
        _surfaceH = h;
        return YES;
    }
    return NO;
}

- (NSData *)encodeSurfaceToJPEG:(PVIOSurfaceRef)surface
                    nativeWidth:(NSInteger)nw
                   nativeHeight:(NSInteger)nh
                          scale:(CGFloat)scale
                       outWidth:(uint16_t *)outW
                      outHeight:(uint16_t *)outH {
    if (!surface || !fn_IOSurfaceLock || !fn_IOSurfaceUnlock || !fn_IOSurfaceGetBaseAddress) return nil;

    uint32_t seed = 0;
    if (fn_IOSurfaceLock(surface, 0x00000001 /* kIOSurfaceLockReadOnly */, &seed) != 0) {
        return nil;
    }

    void *baseAddr = fn_IOSurfaceGetBaseAddress(surface);
    size_t bytesPerRow = fn_IOSurfaceGetBytesPerRow(surface);
    size_t allocSize = fn_IOSurfaceGetAllocSize ? fn_IOSurfaceGetAllocSize(surface) : (bytesPerRow * (size_t)nh);

    NSData *jpegData = nil;
    if (baseAddr && bytesPerRow > 0 && allocSize >= bytesPerRow * (size_t)nh) {
        CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
        CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, baseAddr, allocSize, NULL);
        if (provider && colorSpace) {
            CGBitmapInfo bitmapInfo = kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little;
            CGImageRef fullImage = CGImageCreate(
                (size_t)nw,
                (size_t)nh,
                8,
                32,
                bytesPerRow,
                colorSpace,
                bitmapInfo,
                provider,
                NULL,
                false,
                kCGRenderingIntentDefault
            );
            if (fullImage) {
                CGImageRef targetImage = NULL;
                NSInteger dstW = ((NSInteger)(nw * scale)) & ~1;
                NSInteger dstH = ((NSInteger)(nh * scale)) & ~1;
                if (dstW < 120) dstW = 120;
                if (dstH < 120) dstH = 120;

                if (scale < 0.98) {
                    CGContextRef ctx = CGBitmapContextCreate(
                        NULL,
                        (size_t)dstW,
                        (size_t)dstH,
                        8,
                        (size_t)(dstW * 4),
                        colorSpace,
                        kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little
                    );
                    if (ctx) {
                        CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
                        CGContextDrawImage(ctx, CGRectMake(0, 0, dstW, dstH), fullImage);
                        targetImage = CGBitmapContextCreateImage(ctx);
                        CGContextRelease(ctx);
                    }
                }
                if (!targetImage) {
                    targetImage = CGImageRetain(fullImage);
                    dstW = nw;
                    dstH = nh;
                }

                NSMutableData *outData = [NSMutableData data];
                CGImageDestinationRef dest = CGImageDestinationCreateWithData(
                    (__bridge CFMutableDataRef)outData,
                    CFSTR("public.jpeg"),
                    1,
                    NULL
                );
                if (dest) {
                    NSDictionary *opts = @{
                        (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(_jpegQuality)
                    };
                    CGImageDestinationAddImage(dest, targetImage, (__bridge CFDictionaryRef)opts);
                    if (CGImageDestinationFinalize(dest)) {
                        jpegData = outData;
                        if (outW) *outW = (uint16_t)dstW;
                        if (outH) *outH = (uint16_t)dstH;
                    }
                    CFRelease(dest);
                }
                CGImageRelease(targetImage);
                CGImageRelease(fullImage);
            }
        }
        if (provider) CGDataProviderRelease(provider);
        if (colorSpace) CGColorSpaceRelease(colorSpace);
    }

    fn_IOSurfaceUnlock(surface, 0x00000001, &seed);
    return jpegData;
}

- (NSData *)captureJPEGFrameWithWidth:(uint16_t *)outWidth height:(uint16_t *)outHeight orientation:(uint8_t *)outOrientation {
    if (!fn_CARenderServerRenderDisplay) return nil;

    [_captureLock lock];
    @try {
        if (fn_CARenderServerGetDirtyFrameCount && _cachedJPEG) {
            CFIndex dirty = fn_CARenderServerGetDirtyFrameCount(NULL);
            if (dirty == _lastDirtyCount) {
                if (outWidth) *outWidth = _cachedW;
                if (outHeight) *outHeight = _cachedH;
                if (outOrientation) *outOrientation = 1;
                return _cachedJPEG;
            }
            _lastDirtyCount = dirty;
        }

        if (![self ensureNativeSurface]) return nil;

        // First parameter MUST be 0 (kern_return_t by value), NOT a pointer!
        fn_CARenderServerRenderDisplay(0, CFSTR("LCD"), _surface, 0, 0);

        CGFloat clampedScale = fmax(0.25, fmin(1.0, _scale));
        uint16_t w = 0, h = 0;
        NSData *jpeg = [self encodeSurfaceToJPEG:_surface
                                     nativeWidth:_nativeWidth
                                    nativeHeight:_nativeHeight
                                           scale:clampedScale
                                        outWidth:&w
                                       outHeight:&h];
        if (jpeg && jpeg.length > 0) {
            _cachedJPEG = jpeg;
            _cachedW = w;
            _cachedH = h;
            if (outWidth) *outWidth = w;
            if (outHeight) *outHeight = h;
            if (outOrientation) *outOrientation = 1;
            return jpeg;
        }
    } @finally {
        [_captureLock unlock];
    }
    return nil;
}

@end
