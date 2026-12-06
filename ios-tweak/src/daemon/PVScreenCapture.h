// ios-tweak/src/daemon/PVScreenCapture.h
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

@interface PVScreenCapture : NSObject

@property (nonatomic, assign) CGFloat scale;
@property (nonatomic, assign) CGFloat jpegQuality;
@property (nonatomic, assign) NSInteger targetFPS;
@property (nonatomic, readonly) NSInteger nativeWidth;
@property (nonatomic, readonly) NSInteger nativeHeight;
@property (nonatomic, copy, readonly) NSString *lastStatus;

- (instancetype)init;
- (NSData *)captureJPEGFrameWithWidth:(uint16_t *)outWidth height:(uint16_t *)outHeight orientation:(uint8_t *)outOrientation;

@end
