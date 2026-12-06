// ios-tweak/src/daemon/main.m
#import <Foundation/Foundation.h>
#import "PVServer.h"
#import "../common/PVProtocol.h"

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        uint16_t port = PV_DEFAULT_PORT;
        if (argc > 1) {
            int p = atoi(argv[1]);
            if (p > 0 && p <= 65535) port = (uint16_t)p;
        }

        PVServer *server = [[PVServer alloc] initWithPort:port];
        if (![server start]) {
            NSLog(@"[phoneviewd] Failed to bind TCP port %d", port);
            return 1;
        }
        NSLog(@"[phoneviewd] Listening on port %d", port);
        [[NSRunLoop currentRunLoop] run];
    }
    return 0;
}
