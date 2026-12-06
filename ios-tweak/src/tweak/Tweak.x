// ios-tweak/src/tweak/Tweak.x
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import "../common/PVProtocol.h"
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>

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
            // Keep SpringBoard safe from any unsupported selector exception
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

static void pv_startBridgeServer(void) {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        int sfd = socket(AF_INET, SOCK_STREAM, 0);
        if (sfd < 0) return;
        int yes = 1;
        setsockopt(sfd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

        struct sockaddr_in addr = {0};
        addr.sin_family = AF_INET;
        addr.sin_port = htons(PV_SB_BRIDGE_PORT);
        addr.sin_addr.s_addr = inet_addr("127.0.0.1");

        if (bind(sfd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(sfd, 4) != 0) {
            close(sfd);
            return;
        }

        while (YES) {
            int cfd = accept(sfd, NULL, NULL);
            if (cfd < 0) {
                usleep(50000);
                continue;
            }
            uint8_t op = 0;
            if (PVRecvAll(cfd, &op, 1) && op == 0x02) {
                uint32_t netLen = 0;
                if (PVRecvAll(cfd, &netLen, 4)) {
                    uint32_t len = ntohl(netLen);
                    if (len > 0 && len < 65536) {
                        NSMutableData *buf = [NSMutableData dataWithLength:len];
                        if (PVRecvAll(cfd, buf.mutableBytes, len)) {
                            NSDictionary *d = PVDecodeJSON(buf);
                            NSString *type = d[@"type"];
                            if ([type isEqualToString:@"key"]) {
                                pv_handleSpringBoardKeyAction(d[@"action"]);
                            } else if ([type isEqualToString:@"text"]) {
                                pv_handleTextInput(d[@"text"], [d[@"submit"] boolValue]);
                            }
                        }
                    }
                }
            }
            close(cfd);
        }
    });
}

%ctor {
    @autoreleasepool {
        pv_startBridgeServer();
    }
}
