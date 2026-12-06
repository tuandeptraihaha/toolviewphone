// ios-tweak/src/daemon/PVTouchInjector.m
#import "PVTouchInjector.h"
#import "../common/PVProtocol.h"
#import <dlfcn.h>
#import <math.h>
#import <mach/mach_time.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <unistd.h>

typedef CFTypeRef PVIOHIDEventSystemClientRef;
typedef CFTypeRef PVIOHIDEventRef;

typedef PVIOHIDEventSystemClientRef (*PV_IOHIDEventSystemClientCreate)(CFAllocatorRef allocator);
typedef PVIOHIDEventRef (*PV_IOHIDEventCreateDigitizerEvent)(
    CFAllocatorRef allocator, uint64_t timeStamp, uint32_t transducerType,
    uint32_t index, uint32_t identity, uint32_t eventMask, uint32_t buttonMask,
    double x, double y, double z, double tipPressure, double twist,
    Boolean range, Boolean touch, uint32_t options);
typedef PVIOHIDEventRef (*PV_IOHIDEventCreateDigitizerFingerEvent)(
    CFAllocatorRef allocator, uint64_t timeStamp, uint32_t index, uint32_t identity,
    uint32_t eventMask, double x, double y, double z, double tipPressure,
    double twist, Boolean range, Boolean touch, uint32_t options);
typedef PVIOHIDEventRef (*PV_IOHIDEventCreateKeyboardEvent)(
    CFAllocatorRef allocator, uint64_t timeStamp, uint32_t usagePage,
    uint32_t usage, Boolean down, uint32_t flags);
typedef void (*PV_IOHIDEventAppendEvent)(PVIOHIDEventRef parent, PVIOHIDEventRef child, uint32_t options);
typedef void (*PV_IOHIDEventSetIntegerValue)(PVIOHIDEventRef event, uint32_t field, CFIndex value);
typedef void (*PV_IOHIDEventSystemClientDispatchEvent)(PVIOHIDEventSystemClientRef client, PVIOHIDEventRef event);
typedef void (*PV_BKSHIDEventSetDigitizerInfo)(
    PVIOHIDEventRef event, uint32_t contextID, uint8_t systemGesturePossible,
    uint8_t isSystemGestureChange, CFStringRef displayUUID, double initialTouchTS, float maxForce);

static PV_IOHIDEventSystemClientCreate fn_IOHIDEventSystemClientCreate = NULL;
static PV_IOHIDEventCreateDigitizerEvent fn_IOHIDEventCreateDigitizerEvent = NULL;
static PV_IOHIDEventCreateDigitizerFingerEvent fn_IOHIDEventCreateDigitizerFingerEvent = NULL;
static PV_IOHIDEventCreateKeyboardEvent fn_IOHIDEventCreateKeyboardEvent = NULL;
static PV_IOHIDEventAppendEvent fn_IOHIDEventAppendEvent = NULL;
static PV_IOHIDEventSetIntegerValue fn_IOHIDEventSetIntegerValue = NULL;
static PV_IOHIDEventSystemClientDispatchEvent fn_IOHIDEventSystemClientDispatchEvent = NULL;
static PV_BKSHIDEventSetDigitizerInfo fn_BKSHIDEventSetDigitizerInfo = NULL;

@interface PVTouchInjector ()
@property (nonatomic, assign) PVIOHIDEventSystemClientRef hidClient;
@property (nonatomic, strong) dispatch_queue_t hidQueue;
@property (nonatomic, assign) CFAbsoluteTime lastDownTime;
@property (nonatomic, assign) int sbTouchFD;
@property (nonatomic, strong) NSLock *sbLock;
@end

@implementation PVTouchInjector

+ (void)loadHIDSymbols {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
        if (iokit) {
            fn_IOHIDEventSystemClientCreate = (PV_IOHIDEventSystemClientCreate)dlsym(iokit, "IOHIDEventSystemClientCreate");
            fn_IOHIDEventCreateDigitizerEvent = (PV_IOHIDEventCreateDigitizerEvent)dlsym(iokit, "IOHIDEventCreateDigitizerEvent");
            fn_IOHIDEventCreateDigitizerFingerEvent = (PV_IOHIDEventCreateDigitizerFingerEvent)dlsym(iokit, "IOHIDEventCreateDigitizerFingerEvent");
            fn_IOHIDEventCreateKeyboardEvent = (PV_IOHIDEventCreateKeyboardEvent)dlsym(iokit, "IOHIDEventCreateKeyboardEvent");
            fn_IOHIDEventAppendEvent = (PV_IOHIDEventAppendEvent)dlsym(iokit, "IOHIDEventAppendEvent");
            fn_IOHIDEventSetIntegerValue = (PV_IOHIDEventSetIntegerValue)dlsym(iokit, "IOHIDEventSetIntegerValue");
            fn_IOHIDEventSystemClientDispatchEvent = (PV_IOHIDEventSystemClientDispatchEvent)dlsym(iokit, "IOHIDEventSystemClientDispatchEvent");
        }
        void *bks = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_LAZY);
        if (bks) {
            fn_BKSHIDEventSetDigitizerInfo = (PV_BKSHIDEventSetDigitizerInfo)dlsym(bks, "BKSHIDEventSetDigitizerInfo");
        }
    });
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [PVTouchInjector loadHIDSymbols];
        _hidQueue = dispatch_queue_create("com.phoneview.hid", DISPATCH_QUEUE_SERIAL);
        _sbTouchFD = -1;
        _sbLock = [NSLock new];
        if (fn_IOHIDEventSystemClientCreate) {
            _hidClient = fn_IOHIDEventSystemClientCreate(kCFAllocatorDefault);
        }
    }
    return self;
}

- (void)dealloc {
    if (_sbTouchFD >= 0) {
        close(_sbTouchFD);
        _sbTouchFD = -1;
    }
    if (_hidClient) {
        CFRelease(_hidClient);
        _hidClient = NULL;
    }
}

- (BOOL)sendSBBridgePacket:(const void *)bytes length:(size_t)len {
    [_sbLock lock];
    @try {
        for (int attempt = 0; attempt < 2; attempt++) {
            if (_sbTouchFD < 0) {
                int fd = socket(AF_INET, SOCK_STREAM, 0);
                if (fd < 0) break;
                int nodelay = 1;
                setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay));
                struct timeval tv = { .tv_sec = 0, .tv_usec = 250000 };
                setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

                struct sockaddr_in addr = {0};
                addr.sin_family = AF_INET;
                addr.sin_port = htons(PV_SB_BRIDGE_PORT);
                addr.sin_addr.s_addr = inet_addr("127.0.0.1");
                if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
                    close(fd);
                    break;
                }
                _sbTouchFD = fd;
            }
            if (PVSendAll(_sbTouchFD, bytes, len)) {
                return YES;
            }
            close(_sbTouchFD);
            _sbTouchFD = -1;
        }
    } @finally {
        [_sbLock unlock];
    }
    return NO;
}

- (BOOL)sendTouchViaSpringBoard:(PVTouchAction)action normX:(float)normX normY:(float)normY fingerId:(uint8_t)fingerId {
    uint8_t pkt[11];
    pkt[0] = 0x03;
    pkt[1] = (uint8_t)action;
    memcpy(pkt + 2, &normX, 4);
    memcpy(pkt + 6, &normY, 4);
    pkt[10] = fingerId;
    return [self sendSBBridgePacket:pkt length:sizeof(pkt)];
}

- (void)injectMultiTouchPayload:(NSData *)payload {
    if (!payload || payload.length < 11) return;
    NSMutableData *pkt = [NSMutableData dataWithCapacity:1 + payload.length];
    uint8_t op = 0x05;
    [pkt appendBytes:&op length:1];
    [pkt appendData:payload];
    [self sendSBBridgePacket:pkt.bytes length:pkt.length];
}

- (void)performGesture:(NSDictionary *)gestureDict {
    if (!gestureDict) return;
    NSMutableDictionary *cmd = [gestureDict mutableCopy];
    cmd[@"type"] = @"gesture";
    [self sendSpringBoardCommand:cmd];
}

- (void)dispatchEvent:(PVIOHIDEventRef)eventRef action:(PVTouchAction)action isTouchEvent:(BOOL)isTouchEvent {
    if (!_hidClient || !eventRef || !fn_IOHIDEventSystemClientDispatchEvent) return;
    CFRetain(eventRef);
    dispatch_async(_hidQueue, ^{
        if (isTouchEvent) {
            if (action == PVTouchDown) {
                _lastDownTime = CFAbsoluteTimeGetCurrent();
            } else if (action == PVTouchUp || action == PVTouchCancel) {
                CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - _lastDownTime;
                if (elapsed >= 0.0 && elapsed < 0.05) {
                    usleep((useconds_t)((0.05 - elapsed) * 1000000.0));
                }
            }
            if (fn_BKSHIDEventSetDigitizerInfo) {
                fn_BKSHIDEventSetDigitizerInfo(eventRef, 0, 0, 0, NULL, 0, 0.0f);
            }
        }
        fn_IOHIDEventSystemClientDispatchEvent(_hidClient, eventRef);
        CFRelease(eventRef);
    });
}

- (void)dispatchEvent:(PVIOHIDEventRef)eventRef {
    [self dispatchEvent:eventRef action:PVTouchMove isTouchEvent:NO];
}

- (void)injectTouchAction:(PVTouchAction)action normX:(float)normX normY:(float)normY fingerId:(uint8_t)fingerId {
    // Primary path: dispatch from inside SpringBoard (works reliably on Dopamine RootHide)
    if ([self sendTouchViaSpringBoard:action normX:normX normY:normY fingerId:fingerId]) {
        return;
    }

    // Fallback: direct daemon HID dispatch
    if (!_hidClient || !fn_IOHIDEventCreateDigitizerEvent || !fn_IOHIDEventCreateDigitizerFingerEvent) {
        return;
    }

    double x = fmax(0.0, fmin(1.0, (double)normX));
    double y = fmax(0.0, fmin(1.0, (double)normY));
    uint64_t ts = mach_absolute_time();

    Boolean inRange = (action == PVTouchDown || action == PVTouchMove);
    Boolean isTouch = (action == PVTouchDown || action == PVTouchMove);
    uint32_t eventMask = (action == PVTouchMove) ? 0x04 /* Position */ : 0x03 /* Range | Touch */;

    PVIOHIDEventRef parent = fn_IOHIDEventCreateDigitizerEvent(
        kCFAllocatorDefault, ts, 3 /* Hand */, 0, 0, eventMask, 0,
        0, 0, 0, 0, 0, inRange, isTouch, 0
    );
    if (!parent) return;

    if (fn_IOHIDEventSetIntegerValue) {
        fn_IOHIDEventSetIntegerValue(parent, 0x4 /* kIOHIDEventFieldIsBuiltIn */, 1);
        fn_IOHIDEventSetIntegerValue(parent, 0xB0019 /* DigitizerIsDisplayIntegrated */, 1);
    }

    uint32_t fingerIdx = (fingerId == 0) ? 1 : (uint32_t)fingerId;
    PVIOHIDEventRef child = fn_IOHIDEventCreateDigitizerFingerEvent(
        kCFAllocatorDefault, ts, fingerIdx, fingerIdx, eventMask,
        x, y, 0.0, isTouch ? 1.0 : 0.0, 0.0, inRange, isTouch, 0
    );

    if (child) {
        if (fn_IOHIDEventSetIntegerValue) {
            fn_IOHIDEventSetIntegerValue(child, 0xB0019, 1);
        }
        if (fn_IOHIDEventAppendEvent) {
            fn_IOHIDEventAppendEvent(parent, child, 0);
        }
        CFRelease(child);
    }

    [self dispatchEvent:parent action:action isTouchEvent:YES];
    CFRelease(parent);
}

- (void)dispatchHIDKeyUsagePage:(uint32_t)page usage:(uint32_t)usage {
    if (!_hidClient || !fn_IOHIDEventCreateKeyboardEvent) return;
    uint64_t ts = mach_absolute_time();
    PVIOHIDEventRef downEv = fn_IOHIDEventCreateKeyboardEvent(kCFAllocatorDefault, ts, page, usage, true, 0);
    if (downEv) {
        [self dispatchEvent:downEv];
        CFRelease(downEv);
    }
    usleep(35000);
    PVIOHIDEventRef upEv = fn_IOHIDEventCreateKeyboardEvent(kCFAllocatorDefault, mach_absolute_time(), page, usage, false, 0);
    if (upEv) {
        [self dispatchEvent:upEv];
        CFRelease(upEv);
    }
}

- (BOOL)sendSpringBoardCommand:(NSDictionary *)cmd {
    int sock = socket(AF_INET, SOCK_STREAM, 0);
    if (sock < 0) return NO;

    struct timeval tv = { .tv_sec = 0, .tv_usec = 300000 };
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(PV_SB_BRIDGE_PORT);
    addr.sin_addr.s_addr = inet_addr("127.0.0.1");

    if (connect(sock, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(sock);
        return NO;
    }

    NSData *json = [NSJSONSerialization dataWithJSONObject:cmd options:0 error:nil];
    uint8_t hdr[5];
    hdr[0] = 0x02;
    uint32_t netLen = htonl((uint32_t)json.length);
    memcpy(hdr + 1, &netLen, 4);

    BOOL ok = PVSendAll(sock, hdr, 5) && PVSendAll(sock, json.bytes, json.length);
    close(sock);
    return ok;
}

- (NSString *)querySpringBoardDiagnostic {
    int sock = socket(AF_INET, SOCK_STREAM, 0);
    if (sock < 0) return @"sb=sock_err";
    struct timeval tv = { .tv_sec = 0, .tv_usec = 300000 };
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(PV_SB_BRIDGE_PORT);
    addr.sin_addr.s_addr = inet_addr("127.0.0.1");
    if (connect(sock, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(sock);
        return @"sb=offline";
    }
    uint8_t op = 0x04;
    if (!PVSendAll(sock, &op, 1)) {
        close(sock);
        return @"sb=send_err";
    }
    uint32_t netLen = 0;
    if (!PVRecvAll(sock, &netLen, 4)) {
        close(sock);
        return @"sb=old_tweak(need_respring)";
    }
    uint32_t len = ntohl(netLen);
    if (len == 0 || len > 1024) {
        close(sock);
        return @"sb=bad_len";
    }
    NSMutableData *buf = [NSMutableData dataWithLength:len];
    if (!PVRecvAll(sock, buf.mutableBytes, len)) {
        close(sock);
        return @"sb=recv_err";
    }
    close(sock);
    return [[NSString alloc] initWithData:buf encoding:NSUTF8StringEncoding] ?: @"sb=ok";
}

- (void)performKeyAction:(NSString *)action {
    if (!action.length) return;
    [self sendSpringBoardCommand:@{ @"type": @"key", @"action": action }];

    if ([action isEqualToString:@"home"]) {
        [self dispatchHIDKeyUsagePage:0x0C usage:0x40];
    } else if ([action isEqualToString:@"lock"] || [action isEqualToString:@"wake"]) {
        [self dispatchHIDKeyUsagePage:0x0C usage:0x30];
    } else if ([action isEqualToString:@"vol_up"]) {
        [self dispatchHIDKeyUsagePage:0x0C usage:0xE9];
    } else if ([action isEqualToString:@"vol_down"]) {
        [self dispatchHIDKeyUsagePage:0x0C usage:0xEA];
    }
}

- (void)injectText:(NSString *)text submit:(BOOL)submit {
    if (!text) return;
    [self sendSpringBoardCommand:@{
        @"type": @"text",
        @"text": text,
        @"submit": @(submit)
    }];
}

@end
