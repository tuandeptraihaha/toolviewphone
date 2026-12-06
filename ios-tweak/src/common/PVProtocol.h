// ios-tweak/src/common/PVProtocol.h
#import <Foundation/Foundation.h>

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
    PVMsgVideoPushStart  = 0x20,
    PVMsgVideoPushChunk  = 0x21,
    PVMsgVideoPushEnd    = 0x22,
    PVMsgVideoPushAck    = 0x23,
    PVMsgPing            = 0x30,
    PVMsgPong            = 0x31
};

typedef NS_ENUM(uint8_t, PVTouchAction) {
    PVTouchDown   = 0,
    PVTouchMove   = 1,
    PVTouchUp     = 2,
    PVTouchCancel = 3
};

NSData *PVEncodePacket(PVMessageType type, NSData *payload);
NSData *PVEncodeJSONPacket(PVMessageType type, NSDictionary *dict);
BOOL PVSendAll(int fd, const void *buf, size_t len);
BOOL PVRecvAll(int fd, void *buf, size_t len);
NSDictionary *PVDecodeJSON(NSData *data);
