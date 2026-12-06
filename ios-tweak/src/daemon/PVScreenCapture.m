// ios-tweak/src/daemon/PVScreenCapture.m
#import "PVScreenCapture.h"
#import "../common/PVProtocol.h"
#import <ImageIO/ImageIO.h>
#import <dlfcn.h>
#import <math.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>

typedef struct __IOSurface *PVIOSurfaceRef;
typedef PVIOSurfaceRef (*PV_IOSurfaceCreate)(CFDictionaryRef properties);
typedef kern_return_t (*PV_IOSurfaceLock)(PVIOSurfaceRef buffer, uint32_t options, uint32_t *seed);
typedef kern_return_t (*PV_IOSurfaceUnlock)(PVIOSurfaceRef buffer, uint32_t options, uint32_t *seed);
typedef void *(*PV_IOSurfaceGetBaseAddress)(PVIOSurfaceRef buffer);
typedef size_t (*PV_IOSurfaceGetBytesPerRow)(PVIOSurfaceRef buffer);
typedef size_t (*PV_IOSurfaceGetAllocSize)(PVIOSurfaceRef buffer);

typedef void (*PV_CARenderServerRenderDisplay)(kern_return_t *err, CFStringRef displayName, PVIOSurfaceRef surface, int32_t x, int32_t y);
typedef CFTypeRef (*PV_MGCopyAnswer)(CFStringRef key);

static PV_IOSurfaceCreate fn_IOSurfaceCreate = NULL;
static PV_IOSurfaceLock fn_IOSurfaceLock = NULL;
static PV_IOSurfaceUnlock fn_IOSurfaceUnlock = NULL;
static PV_IOSurfaceGetBaseAddress fn_IOSurfaceGetBaseAddress = NULL;
static PV_IOSurfaceGetBytesPerRow fn_IOSurfaceGetBytesPerRow = NULL;
static PV_IOSurfaceGetAllocSize fn_IOSurfaceGetAllocSize = NULL;
static PV_CARenderServerRenderDisplay fn_CARenderServerRenderDisplay = NULL;
static PV_MGCopyAnswer fn_MGCopyAnswer = NULL;

@interface PVScreenCapture ()
@property (nonatomic, assign) PVIOSurfaceRef surface;
@property (nonatomic, assign) NSInteger surfaceW;
@property (nonatomic, assign) NSInteger surfaceH;
@property (nonatomic, assign) NSInteger nativeWidth;
@property (nonatomic, assign) NSInteger nativeHeight;
@property (nonatomic, assign) BOOL useSBBridgeFallback;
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
        }

        void *qc = dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_LAZY);
        if (qc) {
            fn_CARenderServerRenderDisplay = (PV_CARenderServerRenderDisplay)dlsym(qc, "CARenderServerRenderDisplay");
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
        _scale = 0.5;
        _jpegQuality = 0.65;
        _targetFPS = 30;
        _nativeWidth = 1170;
        _nativeHeight = 2532;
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

- (BOOL)ensureSurfaceWithWidth:(NSInteger)w height:(NSInteger)h {
    if (!fn_IOSurfaceCreate) return NO;
    if (_surface && _surfaceW == w && _surfaceH == h) return YES;

    if (_surface) {
        CFRelease(_surface);
        _surface = NULL;
    }

    NSInteger bytesPerElement = 4;
    NSInteger bytesPerRow = ((w * bytesPerElement) + 15) & ~15;
    NSInteger allocSize = bytesPerRow * h;

    NSDictionary *props = @{
        @"IOSurfaceWidth": @(w),
        @"IOSurfaceHeight": @(h),
        @"IOSurfaceBytesPerElement": @(bytesPerElement),
        @"IOSurfaceBytesPerRow": @(bytesPerRow),
        @"IOSurfaceAllocSize": @(allocSize),
        @"IOSurfacePixelFormat": @(0x42475241) // 'BGRA'
    };

    _surface = fn_IOSurfaceCreate((__bridge CFDictionaryRef)props);
    if (_surface) {
        _surfaceW = w;
        _surfaceH = h;
        return YES;
    }
    return NO;
}

- (NSData *)encodeSurfaceToJPEG:(PVIOSurfaceRef)surface width:(NSInteger)w height:(NSInteger)h {
    if (!surface || !fn_IOSurfaceLock || !fn_IOSurfaceGetBaseAddress) return nil;

    fn_IOSurfaceLock(surface, 0x00000001 /* kIOSurfaceLockReadOnly */, NULL);
    void *baseAddr = fn_IOSurfaceGetBaseAddress(surface);
    size_t bytesPerRow = fn_IOSurfaceGetBytesPerRow(surface);
    size_t allocSize = fn_IOSurfaceGetAllocSize ? fn_IOSurfaceGetAllocSize(surface) : (bytesPerRow * h);

    NSData *jpegData = nil;
    if (baseAddr && bytesPerRow > 0) {
        CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
        CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, baseAddr, allocSize, NULL);
        if (provider && colorSpace) {
            CGBitmapInfo bitmapInfo = kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little;
            CGImageRef cgImage = CGImageCreate(
                (size_t)w,
                (size_t)h,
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
            if (cgImage) {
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
                    CGImageDestinationAddImage(dest, cgImage, (__bridge CFDictionaryRef)opts);
                    if (CGImageDestinationFinalize(dest)) {
                        jpegData = outData;
                    }
                    CFRelease(dest);
                }
                CGImageRelease(cgImage);
            }
        }
        if (provider) CGDataProviderRelease(provider);
        if (colorSpace) CGColorSpaceRelease(colorSpace);
    }

    fn_IOSurfaceUnlock(surface, 0x00000001, NULL);
    return jpegData;
}

- (NSData *)fetchFrameFromSpringBoardBridge:(uint16_t *)outW height:(uint16_t *)outH orientation:(uint8_t *)outOri {
    int sock = socket(AF_INET, SOCK_STREAM, 0);
    if (sock < 0) return nil;

    struct timeval tv = { .tv_sec = 0, .tv_usec = 350000 };
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(PV_SB_BRIDGE_PORT);
    addr.sin_addr.s_addr = inet_addr("127.0.0.1");

    if (connect(sock, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(sock);
        return nil;
    }

    uint8_t req[5];
    req[0] = 0x01; // request capture
    uint16_t qScaled = (uint16_t)(_jpegQuality * 100.0);
    uint16_t sScaled = (uint16_t)(_scale * 100.0);
    uint16_t qNet = htons(qScaled);
    uint16_t sNet = htons(sScaled);
    memcpy(req + 1, &qNet, 2);
    memcpy(req + 3, &sNet, 2);
    if (!PVSendAll(sock, req, 5)) {
        close(sock);
        return nil;
    }

    uint8_t hdr[9];
    if (!PVRecvAll(sock, hdr, 9)) {
        close(sock);
        return nil;
    }

    uint8_t ori = hdr[0];
    uint16_t w = 0, h = 0;
    uint32_t dataLen = 0;
    memcpy(&w, hdr + 1, 2);
    memcpy(&h, hdr + 3, 2);
    memcpy(&dataLen, hdr + 5, 4);
    w = ntohs(w);
    h = ntohs(h);
    dataLen = ntohl(dataLen);

    if (dataLen == 0 || dataLen > 10 * 1024 * 1024) {
        close(sock);
        return nil;
    }

    NSMutableData *img = [NSMutableData dataWithLength:dataLen];
    if (!PVRecvAll(sock, img.mutableBytes, dataLen)) {
        close(sock);
        return nil;
    }
    close(sock);

    if (outW) *outW = w;
    if (outH) *outH = h;
    if (outOri) *outOri = ori;
    return img;
}

- (NSData *)captureJPEGFrameWithWidth:(uint16_t *)outWidth height:(uint16_t *)outHeight orientation:(uint8_t *)outOrientation {
    if (_useSBBridgeFallback) {
        NSData *sbData = [self fetchFrameFromSpringBoardBridge:outWidth height:outHeight orientation:outOrientation];
        if (sbData) return sbData;
    }

    CGFloat clampedScale = fmax(0.2, fmin(1.0, _scale));
    NSInteger w = ((NSInteger)(_nativeWidth * clampedScale)) & ~1;
    NSInteger h = ((NSInteger)(_nativeHeight * clampedScale)) & ~1;
    if (w < 120) w = 120;
    if (h < 120) h = 120;

    if (fn_CARenderServerRenderDisplay && [self ensureSurfaceWithWidth:w height:h]) {
        kern_return_t err = 0;
        fn_CARenderServerRenderDisplay(&err, CFSTR("LCD"), _surface, 0, 0);
        if (err == 0) {
            NSData *jpeg = [self encodeSurfaceToJPEG:_surface width:w height:h];
            if (jpeg && jpeg.length > 512) {
                if (outWidth) *outWidth = (uint16_t)w;
                if (outHeight) *outHeight = (uint16_t)h;
                if (outOrientation) *outOrientation = 1;
                return jpeg;
            }
        }
    }

    // Fallback to SpringBoard bridge if CARenderServerRenderDisplay is blocked on this iOS build
    NSData *sbData = [self fetchFrameFromSpringBoardBridge:outWidth height:outHeight orientation:outOrientation];
    if (sbData) {
        _useSBBridgeFallback = YES;
        return sbData;
    }
    return nil;
}

@end
