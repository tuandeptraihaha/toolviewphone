// ios-tweak/src/broadcast/PVBroadcastHandler.m
#import "PVBroadcastHandler.h"
#import "../common/PVProtocol.h"
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#import <ImageIO/ImageIO.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <signal.h>
#include <sys/socket.h>
#include <unistd.h>

#define PV_BROADCAST_BRIDGE_PORT 27185

@interface PVBroadcastHandler ()
@property (nonatomic, assign) int sockFD;
@property (nonatomic, assign) CFAbsoluteTime lastFrameTime;
@property (nonatomic, assign) CFAbsoluteTime lastConnectAttempt;
@property (nonatomic, strong) CIContext *ciContext;
@property (nonatomic, assign) CGColorSpaceRef colorSpace;
@property (nonatomic, strong) NSLock *sendLock;
@end

@implementation PVBroadcastHandler

- (void)ensureInit {
    if (!_sendLock) _sendLock = [NSLock new];
    if (_sockFD <= 0) _sockFD = -1;
    if (!_ciContext) {
        _ciContext = [CIContext contextWithOptions:@{ kCIContextCacheIntermediates: @NO }];
    }
    if (!_colorSpace) {
        _colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (!_colorSpace) _colorSpace = CGColorSpaceCreateDeviceRGB();
    }
}

- (void)dealloc {
    if (_sockFD >= 0) {
        close(_sockFD);
        _sockFD = -1;
    }
    if (_colorSpace) {
        CGColorSpaceRelease(_colorSpace);
        _colorSpace = NULL;
    }
}

- (BOOL)ensureSocketConnected {
    if (_sockFD >= 0) return YES;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - _lastConnectAttempt < 0.35) return NO;
    _lastConnectAttempt = now;

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NO;
    int nd = 1, ns = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &nd, sizeof(nd));
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &ns, sizeof(ns));
    struct timeval tv = { .tv_sec = 0, .tv_usec = 300000 };
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(PV_BROADCAST_BRIDGE_PORT);
    addr.sin_addr.s_addr = inet_addr("127.0.0.1");
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return NO;
    }
    _sockFD = fd;
    return YES;
}

- (void)broadcastStartedWithSetupInfo:(NSDictionary<NSString *, NSObject *> *)setupInfo {
    signal(SIGPIPE, SIG_IGN);
    _sockFD = -1;
    [self ensureInit];
    [self ensureSocketConnected];
}

- (void)broadcastFinished {
    if (_sockFD >= 0) {
        shutdown(_sockFD, SHUT_RDWR);
        close(_sockFD);
        _sockFD = -1;
    }
}

- (void)processSampleBuffer:(CMSampleBufferRef)sampleBuffer withType:(RPSampleBufferType)sampleBufferType {
    if (sampleBufferType != RPSampleBufferTypeVideo) return;
    [self ensureInit];

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    // Cap ~20 FPS inside ReplayKit's 50 MB memory budget
    if (now - _lastFrameTime < 0.045) return;
    _lastFrameTime = now;

    CVImageBufferRef pb = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pb) return;

    @autoreleasepool {
        size_t srcW = CVPixelBufferGetWidth(pb);
        size_t srcH = CVPixelBufferGetHeight(pb);
        if (srcW < 10 || srcH < 10) return;

        // Downscale to crisp ~828w max (preserving exact aspect ratio; XS Max 1242x2688 -> ~828x1792)
        CGFloat scale = (srcW > 860) ? (828.0 / (CGFloat)srcW) : 1.0;
        NSInteger dstW = ((NSInteger)(srcW * scale)) & ~1;
        NSInteger dstH = ((NSInteger)(srcH * scale)) & ~1;
        if (dstW < 120) dstW = (NSInteger)srcW;
        if (dstH < 120) dstH = (NSInteger)srcH;

        CIImage *ci = [CIImage imageWithCVImageBuffer:pb];
        if (!ci) return;
        if (scale < 0.99) {
            ci = [ci imageByApplyingTransform:CGAffineTransformMakeScale((CGFloat)dstW / (CGFloat)srcW, (CGFloat)dstH / (CGFloat)srcH)];
        }

        NSData *jpeg = [_ciContext JPEGRepresentationOfImage:ci
                                                  colorSpace:_colorSpace
                                                     options:@{
            (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(0.78)
        }];
        if (!jpeg || jpeg.length == 0) return;

        uint8_t ori = (dstW > dstH) ? 3 : 1;
        uint16_t nw = htons((uint16_t)dstW);
        uint16_t nh = htons((uint16_t)dstH);
        uint32_t bodyLen = (uint32_t)(1 + 5 + jpeg.length);
        uint32_t netLen = htonl(bodyLen);
        uint8_t msgType = PVMsgVideoFrame;

        uint8_t hdr[10];
        memcpy(hdr, &netLen, 4);
        hdr[4] = msgType;
        hdr[5] = ori;
        memcpy(hdr + 6, &nw, 2);
        memcpy(hdr + 8, &nh, 2);

        [_sendLock lock];
        if ([self ensureSocketConnected]) {
            if (!PVSendAll(_sockFD, hdr, sizeof(hdr)) || !PVSendAll(_sockFD, jpeg.bytes, jpeg.length)) {
                close(_sockFD);
                _sockFD = -1;
            }
        }
        [_sendLock unlock];
    }
}

@end
