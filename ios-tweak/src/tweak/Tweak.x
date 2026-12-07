// ios-tweak/src/tweak/Tweak.x
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import "../common/PVProtocol.h"
#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <mach/mach_time.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <unistd.h>

typedef CFTypeRef SBIOHIDClientRef;
typedef CFTypeRef SBIOHIDEventRef;
typedef CFTypeRef SBIOHIDServiceRef;

typedef SBIOHIDClientRef (*SB_IOHIDEventSystemClientCreate)(CFAllocatorRef allocator);
typedef void (*SB_IOHIDEventSystemClientSetMatching)(SBIOHIDClientRef client, CFDictionaryRef match);
typedef CFArrayRef (*SB_IOHIDEventSystemClientCopyServices)(SBIOHIDClientRef client);
typedef CFTypeRef (*SB_IOHIDServiceClientGetRegistryID)(SBIOHIDServiceRef service);
typedef SBIOHIDEventRef (*SB_IOHIDEventCreateDigitizerEvent)(
    CFAllocatorRef allocator, uint64_t timeStamp, uint32_t transducerType,
    uint32_t index, uint32_t identity, uint32_t eventMask, uint32_t buttonMask,
    double x, double y, double z, double tipPressure, double twist,
    Boolean range, Boolean touch, uint32_t options);
typedef SBIOHIDEventRef (*SB_IOHIDEventCreateDigitizerFingerEvent)(
    CFAllocatorRef allocator, uint64_t timeStamp, uint32_t index, uint32_t identity,
    uint32_t eventMask, double x, double y, double z, double tipPressure,
    double twist, Boolean range, Boolean touch, uint32_t options);
typedef void (*SB_IOHIDEventAppendEvent)(SBIOHIDEventRef parent, SBIOHIDEventRef child, uint32_t options);
typedef void (*SB_IOHIDEventSetIntegerValue)(SBIOHIDEventRef event, uint32_t field, CFIndex value);
typedef void (*SB_IOHIDEventSetFloatValue)(SBIOHIDEventRef event, uint32_t field, double value);
typedef void (*SB_IOHIDEventSetSenderID)(SBIOHIDEventRef event, uint64_t senderID);
typedef uint64_t (*SB_IOHIDEventGetSenderID)(SBIOHIDEventRef event);
typedef uint32_t (*SB_IOHIDEventGetType)(SBIOHIDEventRef event);
typedef CFIndex (*SB_IOHIDEventGetIntegerValue)(SBIOHIDEventRef event, uint32_t field);
typedef double (*SB_IOHIDEventGetFloatValue)(SBIOHIDEventRef event, uint32_t field);
typedef CFArrayRef (*SB_IOHIDEventGetChildren)(SBIOHIDEventRef event);
typedef void (*SB_IOHIDEventSystemClientDispatchEvent)(SBIOHIDClientRef client, SBIOHIDEventRef event);
typedef void (*SB_IOHIDEventSystemClientScheduleWithRunLoop)(SBIOHIDClientRef client, CFRunLoopRef runloop, CFStringRef mode);
typedef void (*SB_IOHIDEventSystemClientRegisterEventCallback)(SBIOHIDClientRef client, void *callback, void *target, void *refcon);
typedef void (*SB_BKSHIDEventSetDigitizerInfo)(
    SBIOHIDEventRef event, uint32_t contextID, uint8_t systemGesturePossible,
    uint8_t isSystemGestureChange, CFStringRef displayUUID, double initialTouchTS, float maxForce);

static SB_IOHIDEventSystemClientCreate fn_sb_IOHIDEventSystemClientCreate = NULL;
static SB_IOHIDEventSystemClientSetMatching fn_sb_IOHIDEventSystemClientSetMatching = NULL;
static SB_IOHIDEventSystemClientCopyServices fn_sb_IOHIDEventSystemClientCopyServices = NULL;
static SB_IOHIDServiceClientGetRegistryID fn_sb_IOHIDServiceClientGetRegistryID = NULL;
static SB_IOHIDEventCreateDigitizerEvent fn_sb_IOHIDEventCreateDigitizerEvent = NULL;
static SB_IOHIDEventCreateDigitizerFingerEvent fn_sb_IOHIDEventCreateDigitizerFingerEvent = NULL;
static SB_IOHIDEventAppendEvent fn_sb_IOHIDEventAppendEvent = NULL;
static SB_IOHIDEventSetIntegerValue fn_sb_IOHIDEventSetIntegerValue = NULL;
static SB_IOHIDEventSetFloatValue fn_sb_IOHIDEventSetFloatValue = NULL;
static SB_IOHIDEventSetSenderID fn_sb_IOHIDEventSetSenderID = NULL;
static SB_IOHIDEventGetSenderID fn_sb_IOHIDEventGetSenderID = NULL;
static SB_IOHIDEventGetType fn_sb_IOHIDEventGetType = NULL;
static SB_IOHIDEventGetIntegerValue fn_sb_IOHIDEventGetIntegerValue = NULL;
static SB_IOHIDEventGetFloatValue fn_sb_IOHIDEventGetFloatValue = NULL;
static SB_IOHIDEventGetChildren fn_sb_IOHIDEventGetChildren = NULL;
static SB_IOHIDEventSystemClientDispatchEvent fn_sb_IOHIDEventSystemClientDispatchEvent = NULL;
static SB_IOHIDEventSystemClientScheduleWithRunLoop fn_sb_IOHIDEventSystemClientScheduleWithRunLoop = NULL;
static SB_IOHIDEventSystemClientRegisterEventCallback fn_sb_IOHIDEventSystemClientRegisterEventCallback = NULL;
static SB_BKSHIDEventSetDigitizerInfo fn_sb_BKSHIDEventSetDigitizerInfo = NULL;

static SBIOHIDClientRef gSBHidClient = NULL;
static SBIOHIDClientRef gSBMonitorClient = NULL;
static dispatch_queue_t gSBHidQueue = nil;
static volatile uint64_t gSBSenderID = 0;
static volatile uint64_t gSBTouchCount = 0;
static char gHWDownDesc[96] = "none";
static char gHWUpDesc[96] = "none";

#define PV_MAX_FINGERS 6
typedef struct {
    BOOL active;
    uint8_t lastAction;
    float x;
    float y;
} PVActiveFingerState;

static PVActiveFingerState gActiveFingers[PV_MAX_FINGERS];

static void pv_sb_hidMonitorCallback(void *target, void *refcon, SBIOHIDServiceRef service, SBIOHIDEventRef event) {
    if (!event || !fn_sb_IOHIDEventGetType || !fn_sb_IOHIDEventGetSenderID) return;
    if (fn_sb_IOHIDEventGetType(event) == 11 /* kIOHIDEventTypeDigitizer */) {
        uint64_t sid = fn_sb_IOHIDEventGetSenderID(event);
        if (sid != 0) {
            gSBSenderID = sid;
        }
        if (fn_sb_IOHIDEventGetIntegerValue && fn_sb_IOHIDEventGetChildren) {
            long pm = (long)fn_sb_IOHIDEventGetIntegerValue(event, 0xB0007);
            long pr = (long)fn_sb_IOHIDEventGetIntegerValue(event, 0xB0008);
            long pt = (long)fn_sb_IOHIDEventGetIntegerValue(event, 0xB0009);
            long pi = (long)fn_sb_IOHIDEventGetIntegerValue(event, 0xB0005);
            long pid = (long)fn_sb_IOHIDEventGetIntegerValue(event, 0xB0006);
            CFArrayRef children = fn_sb_IOHIDEventGetChildren(event);
            long cm = -1, cr = -1, ct = -1, ci = -1, cid = -1;
            double rad = -1.0;
            if (children && CFArrayGetCount(children) > 0) {
                SBIOHIDEventRef ch = CFArrayGetValueAtIndex(children, 0);
                if (ch) {
                    cm = (long)fn_sb_IOHIDEventGetIntegerValue(ch, 0xB0007);
                    cr = (long)fn_sb_IOHIDEventGetIntegerValue(ch, 0xB0008);
                    ct = (long)fn_sb_IOHIDEventGetIntegerValue(ch, 0xB0009);
                    ci = (long)fn_sb_IOHIDEventGetIntegerValue(ch, 0xB0005);
                    cid = (long)fn_sb_IOHIDEventGetIntegerValue(ch, 0xB0006);
                    if (fn_sb_IOHIDEventGetFloatValue) {
                        rad = fn_sb_IOHIDEventGetFloatValue(ch, 0xB0014);
                    }
                }
            }
            if (pt == 1 && (pm != 0x4 && pm != 0x44)) {
                snprintf(gHWDownDesc, sizeof(gHWDownDesc), "p=%lx/%ld/%ld/%ld/%ld c=%lx/%ld/%ld/%ld/%ld r=%.1f",
                         pm, pr, pt, pi, pid, cm, cr, ct, ci, cid, rad);
            } else if (pt == 0) {
                snprintf(gHWUpDesc, sizeof(gHWUpDesc), "p=%lx/%ld/%ld/%ld/%ld c=%lx/%ld/%ld/%ld/%ld r=%.1f",
                         pm, pr, pt, pi, pid, cm, cr, ct, ci, cid, rad);
            }
        }
    }
}

static void pv_sb_discoverDigitizerSenderID(void) {
    if (!fn_sb_IOHIDEventSystemClientCreate || !fn_sb_IOHIDEventSystemClientSetMatching ||
        !fn_sb_IOHIDEventSystemClientCopyServices || !fn_sb_IOHIDServiceClientGetRegistryID) {
        return;
    }
    SBIOHIDClientRef queryClient = fn_sb_IOHIDEventSystemClientCreate(kCFAllocatorDefault);
    if (!queryClient) return;
    NSDictionary *match = @{ @"PrimaryUsagePage": @(0x0D), @"PrimaryUsage": @(0x04) };
    fn_sb_IOHIDEventSystemClientSetMatching(queryClient, (__bridge CFDictionaryRef)match);
    CFArrayRef services = fn_sb_IOHIDEventSystemClientCopyServices(queryClient);
    if (services) {
        CFIndex cnt = CFArrayGetCount(services);
        for (CFIndex i = 0; i < cnt; i++) {
            SBIOHIDServiceRef svc = CFArrayGetValueAtIndex(services, i);
            CFTypeRef regId = fn_sb_IOHIDServiceClientGetRegistryID(svc);
            if (regId && CFGetTypeID(regId) == CFNumberGetTypeID()) {
                uint64_t val = [(__bridge NSNumber *)regId unsignedLongLongValue];
                if (val != 0) {
                    gSBSenderID = val;
                    break;
                }
            }
        }
        CFRelease(services);
    }
    CFRelease(queryClient);
}

static void pv_sb_initHID(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        memset(gActiveFingers, 0, sizeof(gActiveFingers));
        gSBHidQueue = dispatch_queue_create("com.phoneview.sb.hid", DISPATCH_QUEUE_SERIAL);
        void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
        if (iokit) {
            fn_sb_IOHIDEventSystemClientCreate = (SB_IOHIDEventSystemClientCreate)dlsym(iokit, "IOHIDEventSystemClientCreate");
            fn_sb_IOHIDEventSystemClientSetMatching = (SB_IOHIDEventSystemClientSetMatching)dlsym(iokit, "IOHIDEventSystemClientSetMatching");
            fn_sb_IOHIDEventSystemClientCopyServices = (SB_IOHIDEventSystemClientCopyServices)dlsym(iokit, "IOHIDEventSystemClientCopyServices");
            fn_sb_IOHIDServiceClientGetRegistryID = (SB_IOHIDServiceClientGetRegistryID)dlsym(iokit, "IOHIDServiceClientGetRegistryID");
            fn_sb_IOHIDEventCreateDigitizerEvent = (SB_IOHIDEventCreateDigitizerEvent)dlsym(iokit, "IOHIDEventCreateDigitizerEvent");
            fn_sb_IOHIDEventCreateDigitizerFingerEvent = (SB_IOHIDEventCreateDigitizerFingerEvent)dlsym(iokit, "IOHIDEventCreateDigitizerFingerEvent");
            fn_sb_IOHIDEventAppendEvent = (SB_IOHIDEventAppendEvent)dlsym(iokit, "IOHIDEventAppendEvent");
            fn_sb_IOHIDEventSetIntegerValue = (SB_IOHIDEventSetIntegerValue)dlsym(iokit, "IOHIDEventSetIntegerValue");
            fn_sb_IOHIDEventSetFloatValue = (SB_IOHIDEventSetFloatValue)dlsym(iokit, "IOHIDEventSetFloatValue");
            fn_sb_IOHIDEventSetSenderID = (SB_IOHIDEventSetSenderID)dlsym(iokit, "IOHIDEventSetSenderID");
            fn_sb_IOHIDEventGetSenderID = (SB_IOHIDEventGetSenderID)dlsym(iokit, "IOHIDEventGetSenderID");
            fn_sb_IOHIDEventGetType = (SB_IOHIDEventGetType)dlsym(iokit, "IOHIDEventGetType");
            fn_sb_IOHIDEventGetIntegerValue = (SB_IOHIDEventGetIntegerValue)dlsym(iokit, "IOHIDEventGetIntegerValue");
            fn_sb_IOHIDEventGetFloatValue = (SB_IOHIDEventGetFloatValue)dlsym(iokit, "IOHIDEventGetFloatValue");
            fn_sb_IOHIDEventGetChildren = (SB_IOHIDEventGetChildren)dlsym(iokit, "IOHIDEventGetChildren");
            fn_sb_IOHIDEventSystemClientDispatchEvent = (SB_IOHIDEventSystemClientDispatchEvent)dlsym(iokit, "IOHIDEventSystemClientDispatchEvent");
            fn_sb_IOHIDEventSystemClientScheduleWithRunLoop = (SB_IOHIDEventSystemClientScheduleWithRunLoop)dlsym(iokit, "IOHIDEventSystemClientScheduleWithRunLoop");
            fn_sb_IOHIDEventSystemClientRegisterEventCallback = (SB_IOHIDEventSystemClientRegisterEventCallback)dlsym(iokit, "IOHIDEventSystemClientRegisterEventCallback");
        }
        void *bks = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_LAZY);
        if (bks) {
            fn_sb_BKSHIDEventSetDigitizerInfo = (SB_BKSHIDEventSetDigitizerInfo)dlsym(bks, "BKSHIDEventSetDigitizerInfo");
        }

        if (fn_sb_IOHIDEventSystemClientCreate) {
            gSBHidClient = fn_sb_IOHIDEventSystemClientCreate(kCFAllocatorDefault);
            pv_sb_discoverDigitizerSenderID();
            if (fn_sb_IOHIDEventSystemClientScheduleWithRunLoop && fn_sb_IOHIDEventSystemClientRegisterEventCallback) {
                gSBMonitorClient = fn_sb_IOHIDEventSystemClientCreate(kCFAllocatorDefault);
                if (gSBMonitorClient) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        if (gSBSenderID == 0) {
                            pv_sb_discoverDigitizerSenderID();
                        }
                        fn_sb_IOHIDEventSystemClientScheduleWithRunLoop(gSBMonitorClient, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
                        fn_sb_IOHIDEventSystemClientRegisterEventCallback(gSBMonitorClient, (void *)pv_sb_hidMonitorCallback, NULL, NULL);
                    });
                }
            }
        }
    });
}

typedef struct {
    uint8_t fingerId;
    uint8_t action;
    float x;
    float y;
} PVFingerEntry;

static void pv_sb_appendFingerChild(SBIOHIDEventRef parent, uint64_t ts, uint32_t fingerIdx, uint8_t act, double x, double y) {
    Boolean isTouch = (act == PVTouchDown || act == PVTouchMove);
    // Exact TrollVNC STHIDEventGenerator masks:
    // Down/Up: Touch | Identity (0x22), Move: Position | Attribute (0x44)
    uint32_t childMask = (act == PVTouchMove) ? 0x44 : 0x22;
    uint32_t hidIdx = fingerIdx + 1; // 2..6 (matching TrollVNC finger index >= 2)
    SBIOHIDEventRef child = fn_sb_IOHIDEventCreateDigitizerFingerEvent(
        kCFAllocatorDefault, ts, hidIdx, hidIdx, childMask,
        fmax(0.0, fmin(1.0, x)), fmax(0.0, fmin(1.0, y)),
        0.0, 0.0, 90.0, isTouch, isTouch, 0
    );
    if (child) {
        if (fn_sb_IOHIDEventSetIntegerValue) {
            fn_sb_IOHIDEventSetIntegerValue(child, 0xB0019 /* DigitizerIsDisplayIntegrated */, 1);
        }
        if (fn_sb_IOHIDEventSetFloatValue) {
            double radius = isTouch ? 5.0 : 0.0;
            fn_sb_IOHIDEventSetFloatValue(child, 0xB0014 /* MajorRadius */, radius);
            fn_sb_IOHIDEventSetFloatValue(child, 0xB0015 /* MinorRadius */, radius);
        }
        if (fn_sb_IOHIDEventAppendEvent) {
            fn_sb_IOHIDEventAppendEvent(parent, child, 0);
        }
        CFRelease(child);
    }
}

static void pv_sb_dispatchMultiDigitizer(const PVFingerEntry *entries, uint8_t count) {
    if (!entries || count == 0) return;
    uint64_t ts = mach_absolute_time();

    BOOL hasTransition = NO;
    Boolean postAnyTouching = false;
    BOOL included[PV_MAX_FINGERS];
    memset(included, 0, sizeof(included));
    PVActiveFingerState nextState[PV_MAX_FINGERS];
    memcpy(nextState, gActiveFingers, sizeof(nextState));

    for (uint8_t i = 0; i < count; i++) {
        uint8_t rawFid = entries[i].fingerId;
        uint32_t idx = (rawFid == 0) ? (uint32_t)(i + 1) : (uint32_t)rawFid;
        if (idx >= PV_MAX_FINGERS) idx = PV_MAX_FINGERS - 1;
        uint8_t act = entries[i].action;
        if (act != PVTouchMove) {
            hasTransition = YES;
        }
        nextState[idx].active = (act == PVTouchDown || act == PVTouchMove);
        nextState[idx].lastAction = act;
        nextState[idx].x = (float)fmax(0.0, fmin(1.0, (double)entries[i].x));
        nextState[idx].y = (float)fmax(0.0, fmin(1.0, (double)entries[i].y));
        included[idx] = YES;
    }
    for (uint32_t idx = 1; idx < PV_MAX_FINGERS; idx++) {
        if (nextState[idx].active) {
            postAnyTouching = true;
            break;
        }
    }

    uint32_t parentMask = hasTransition ? 0x22 : 0x44;
    SBIOHIDEventRef parent = fn_sb_IOHIDEventCreateDigitizerEvent(
        kCFAllocatorDefault, ts, 3 /* Hand */, 0, 0, parentMask, 0,
        0.0, 0.0, 0.0, 0.0, 0.0, 0 /* isRange */, postAnyTouching, 0
    );
    if (!parent) return;

    if (fn_sb_IOHIDEventSetIntegerValue) {
        fn_sb_IOHIDEventSetIntegerValue(parent, 0x4 /* kIOHIDEventFieldIsBuiltIn */, 1);
        fn_sb_IOHIDEventSetIntegerValue(parent, 0xB0019 /* DigitizerIsDisplayIntegrated */, 1);
    }

    for (uint8_t i = 0; i < count; i++) {
        uint8_t rawFid = entries[i].fingerId;
        uint32_t idx = (rawFid == 0) ? (uint32_t)(i + 1) : (uint32_t)rawFid;
        if (idx >= PV_MAX_FINGERS) idx = PV_MAX_FINGERS - 1;
        uint8_t act = entries[i].action;
        pv_sb_appendFingerChild(parent, ts, idx, act, nextState[idx].x, nextState[idx].y);
    }

    // Keep other held fingers alive in the same multi-touch chord
    for (uint32_t idx = 1; idx < PV_MAX_FINGERS; idx++) {
        if (nextState[idx].active && !included[idx]) {
            pv_sb_appendFingerChild(parent, ts, idx, PVTouchMove, nextState[idx].x, nextState[idx].y);
        }
    }

    memcpy(gActiveFingers, nextState, sizeof(gActiveFingers));

    uint64_t sid = gSBSenderID;
    if (sid != 0 && fn_sb_IOHIDEventSetSenderID) {
        fn_sb_IOHIDEventSetSenderID(parent, sid);
    } else if (fn_sb_BKSHIDEventSetDigitizerInfo) {
        fn_sb_BKSHIDEventSetDigitizerInfo(parent, 0, 0, 0, NULL, 0, 0.0f);
    }
    fn_sb_IOHIDEventSystemClientDispatchEvent(gSBHidClient, parent);
    CFRelease(parent);
}

static void pv_sb_injectMultiTouch(const PVFingerEntry *entries, uint8_t count) {
    pv_sb_initHID();
    if (!gSBHidClient || !fn_sb_IOHIDEventCreateDigitizerEvent || !fn_sb_IOHIDEventCreateDigitizerFingerEvent || !fn_sb_IOHIDEventSystemClientDispatchEvent) {
        return;
    }
    if (!entries || count == 0 || count > 5) return;
    gSBTouchCount++;
    NSData *copyData = [NSData dataWithBytes:entries length:(NSUInteger)(count * sizeof(PVFingerEntry))];
    dispatch_async(gSBHidQueue, ^{
        pv_sb_dispatchMultiDigitizer((const PVFingerEntry *)copyData.bytes, count);
    });
}

static void pv_sb_executeGesture(NSDictionary *cmd) {
    pv_sb_initHID();
    if (!gSBHidClient || !fn_sb_IOHIDEventCreateDigitizerEvent || !fn_sb_IOHIDEventCreateDigitizerFingerEvent || !fn_sb_IOHIDEventSystemClientDispatchEvent) {
        return;
    }
    NSString *kind = cmd[@"gesture"];
    if (![kind isKindOfClass:[NSString class]]) return;

    gSBTouchCount++;
    NSDictionary *params = [cmd copy];
    dispatch_async(gSBHidQueue, ^{
        // Release any stuck fingers cleanly before running a scripted gesture
        for (uint32_t i = 1; i < PV_MAX_FINGERS; i++) {
            if (gActiveFingers[i].active) {
                PVFingerEntry lift = { (uint8_t)i, PVTouchUp, gActiveFingers[i].x, gActiveFingers[i].y };
                pv_sb_dispatchMultiDigitizer(&lift, 1);
            }
        }

        if ([kind isEqualToString:@"tap"]) {
            float x = [params[@"x"] floatValue];
            float y = [params[@"y"] floatValue];
            NSInteger dur = MAX(45, MIN(500, params[@"duration_ms"] ? [params[@"duration_ms"] integerValue] : 60));
            PVFingerEntry d = { 1, PVTouchDown, x, y };
            PVFingerEntry u = { 1, PVTouchUp, x, y };
            pv_sb_dispatchMultiDigitizer(&d, 1);
            usleep((useconds_t)(dur * 1000));
            pv_sb_dispatchMultiDigitizer(&u, 1);
        } else if ([kind isEqualToString:@"long_press"]) {
            float x = [params[@"x"] floatValue];
            float y = [params[@"y"] floatValue];
            NSInteger dur = MAX(300, MIN(5000, params[@"duration_ms"] ? [params[@"duration_ms"] integerValue] : 800));
            PVFingerEntry d = { 1, PVTouchDown, x, y };
            PVFingerEntry u = { 1, PVTouchUp, x, y };
            pv_sb_dispatchMultiDigitizer(&d, 1);
            usleep((useconds_t)(dur * 1000));
            pv_sb_dispatchMultiDigitizer(&u, 1);
        } else if ([kind isEqualToString:@"swipe"]) {
            float x1 = params[@"x1"] ? [params[@"x1"] floatValue] : 0.82f;
            float y1 = params[@"y1"] ? [params[@"y1"] floatValue] : 0.50f;
            float x2 = params[@"x2"] ? [params[@"x2"] floatValue] : 0.18f;
            float y2 = params[@"y2"] ? [params[@"y2"] floatValue] : 0.50f;
            NSString *dir = params[@"direction"];
            if ([dir isKindOfClass:[NSString class]] && !params[@"x1"]) {
                if ([dir isEqualToString:@"left"]) { x1 = 0.82f; y1 = 0.50f; x2 = 0.18f; y2 = 0.50f; }
                else if ([dir isEqualToString:@"right"]) { x1 = 0.18f; y1 = 0.50f; x2 = 0.82f; y2 = 0.50f; }
                else if ([dir isEqualToString:@"up"]) { x1 = 0.50f; y1 = 0.78f; x2 = 0.50f; y2 = 0.22f; }
                else if ([dir isEqualToString:@"down"]) { x1 = 0.50f; y1 = 0.22f; x2 = 0.50f; y2 = 0.78f; }
            }
            NSInteger dur = MAX(80, MIN(3000, params[@"duration_ms"] ? [params[@"duration_ms"] integerValue] : 280));
            int steps = MAX(8, (int)(dur / 16));
            PVFingerEntry d = { 1, PVTouchDown, x1, y1 };
            pv_sb_dispatchMultiDigitizer(&d, 1);
            for (int i = 1; i <= steps; i++) {
                usleep(16000);
                double t = (double)i / (double)steps;
                double ease = sin(t * M_PI_2);
                PVFingerEntry m = { 1, PVTouchMove, (float)(x1 + (x2 - x1) * ease), (float)(y1 + (y2 - y1) * ease) };
                pv_sb_dispatchMultiDigitizer(&m, 1);
            }
            usleep(12000);
            PVFingerEntry u = { 1, PVTouchUp, x2, y2 };
            pv_sb_dispatchMultiDigitizer(&u, 1);
        } else if ([kind isEqualToString:@"multi_touch"]) {
            NSArray *fingers = params[@"fingers"];
            if (![fingers isKindOfClass:[NSArray class]] || fingers.count == 0) return;
            NSUInteger fcount = MIN((NSUInteger)5, fingers.count);
            typedef struct {
                uint8_t fid;
                float x1, y1, x2, y2;
                NSInteger delayMs;
                NSInteger durMs;
                BOOL started;
                BOOL finished;
            } PVMTTrack;
            PVMTTrack tracks[5];
            memset(tracks, 0, sizeof(tracks));
            NSInteger maxEndMs = 60;
            for (NSUInteger i = 0; i < fcount; i++) {
                NSDictionary *fd = fingers[i];
                if (![fd isKindOfClass:[NSDictionary class]]) continue;
                uint8_t fid = fd[@"id"] ? (uint8_t)[fd[@"id"] integerValue] : (uint8_t)(i + 1);
                if (fid == 0 || fid >= PV_MAX_FINGERS) fid = (uint8_t)(i + 1);
                tracks[i].fid = fid;
                tracks[i].x1 = [fd[@"x1"] floatValue];
                tracks[i].y1 = [fd[@"y1"] floatValue];
                tracks[i].x2 = fd[@"x2"] ? [fd[@"x2"] floatValue] : tracks[i].x1;
                tracks[i].y2 = fd[@"y2"] ? [fd[@"y2"] floatValue] : tracks[i].y1;
                tracks[i].delayMs = MAX(0, MIN(3000, fd[@"delay_ms"] ? [fd[@"delay_ms"] integerValue] : 0));
                NSInteger defaultDur = params[@"duration_ms"] ? [params[@"duration_ms"] integerValue] : 320;
                tracks[i].durMs = MAX(45, MIN(5000, fd[@"duration_ms"] ? [fd[@"duration_ms"] integerValue] : defaultDur));
                maxEndMs = MAX(maxEndMs, tracks[i].delayMs + tracks[i].durMs);
            }
            const NSInteger tickMs = 16;
            for (NSInteger nowMs = 0; nowMs <= maxEndMs + tickMs; nowMs += tickMs) {
                PVFingerEntry frame[5];
                uint8_t n = 0;
                for (NSUInteger i = 0; i < fcount; i++) {
                    if (tracks[i].fid == 0 || tracks[i].finished) continue;
                    if (nowMs < tracks[i].delayMs) continue;
                    NSInteger endMs = tracks[i].delayMs + tracks[i].durMs;
                    if (!tracks[i].started) {
                        tracks[i].started = YES;
                        frame[n++] = (PVFingerEntry){ tracks[i].fid, PVTouchDown, tracks[i].x1, tracks[i].y1 };
                    } else if (nowMs >= endMs) {
                        tracks[i].finished = YES;
                        frame[n++] = (PVFingerEntry){ tracks[i].fid, PVTouchUp, tracks[i].x2, tracks[i].y2 };
                    } else {
                        double t = (double)(nowMs - tracks[i].delayMs) / (double)MAX(1, tracks[i].durMs);
                        double ease = sin(t * M_PI_2);
                        float cx = (float)(tracks[i].x1 + (tracks[i].x2 - tracks[i].x1) * ease);
                        float cy = (float)(tracks[i].y1 + (tracks[i].y2 - tracks[i].y1) * ease);
                        frame[n++] = (PVFingerEntry){ tracks[i].fid, PVTouchMove, cx, cy };
                    }
                }
                if (n > 0) {
                    pv_sb_dispatchMultiDigitizer(frame, n);
                }
                usleep((useconds_t)(tickMs * 1000));
            }
            for (uint32_t i = 1; i < PV_MAX_FINGERS; i++) {
                if (gActiveFingers[i].active) {
                    PVFingerEntry lift = { (uint8_t)i, PVTouchUp, gActiveFingers[i].x, gActiveFingers[i].y };
                    pv_sb_dispatchMultiDigitizer(&lift, 1);
                }
            }
        } else if ([kind isEqualToString:@"pinch"]) {
            double cx = params[@"cx"] ? [params[@"cx"] doubleValue] : 0.5;
            double cy = params[@"cy"] ? [params[@"cy"] doubleValue] : 0.5;
            double r0 = params[@"r0"] ? [params[@"r0"] doubleValue] : 0.05;
            double r1 = params[@"r1"] ? [params[@"r1"] doubleValue] : 0.22;
            NSInteger dur = MAX(120, MIN(2500, params[@"duration_ms"] ? [params[@"duration_ms"] integerValue] : 320));
            int steps = MAX(10, (int)(dur / 16));
            double ang = 0.78;
            for (int i = 0; i <= steps; i++) {
                double t = (double)i / (double)steps;
                double r = r0 + (r1 - r0) * t;
                double dx = r * cos(ang);
                double dy = r * sin(ang) * 0.65;
                uint8_t act = (i == 0) ? PVTouchDown : PVTouchMove;
                PVFingerEntry pair[2] = {
                    { 1, act, (float)(cx - dx), (float)(cy - dy) },
                    { 2, act, (float)(cx + dx), (float)(cy + dy) }
                };
                pv_sb_dispatchMultiDigitizer(pair, 2);
                usleep(16000);
            }
            double dx = r1 * cos(ang), dy = r1 * sin(ang) * 0.65;
            PVFingerEntry upPair[2] = {
                { 1, PVTouchUp, (float)(cx - dx), (float)(cy - dy) },
                { 2, PVTouchUp, (float)(cx + dx), (float)(cy + dy) }
            };
            pv_sb_dispatchMultiDigitizer(upPair, 2);
        } else if ([kind isEqualToString:@"rotate"]) {
            double cx = params[@"cx"] ? [params[@"cx"] doubleValue] : 0.5;
            double cy = params[@"cy"] ? [params[@"cy"] doubleValue] : 0.5;
            double r = params[@"radius"] ? [params[@"radius"] doubleValue] : 0.16;
            double angleDeg = params[@"angle_deg"] ? [params[@"angle_deg"] doubleValue] : 45.0;
            NSInteger dur = MAX(120, MIN(2500, params[@"duration_ms"] ? [params[@"duration_ms"] integerValue] : 350));
            int steps = MAX(10, (int)(dur / 16));
            double a0 = 0.4;
            double deltaRad = angleDeg * M_PI / 180.0;
            for (int i = 0; i <= steps; i++) {
                double t = (double)i / (double)steps;
                double a = a0 + deltaRad * t;
                double dx = r * cos(a);
                double dy = r * sin(a) * 0.65;
                uint8_t act = (i == 0) ? PVTouchDown : PVTouchMove;
                PVFingerEntry pair[2] = {
                    { 1, act, (float)(cx - dx), (float)(cy - dy) },
                    { 2, act, (float)(cx + dx), (float)(cy + dy) }
                };
                pv_sb_dispatchMultiDigitizer(pair, 2);
                usleep(16000);
            }
            double aEnd = a0 + deltaRad;
            double dx = r * cos(aEnd), dy = r * sin(aEnd) * 0.65;
            PVFingerEntry upPair[2] = {
                { 1, PVTouchUp, (float)(cx - dx), (float)(cy - dy) },
                { 2, PVTouchUp, (float)(cx + dx), (float)(cy + dy) }
            };
            pv_sb_dispatchMultiDigitizer(upPair, 2);
        }
    });
}

static id pv_sharedInstance(NSString *className) {
    Class cls = NSClassFromString(className);
    if (!cls) return nil;
    SEL sel = @selector(sharedInstance);
    if (![cls respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(cls, sel);
}

static void pv_callVoid0(id obj, SEL sel) {
    if (obj && [obj respondsToSelector:sel]) {
        ((void (*)(id, SEL))objc_msgSend)(obj, sel);
    }
}

static void pv_handleSpringBoardKeyAction(NSString *action) {
    if (!action.length) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            if ([action isEqualToString:@"home"]) {
                id inst = pv_sharedInstance(@"SBUIController");
                SEL homeSel = @selector(handleHomeButtonSinglePressUp);
                if (inst && [inst respondsToSelector:homeSel]) {
                    ((BOOL (*)(id, SEL))objc_msgSend)(inst, homeSel);
                    return;
                }
                pv_callVoid0([UIApplication sharedApplication], @selector(_simulateHomeButtonPress));
            } else if ([action isEqualToString:@"lock"]) {
                id mgr = pv_sharedInstance(@"SBLockScreenManager");
                SEL lockSel = @selector(lockUIFromSource:withOptions:);
                if (mgr && [mgr respondsToSelector:lockSel]) {
                    ((void (*)(id, SEL, int, id))objc_msgSend)(mgr, lockSel, 1, nil);
                    return;
                }
                pv_callVoid0([UIApplication sharedApplication], @selector(_simulateLockButtonPress));
            } else if ([action isEqualToString:@"wake"]) {
                id mgr = pv_sharedInstance(@"SBLockScreenManager");
                SEL unlockSel = @selector(unlockUIFromSource:withOptions:);
                if (mgr && [mgr respondsToSelector:unlockSel]) {
                    ((void (*)(id, SEL, int, id))objc_msgSend)(mgr, unlockSel, 1, nil);
                }
            } else if ([action isEqualToString:@"switcher"]) {
                id sw = pv_sharedInstance(@"SBMainSwitcherViewController");
                SEL swSel = @selector(toggleMainSwitcherWithSource:animated:);
                if (sw && [sw respondsToSelector:swSel]) {
                    ((void (*)(id, SEL, long long, BOOL))objc_msgSend)(sw, swSel, 1, YES);
                }
            } else if ([action isEqualToString:@"control_center"]) {
                id cc = pv_sharedInstance(@"SBControlCenterController");
                SEL ccSel = @selector(presentAnimated:);
                if (cc && [cc respondsToSelector:ccSel]) {
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(cc, ccSel, YES);
                }
            } else if ([action isEqualToString:@"screenshot"]) {
                id ss = pv_sharedInstance(@"SBScreenShotter");
                SEL ssSel = @selector(saveScreenshot:);
                if (ss && [ss respondsToSelector:ssSel]) {
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(ss, ssSel, YES);
                }
            }
        } @catch (NSException *ex) {
        }
    });
}

static void pv_handleTextInput(NSString *text, BOOL submit) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            [UIPasteboard generalPasteboard].string = text ?: @"";
            [[UIApplication sharedApplication] sendAction:@selector(paste:) to:nil from:nil forEvent:nil];
            if (submit) {
                [[UIApplication sharedApplication] sendAction:@selector(insertNewline:) to:nil from:nil forEvent:nil];
            }
        } @catch (NSException *ex) {
        }
    });
}

static void pv_handleBridgeClient(int cfd) {
    int nodelay = 1;
    setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay));

    while (YES) {
        uint8_t op = 0;
        if (!PVRecvAll(cfd, &op, 1)) break;

        if (op == 0x02) {
            uint32_t netLen = 0;
            if (!PVRecvAll(cfd, &netLen, 4)) break;
            uint32_t len = ntohl(netLen);
            if (len > 0 && len < 65536) {
                NSMutableData *buf = [NSMutableData dataWithLength:len];
                if (!PVRecvAll(cfd, buf.mutableBytes, len)) break;
                NSDictionary *d = PVDecodeJSON(buf);
                NSString *type = d[@"type"];
                if ([type isEqualToString:@"key"]) {
                    pv_handleSpringBoardKeyAction(d[@"action"]);
                } else if ([type isEqualToString:@"text"]) {
                    pv_handleTextInput(d[@"text"], [d[@"submit"] boolValue]);
                } else if ([type isEqualToString:@"gesture"]) {
                    pv_sb_executeGesture(d);
                }
            }
        } else if (op == 0x04) {
            pv_sb_initHID();
            NSString *diag = [NSString stringWithFormat:@"sb=1.0.18 hid=%d sid=0x%llx bks=%d cnt=%llu hwD=[%s] hwU=[%s]",
                              gSBHidClient ? 1 : 0, (unsigned long long)gSBSenderID,
                              fn_sb_BKSHIDEventSetDigitizerInfo ? 1 : 0, (unsigned long long)gSBTouchCount,
                              gHWDownDesc, gHWUpDesc];
            NSData *d = [diag dataUsingEncoding:NSUTF8StringEncoding];
            uint32_t netLen = htonl((uint32_t)d.length);
            PVSendAll(cfd, &netLen, 4);
            PVSendAll(cfd, d.bytes, d.length);
        } else if (op == 0x05) {
            uint8_t count = 0;
            if (!PVRecvAll(cfd, &count, 1)) break;
            if (count == 0 || count > 5) break;
            uint8_t raw[50];
            if (!PVRecvAll(cfd, raw, (size_t)count * 10)) break;
            PVFingerEntry entries[5];
            for (uint8_t i = 0; i < count; i++) {
                const uint8_t *p = raw + (i * 10);
                entries[i].fingerId = p[0];
                entries[i].action = p[1];
                memcpy(&entries[i].x, p + 2, 4);
                memcpy(&entries[i].y, p + 6, 4);
            }
            pv_sb_injectMultiTouch(entries, count);
        } else {
            break;
        }
    }
    close(cfd);
}

static void pv_startBridgeServer(void) {
    pv_sb_initHID();
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        int sfd = socket(AF_INET, SOCK_STREAM, 0);
        if (sfd < 0) return;
        int yes = 1;
        setsockopt(sfd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

        struct sockaddr_in addr = {0};
        addr.sin_family = AF_INET;
        addr.sin_port = htons(PV_SB_BRIDGE_PORT);
        addr.sin_addr.s_addr = inet_addr("127.0.0.1");

        if (bind(sfd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(sfd, 8) != 0) {
            close(sfd);
            return;
        }

        while (YES) {
            int cfd = accept(sfd, NULL, NULL);
            if (cfd < 0) {
                usleep(50000);
                continue;
            }
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
                pv_handleBridgeClient(cfd);
            });
        }
    });
}

%ctor {
    @autoreleasepool {
        pv_startBridgeServer();
    }
}
