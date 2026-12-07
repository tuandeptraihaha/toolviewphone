// ios-tweak/src/daemon/PVVideoImporter.m
#import "PVVideoImporter.h"
#import <Photos/Photos.h>
#import <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>

@interface PVTransferState : NSObject {
@public
    CC_SHA256_CTX shaCtx;
}
@property (nonatomic, copy) NSString *transferId;
@property (nonatomic, copy) NSString *filename;
@property (nonatomic, copy) NSString *filePath;
@property (nonatomic, copy) NSString *expectedSha256;
@property (nonatomic, assign) uint64_t expectedSize;
@property (nonatomic, assign) uint64_t receivedSize;
@property (nonatomic, assign) BOOL saveToPhotos;
@property (nonatomic, assign) int fd;
@end

@implementation PVTransferState
- (instancetype)init {
    self = [super init];
    if (self) {
        _fd = -1;
        CC_SHA256_Init(&shaCtx);
    }
    return self;
}
- (void)dealloc {
    if (_fd >= 0) {
        close(_fd);
        _fd = -1;
    }
}
@end

@interface PVVideoImporter ()
@property (nonatomic, strong) NSMutableDictionary<NSString *, PVTransferState *> *activeTransfers;
@property (nonatomic, copy) NSString *storageDir;
@property (nonatomic, strong) dispatch_queue_t ioQueue;
@end

@implementation PVVideoImporter

- (instancetype)init {
    self = [super init];
    if (self) {
        _activeTransfers = [NSMutableDictionary dictionary];
        _ioQueue = dispatch_queue_create("com.phoneview.videoimporter", DISPATCH_QUEUE_SERIAL);
        _storageDir = @"/var/mobile/Media/DCIM/PhoneView";
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:_storageDir]) {
            NSError *err = nil;
            [fm createDirectoryAtPath:_storageDir withIntermediateDirectories:YES attributes:nil error:&err];
            if (err) {
                _storageDir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"PhoneViewVideos"];
                [fm createDirectoryAtPath:_storageDir withIntermediateDirectories:YES attributes:nil error:nil];
            }
        }
    }
    return self;
}

- (NSString *)sanitizedFilename:(NSString *)raw {
    NSString *base = [raw lastPathComponent];
    if (!base.length) base = @"video.mp4";
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"];
    NSMutableString *clean = [NSMutableString stringWithCapacity:base.length];
    for (NSUInteger i = 0; i < base.length; i++) {
        unichar c = [base characterAtIndex:i];
        if ([allowed characterIsMember:c]) {
            [clean appendFormat:@"%C", c];
        } else {
            [clean appendString:@"_"];
        }
    }
    if (!clean.length) return @"video.mp4";
    return clean;
}

- (BOOL)beginTransfer:(NSString *)transferId
             filename:(NSString *)filename
         expectedSize:(uint64_t)expectedSize
               sha256:(NSString *)sha256
         saveToPhotos:(BOOL)saveToPhotos
                error:(NSString **)outError {
    if (!transferId.length) {
        if (outError) *outError = @"Missing transfer_id";
        return NO;
    }

    __block BOOL ok = NO;
    __block NSString *errMsg = nil;
    dispatch_sync(_ioQueue, ^{
        @autoreleasepool {
            NSString *safeName = [self sanitizedFilename:filename];
            NSString *stamp = [NSString stringWithFormat:@"%lld_%@", (long long)([[NSDate date] timeIntervalSince1970] * 1000.0), safeName];
            NSString *destPath = [_storageDir stringByAppendingPathComponent:stamp];

            int fd = open(destPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
            if (fd < 0) {
                errMsg = [NSString stringWithFormat:@"Cannot open %@ (errno=%d)", destPath, errno];
                return;
            }

            PVTransferState *st = [PVTransferState new];
            st.transferId = transferId;
            st.filename = safeName;
            st.filePath = destPath;
            st.expectedSize = expectedSize;
            st.expectedSha256 = sha256;
            st.saveToPhotos = saveToPhotos;
            st.receivedSize = 0;
            st.fd = fd;
            _activeTransfers[transferId] = st;
            ok = YES;
        }
    });

    if (!ok && outError) *outError = errMsg;
    return ok;
}

- (BOOL)appendChunkForTransfer:(NSString *)transferId data:(NSData *)chunk error:(NSString **)outError {
    if (!transferId.length || !chunk) {
        if (outError) *outError = @"Invalid chunk arguments";
        return NO;
    }
    __block BOOL ok = NO;
    __block NSString *errMsg = nil;
    dispatch_sync(_ioQueue, ^{
        @autoreleasepool {
            PVTransferState *st = _activeTransfers[transferId];
            if (!st || st.fd < 0) {
                errMsg = @"Unknown transfer_id";
                return;
            }
            const uint8_t *ptr = (const uint8_t *)chunk.bytes;
            size_t left = chunk.length;
            while (left > 0) {
                ssize_t w = write(st.fd, ptr, left);
                if (w < 0) {
                    if (errno == EINTR) continue;
                    errMsg = [NSString stringWithFormat:@"Disk write error (errno=%d)", errno];
                    return;
                }
                ptr += (size_t)w;
                left -= (size_t)w;
            }
            CC_SHA256_Update(&st->shaCtx, chunk.bytes, (CC_LONG)chunk.length);
            st.receivedSize += chunk.length;
            ok = YES;
        }
    });
    if (!ok && outError) *outError = errMsg;
    return ok;
}

- (void)finishTransfer:(NSString *)transferId
            completion:(void (^)(BOOL success, NSString *assetId, NSString *savedPath, NSString *message))completion {
    dispatch_async(_ioQueue, ^{
        @autoreleasepool {
            PVTransferState *st = _activeTransfers[transferId];
            if (!st) {
                if (completion) completion(NO, @"", @"", @"Unknown transfer_id");
                return;
            }
            [_activeTransfers removeObjectForKey:transferId];
            if (st.fd >= 0) {
                fsync(st.fd);
                close(st.fd);
                st.fd = -1;
            }

            if (st.expectedSize > 0 && st.receivedSize != st.expectedSize) {
                NSString *msg = [NSString stringWithFormat:@"Size mismatch: got %llu expected %llu", st.receivedSize, st.expectedSize];
                if (completion) completion(NO, @"", st.filePath, msg);
                return;
            }

            if (st.expectedSha256.length == 64) {
                uint8_t digest[CC_SHA256_DIGEST_LENGTH];
                CC_SHA256_Final(digest, &st->shaCtx);
                NSMutableString *actual = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
                for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
                    [actual appendFormat:@"%02x", digest[i]];
                }
                if (![actual isEqualToString:[st.expectedSha256 lowercaseString]]) {
                    if (completion) completion(NO, @"", st.filePath, @"SHA-256 checksum mismatch");
                    return;
                }
            }

            if (!st.saveToPhotos) {
                if (completion) completion(YES, @"", st.filePath, @"Saved to device folder");
                return;
            }

            NSURL *fileURL = [NSURL fileURLWithPath:st.filePath];
            NSString *savedPath = st.filePath;
            __block NSString *localId = @"";
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                PHAssetChangeRequest *req = [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:fileURL];
                PHObjectPlaceholder *ph = req.placeholderForCreatedAsset;
                if (ph) localId = ph.localIdentifier ?: @"";
            } completionHandler:^(BOOL success, NSError * _Nullable error) {
                @autoreleasepool {
                    if (success) {
                        // Photos already copied the video into PhotoLibrary; remove temp staging file
                        [[NSFileManager defaultManager] removeItemAtPath:savedPath error:nil];
                        if (completion) completion(YES, localId, savedPath, @"Imported to Photos Camera Roll");
                    } else {
                        NSString *errDesc = error ? error.localizedDescription : @"PHPhotoLibrary import failed (file kept in DCIM/PhoneView)";
                        if (completion) completion(NO, @"", savedPath, errDesc);
                    }
                }
            }];
        }
    });
}

@end
