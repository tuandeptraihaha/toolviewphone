// ios-tweak/src/app/PVAppServer.m
#import "PVAppServer.h"
#import "../common/PVProtocol.h"
#import <CommonCrypto/CommonDigest.h>
#import <Photos/Photos.h>
#import <UIKit/UIKit.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <signal.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <unistd.h>

@interface PVAppUpload : NSObject
@property (nonatomic, copy) NSString *transferId;
@property (nonatomic, copy) NSString *filePath;
@property (nonatomic, copy) NSString *expectedSha256;
@property (nonatomic, assign) uint64_t expectedSize;
@property (nonatomic, assign) uint64_t receivedSize;
@property (nonatomic, assign) BOOL saveToPhotos;
@property (nonatomic, assign) int fd;
@end

@implementation PVAppUpload
- (instancetype)init {
    self = [super init];
    if (self) _fd = -1;
    return self;
}
- (void)dealloc {
    if (_fd >= 0) {
        close(_fd);
        _fd = -1;
    }
}
@end

@interface PVAppServer ()
@property (nonatomic, assign) int listenFD;
@property (nonatomic, assign) int udpFD;
@property (nonatomic, assign) uint16_t port;
@property (nonatomic, assign, readwrite) BOOL running;
@property (nonatomic, copy, readwrite) NSString *localStagingDir;
@property (nonatomic, copy, readwrite) NSString *lastError;
@property (nonatomic, assign) NSInteger targetFPS;
@property (nonatomic, assign) CGFloat streamScale;
@property (nonatomic, assign) CGFloat jpegQuality;
@property (nonatomic, strong) dispatch_queue_t ioQueue;
@property (nonatomic, strong) NSMutableDictionary<NSString *, PVAppUpload *> *transfers;
@property (nonatomic, assign) NSInteger lastClipCount;
@property (nonatomic, copy) NSString *lastClipText;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *clientFDs;
@property (nonatomic, strong) NSLock *clientsLock;
@property (nonatomic, strong) NSTimer *clipTimer;
@end

@implementation PVAppServer

- (instancetype)init {
    self = [super init];
    if (self) {
        _listenFD = -1;
        _udpFD = -1;
        // High-clarity defaults tailored for @3x Super Retina screens like iPhone XS Max (1242x2688)
        _targetFPS = 12;
        _streamScale = 0.75;
        _jpegQuality = 0.88;
        _ioQueue = dispatch_queue_create("com.phoneview.app.io", DISPATCH_QUEUE_SERIAL);
        _transfers = [NSMutableDictionary dictionary];
        _clientFDs = [NSMutableArray array];
        _clientsLock = [NSLock new];
        _lastClipCount = -1;
        _lastClipText = @"";
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
        _localStagingDir = [docs stringByAppendingPathComponent:@"PhoneView"];
        [[NSFileManager defaultManager] createDirectoryAtPath:_localStagingDir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    return self;
}

- (void)dealloc {
    [self stop];
}

- (NSString *)machineString {
    size_t len = 0;
    if (sysctlbyname("hw.machine", NULL, &len, NULL, 0) != 0 || len == 0) return @"iPhone";
    char *buf = (char *)malloc(len + 1);
    if (!buf) return @"iPhone";
    if (sysctlbyname("hw.machine", buf, &len, NULL, 0) != 0) {
        free(buf);
        return @"iPhone";
    }
    buf[len] = '\0';
    NSString *res = [NSString stringWithUTF8String:buf] ?: @"iPhone";
    free(buf);
    return res;
}

- (NSDictionary *)helloInfo {
    UIDevice *dev = [UIDevice currentDevice];
    UIScreen *scr = [UIScreen mainScreen];
    CGSize px = scr.nativeBounds.size;
    if (px.width < 1.0 || px.height < 1.0) {
        px = CGSizeMake(scr.bounds.size.width * scr.scale, scr.bounds.size.height * scr.scale);
    }
    return @{
        @"name": dev.name ?: @"iPhone (ESign)",
        @"model": [self machineString],
        @"ios_version": dev.systemVersion ?: @"15.0",
        @"width": @((NSInteger)px.width),
        @"height": @((NSInteger)px.height),
        @"screen_scale": @(scr.scale),
        @"fps": @(_targetFPS),
        @"scale": @(_streamScale),
        @"quality": @(_jpegQuality),
        @"port": @(_port)
    };
}

- (NSInteger)connectedClients {
    [_clientsLock lock];
    NSInteger c = (NSInteger)_clientFDs.count;
    [_clientsLock unlock];
    return c;
}

- (BOOL)startOnPort:(uint16_t)port {
    if (_running) return YES;
    signal(SIGPIPE, SIG_IGN);
    _port = port ?: PV_DEFAULT_PORT;
    _lastError = @"";

    _listenFD = socket(AF_INET, SOCK_STREAM, 0);
    if (_listenFD < 0) {
        _lastError = [NSString stringWithFormat:@"socket err %d", errno];
        return NO;
    }
    int yes = 1;
    setsockopt(_listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(_port);
    addr.sin_addr.s_addr = INADDR_ANY;

    if (bind(_listenFD, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(_listenFD, 8) != 0) {
        _lastError = [NSString stringWithFormat:@"bind/listen err %d (%s)", errno, strerror(errno)];
        close(_listenFD);
        _listenFD = -1;
        return NO;
    }

    _running = YES;
    [self startUDP];

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        int u = socket(AF_INET, SOCK_DGRAM, 0);
        if (u >= 0) {
            int bc = 1;
            setsockopt(u, SOL_SOCKET, SO_BROADCAST, &bc, sizeof(bc));
            struct sockaddr_in dst = {0};
            dst.sin_family = AF_INET;
            dst.sin_port = htons(self.port);
            dst.sin_addr.s_addr = inet_addr("224.0.0.251");
            const char *msg = "PV_READY";
            sendto(u, msg, strlen(msg), 0, (struct sockaddr *)&dst, sizeof(dst));
            close(u);
        }
    });

    dispatch_async(dispatch_get_main_queue(), ^{
        self.lastClipCount = [UIPasteboard generalPasteboard].changeCount;
        self.lastClipText = [UIPasteboard generalPasteboard].string ?: @"";
        self.clipTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(pollClipboard) userInfo:nil repeats:YES];
    });

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        while (self.running) {
            struct sockaddr_in cli = {0};
            socklen_t clen = sizeof(cli);
            int cfd = accept(self.listenFD, (struct sockaddr *)&cli, &clen);
            if (cfd < 0) {
                if (!self.running) break;
                usleep(50000);
                continue;
            }
            int nd = 1;
            setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &nd, sizeof(nd));
            int ns = 1;
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &ns, sizeof(ns));
            [self handleClient:cfd];
        }
    });
    return YES;
}

- (void)startUDP {
    _udpFD = socket(AF_INET, SOCK_DGRAM, 0);
    if (_udpFD < 0) return;
    int yes = 1;
    setsockopt(_udpFD, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    setsockopt(_udpFD, SOL_SOCKET, SO_BROADCAST, &yes, sizeof(yes));
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(_port);
    addr.sin_addr.s_addr = INADDR_ANY;
    if (bind(_udpFD, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(_udpFD);
        _udpFD = -1;
        return;
    }
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        char buf[256];
        while (self.running && self.udpFD >= 0) {
            struct sockaddr_in src = {0};
            socklen_t slen = sizeof(src);
            ssize_t n = recvfrom(self.udpFD, buf, sizeof(buf) - 1, 0, (struct sockaddr *)&src, &slen);
            if (n <= 0) {
                usleep(50000);
                continue;
            }
            buf[n] = '\0';
            if (strncmp(buf, "PV_DISCOVER", 11) == 0) {
                NSData *json = [NSJSONSerialization dataWithJSONObject:[self helloInfo] options:0 error:nil];
                if (json) sendto(self.udpFD, json.bytes, json.length, 0, (struct sockaddr *)&src, slen);
            }
        }
    });
}

- (void)pollClipboard {
    UIPasteboard *pb = [UIPasteboard generalPasteboard];
    if (pb.changeCount == _lastClipCount) return;
    _lastClipCount = pb.changeCount;
    NSString *txt = pb.string;
    if (!txt.length || [txt isEqualToString:_lastClipText]) return;
    _lastClipText = txt;
    NSData *pkt = PVEncodeJSONPacket(PVMsgClipboardSync, @{ @"text": txt });
    [_clientsLock lock];
    NSArray *copy = [_clientFDs copy];
    [_clientsLock unlock];
    for (NSNumber *n in copy) {
        PVSendAll(n.intValue, pkt.bytes, pkt.length);
    }
}

- (UIWindow *)activeAppWindow {
    UIWindow *win = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *scene = (UIWindowScene *)s;
        for (UIWindow *candidate in scene.windows) {
            if (candidate.isKeyWindow) return candidate;
            if (!win) win = candidate;
        }
    }
    return win;
}

- (NSData *)captureAppWindowJPEGWidth:(uint16_t *)outW height:(uint16_t *)outH {
    __block NSData *jpeg = nil;
    __block uint16_t w = 0, h = 0;
    CGFloat scReq = _streamScale;
    CGFloat q = _jpegQuality;
    void (^block)(void) = ^{
        @autoreleasepool {
            if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
            UIWindow *win = [self activeAppWindow];
            if (!win) return;
            CGSize bounds = win.bounds.size;
            if (bounds.width < 1.0 || bounds.height < 1.0) return;

            CGFloat nativeScale = win.screen.scale > 0 ? win.screen.scale : [UIScreen mainScreen].scale;
            // On @3x XS Max: scale=1.0 -> 3.0x (1242x2688), scale=0.75 -> 2.25x (931x2016), scale=0.5 -> 1.5x (621x1344)
            CGFloat renderScale = fmax(1.25, fmin(nativeScale, nativeScale * scReq));

            UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
            fmt.scale = renderScale;
            fmt.opaque = YES;
            UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:bounds format:fmt];
            UIImage *img = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
                [win drawViewHierarchyInRect:win.bounds afterScreenUpdates:NO];
            }];
            w = (uint16_t)lrint(bounds.width * renderScale);
            h = (uint16_t)lrint(bounds.height * renderScale);
            jpeg = UIImageJPEGRepresentation(img, q);
        }
    };
    if ([NSThread isMainThread]) block();
    else dispatch_sync(dispatch_get_main_queue(), block);
    if (outW) *outW = w;
    if (outH) *outH = h;
    return jpeg;
}

- (void)handleInAppGesture:(NSDictionary *)cmd {
    NSString *kind = cmd[@"gesture"];
    if (![kind isKindOfClass:[NSString class]]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            UIWindow *win = [self activeAppWindow];
            if (!win) return;
            CGSize sz = win.bounds.size;
            if ([kind isEqualToString:@"tap"] || [kind isEqualToString:@"long_press"]) {
                CGFloat nx = [cmd[@"x"] doubleValue];
                CGFloat ny = [cmd[@"y"] doubleValue];
                CGPoint pt = CGPointMake(nx * sz.width, ny * sz.height);
                UIView *hit = [win hitTest:pt withEvent:nil];
                UIView *cur = hit;
                while (cur) {
                    if ([cur isKindOfClass:[UIControl class]]) {
                        [(UIControl *)cur sendActionsForControlEvents:UIControlEventTouchUpInside];
                        return;
                    }
                    if ([cur isKindOfClass:[UITableViewCell class]]) {
                        UIView *sup = cur.superview;
                        while (sup && ![sup isKindOfClass:[UITableView class]]) sup = sup.superview;
                        if ([sup isKindOfClass:[UITableView class]]) {
                            UITableView *tv = (UITableView *)sup;
                            NSIndexPath *ip = [tv indexPathForCell:(UITableViewCell *)cur];
                            if (ip && [tv.delegate respondsToSelector:@selector(tableView:didSelectRowAtIndexPath:)]) {
                                [tv.delegate tableView:tv didSelectRowAtIndexPath:ip];
                            }
                        }
                        return;
                    }
                    cur = cur.superview;
                }
            } else if ([kind isEqualToString:@"swipe"]) {
                CGFloat x1 = [cmd[@"x1"] doubleValue] * sz.width;
                CGFloat y1 = [cmd[@"y1"] doubleValue] * sz.height;
                CGFloat y2 = [cmd[@"y2"] doubleValue] * sz.height;
                CGFloat dy = y2 - y1;
                UIView *hit = [win hitTest:CGPointMake(x1, y1) withEvent:nil];
                UIView *cur = hit;
                while (cur && ![cur isKindOfClass:[UIScrollView class]]) cur = cur.superview;
                if ([cur isKindOfClass:[UIScrollView class]]) {
                    UIScrollView *sv = (UIScrollView *)cur;
                    CGFloat maxY = fmax(0.0, sv.contentSize.height - sv.bounds.size.height);
                    CGFloat newY = fmax(0.0, fmin(maxY, sv.contentOffset.y - dy));
                    [sv setContentOffset:CGPointMake(sv.contentOffset.x, newY) animated:YES];
                }
            }
        } @catch (NSException *ex) {
        }
    });
}

- (void)handleClient:(int)cfd {
    NSLock *sendLock = [NSLock new];
    __block volatile BOOL active = YES;
    NSNumber *fdObj = @(cfd);
    [_clientsLock lock];
    [_clientFDs addObject:fdObj];
    [_clientsLock unlock];

    BOOL (^sendPkt)(NSData *) = ^BOOL(NSData *pkt) {
        if (!active || !pkt) return NO;
        [sendLock lock];
        BOOL ok = PVSendAll(cfd, pkt.bytes, pkt.length);
        [sendLock unlock];
        if (!ok) active = NO;
        return ok;
    };

    sendPkt(PVEncodeJSONPacket(PVMsgHelloInfo, [self helloInfo]));
    UIScreen *scr = [UIScreen mainScreen];
    NSString *modeMsg = [NSString stringWithFormat:@"ESign Mode (%@ @%.0fx %ldx%ld)",
                         [self machineString], scr.scale,
                         (long)scr.nativeBounds.size.width, (long)scr.nativeBounds.size.height];
    sendPkt(PVEncodeJSONPacket(PVMsgStatusLog, @{ @"message": modeMsg }));

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        while (self.running && active) {
            NSInteger fps = MAX(1, MIN(30, self.targetFPS));
            useconds_t intervalUs = (useconds_t)(1000000 / fps);
            CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
            @autoreleasepool {
                uint16_t w = 0, h = 0;
                NSData *jpg = [self captureAppWindowJPEGWidth:&w height:&h];
                if (jpg.length > 0 && w > 0 && h > 0) {
                    NSMutableData *payload = [NSMutableData dataWithCapacity:5 + jpg.length];
                    uint8_t ori = 1;
                    uint16_t nw = htons(w), nh = htons(h);
                    [payload appendBytes:&ori length:1];
                    [payload appendBytes:&nw length:2];
                    [payload appendBytes:&nh length:2];
                    [payload appendData:jpg];
                    if (!sendPkt(PVEncodePacket(PVMsgVideoFrame, payload))) break;
                }
            }
            useconds_t spentUs = (useconds_t)((CFAbsoluteTimeGetCurrent() - t0) * 1000000.0);
            if (spentUs < intervalUs) {
                usleep(intervalUs - spentUs);
            } else {
                usleep(10000);
            }
        }
    });

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        while (self.running && active) {
            BOOL ok = YES;
            @autoreleasepool {
                uint32_t netLen = 0;
                if (!PVRecvAll(cfd, &netLen, 4)) { ok = NO; }
                else {
                    uint32_t totalLen = ntohl(netLen);
                    uint8_t msgType = 0;
                    if (totalLen == 0 || totalLen > PV_MAX_PACKET_SIZE || !PVRecvAll(cfd, &msgType, 1)) {
                        ok = NO;
                    } else {
                        NSData *payload = nil;
                        uint32_t payloadLen = totalLen - 1;
                        if (payloadLen > 0) {
                            NSMutableData *buf = [NSMutableData dataWithLength:payloadLen];
                            if (!buf || !PVRecvAll(cfd, buf.mutableBytes, payloadLen)) ok = NO;
                            else payload = buf;
                        }
                        if (ok) [self processMsg:msgType payload:payload sendPkt:sendPkt];
                    }
                }
            }
            if (!ok) break;
        }
        active = NO;
        [self.clientsLock lock];
        [self.clientFDs removeObject:fdObj];
        [self.clientsLock unlock];
        shutdown(cfd, SHUT_RDWR);
        close(cfd);
    });
}

- (NSString *)sha256File:(NSString *)path {
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return @"";
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    uint8_t buf[65536];
    while (YES) {
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n > 0) CC_SHA256_Update(&ctx, buf, (CC_LONG)n);
        else if (n < 0 && errno == EINTR) continue;
        else break;
    }
    close(fd);
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    NSMutableString *hex = [NSMutableString stringWithCapacity:64];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

- (void)processMsg:(uint8_t)msgType payload:(NSData *)payload sendPkt:(BOOL (^)(NSData *))sendPkt {
    switch (msgType) {
        case PVMsgPing:
            sendPkt(PVEncodePacket(PVMsgPong, payload));
            break;
        case PVMsgStreamConfig: {
            NSDictionary *d = PVDecodeJSON(payload);
            if (d[@"fps"]) self.targetFPS = MAX(1, MIN(30, [d[@"fps"] integerValue]));
            if (d[@"scale"]) self.streamScale = fmax(0.35, fmin(1.0, [d[@"scale"] doubleValue]));
            if (d[@"quality"]) self.jpegQuality = fmax(0.30, fmin(0.95, [d[@"quality"] doubleValue]));
            break;
        }
        case PVMsgGestureCmd: {
            NSDictionary *d = PVDecodeJSON(payload);
            [self handleInAppGesture:d];
            break;
        }
        case PVMsgClipboardSync: {
            NSDictionary *d = PVDecodeJSON(payload);
            NSString *txt = d[@"text"];
            if ([txt isKindOfClass:[NSString class]]) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    self.lastClipText = txt;
                    [UIPasteboard generalPasteboard].string = txt;
                    self.lastClipCount = [UIPasteboard generalPasteboard].changeCount;
                });
            }
            break;
        }
        case PVMsgVideoPushStart: {
            NSDictionary *d = PVDecodeJSON(payload);
            NSString *tid = d[@"transfer_id"] ?: @"";
            NSString *fname = [(d[@"filename"] ?: @"video.mp4") lastPathComponent];
            uint64_t size = [d[@"size"] unsignedLongLongValue];
            NSString *sha = d[@"sha256"] ?: @"";
            BOOL savePhotos = d[@"save_to_photos"] ? [d[@"save_to_photos"] boolValue] : YES;
            dispatch_sync(_ioQueue, ^{
                @autoreleasepool {
                    NSString *dest = [self.localStagingDir stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"%lld_%@", (long long)([[NSDate date] timeIntervalSince1970] * 1000.0), fname]];
                    int fd = open(dest.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
                    if (fd < 0) {
                        sendPkt(PVEncodeJSONPacket(PVMsgVideoPushAck, @{ @"transfer_id": tid, @"status": @"error", @"message": @"Cannot create file in Documents" }));
                        return;
                    }
                    PVAppUpload *up = [PVAppUpload new];
                    up.transferId = tid; up.filePath = dest; up.expectedSize = size;
                    up.expectedSha256 = sha; up.saveToPhotos = savePhotos; up.fd = fd;
                    self.transfers[tid] = up;
                }
            });
            break;
        }
        case PVMsgVideoPushChunk: {
            if (payload.length < 2) break;
            const uint8_t *b = (const uint8_t *)payload.bytes;
            uint16_t idLenNet = 0; memcpy(&idLenNet, b, 2);
            uint16_t idLen = ntohs(idLenNet);
            if (payload.length < (NSUInteger)(2 + idLen)) break;
            NSString *tid = [[NSString alloc] initWithBytes:b + 2 length:idLen encoding:NSUTF8StringEncoding];
            const uint8_t *ptr = b + 2 + idLen;
            size_t len = payload.length - 2 - idLen;
            dispatch_sync(_ioQueue, ^{
                PVAppUpload *up = self.transfers[tid];
                if (!up || up.fd < 0) return;
                size_t rem = len; const uint8_t *p = ptr;
                while (rem > 0) {
                    ssize_t w = write(up.fd, p, rem);
                    if (w <= 0) { if (w < 0 && errno == EINTR) continue; break; }
                    p += w; rem -= (size_t)w;
                }
                up.receivedSize += len;
            });
            break;
        }
        case PVMsgVideoPushEnd: {
            NSDictionary *d = PVDecodeJSON(payload);
            NSString *tid = d[@"transfer_id"] ?: @"";
            dispatch_async(_ioQueue, ^{
                @autoreleasepool {
                    PVAppUpload *up = self.transfers[tid];
                    if (!up) {
                        sendPkt(PVEncodeJSONPacket(PVMsgVideoPushAck, @{ @"transfer_id": tid, @"status": @"error", @"message": @"Unknown transfer" }));
                        return;
                    }
                    [self.transfers removeObjectForKey:tid];
                    if (up.fd >= 0) { fsync(up.fd); close(up.fd); up.fd = -1; }
                    if (up.expectedSize > 0 && up.receivedSize != up.expectedSize) {
                        [[NSFileManager defaultManager] removeItemAtPath:up.filePath error:nil];
                        sendPkt(PVEncodeJSONPacket(PVMsgVideoPushAck, @{ @"transfer_id": tid, @"status": @"error", @"message": @"Size mismatch" }));
                        return;
                    }
                    if (up.expectedSha256.length == 64 && ![[self sha256File:up.filePath] isEqualToString:up.expectedSha256.lowercaseString]) {
                        [[NSFileManager defaultManager] removeItemAtPath:up.filePath error:nil];
                        sendPkt(PVEncodeJSONPacket(PVMsgVideoPushAck, @{ @"transfer_id": tid, @"status": @"error", @"message": @"SHA-256 mismatch" }));
                        return;
                    }
                    if (!up.saveToPhotos) {
                        sendPkt(PVEncodeJSONPacket(PVMsgVideoPushAck, @{ @"transfer_id": tid, @"status": @"saved", @"path": up.filePath, @"message": @"Saved to app Documents" }));
                        if (self.onEvent) dispatch_async(dispatch_get_main_queue(), self.onEvent);
                        return;
                    }
                    NSString *fp = [up.filePath copy];
                    NSURL *url = [NSURL fileURLWithPath:fp];
                    __block NSString *lid = @"";
                    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                        PHAssetChangeRequest *req = [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:url];
                        if (req.placeholderForCreatedAsset) lid = [req.placeholderForCreatedAsset.localIdentifier copy] ?: @"";
                    } completionHandler:^(BOOL success, NSError * _Nullable error) {
                        @autoreleasepool {
                            if (success) {
                                [[NSFileManager defaultManager] removeItemAtPath:fp error:nil];
                                sendPkt(PVEncodeJSONPacket(PVMsgVideoPushAck, @{ @"transfer_id": tid, @"status": @"saved", @"asset_id": lid, @"message": @"Imported to Photos Camera Roll" }));
                            } else {
                                sendPkt(PVEncodeJSONPacket(PVMsgVideoPushAck, @{ @"transfer_id": tid, @"status": @"error", @"path": fp, @"message": error.localizedDescription ?: @"Photos permission denied (kept in Documents)" }));
                            }
                            if (self.onEvent) dispatch_async(dispatch_get_main_queue(), self.onEvent);
                        }
                    }];
                }
            });
            break;
        }
        default:
            break;
    }
}

- (void)stop {
    _running = NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.clipTimer invalidate];
        self.clipTimer = nil;
    });
    if (_listenFD >= 0) { close(_listenFD); _listenFD = -1; }
    if (_udpFD >= 0) { close(_udpFD); _udpFD = -1; }
}

@end
