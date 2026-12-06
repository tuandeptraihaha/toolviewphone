// ios-tweak/src/daemon/PVTouchInjector.m
#import "PVTouchInjector.h"
#import "../common/PVProtocol.h"
#import <dlfcn.h>
#import <math.h>
#import <mach/mach_time.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>

typedef CFTypeRef PVIOHIDEventSystemClientRef;
typedef CFTypeRef PVIOHIDEventRef;
typedef CFTypeRef PVIOHIDServiceRef;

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
typedef void (*PV_IOHIDEventSetFloatValue)(PVIOHIDEventRef event, uint32_t field, double value);
typedef void (*PV_IOHIDEventSetSenderID)(PVIOHIDEventRef event, uint64_t senderID);
typedef uint64_t (*PV_IOHIDEventGetSenderID)(PVIOHIDEventRef event);
typedef uint32_t (*PV_IOHIDEventGetType)(PVIOHIDEventRef event);
typedef void (*PV_IOHIDEventSystemClientDispatchEvent)(PVIOHIDEventSystemClientRef client, PVIOHIDEventRef event);
typedef void (*PV_IOHIDEventSystemClientScheduleWithRunLoop)(PVIOHIDEventSystemClientRef client, CFRunLoopRef runloop, CFStringRef mode);
typedef void (*PV_IOHIDEventSystemClientRegisterEventCallback)(PVIOHIDEventSystemClientRef client, void *callback, void *target, void *refcon);
typedef void (*PV_BKSHIDEventSetDigitizerInfo)(
    PVIOHIDEventRef event, uint32_t contextID, uint8_t systemGesturePossible,
    uint8_t isSystemGestureChange, CFStringRef displayUUID, double initialTouchTS, float maxForce);

static PV_IOHIDEventSystemClientCreate fn_IOHIDEventSystemClientCreate = NULL;
static PV_IOHIDEventCreateDigitizerEvent fn_IOHIDEventCreateDigitizerEvent = NULL;
static PV_IOHIDEventCreateDigitizerFingerEvent fn_IOHIDEventCreateDigitizerFingerEvent = NULL;
static PV_IOHIDEventCreateKeyboardEvent fn_IOHIDEventCreateKeyboardEvent = NULL;
static PV_IOHIDEventAppendEvent fn_IOHIDEventAppendEvent = NULL;
static PV_IOHIDEventSetIntegerValue fn_IOHIDEventSetIntegerValue = NULL;
static PV_IOHIDEventSetFloatValue fn_IOHIDEventSetFloatValue = NULL;
static PV_IOHIDEventSetSenderID fn_IOHIDEventSetSenderID = NULL;
static PV_IOHIDEventGetSenderID fn_IOHIDEventGetSenderID = NULL;
static PV_IOHIDEventGetType fn_IOHIDEventGetType = NULL;
static PV_IOHIDEventSystemClientDispatchEvent fn_IOHIDEventSystemClientDispatchEvent = NULL;
static PV_IOHIDEventSystemClientScheduleWithRunLoop fn_IOHIDEventSystemClientScheduleWithRunLoop = NULL;
static PV_IOHIDEventSystemClientRegisterEventCallback fn_IOHIDEventSystemClientRegisterEventCallback = NULL;
static PV_BKSHIDEventSetDigitizerInfo fn_BKSHIDEventSetDigitizerInfo = NULL;

static volatile uint64_t gHardwareDigitizerSenderID = 0;

static void pv_hidMonitorCallback(void *target, void *refcon, PVIOHIDServiceRef service, PVIOHIDEventRef event) {
    if (!event || !fn_IOHIDEventGetType || !fn_IOHIDEventGetSenderID) return;
    if (fn_IOHIDEventGetType(event) == 11 /* kIOHIDEventTypeDigitizer */) {
        uint64_t sid = fn_IOHIDEventGetSenderID(event);
        if (sid != 0) {
            gHardwareDigitizerSenderID = sid;
        }
    }
}

@interface PVTouchInjector ()
@property (nonatomic, assign) PVIOHIDEventSystemClientRef hidClient;
@property (nonatomic, assign) PVIOHIDEventSystemClientRef monitorClient;
@property (nonatomic, strong) dispatch_queue_t hidQueue;
@property (nonatomic, assign) CFAbsoluteTime lastDownTime;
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
            fn_IOHIDEventSetFloatValue = (PV_IOHIDEventSetFloatValue)dlsym(iokit, "IOHIDEventSetFloatValue");
            fn_IOHIDEventSetSenderID = (PV_IOHIDEventSetSenderID)dlsym(iokit, "IOHIDEventSetSenderID");
            fn_IOHIDEventGetSenderID = (PV_IOHIDEventGetSenderID)dlsym(iokit, "IOHIDEventGetSenderID");
            fn_IOHIDEventGetType = (PV_IOHIDEventGetType)dlsym(iokit, "IOHIDEventGetType");
            fn_IOHIDEventSystemClientDispatchEvent = (PV_IOHIDEventSystemClientDispatchEvent)dlsym(iokit, "IOHIDEventSystemClientDispatchEvent");
            fn_IOHIDEventSystemClientScheduleWithRunLoop = (PV_IOHIDEventSystemClientScheduleWithRunLoop)dlsym(iokit, "IOHIDEventSystemClientScheduleWithRunLoop");
            fn_IOHIDEventSystemClientRegisterEventCallback = (PV_IOHIDEventSystemClientRegisterEventCallback)dlsym(iokit, "IOHIDEventSystemClientRegisterEventCallback");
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
        if (fn_IOHIDEventSystemClientCreate) {
            _hidClient = fn_IOHIDEventSystemClientCreate(kCFAllocatorDefault);
            if (fn_IOHIDEventSystemClientScheduleWithRunLoop && fn_IOHIDEventSystemClientRegisterEventCallback) {
                _monitorClient = fn_IOHIDEventSystemClientCreate(kCFAllocatorDefault);
                if (_monitorClient) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        fn_IOHIDEventSystemClientScheduleWithRunLoop(_monitorClient, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
                        fn_IOHIDEventSystemClientRegisterEventCallback(_monitorClient, (void *)pv_hidMonitorCallback, NULL, NULL);
                    });
                }
            }
        }
    }
    return self;
}

- (void)dealloc {
    if (_hidClient) {
        CFRelease(_hidClient);
        _hidClient = NULL;
    }
    if (_monitorClient) {
        CFRelease(_monitorClient);
        _monitorClient = NULL;
    }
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
                if (elapsed >= 0.0 && elapsed < 0.045) {
                    usleep((useconds_t)((0.045 - elapsed) * 1000000.0));
                }
            }
        }
        uint64_t sid = gHardwareDigitizerSenderID;
        if (sid != 0 && fn_IOHIDEventSetSenderID) {
            fn_IOHIDEventSetSenderID(eventRef, sid);
        } else if (isTouchEvent && fn_BKSHIDEventSetDigitizerInfo) {
            fn_BKSHIDEventSetDigitizerInfo(eventRef, 0, 0, 0, NULL, 0, 0.0f);
        }
        fn_IOHIDEventSystemClientDispatchEvent(_hidClient, eventRef);
        CFRelease(eventRef);
    });
}

- (void)dispatchEvent:(PVIOHIDEventRef)eventRef {
    [self dispatchEvent:eventRef action:PVTouchMove isTouchEvent:NO];
}

- (void)injectTouchAction:(PVTouchAction)action normX:(float)normX normY:(float)normY fingerId:(uint8_t)fingerId {
    if (!_hidClient || !fn_IOHIDEventCreateDigitizerEvent || !fn_IOHIDEventCreateDigitizerFingerEvent) {
        return;
    }

    double x = fmax(0.0, fmin(1.0, (double)normX));
    double y = fmax(0.0, fmin(1.0, (double)normY));
    uint64_t ts = mach_absolute_time();

    Boolean isTouch = (action == PVTouchDown || action == PVTouchMove);
    // Exact Touch.xm child event masks: DOWN=3 (Range|Touch), MOVE=4 (Position), UP=2 (Touch)
    uint32_t childMask = (action == PVTouchDown) ? 3 : ((action == PVTouchMove) ? 4 : 2);

    PVIOHIDEventRef parent = fn_IOHIDEventCreateDigitizerEvent(
        kCFAllocatorDefault, ts, 3 /* Hand */, 99, 1, 0, 0,
        0.0, 0.0, 0.0, 0.0, 0.0, 0, 0, 0
    );
    if (!parent) return;

    if (fn_IOHIDEventSetIntegerValue) {
        fn_IOHIDEventSetIntegerValue(parent, 0x4 /* kIOHIDEventFieldIsBuiltIn */, 1);
        fn_IOHIDEventSetIntegerValue(parent, 0xB0019 /* DigitizerIsDisplayIntegrated */, 1);
    }

    uint32_t fingerIdx = (fingerId == 0) ? 1 : (uint32_t)fingerId;
    PVIOHIDEventRef child = fn_IOHIDEventCreateDigitizerFingerEvent(
        kCFAllocatorDefault, ts, fingerIdx, 3, childMask,
        x, y, 0.0, 0.0, 0.0, isTouch, isTouch, 0
    );

    if (child) {
        if (fn_IOHIDEventSetFloatValue) {
            fn_IOHIDEventSetFloatValue(child, 0xB0014 /* MajorRadius */, 0.04);
            fn_IOHIDEventSetFloatValue(child, 0xB0015 /* MinorRadius */, 0.04);
        }
        if (fn_IOHIDEventAppendEvent) {
            fn_IOHIDEventAppendEvent(parent, child, 0);
        }
        CFRelease(child);
    }

    if (fn_IOHIDEventSetIntegerValue) {
        fn_IOHIDEventSetIntegerValue(parent, 0xB0007 /* DigitizerEventMask */, 0x23);
        fn_IOHIDEventSetIntegerValue(parent, 0xB0008 /* DigitizerRange */, isTouch ? 1 : 0);
        fn_IOHIDEventSetIntegerValue(parent, 0xB0009 /* DigitizerTouch */, isTouch ? 1 : 0);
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
