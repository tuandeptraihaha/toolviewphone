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
typedef void (*PV_IOHIDEventSetSenderID)(PVIOHIDEventRef event, uint64_t senderID);
typedef void (*PV_IOHIDEventSystemClientDispatchEvent)(PVIOHIDEventSystemClientRef client, PVIOHIDEventRef event);

static PV_IOHIDEventSystemClientCreate fn_IOHIDEventSystemClientCreate = NULL;
static PV_IOHIDEventCreateDigitizerEvent fn_IOHIDEventCreateDigitizerEvent = NULL;
static PV_IOHIDEventCreateDigitizerFingerEvent fn_IOHIDEventCreateDigitizerFingerEvent = NULL;
static PV_IOHIDEventCreateKeyboardEvent fn_IOHIDEventCreateKeyboardEvent = NULL;
static PV_IOHIDEventAppendEvent fn_IOHIDEventAppendEvent = NULL;
static PV_IOHIDEventSetIntegerValue fn_IOHIDEventSetIntegerValue = NULL;
static PV_IOHIDEventSetSenderID fn_IOHIDEventSetSenderID = NULL;
static PV_IOHIDEventSystemClientDispatchEvent fn_IOHIDEventSystemClientDispatchEvent = NULL;

@interface PVTouchInjector ()
@property (nonatomic, assign) PVIOHIDEventSystemClientRef hidClient;
@property (nonatomic, strong) dispatch_queue_t hidQueue;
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
            fn_IOHIDEventSetSenderID = (PV_IOHIDEventSetSenderID)dlsym(iokit, "IOHIDEventSetSenderID");
            fn_IOHIDEventSystemClientDispatchEvent = (PV_IOHIDEventSystemClientDispatchEvent)dlsym(iokit, "IOHIDEventSystemClientDispatchEvent");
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
        }
    }
    return self;
}

- (void)dealloc {
    if (_hidClient) {
        CFRelease(_hidClient);
        _hidClient = NULL;
    }
}

- (void)dispatchEvent:(PVIOHIDEventRef)eventRef {
    if (!_hidClient || !eventRef || !fn_IOHIDEventSystemClientDispatchEvent) return;
    CFRetain(eventRef);
    dispatch_async(_hidQueue, ^{
        if (fn_IOHIDEventSetSenderID) {
            fn_IOHIDEventSetSenderID(eventRef, 0x8000000817319371ULL);
        }
        fn_IOHIDEventSystemClientDispatchEvent(_hidClient, eventRef);
        CFRelease(eventRef);
    });
}

- (void)injectTouchAction:(PVTouchAction)action normX:(float)normX normY:(float)normY fingerId:(uint8_t)fingerId {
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

    [self dispatchEvent:parent];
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
