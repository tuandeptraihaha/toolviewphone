// ios-tweak/src/daemon/PVServer.h
#import <Foundation/Foundation.h>

@interface PVServer : NSObject

@property (nonatomic, assign) uint16_t port;

- (instancetype)initWithPort:(uint16_t)port;
- (BOOL)start;
- (void)stop;

@end
