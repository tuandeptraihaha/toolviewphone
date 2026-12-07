// ios-tweak/src/daemon/PVVideoImporter.m
#import "PVVideoImporter.h"
#import <Photos/Photos.h>
#import <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <unistd.h>

@interface PVTransferState : NSObject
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
@property (nonatomic, copy) NSString *stagingDir;
@property (nonatomic, copy) NSString *dcimDir;
@property (nonatomic, strong) dispatch_queue_t ioQueue;
@end

@implementation PVVideoImporter

- (instancetype)init {
    self = [super init];
    if (self) {
        _activeTransfers = [NSMutableDictionary dictionary];
        _ioQueue = dispatch_queue_create("com.phoneview.videoimporter", DISPATCH_QUEUE_SERIAL);
        _stagingDir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"PhoneViewStaging"];
        _dcimDir = @"/var/mobile/Media/DCIM/PhoneView";
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:_stagingDir withIntermediateDirectories:YES attributes:nil error:nil];
        // Clean stale staged files from previous daemon runs
        NSArray<NSString *> *stale = [fm contentsOfDirectoryAtPath:_stagingDir error:nil];
        for (NSString *name in stale) {
            [fm removeItemAtPath:[_stagingDir stringByAppendingPathComponent:name] error:nil];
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
            NSFileManager *fm = [NSFileManager defaultManager];
            NSString *baseDir = saveToPhotos ? _stagingDir : _dcimDir;
            [fm createDirectoryAtPath:baseDir withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *destPath = [baseDir stringByAppendingPathComponent:stamp];

            int fd = open(destPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
            if (fd < 0 && !saveToPhotos) {
                [fm createDirectoryAtPath:_stagingDir withIntermediateDirectories:YES attributes:nil error:nil];
                destPath = [_stagingDir stringByAppendingPathComponent:stamp];
                fd = open(destPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
            }
            if (fd < 0) {
                errMsg = [NSString stringWithFormat:@"Cannot open file %@ (%s)", destPath, strerror(errno)];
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
            size_t remaining = chunk.length;
            while (remaining > 0) {
                ssize_t written = write(st.fd, ptr, remaining);
                if (written <= 0) {
                    if (written < 0 && errno == EINTR) continue;
                    errMsg = [NSString stringWithFormat:@"Write error (%s)", strerror(errno)];
                    return;
                }
                ptr += written;
                remaining -= (size_t)written;
            }
            st.receivedSize += chunk.length;
            ok = YES;
        }
    });
    if (!ok && outError) *outError = errMsg;
    return ok;
}

- (NSString *)sha256ForFile:(NSString *)path {
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return nil;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    uint8_t buf[65536];
    while (YES) {
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n > 0) {
            CC_SHA256_Update(&ctx, buf, (CC_LONG)n);
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
    close(fd);
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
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
                [[NSFileManager defaultManager] removeItemAtPath:st.filePath error:nil];
                if (completion) completion(NO, @"", @"", msg);
                return;
            }

            if (st.expectedSha256.length == 64) {
                NSString *actual = [self sha256ForFile:st.filePath];
                if (![actual isEqualToString:[st.expectedSha256 lowercaseString]]) {
                    [[NSFileManager defaultManager] removeItemAtPath:st.filePath error:nil];
                    if (completion) completion(NO, @"", @"", @"SHA-256 checksum mismatch");
                    return;
                }
            }

            if (!st.saveToPhotos) {
                if (completion) completion(YES, @"", st.filePath, @"Saved to device folder");
                return;
            }

            NSString *filePathCopy = [st.filePath copy];
            NSURL *fileURL = [NSURL fileURLWithPath:filePathCopy];
            __block NSString *localId = @"";
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                PHAssetChangeRequest *req = [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:fileURL];
                PHObjectPlaceholder *ph = req.placeholderForCreatedAsset;
                if (ph) localId = [ph.localIdentifier copy] ?: @"";
            } completionHandler:^(BOOL success, NSError * _Nullable error) {
                @autoreleasepool {
                    if (success) {
                        [[NSFileManager defaultManager] removeItemAtPath:filePathCopy error:nil];
                        if (completion) completion(YES, localId, @"Photos", @"Imported to Photos Camera Roll");
                    } else {
                        NSString *errDesc = error ? error.localizedDescription : @"PHPhotoLibrary import failed";
                        if (completion) completion(NO, @"", filePathCopy, errDesc);
                    }
                }
            }];
        }
    });
}

@end
