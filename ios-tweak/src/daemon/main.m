// ios-tweak/src/daemon/main.m
#import <Foundation/Foundation.h>
#import "PVServer.h"
#import "../common/PVProtocol.h"
#include <dlfcn.h>
#include <signal.h>
#include <unistd.h>

typedef int (*PV_memorystatus_control)(uint32_t command, int32_t pid, uint32_t flags, void *buffer, size_t buffersize);

static void pv_raiseJetsamLimit(void) {
    PV_memorystatus_control fn = (PV_memorystatus_control)dlsym(RTLD_DEFAULT, "memorystatus_control");
    if (fn) {
        // 5 = MEMORYSTATUS_CMD_SET_JETSAM_HIGH_WATER_MARK, 6 = MEMORYSTATUS_CMD_SET_JETSAM_TASK_LIMIT
        pid_t pid = getpid();
        fn(5, pid, 512, NULL, 0);
        fn(6, pid, 512, NULL, 0);
    }
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        pv_raiseJetsamLimit();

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
