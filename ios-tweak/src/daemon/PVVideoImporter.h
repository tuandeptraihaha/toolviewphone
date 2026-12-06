// ios-tweak/src/daemon/PVVideoImporter.h
#import <Foundation/Foundation.h>

@interface PVVideoImporter : NSObject

- (instancetype)init;
- (BOOL)beginTransfer:(NSString *)transferId
             filename:(NSString *)filename
         expectedSize:(uint64_t)expectedSize
               sha256:(NSString *)sha256
         saveToPhotos:(BOOL)saveToPhotos
                error:(NSString **)outError;

- (BOOL)appendChunkForTransfer:(NSString *)transferId data:(NSData *)chunk error:(NSString **)outError;

- (void)finishTransfer:(NSString *)transferId
            completion:(void (^)(BOOL success, NSString *assetId, NSString *savedPath, NSString *message))completion;

@end
