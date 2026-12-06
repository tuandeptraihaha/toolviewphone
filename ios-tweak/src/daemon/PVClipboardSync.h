// ios-tweak/src/daemon/PVClipboardSync.h
#import <Foundation/Foundation.h>

@interface PVClipboardSync : NSObject

@property (nonatomic, copy) void (^onClipboardChanged)(NSString *text);

- (void)start;
- (void)stop;
- (void)setRemoteText:(NSString *)text;
- (NSString *)currentText;

@end
