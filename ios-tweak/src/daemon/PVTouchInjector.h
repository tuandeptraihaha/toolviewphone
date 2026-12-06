// ios-tweak/src/daemon/PVTouchInjector.h
#import <Foundation/Foundation.h>
#import "../common/PVProtocol.h"

@interface PVTouchInjector : NSObject

- (instancetype)init;
- (void)injectTouchAction:(PVTouchAction)action normX:(float)normX normY:(float)normY fingerId:(uint8_t)fingerId;
- (void)injectMultiTouchPayload:(NSData *)payload;
- (void)performGesture:(NSDictionary *)gestureDict;
- (void)performKeyAction:(NSString *)action;
- (void)injectText:(NSString *)text submit:(BOOL)submit;
- (NSString *)querySpringBoardDiagnostic;

@end
