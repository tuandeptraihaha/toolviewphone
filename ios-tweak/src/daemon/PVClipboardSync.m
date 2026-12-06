// ios-tweak/src/daemon/PVClipboardSync.m
#import "PVClipboardSync.h"
#import <UIKit/UIKit.h>
#import <notify.h>

@interface PVClipboardSync ()
@property (nonatomic, assign) int notifyToken;
@property (nonatomic, assign) NSInteger lastChangeCount;
@property (nonatomic, copy) NSString *lastSyncedText;
@property (nonatomic, assign) BOOL started;
@property (nonatomic, strong) NSTimer *pollTimer;
@end

@implementation PVClipboardSync

- (instancetype)init {
    self = [super init];
    if (self) {
        _notifyToken = 0;
        _lastChangeCount = -1;
        _lastSyncedText = @"";
    }
    return self;
}

- (void)dealloc {
    [self stop];
}

- (void)start {
    if (_started) return;
    _started = YES;

    dispatch_async(dispatch_get_main_queue(), ^{
        UIPasteboard *pb = [UIPasteboard generalPasteboard];
        self.lastChangeCount = pb.changeCount;
        self.lastSyncedText = pb.string ?: @"";

        __weak typeof(self) weakSelf = self;
        int token = 0;
        notify_register_dispatch("com.apple.pasteboard.notify.changed", &token, dispatch_get_main_queue(), ^(int t) {
            [weakSelf checkPasteboard];
        });
        self.notifyToken = token;

        self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.9
                                                          target:self
                                                        selector:@selector(checkPasteboard)
                                                        userInfo:nil
                                                         repeats:YES];
    });
}

- (void)stop {
    if (!_started) return;
    _started = NO;
    if (_notifyToken != 0) {
        notify_cancel(_notifyToken);
        _notifyToken = 0;
    }
    if (_pollTimer) {
        [_pollTimer invalidate];
        _pollTimer = nil;
    }
}

- (void)checkPasteboard {
    UIPasteboard *pb = [UIPasteboard generalPasteboard];
    NSInteger count = pb.changeCount;
    if (count == self.lastChangeCount) return;
    self.lastChangeCount = count;

    NSString *str = pb.string;
    if (!str || str.length == 0) return;
    if ([str isEqualToString:self.lastSyncedText]) return;

    self.lastSyncedText = str;
    if (self.onClipboardChanged) {
        self.onClipboardChanged(str);
    }
}

- (void)setRemoteText:(NSString *)text {
    if (!text) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIPasteboard *pb = [UIPasteboard generalPasteboard];
        if ([text isEqualToString:pb.string]) {
            self.lastSyncedText = text;
            self.lastChangeCount = pb.changeCount;
            return;
        }
        self.lastSyncedText = text;
        pb.string = text;
        self.lastChangeCount = pb.changeCount;
    });
}

- (NSString *)currentText {
    __block NSString *res = nil;
    if ([NSThread isMainThread]) {
        res = [UIPasteboard generalPasteboard].string;
    } else {
        dispatch_sync(dispatch_get_main_queue(), ^{
            res = [UIPasteboard generalPasteboard].string;
        });
    }
    return res;
}

@end
