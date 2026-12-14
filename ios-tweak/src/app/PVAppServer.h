// ios-tweak/src/app/PVAppServer.h
#import <Foundation/Foundation.h>

@interface PVAppServer : NSObject

@property (nonatomic, assign, readonly) BOOL running;
@property (nonatomic, assign, readonly) BOOL broadcastActive;
@property (nonatomic, assign, readonly) NSInteger connectedClients;
@property (nonatomic, copy, readonly) NSString *localStagingDir;
@property (nonatomic, copy, readonly) NSString *lastError;
@property (nonatomic, copy) void (^onEvent)(void);

- (BOOL)startOnPort:(uint16_t)port;
- (void)stop;

@end
