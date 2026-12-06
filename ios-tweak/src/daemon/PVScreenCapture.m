// ios-tweak/src/daemon/PVScreenCapture.m
#import "PVScreenCapture.h"
#import "../common/PVProtocol.h"
#import <CoreImage/CoreImage.h>
#import <IOSurface/IOSurfaceRef.h>
#import <ImageIO/ImageIO.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <math.h>

typedef struct __IOSurfaceAccelerator *PVIOSurfaceAcceleratorRef;

extern kern_return_t IOSurfaceAcceleratorCreate(CFAllocatorRef allocator, CFDictionaryRef properties, PVIOSurfaceAcceleratorRef *acceleratorOut);
extern CFRunLoopSourceRef IOSurfaceAcceleratorGetRunLoopSource(PVIOSurfaceAcceleratorRef accelerator);
extern kern_return_t IOSurfaceAcceleratorTransferSurface(PVIOSurfaceAcceleratorRef accelerator, IOSurfaceRef sourceBuffer, IOSurfaceRef destinationBuffer, void *p1, void *p2, void *p3, void *p4);
extern void CARenderServerRenderDisplay(kern_return_t a, CFStringRef b, IOSurfaceRef surface, int32_t x, int32_t y);
extern CFIndex CARenderServerGetDirtyFrameCount(void *ctx);

typedef CFTypeRef (*PV_MGCopyAnswer)(CFStringRef key);

@interface PVScreenCapture ()
@property (nonatomic, assign) IOSurfaceRef srcSurface;
@property (nonatomic, assign) IOSurfaceRef dstSurface;
@property (nonatomic, assign) PVIOSurfaceAcceleratorRef accelerator;
@property (nonatomic, assign) BOOL accelInitAttempted;
@property (nonatomic, assign) NSInteger surfaceW;
@property (nonatomic, assign) NSInteger surfaceH;
@property (nonatomic, assign) NSInteger nativeWidth;
@property (nonatomic, assign) NSInteger nativeHeight;
@property (nonatomic, assign) CFIndex lastDirtyCount;
@property (nonatomic, strong) NSData *cachedJPEG;
@property (nonatomic, assign) uint16_t cachedW;
@property (nonatomic, assign) uint16_t cachedH;
@property (nonatomic, strong) NSLock *captureLock;
@property (nonatomic, strong) CIContext *ciContext;
@property (nonatomic, copy, readwrite) NSString *lastStatus;
@end

@implementation PVScreenCapture

- (instancetype)init {
    self = [super init];
    if (self) {
        _captureLock = [NSLock new];
        _scale = 0.5;
        _jpegQuality = 0.65;
        _targetFPS = 30;
        _nativeWidth = 750;
        _nativeHeight = 1334;
        _lastDirtyCount = -1;
        _lastStatus = @"init";
        [self detectScreenResolution];
    }
    return self;
}

- (void)dealloc {
    if (_srcSurface) {
        CFRelease(_srcSurface);
        _srcSurface = NULL;
    }
    if (_dstSurface) {
        CFRelease(_dstSurface);
        _dstSurface = NULL;
    }
    if (_accelerator) {
        CFRelease(_accelerator);
        _accelerator = NULL;
    }
}

- (void)detectScreenResolution {
    void *mg = dlopen("/usr/lib/libMobileGestalt.dylib", RTLD_LAZY);
    if (mg) {
        PV_MGCopyAnswer fn = (PV_MGCopyAnswer)dlsym(mg, "MGCopyAnswer");
        if (fn) {
            CFTypeRef wRef = fn(CFSTR("main-screen-width"));
            CFTypeRef hRef = fn(CFSTR("main-screen-height"));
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
    }
}

- (NSDictionary *)surfacePropertiesForWidth:(NSInteger)w height:(NSInteger)h {
    int bytesPerElement = 4;
    size_t bytesPerRow = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, (size_t)(bytesPerElement * w));
    if (bytesPerRow == 0) {
        bytesPerRow = ((size_t)(bytesPerElement * w) + 63) & ~63;
    }
    size_t allocSize = bytesPerRow * (size_t)h;

    NSMutableDictionary *props = [@{
        (__bridge NSString *)kIOSurfaceWidth: @(w),
        (__bridge NSString *)kIOSurfaceHeight: @(h),
        (__bridge NSString *)kIOSurfaceBytesPerElement: @(bytesPerElement),
        (__bridge NSString *)kIOSurfaceBytesPerRow: @(bytesPerRow),
        (__bridge NSString *)kIOSurfaceAllocSize: @(allocSize),
        (__bridge NSString *)kIOSurfacePixelFormat: @(0x42475241) // 'BGRA'
    } mutableCopy];

    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (cs) {
        CFPropertyListRef csPlist = CGColorSpaceCopyPropertyList(cs);
        if (csPlist) {
            props[@"IOSurfaceColorSpace"] = CFBridgingRelease(csPlist);
        }
        CGColorSpaceRelease(cs);
    }
    return props;
}

- (BOOL)ensureSurfaces {
    NSInteger w = _nativeWidth;
    NSInteger h = _nativeHeight;
    if (_srcSurface && _dstSurface && _surfaceW == w && _surfaceH == h) {
        return YES;
    }

    if (_srcSurface) { CFRelease(_srcSurface); _srcSurface = NULL; }
    if (_dstSurface) { CFRelease(_dstSurface); _dstSurface = NULL; }

    NSDictionary *props = [self surfacePropertiesForWidth:w height:h];
    _srcSurface = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    _dstSurface = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    if (!_srcSurface || !_dstSurface) {
        _lastStatus = @"IOSurfaceCreate returned NULL";
        return NO;
    }

    if (!_accelInitAttempted) {
        _accelInitAttempted = YES;
        kern_return_t accRet = IOSurfaceAcceleratorCreate(kCFAllocatorDefault, NULL, &_accelerator);
        if (accRet == KERN_SUCCESS && _accelerator) {
            CFRunLoopSourceRef rls = IOSurfaceAcceleratorGetRunLoopSource(_accelerator);
            if (rls) {
                CFRunLoopAddSource(CFRunLoopGetMain(), rls, kCFRunLoopDefaultMode);
            }
        } else {
            _accelerator = NULL;
        }
    }

    _surfaceW = w;
    _surfaceH = h;
    return YES;
}

- (NSData *)encodeSurfaceViaCoreImage:(IOSurfaceRef)surface
                          nativeWidth:(NSInteger)nw
                         nativeHeight:(NSInteger)nh
                                scale:(CGFloat)scale
                             outWidth:(uint16_t *)outW
                            outHeight:(uint16_t *)outH {
    if (!surface) return nil;
    if (!_ciContext) {
        _ciContext = [CIContext contextWithOptions:nil];
    }
    CIImage *ciImg = [CIImage imageWithIOSurface:surface];
    if (!ciImg) return nil;

    NSInteger dstW = ((NSInteger)(nw * scale)) & ~1;
    NSInteger dstH = ((NSInteger)(nh * scale)) & ~1;
    if (dstW < 120) dstW = 120;
    if (dstH < 120) dstH = 120;

    if (scale < 0.98) {
        ciImg = [ciImg imageByApplyingTransform:CGAffineTransformMakeScale((CGFloat)dstW / nw, (CGFloat)dstH / nh)];
    } else {
        dstW = nw;
        dstH = nh;
    }

    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!cs) cs = CGColorSpaceCreateDeviceRGB();
    NSData *jpeg = [_ciContext JPEGRepresentationOfImage:ciImg
                                              colorSpace:cs
                                                 options:@{
        (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(_jpegQuality)
    }];
    if (cs) CGColorSpaceRelease(cs);

    if (jpeg && jpeg.length > 0) {
        if (outW) *outW = (uint16_t)dstW;
        if (outH) *outH = (uint16_t)dstH;
        return jpeg;
    }
    return nil;
}

- (NSData *)encodeSurfaceToJPEG:(IOSurfaceRef)surface
                    nativeWidth:(NSInteger)nw
                   nativeHeight:(NSInteger)nh
                          scale:(CGFloat)scale
                       outWidth:(uint16_t *)outW
                      outHeight:(uint16_t *)outH {
    if (!surface) return nil;

    uint32_t seed = 0;
    kern_return_t lockRet = IOSurfaceLock(surface, kIOSurfaceLockReadOnly, &seed);
    if (lockRet != KERN_SUCCESS) {
        _lastStatus = [NSString stringWithFormat:@"IOSurfaceLock err=0x%x", lockRet];
        return nil;
    }

    void *baseAddr = IOSurfaceGetBaseAddress(surface);
    size_t bytesPerRow = IOSurfaceGetBytesPerRow(surface);
    size_t allocSize = IOSurfaceGetAllocSize(surface);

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
    } else {
        _lastStatus = [NSString stringWithFormat:@"Surface addr=%p row=%zu alloc=%zu", baseAddr, bytesPerRow, allocSize];
    }

    IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, &seed);
    return jpegData;
}

- (NSData *)captureJPEGFrameWithWidth:(uint16_t *)outWidth height:(uint16_t *)outHeight orientation:(uint8_t *)outOrientation {
    [_captureLock lock];
    @try {
        CFIndex dirty = CARenderServerGetDirtyFrameCount(NULL);
        if (_cachedJPEG && dirty == _lastDirtyCount) {
            if (outWidth) *outWidth = _cachedW;
            if (outHeight) *outHeight = _cachedH;
            if (outOrientation) *outOrientation = 1;
            return _cachedJPEG;
        }
        _lastDirtyCount = dirty;

        if (![self ensureSurfaces]) return nil;

        IOSurfaceRef readSurface = _srcSurface;
        CARenderServerRenderDisplay(0, CFSTR("LCD"), _srcSurface, 0, 0);

        if (_accelerator) {
            kern_return_t xfer = IOSurfaceAcceleratorTransferSurface(_accelerator, _srcSurface, _dstSurface, NULL, NULL, NULL, NULL);
            if (xfer == KERN_SUCCESS) {
                readSurface = _dstSurface;
            }
        }

        CGFloat clampedScale = fmax(0.25, fmin(1.0, _scale));
        uint16_t w = 0, h = 0;

        NSData *jpeg = [self encodeSurfaceToJPEG:readSurface
                                     nativeWidth:_nativeWidth
                                    nativeHeight:_nativeHeight
                                           scale:clampedScale
                                        outWidth:&w
                                       outHeight:&h];
        if (!jpeg || jpeg.length == 0) {
            jpeg = [self encodeSurfaceViaCoreImage:readSurface
                                       nativeWidth:_nativeWidth
                                      nativeHeight:_nativeHeight
                                             scale:clampedScale
                                          outWidth:&w
                                         outHeight:&h];
        }

        if (jpeg && jpeg.length > 0) {
            _lastStatus = [NSString stringWithFormat:@"OK %ux%u (%s)", w, h, _accelerator ? "accel" : "direct"];
            _cachedJPEG = jpeg;
            _cachedW = w;
            _cachedH = h;
            if (outWidth) *outWidth = w;
            if (outHeight) *outHeight = h;
            if (outOrientation) *outOrientation = 1;
            return jpeg;
        } else if ([_lastStatus isEqualToString:@"init"]) {
            _lastStatus = @"JPEG encode returned empty";
        }
    } @finally {
        [_captureLock unlock];
    }
    return nil;
}

@end
