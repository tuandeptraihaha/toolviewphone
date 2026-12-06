// ios-tweak/src/daemon/PVTouchInjector.h
#import <Foundation/Foundation.h>
#import "../common/PVProtocol.h"

@interface PVTouchInjector : NSObject

- (instancetype)init;
- (void)injectMultiTouchPayload:(NSData *)payload;
- (void)performGesture:(NSDictionary *)gestureDict;
- (void)performKeyAction:(NSString *)action;
- (void)injectText:(NSString *)text submit:(BOOL)submit;
- (NSString *)querySpringBoardDiagnostic;

@end
