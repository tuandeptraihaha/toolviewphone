// ios-tweak/src/daemon/PVServer.m
#import "PVServer.h"
#import "PVClipboardSync.h"
#import "PVScreenCapture.h"
#import "PVTouchInjector.h"
#import "PVVideoImporter.h"
#import "../common/PVProtocol.h"
#import <signal.h>
#import <sys/socket.h>
#import <sys/sysctl.h>
#import <sys/time.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <dlfcn.h>

typedef CFTypeRef (*PV_MGCopyAnswerStr)(CFStringRef key);

@interface PVClientSession : NSObject
@property (nonatomic, assign) int fd;
@property (nonatomic, assign) volatile BOOL active;
@property (nonatomic, strong) NSLock *sendLock;
@end

@implementation PVClientSession
- (instancetype)initWithFD:(int)fd {
    self = [super init];
    if (self) {
        _fd = fd;
        _active = YES;
        _sendLock = [NSLock new];
    }
    return self;
}
- (BOOL)sendPacket:(NSData *)packet {
    if (!self.active || self.fd < 0) return NO;
    [self.sendLock lock];
    BOOL ok = (self.fd >= 0) && PVSendAll(self.fd, packet.bytes, packet.length);
    [self.sendLock unlock];
    if (!ok) self.active = NO;
    return ok;
}
- (void)closeSocket {
    self.active = NO;
    [self.sendLock lock];
    if (self.fd >= 0) {
        shutdown(self.fd, SHUT_RDWR);
        close(self.fd);
        self.fd = -1;
    }
    [self.sendLock unlock];
}
@end

@interface PVServer ()
@property (nonatomic, assign) int listenFD;
@property (nonatomic, assign) int udpFD;
@property (nonatomic, assign) volatile BOOL running;
@property (nonatomic, strong) PVScreenCapture *capture;
@property (nonatomic, strong) PVTouchInjector *injector;
@property (nonatomic, strong) PVVideoImporter *importer;
@property (nonatomic, strong) PVClipboardSync *clipboard;
@property (nonatomic, strong) NSMutableArray<PVClientSession *> *sessions;
@property (nonatomic, strong) NSLock *sessionsLock;
@end

@implementation PVServer

- (instancetype)initWithPort:(uint16_t)port {
    self = [super init];
    if (self) {
        _port = port ? port : PV_DEFAULT_PORT;
        _listenFD = -1;
        _udpFD = -1;
        _capture = [PVScreenCapture new];
        _injector = [PVTouchInjector new];
        _importer = [PVVideoImporter new];
        _clipboard = [PVClipboardSync new];
        _sessions = [NSMutableArray array];
        _sessionsLock = [NSLock new];
        __weak typeof(self) weakSelf = self;
        _clipboard.onClipboardChanged = ^(NSString *text) {
            [weakSelf broadcastClipboardText:text];
        };
    }
    return self;
}

- (void)broadcastClipboardText:(NSString *)text {
    if (!text.length) return;
    NSData *pkt = PVEncodeJSONPacket(PVMsgClipboardSync, @{ @"text": text });
    [_sessionsLock lock];
    NSArray *copy = [_sessions copy];
    [_sessionsLock unlock];
    for (PVClientSession *s in copy) {
        [s sendPacket:pkt];
    }
}

- (NSString *)sysctlString:(const char *)name fallback:(NSString *)fb {
    size_t len = 0;
    if (sysctlbyname(name, NULL, &len, NULL, 0) != 0 || len == 0) return fb;
    char *buf = (char *)malloc(len + 1);
    if (!buf) return fb;
    if (sysctlbyname(name, buf, &len, NULL, 0) != 0) {
        free(buf);
        return fb;
    }
    buf[len] = '\0';
    NSString *res = [NSString stringWithUTF8String:buf] ?: fb;
    free(buf);
    return res;
}

- (NSDictionary *)deviceHelloInfo {
    NSString *deviceName = [[NSProcessInfo processInfo] hostName] ?: @"iPhone";
    NSString *machine = [self sysctlString:"hw.machine" fallback:@"iPhone"];
    NSOperatingSystemVersion osVer = [[NSProcessInfo processInfo] operatingSystemVersion];
    NSString *iosVersion = [NSString stringWithFormat:@"%ld.%ld.%ld",
                            (long)osVer.majorVersion, (long)osVer.minorVersion, (long)osVer.patchVersion];

    NSString *udid = @"";
    static PV_MGCopyAnswerStr fn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *mg = dlopen("/usr/lib/libMobileGestalt.dylib", RTLD_LAZY);
        if (mg) {
            fn = (PV_MGCopyAnswerStr)dlsym(mg, "MGCopyAnswer");
        }
    });
    if (fn) {
        CFTypeRef nameRef = fn(CFSTR("UserAssignedDeviceName"));
        if (nameRef && CFGetTypeID(nameRef) == CFStringGetTypeID()) {
            deviceName = [(__bridge NSString *)nameRef copy];
        }
        if (nameRef) CFRelease(nameRef);

        CFTypeRef udidRef = fn(CFSTR("UniqueDeviceID"));
        if (udidRef && CFGetTypeID(udidRef) == CFStringGetTypeID()) {
            udid = [(__bridge NSString *)udidRef copy];
        }
        if (udidRef) CFRelease(udidRef);
    }

    return @{
        @"name": deviceName ?: @"iPhone",
        @"model": machine ?: @"iPhone",
        @"udid": udid ?: @"",
        @"ios_version": iosVersion,
        @"width": @(_capture.nativeWidth),
        @"height": @(_capture.nativeHeight),
        @"fps": @(_capture.targetFPS),
        @"scale": @(_capture.scale),
        @"quality": @(_capture.jpegQuality),
        @"port": @(_port)
    };
}

- (BOOL)start {
    signal(SIGPIPE, SIG_IGN);

    _listenFD = socket(AF_INET, SOCK_STREAM, 0);
    if (_listenFD < 0) return NO;

    int yes = 1;
    setsockopt(_listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(_port);
    addr.sin_addr.s_addr = INADDR_ANY;

    if (bind(_listenFD, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(_listenFD);
        _listenFD = -1;
        return NO;
    }

    if (listen(_listenFD, 8) != 0) {
        close(_listenFD);
        _listenFD = -1;
        return NO;
    }

    _running = YES;
    [_clipboard start];
    [self startUDPDiscoveryResponder];

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        while (_running) {
            struct sockaddr_in cliAddr = {0};
            socklen_t cliLen = sizeof(cliAddr);
            int cfd = accept(_listenFD, (struct sockaddr *)&cliAddr, &cliLen);
            if (cfd < 0) {
                if (!_running) break;
                usleep(50000);
                continue;
            }
            int nodelay = 1;
            setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay));
            int nosig = 1;
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));
            [self handleClientFD:cfd];
        }
    });

    return YES;
}

- (void)startUDPDiscoveryResponder {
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
        while (_running && _udpFD >= 0) {
            struct sockaddr_in src = {0};
            socklen_t slen = sizeof(src);
            ssize_t n = recvfrom(_udpFD, buf, sizeof(buf) - 1, 0, (struct sockaddr *)&src, &slen);
            if (n <= 0) {
                usleep(50000);
                continue;
            }
            buf[n] = '\0';
            if (strncmp(buf, "PV_DISCOVER", 11) == 0) {
                NSDictionary *info = [self deviceHelloInfo];
                NSData *json = [NSJSONSerialization dataWithJSONObject:info options:0 error:nil];
                if (json) {
                    sendto(_udpFD, json.bytes, json.length, 0, (struct sockaddr *)&src, slen);
                }
            }
        }
    });
}

- (void)handleClientFD:(int)cfd {
    PVClientSession *session = [[PVClientSession alloc] initWithFD:cfd];
    [_sessionsLock lock];
    [_sessions addObject:session];
    [_sessionsLock unlock];

    // Send HELLO_INFO immediately
    [session sendPacket:PVEncodeJSONPacket(PVMsgHelloInfo, [self deviceHelloInfo])];
    NSString *sbDiag = [_injector querySpringBoardDiagnostic];
    if (sbDiag.length > 0) {
        [session sendPacket:PVEncodeJSONPacket(PVMsgStatusLog, @{ @"message": sbDiag })];
    }
    NSString *curClip = [_clipboard currentText];
    if (curClip.length > 0) {
        [session sendPacket:PVEncodeJSONPacket(PVMsgClipboardSync, @{ @"text": curClip })];
    }

    // Video streaming loop
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        NSString *lastReportedStatus = @"";
        while (_running && session.active) {
            NSInteger fps = MAX(1, MIN(60, _capture.targetFPS));
            uint64_t intervalUs = (uint64_t)(1000000 / fps);
            uint64_t tStart = (uint64_t)([[NSDate date] timeIntervalSince1970] * 1000000.0);

            @autoreleasepool {
                uint16_t w = 0, h = 0;
                uint8_t ori = 1;
                NSData *jpeg = [_capture captureJPEGFrameWithWidth:&w height:&h orientation:&ori];
                NSString *curStatus = _capture.lastStatus ?: @"";
                if (![curStatus isEqualToString:lastReportedStatus] && curStatus.length > 0) {
                    lastReportedStatus = curStatus;
                    [session sendPacket:PVEncodeJSONPacket(PVMsgStatusLog, @{ @"message": curStatus })];
                }
                if (jpeg && jpeg.length > 0) {
                    NSMutableData *payload = [NSMutableData dataWithCapacity:5 + jpeg.length];
                    uint16_t netW = htons(w);
                    uint16_t netH = htons(h);
                    [payload appendBytes:&ori length:1];
                    [payload appendBytes:&netW length:2];
                    [payload appendBytes:&netH length:2];
                    [payload appendData:jpeg];
                    if (![session sendPacket:PVEncodePacket(PVMsgVideoFrame, payload)]) {
                        break;
                    }
                }
            }

            uint64_t tEnd = (uint64_t)([[NSDate date] timeIntervalSince1970] * 1000000.0);
            if (tEnd > tStart && (tEnd - tStart) < intervalUs) {
                usleep((useconds_t)(intervalUs - (tEnd - tStart)));
            } else {
                usleep(2000);
            }
        }
    });

    // Command reader loop
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        while (_running && session.active) {
            BOOL ok = YES;
            @autoreleasepool {
                uint32_t netLen = 0;
                if (!PVRecvAll(cfd, &netLen, 4)) {
                    ok = NO;
                } else {
                    uint32_t totalLen = ntohl(netLen);
                    if (totalLen == 0 || totalLen > PV_MAX_PACKET_SIZE) {
                        ok = NO;
                    } else {
                        uint8_t msgType = 0;
                        if (!PVRecvAll(cfd, &msgType, 1)) {
                            ok = NO;
                        } else {
                            NSData *payload = nil;
                            uint32_t payloadLen = totalLen - 1;
                            if (payloadLen > 0) {
                                NSMutableData *buf = [NSMutableData dataWithLength:payloadLen];
                                if (!buf || !PVRecvAll(cfd, buf.mutableBytes, payloadLen)) {
                                    ok = NO;
                                } else {
                                    payload = buf;
                                }
                            }
                            if (ok) {
                                [self processMessage:msgType payload:payload session:session];
                            }
                        }
                    }
                }
            }
            if (!ok) break;
        }
        [_sessionsLock lock];
        [_sessions removeObject:session];
        [_sessionsLock unlock];
        [session closeSocket];
    });
}

- (void)processMessage:(uint8_t)msgType payload:(NSData *)payload session:(PVClientSession *)session {
    switch (msgType) {
        case PVMsgMultiTouch: {
            [_injector injectMultiTouchPayload:payload];
            break;
        }
        case PVMsgGestureCmd: {
            NSDictionary *d = PVDecodeJSON(payload);
            [_injector performGesture:d];
            break;
        }
        case PVMsgKeyAction: {
            NSDictionary *d = PVDecodeJSON(payload);
            NSString *act = d[@"action"];
            if ([act isKindOfClass:[NSString class]]) {
                [_injector performKeyAction:act];
            }
            break;
        }
        case PVMsgTextInput: {
            NSDictionary *d = PVDecodeJSON(payload);
            NSString *txt = d[@"text"];
            BOOL submit = [d[@"submit"] boolValue];
            if ([txt isKindOfClass:[NSString class]]) {
                [_injector injectText:txt submit:submit];
            }
            break;
        }
        case PVMsgStreamConfig: {
            NSDictionary *d = PVDecodeJSON(payload);
            if (d[@"fps"]) _capture.targetFPS = MAX(1, MIN(60, [d[@"fps"] integerValue]));
            if (d[@"scale"]) _capture.scale = MAX(0.2, MIN(1.0, [d[@"scale"] doubleValue]));
            if (d[@"quality"]) _capture.jpegQuality = MAX(0.15, MIN(0.95, [d[@"quality"] doubleValue]));
            break;
        }
        case PVMsgClipboardSync: {
            NSDictionary *d = PVDecodeJSON(payload);
            NSString *txt = d[@"text"];
            if ([txt isKindOfClass:[NSString class]]) {
                [_clipboard setRemoteText:txt];
            }
            break;
        }
        case PVMsgVideoPushStart: {
            NSDictionary *d = PVDecodeJSON(payload);
            NSString *tid = d[@"transfer_id"] ?: @"";
            NSString *fname = d[@"filename"] ?: @"video.mp4";
            uint64_t size = [d[@"size"] unsignedLongLongValue];
            NSString *sha = d[@"sha256"] ?: @"";
            BOOL saveToPhotos = d[@"save_to_photos"] ? [d[@"save_to_photos"] boolValue] : YES;

            NSString *err = nil;
            if (![_importer beginTransfer:tid filename:fname expectedSize:size sha256:sha saveToPhotos:saveToPhotos error:&err]) {
                [session sendPacket:PVEncodeJSONPacket(PVMsgVideoPushAck, @{
                    @"transfer_id": tid,
                    @"status": @"error",
                    @"message": err ?: @"Failed to start transfer"
                })];
            }
            break;
        }
        case PVMsgVideoPushChunk: {
            if (payload.length < 2) break;
            const uint8_t *b = (const uint8_t *)payload.bytes;
            uint16_t idLenNet = 0;
            memcpy(&idLenNet, b, 2);
            uint16_t idLen = ntohs(idLenNet);
            if (payload.length < (NSUInteger)(2 + idLen)) break;

            NSString *tid = [[NSString alloc] initWithBytes:b + 2 length:idLen encoding:NSUTF8StringEncoding];
            NSData *chunk = [NSData dataWithBytesNoCopy:(void *)(b + 2 + idLen)
                                                 length:payload.length - 2 - idLen
                                           freeWhenDone:NO];
            NSString *err = nil;
            if (![_importer appendChunkForTransfer:tid data:chunk error:&err]) {
                [session sendPacket:PVEncodeJSONPacket(PVMsgVideoPushAck, @{
                    @"transfer_id": tid ?: @"",
                    @"status": @"error",
                    @"message": err ?: @"Chunk write failed"
                })];
            }
            break;
        }
        case PVMsgVideoPushEnd: {
            NSDictionary *d = PVDecodeJSON(payload);
            NSString *tid = d[@"transfer_id"] ?: @"";
            [_importer finishTransfer:tid completion:^(BOOL success, NSString *assetId, NSString *savedPath, NSString *message) {
                [session sendPacket:PVEncodeJSONPacket(PVMsgVideoPushAck, @{
                    @"transfer_id": tid,
                    @"status": success ? @"saved" : @"error",
                    @"asset_id": assetId ?: @"",
                    @"path": savedPath ?: @"",
                    @"message": message ?: @""
                })];
            }];
            break;
        }
        case PVMsgPing: {
            [session sendPacket:PVEncodePacket(PVMsgPong, payload)];
            break;
        }
        default:
            break;
    }
}

- (void)stop {
    _running = NO;
    if (_listenFD >= 0) {
        close(_listenFD);
        _listenFD = -1;
    }
    if (_udpFD >= 0) {
        close(_udpFD);
        _udpFD = -1;
    }
}

@end
