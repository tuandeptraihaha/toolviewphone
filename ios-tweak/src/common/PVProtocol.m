// ios-tweak/src/common/PVProtocol.m
#import "PVProtocol.h"
#import <arpa/inet.h>
#import <errno.h>
#import <sys/socket.h>

NSData *PVEncodePacket(PVMessageType type, NSData *payload) {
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

NSData *PVEncodeJSONPacket(PVMessageType type, NSDictionary *dict) {
    if (!dict) dict = @{};
    NSError *err = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:dict options:0 error:&err];
    if (err || !json) {
        json = [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
    }
    return PVEncodePacket(type, json);
}

BOOL PVSendAll(int fd, const void *buf, size_t len) {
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

BOOL PVRecvAll(int fd, void *buf, size_t len) {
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

NSDictionary *PVDecodeJSON(NSData *data) {
    if (!data || data.length == 0) return @{};
    NSError *err = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (!err && [obj isKindOfClass:[NSDictionary class]]) {
        return (NSDictionary *)obj;
    }
    return @{};
}
