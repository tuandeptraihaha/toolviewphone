// ios-tweak/src/common/PVProtocol.h
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <errno.h>
#include <sys/socket.h>

#define PV_DEFAULT_PORT 27183
#define PV_SB_BRIDGE_PORT 27184
#define PV_MAX_PACKET_SIZE (32 * 1024 * 1024)

typedef NS_ENUM(uint8_t, PVMessageType) {
    PVMsgHelloInfo       = 0x01,
    PVMsgVideoFrame      = 0x02,
    PVMsgTouchEvent      = 0x10,
    PVMsgKeyAction       = 0x11,
    PVMsgTextInput       = 0x12,
    PVMsgStreamConfig    = 0x13,
    PVMsgClipboardSync   = 0x14,
    PVMsgMultiTouch      = 0x15,
    PVMsgGestureCmd      = 0x16,
    PVMsgVideoPushStart  = 0x20,
    PVMsgVideoPushChunk  = 0x21,
    PVMsgVideoPushEnd    = 0x22,
    PVMsgVideoPushAck    = 0x23,
    PVMsgPing            = 0x30,
    PVMsgPong            = 0x31,
    PVMsgStatusLog       = 0x32
};

typedef NS_ENUM(uint8_t, PVTouchAction) {
    PVTouchDown   = 0,
    PVTouchMove   = 1,
    PVTouchUp     = 2,
    PVTouchCancel = 3
};

static inline NSData *PVEncodePacket(PVMessageType type, NSData *payload) {
    uint32_t bodyLen = (uint32_t)(1 + (payload ? payload.length : 0));
    uint32_t netLen = htonl(bodyLen);
    NSMutableData *packet = [NSMutableData dataWithCapacity:4 + bodyLen];
    [packet appendBytes:&netLen length:4];
    [packet appendBytes:&type length:1];
    if (payload && payload.length > 0) {
        [packet appendData:payload];
    }
    return packet;
}

static inline NSData *PVEncodeJSONPacket(PVMessageType type, NSDictionary *dict) {
    if (!dict) dict = @{};
    NSError *err = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:dict options:0 error:&err];
    if (err || !json) {
        json = [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
    }
    return PVEncodePacket(type, json);
}

static inline BOOL PVSendAll(int fd, const void *buf, size_t len) {
    const uint8_t *ptr = (const uint8_t *)buf;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, ptr + sent, len - sent, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return NO;
        }
        sent += (size_t)n;
    }
    return YES;
}

static inline BOOL PVRecvAll(int fd, void *buf, size_t len) {
    uint8_t *ptr = (uint8_t *)buf;
    size_t recvd = 0;
    while (recvd < len) {
        ssize_t n = recv(fd, ptr + recvd, len - recvd, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return NO;
        }
        recvd += (size_t)n;
    }
    return YES;
}

static inline NSDictionary *PVDecodeJSON(NSData *data) {
    if (!data || data.length == 0) return @{};
    NSError *err = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (!err && [obj isKindOfClass:[NSDictionary class]]) {
        return (NSDictionary *)obj;
    }
    return @{};
}
