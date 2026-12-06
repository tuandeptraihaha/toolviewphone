// ios-tweak/src/daemon/PVVideoImporter.m
#import "PVVideoImporter.h"
#import <Photos/Photos.h>
#import <CommonCrypto/CommonDigest.h>

@interface PVTransferState : NSObject
@property (nonatomic, copy) NSString *transferId;
@property (nonatomic, copy) NSString *filename;
@property (nonatomic, copy) NSString *filePath;
@property (nonatomic, copy) NSString *expectedSha256;
@property (nonatomic, assign) uint64_t expectedSize;
@property (nonatomic, assign) uint64_t receivedSize;
@property (nonatomic, assign) BOOL saveToPhotos;
@property (nonatomic, strong) NSFileHandle *fileHandle;
@end

@implementation PVTransferState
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
        NSString *safeName = [self sanitizedFilename:filename];
        NSString *stamp = [NSString stringWithFormat:@"%lld_%@", (long long)([[NSDate date] timeIntervalSince1970] * 1000.0), safeName];
        NSString *destPath = [_storageDir stringByAppendingPathComponent:stamp];

        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm createFileAtPath:destPath contents:nil attributes:nil]) {
            errMsg = [NSString stringWithFormat:@"Cannot create file at %@", destPath];
            return;
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:destPath];
        if (!fh) {
            errMsg = @"Cannot open file handle for writing";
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
        st.fileHandle = fh;
        _activeTransfers[transferId] = st;
        ok = YES;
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
        PVTransferState *st = _activeTransfers[transferId];
        if (!st) {
            errMsg = @"Unknown transfer_id";
            return;
        }
        @try {
            [st.fileHandle writeData:chunk];
            st.receivedSize += chunk.length;
            ok = YES;
        } @catch (NSException *ex) {
            errMsg = ex.reason ?: @"Write exception";
        }
    });
    if (!ok && outError) *outError = errMsg;
    return ok;
}

- (NSString *)sha256ForFile:(NSString *)path {
    NSInputStream *stream = [NSInputStream inputStreamWithFileAtPath:path];
    if (!stream) return nil;
    [stream open];
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    uint8_t buf[65536];
    while (YES) {
        NSInteger n = [stream read:buf maxLength:sizeof(buf)];
        if (n > 0) {
            CC_SHA256_Update(&ctx, buf, (CC_LONG)n);
        } else {
            break;
        }
    }
    [stream close];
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
        PVTransferState *st = _activeTransfers[transferId];
        if (!st) {
            if (completion) completion(NO, @"", @"", @"Unknown transfer_id");
            return;
        }
        [_activeTransfers removeObjectForKey:transferId];
        [st.fileHandle synchronizeFile];
        [st.fileHandle closeFile];
        st.fileHandle = nil;

        if (st.expectedSize > 0 && st.receivedSize != st.expectedSize) {
            NSString *msg = [NSString stringWithFormat:@"Size mismatch: got %llu expected %llu", st.receivedSize, st.expectedSize];
            if (completion) completion(NO, @"", st.filePath, msg);
            return;
        }

        if (st.expectedSha256.length == 64) {
            NSString *actual = [self sha256ForFile:st.filePath];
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
        __block NSString *localId = @"";
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            PHAssetChangeRequest *req = [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:fileURL];
            PHObjectPlaceholder *ph = req.placeholderForCreatedAsset;
            if (ph) localId = ph.localIdentifier ?: @"";
        } completionHandler:^(BOOL success, NSError * _Nullable error) {
            if (success) {
                if (completion) completion(YES, localId, st.filePath, @"Imported to Photos Camera Roll");
            } else {
                NSString *errDesc = error ? error.localizedDescription : @"PHPhotoLibrary import failed (file kept in DCIM/PhoneView)";
                if (completion) completion(NO, @"", st.filePath, errDesc);
            }
        }];
    });
}

@end
