// ios-tweak/src/tweak/Tweak.x
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import "../common/PVProtocol.h"
#include <dlfcn.h>
#include <math.h>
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
static SB_IOHIDEventSystemClientDispatchEvent fn_sb_IOHIDEventSystemClientDispatchEvent = NULL;
static SB_IOHIDEventSystemClientScheduleWithRunLoop fn_sb_IOHIDEventSystemClientScheduleWithRunLoop = NULL;
static SB_IOHIDEventSystemClientRegisterEventCallback fn_sb_IOHIDEventSystemClientRegisterEventCallback = NULL;
static SB_BKSHIDEventSetDigitizerInfo fn_sb_BKSHIDEventSetDigitizerInfo = NULL;

static SBIOHIDClientRef gSBHidClient = NULL;
static SBIOHIDClientRef gSBMonitorClient = NULL;
static dispatch_queue_t gSBHidQueue = nil;
static volatile uint64_t gSBSenderID = 0;
static volatile uint64_t gSBTouchCount = 0;
static CFAbsoluteTime gSBLastDownTime = 0;
static BOOL gSBActiveFinger = NO;
static float gSBLastX = 0.5f;
static float gSBLastY = 0.5f;

static void pv_sb_hidMonitorCallback(void *target, void *refcon, SBIOHIDServiceRef service, SBIOHIDEventRef event) {
    if (!event || !fn_sb_IOHIDEventGetType || !fn_sb_IOHIDEventGetSenderID) return;
    if (fn_sb_IOHIDEventGetType(event) == 11 /* kIOHIDEventTypeDigitizer */) {
        uint64_t sid = fn_sb_IOHIDEventGetSenderID(event);
        if (sid != 0) {
            gSBSenderID = sid;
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

static void pv_sb_dispatchMultiDigitizer(const PVFingerEntry *entries, uint8_t count) {
    if (!entries || count == 0) return;
    uint64_t ts = mach_absolute_time();

    Boolean anyTouching = false;
    for (uint8_t i = 0; i < count; i++) {
        if (entries[i].action == PVTouchDown || entries[i].action == PVTouchMove) {
            anyTouching = true;
            break;
        }
    }

    SBIOHIDEventRef parent = fn_sb_IOHIDEventCreateDigitizerEvent(
        kCFAllocatorDefault, ts, 3 /* Hand */, 99, 1, 0, 0,
        0.0, 0.0, 0.0, 0.0, 0.0, 0, 0, 0
    );
    if (!parent) return;

    if (fn_sb_IOHIDEventSetIntegerValue) {
        fn_sb_IOHIDEventSetIntegerValue(parent, 0x4 /* kIOHIDEventFieldIsBuiltIn */, 1);
        fn_sb_IOHIDEventSetIntegerValue(parent, 0xB0019 /* DigitizerIsDisplayIntegrated */, 1);
    }

    for (uint8_t i = 0; i < count; i++) {
        uint8_t act = entries[i].action;
        Boolean isTouch = (act == PVTouchDown || act == PVTouchMove);
        uint32_t childMask = (act == PVTouchDown) ? 3 : ((act == PVTouchMove) ? 4 : 3);
        uint32_t fingerIdx = (entries[i].fingerId == 0) ? (uint32_t)(i + 1) : (uint32_t)entries[i].fingerId;
        double fx = fmax(0.0, fmin(1.0, (double)entries[i].x));
        double fy = fmax(0.0, fmin(1.0, (double)entries[i].y));

        SBIOHIDEventRef child = fn_sb_IOHIDEventCreateDigitizerFingerEvent(
            kCFAllocatorDefault, ts, fingerIdx, 3, childMask,
            fx, fy, 0.0, 0.0, 0.0, isTouch, isTouch, 0
        );
        if (child) {
            if (fn_sb_IOHIDEventSetFloatValue) {
                fn_sb_IOHIDEventSetFloatValue(child, 0xB0014 /* MajorRadius */, 0.04);
                fn_sb_IOHIDEventSetFloatValue(child, 0xB0015 /* MinorRadius */, 0.04);
            }
            if (fn_sb_IOHIDEventAppendEvent) {
                fn_sb_IOHIDEventAppendEvent(parent, child, 0);
            }
            CFRelease(child);
        }
    }

    if (fn_sb_IOHIDEventSetIntegerValue) {
        fn_sb_IOHIDEventSetIntegerValue(parent, 0xB0007 /* DigitizerEventMask */, 0x23);
        fn_sb_IOHIDEventSetIntegerValue(parent, 0xB0008 /* DigitizerRange */, anyTouching ? 1 : 0);
        fn_sb_IOHIDEventSetIntegerValue(parent, 0xB0009 /* DigitizerTouch */, anyTouching ? 1 : 0);
    }

    uint64_t sid = gSBSenderID;
    if (sid != 0 && fn_sb_IOHIDEventSetSenderID) {
        fn_sb_IOHIDEventSetSenderID(parent, sid);
    } else if (fn_sb_BKSHIDEventSetDigitizerInfo) {
        fn_sb_BKSHIDEventSetDigitizerInfo(parent, 0, 0, 0, NULL, 0, 0.0f);
    }
    fn_sb_IOHIDEventSystemClientDispatchEvent(gSBHidClient, parent);
    CFRelease(parent);
}

static void pv_sb_dispatchDigitizer(PVTouchAction action, double x, double y, uint8_t fingerId) {
    PVFingerEntry entry = { fingerId, (uint8_t)action, (float)x, (float)y };
    pv_sb_dispatchMultiDigitizer(&entry, 1);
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

static void pv_sb_injectTouch(PVTouchAction action, float normX, float normY, uint8_t fingerId) {
    pv_sb_initHID();
    if (!gSBHidClient || !fn_sb_IOHIDEventCreateDigitizerEvent || !fn_sb_IOHIDEventCreateDigitizerFingerEvent || !fn_sb_IOHIDEventSystemClientDispatchEvent) {
        return;
    }

    gSBTouchCount++;
    double x = fmax(0.0, fmin(1.0, (double)normX));
    double y = fmax(0.0, fmin(1.0, (double)normY));

    dispatch_async(gSBHidQueue, ^{
        if (action == PVTouchDown) {
            if (gSBActiveFinger) {
                pv_sb_dispatchDigitizer(PVTouchUp, gSBLastX, gSBLastY, fingerId);
                usleep(12000);
            }
            gSBActiveFinger = YES;
            gSBLastX = (float)x;
            gSBLastY = (float)y;
            gSBLastDownTime = CFAbsoluteTimeGetCurrent();
            pv_sb_dispatchDigitizer(PVTouchDown, x, y, fingerId);
        } else if (action == PVTouchMove) {
            if (!gSBActiveFinger) {
                gSBActiveFinger = YES;
                gSBLastDownTime = CFAbsoluteTimeGetCurrent();
                pv_sb_dispatchDigitizer(PVTouchDown, x, y, fingerId);
            } else {
                gSBLastX = (float)x;
                gSBLastY = (float)y;
                pv_sb_dispatchDigitizer(PVTouchMove, x, y, fingerId);
            }
        } else {
            if (!gSBActiveFinger && action != PVTouchCancel) {
                return;
            }
            CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - gSBLastDownTime;
            if (elapsed >= 0.0 && elapsed < 0.045) {
                usleep((useconds_t)((0.045 - elapsed) * 1000000.0));
            }
            gSBActiveFinger = NO;
            pv_sb_dispatchDigitizer(PVTouchUp, x, y, fingerId);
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
                }
            }
        } else if (op == 0x03) {
            uint8_t touchBuf[10];
            if (!PVRecvAll(cfd, touchBuf, 10)) break;
            PVTouchAction action = (PVTouchAction)touchBuf[0];
            float nx = 0.0f, ny = 0.0f;
            memcpy(&nx, touchBuf + 1, 4);
            memcpy(&ny, touchBuf + 5, 4);
            uint8_t fingerId = touchBuf[9];
            pv_sb_injectTouch(action, nx, ny, fingerId);
        } else if (op == 0x04) {
            pv_sb_initHID();
            NSString *diag = [NSString stringWithFormat:@"sb=1.0.13 hid=%d sid=0x%llx bks=%d cnt=%llu",
                              gSBHidClient ? 1 : 0, (unsigned long long)gSBSenderID,
                              fn_sb_BKSHIDEventSetDigitizerInfo ? 1 : 0, (unsigned long long)gSBTouchCount];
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
