// ios-tweak/src/tweak/Tweak.x
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "../common/PVProtocol.h"
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <dlfcn.h>

@interface SpringBoard : UIApplication
- (void)_simulateHomeButtonPress;
- (void)_simulateLockButtonPress;
@end

@interface SBUIController : NSObject
+ (instancetype)sharedInstance;
- (BOOL)handleHomeButtonSinglePressUp;
@end

@interface SBMainSwitcherViewController : NSObject
+ (instancetype)sharedInstance;
- (void)toggleMainSwitcherWithSource:(long long)source animated:(BOOL)animated;
@end

@interface SBControlCenterController : NSObject
+ (instancetype)sharedInstance;
- (void)presentAnimated:(BOOL)animated;
@end

@interface SBLockScreenManager : NSObject
+ (instancetype)sharedInstance;
- (void)lockUIFromSource:(int)source withOptions:(id)options;
- (void)unlockUIFromSource:(int)source withOptions:(id)options;
@end

@interface SBScreenShotter : NSObject
+ (instancetype)sharedInstance;
- (void)saveScreenshot:(BOOL)save;
@end

static UIImage *pv_captureScreenImage(CGFloat scale) {
    __block UIImage *img = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        UIScreen *mainScreen = [UIScreen mainScreen];
        CGRect bounds = mainScreen.bounds;
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
        fmt.opaque = YES;
        fmt.scale = mainScreen.scale * scale;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:bounds.size format:fmt];
        img = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                UIWindowScene *ws = (UIWindowScene *)scene;
                for (UIWindow *win in ws.windows) {
                    if (!win.hidden && win.alpha > 0.01) {
                        [win drawViewHierarchyInRect:win.bounds afterScreenUpdates:NO];
                    }
                }
            }
        }];
    });
    return img;
}

static void pv_handleSpringBoardKeyAction(NSString *action) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([action isEqualToString:@"home"]) {
            Class sbuiCls = NSClassFromString(@"SBUIController");
            if (sbuiCls && [sbuiCls respondsToSelector:@selector(sharedInstance)]) {
                id inst = [sbuiCls sharedInstance];
                if ([inst respondsToSelector:@selector(handleHomeButtonSinglePressUp)]) {
                    [inst handleHomeButtonSinglePressUp];
                    return;
                }
            }
            SpringBoard *app = (SpringBoard *)[UIApplication sharedApplication];
            if ([app respondsToSelector:@selector(_simulateHomeButtonPress)]) {
                [app _simulateHomeButtonPress];
            }
        } else if ([action isEqualToString:@"lock"]) {
            Class lockCls = NSClassFromString(@"SBLockScreenManager");
            if (lockCls && [lockCls respondsToSelector:@selector(sharedInstance)]) {
                id mgr = [lockCls sharedInstance];
                if ([mgr respondsToSelector:@selector(lockUIFromSource:withOptions:)]) {
                    [mgr lockUIFromSource:1 withOptions:nil];
                    return;
                }
            }
            SpringBoard *app = (SpringBoard *)[UIApplication sharedApplication];
            if ([app respondsToSelector:@selector(_simulateLockButtonPress)]) {
                [app _simulateLockButtonPress];
            }
        } else if ([action isEqualToString:@"wake"]) {
            Class lockCls = NSClassFromString(@"SBLockScreenManager");
            if (lockCls && [lockCls respondsToSelector:@selector(sharedInstance)]) {
                id mgr = [lockCls sharedInstance];
                if ([mgr respondsToSelector:@selector(unlockUIFromSource:withOptions:)]) {
                    [mgr unlockUIFromSource:1 withOptions:nil];
                }
            }
        } else if ([action isEqualToString:@"switcher"]) {
            Class swCls = NSClassFromString(@"SBMainSwitcherViewController");
            if (swCls && [swCls respondsToSelector:@selector(sharedInstance)]) {
                id sw = [swCls sharedInstance];
                if ([sw respondsToSelector:@selector(toggleMainSwitcherWithSource:animated:)]) {
                    [sw toggleMainSwitcherWithSource:1 animated:YES];
                }
            }
        } else if ([action isEqualToString:@"control_center"]) {
            Class ccCls = NSClassFromString(@"SBControlCenterController");
            if (ccCls && [ccCls respondsToSelector:@selector(sharedInstance)]) {
                id cc = [ccCls sharedInstance];
                if ([cc respondsToSelector:@selector(presentAnimated:)]) {
                    [cc presentAnimated:YES];
                }
            }
        } else if ([action isEqualToString:@"screenshot"]) {
            Class ssCls = NSClassFromString(@"SBScreenShotter");
            if (ssCls && [ssCls respondsToSelector:@selector(sharedInstance)]) {
                id ss = [ssCls sharedInstance];
                if ([ss respondsToSelector:@selector(saveScreenshot:)]) {
                    [ss saveScreenshot:YES];
                }
            }
        }
    });
}

static void pv_handleTextInput(NSString *text, BOOL submit) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIPasteboard generalPasteboard].string = text ?: @"";
        [[UIApplication sharedApplication] sendAction:@selector(paste:) to:nil from:nil forEvent:nil];
        if (submit) {
            [[UIApplication sharedApplication] sendAction:@selector(insertNewline:) to:nil from:nil forEvent:nil];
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
            if (!PVRecvAll(cfd, &op, 1)) {
                close(cfd);
                continue;
            }
            if (op == 0x01) {
                uint16_t qNet = 0, sNet = 0;
                if (PVRecvAll(cfd, &qNet, 2) && PVRecvAll(cfd, &sNet, 2)) {
                    CGFloat quality = fmax(0.15, fmin(0.95, ntohs(qNet) / 100.0));
                    CGFloat scale = fmax(0.2, fmin(1.0, ntohs(sNet) / 100.0));
                    UIImage *img = pv_captureScreenImage(scale);
                    NSData *jpeg = img ? UIImageJPEGRepresentation(img, quality) : nil;
                    if (jpeg && jpeg.length > 0) {
                        uint16_t w = htons((uint16_t)(img.size.width * img.scale));
                        uint16_t h = htons((uint16_t)(img.size.height * img.scale));
                        uint32_t dlen = htonl((uint32_t)jpeg.length);
                        uint8_t hdr[9];
                        hdr[0] = 1;
                        memcpy(hdr + 1, &w, 2);
                        memcpy(hdr + 3, &h, 2);
                        memcpy(hdr + 5, &dlen, 4);
                        PVSendAll(cfd, hdr, 9);
                        PVSendAll(cfd, jpeg.bytes, jpeg.length);
                    }
                }
            } else if (op == 0x02) {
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
