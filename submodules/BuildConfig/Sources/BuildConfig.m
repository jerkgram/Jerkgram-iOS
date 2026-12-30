#import <BuildConfig/BuildConfig.h>

#include <errno.h>
#include <dirent.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

static NSString *telegramApplicationSecretKey = @"telegramApplicationSecretKey_v3";
API_AVAILABLE(ios(10))
@interface LocalPrivateKey : NSObject {
    SecKeyRef _privateKey;
    SecKeyRef _publicKey;
}

- (NSData * _Nullable)encrypt:(NSData * _Nonnull)data;
- (NSData * _Nullable)decrypt:(NSData * _Nonnull)data cancelled:(bool *)cancelled;

@end

@implementation LocalPrivateKey

- (instancetype _Nonnull)initWithPrivateKey:(SecKeyRef)privateKey publicKey:(SecKeyRef)publicKey {
    self = [super init];
    if (self != nil) {
        _privateKey = (SecKeyRef)CFRetain(privateKey);
        _publicKey = (SecKeyRef)CFRetain(publicKey);
    }
    return self;
}

- (void)dealloc {
    CFRelease(_privateKey);
    CFRelease(_publicKey);
}

- (NSData * _Nullable)getPublicKey {
    NSData *result = CFBridgingRelease(SecKeyCopyExternalRepresentation(_publicKey, nil));
    return result;
}

- (NSData * _Nullable)encrypt:(NSData * _Nonnull)data {
    if (data.length % 16 != 0) {
        return nil;
    }
    
    CFErrorRef error = NULL;
    NSData *cipherText = (NSData *)CFBridgingRelease(SecKeyCreateEncryptedData(_publicKey, kSecKeyAlgorithmECIESEncryptionCofactorX963SHA256AESGCM, (__bridge CFDataRef)data, &error));
    
    if (!cipherText) {
        __unused NSError *err = CFBridgingRelease(error);
        return nil;
    }
    
    return cipherText;
}

- (NSData * _Nullable)decrypt:(NSData * _Nonnull)data cancelled:(bool *)cancelled {    
    CFErrorRef error = NULL;
    NSData *plainText = (NSData *)CFBridgingRelease(SecKeyCreateDecryptedData(_privateKey, kSecKeyAlgorithmECIESEncryptionCofactorX963SHA256AESGCM, (__bridge CFDataRef)data, &error));
    
    if (!plainText) {
        __unused NSError *err = CFBridgingRelease(error);
        if (err.code == -2) {
            if (cancelled) {
                *cancelled = true;
            }
        }
        return nil;
    }
    
    return plainText;
}

@end

@interface BuildConfig () {
    NSData * _Nullable _bundleData;
    int32_t _apiId;
    NSString * _Nonnull _apiHash;
    NSMutableDictionary * _Nonnull _dataDict;
}

@end

@implementation DeviceSpecificEncryptionParameters

- (instancetype)initWithKey:(NSData * _Nonnull)key salt:(NSData * _Nonnull)salt {
    self = [super init];
    if (self != nil) {
        _key = key;
        _salt = salt;
    }
    return self;
}

@end

@implementation BuildConfig

+ (NSString *)bundleId {
    NSDictionary *query = [NSDictionary dictionaryWithObjectsAndKeys:
        (__bridge NSString *)kSecClassGenericPassword, (__bridge NSString *)kSecClass,
        @"bundleSeedID", kSecAttrAccount,
        @"", kSecAttrService,
        (id)kCFBooleanTrue, kSecReturnAttributes,
    nil];
    CFDictionaryRef result = nil;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, (CFTypeRef *)&result);
    if (status == errSecItemNotFound) {
        status = SecItemAdd((__bridge CFDictionaryRef)query, (CFTypeRef *)&result);
    }
    if (status != errSecSuccess) {
        return nil;
    }
    NSString *accessGroup = [(__bridge NSDictionary *)result objectForKey:(__bridge NSString *)kSecAttrAccessGroup];
    NSArray *components = [accessGroup componentsSeparatedByString:@"."];
    NSString *bundleSeedID = [[components objectEnumerator] nextObject];
    CFRelease(result);
    return bundleSeedID;
}

+ (instancetype _Nonnull)sharedBuildConfig {
    static BuildConfig *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[BuildConfig alloc] init];
    });
    return instance;
}

- (instancetype _Nonnull)initWithBaseAppBundleId:(NSString * _Nonnull)baseAppBundleId {
    self = [super init];
    if (self != nil) {
        _apiId = APP_CONFIG_API_ID;
#if defined(JERKGRAM_ALPHA_PACKAGED_CONFIGURATION) && JERKGRAM_ALPHA_PACKAGED_CONFIGURATION
        id packagedHash = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"JerkgramTelegramAPIHash"];
        _apiHash = [packagedHash isKindOfClass:[NSString class]] && [packagedHash length] == 32
            ? packagedHash : @(APP_CONFIG_API_HASH);
#else
        _apiHash = @(APP_CONFIG_API_HASH);
#endif
        
        _dataDict = [[NSMutableDictionary alloc] init];
        
        if (baseAppBundleId != nil) {
            _dataDict[@"bundleId"] = baseAppBundleId;
        }
    }
    return self;
}

- (NSData * _Nullable)bundleDataWithAppToken:(NSData * _Nullable)appToken tokenType:(NSString * _Nullable)tokenType tokenEnvironment:(NSString * _Nullable)tokenEnvironment signatureDict:(NSDictionary * _Nullable)signatureDict {
    NSMutableDictionary *dataDict = [[NSMutableDictionary alloc] initWithDictionary:_dataDict];
    if (appToken != nil) {
        dataDict[@"device_token"] = [appToken base64EncodedStringWithOptions:0];
        if (tokenType != nil) {
            dataDict[@"device_token_type"] = tokenType;
        }
        if (tokenEnvironment != nil) {
            dataDict[@"device_token_environment"] = tokenEnvironment;
        }
    }
    float tzOffset = [[NSTimeZone systemTimeZone] secondsFromGMT];
    dataDict[@"tz_offset"] = @((int)tzOffset);
    if (signatureDict != nil) {
        for (id<NSCopying> key in signatureDict.allKeys) {
            dataDict[key] = signatureDict[key];
        }
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:dataDict options:0 error:nil];
    return data;
}

- (int32_t)apiId {
    return _apiId;
}

- (NSString * _Nonnull)apiHash {
    return _apiHash;
}

- (bool)isInternalBuild {
    return APP_CONFIG_IS_INTERNAL_BUILD;
}

- (bool)isAppStoreBuild {
    return APP_CONFIG_IS_APPSTORE_BUILD;
}

- (int64_t)appStoreId {
    return APP_CONFIG_APPSTORE_ID;
}

- (NSString *)appSpecificUrlScheme {
    return @(APP_SPECIFIC_URL_SCHEME);
}

- (bool)isICloudEnabled {
    return APP_CONFIG_IS_ICLOUD_ENABLED;
}

- (bool)isSiriEnabled {
    return APP_CONFIG_IS_SIRI_ENABLED;
}

+ (NSString * _Nullable)bundleSeedId {
    NSDictionary *query = [NSDictionary dictionaryWithObjectsAndKeys:
       (__bridge NSString *)kSecClassGenericPassword, (__bridge NSString *)kSecClass,
       @"bundleSeedID", kSecAttrAccount,
       @"", kSecAttrService,
       (id)kCFBooleanTrue, kSecReturnAttributes,
    nil];
    CFDictionaryRef result = nil;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, (CFTypeRef *)&result);
    if (status == errSecItemNotFound) {
        status = SecItemAdd((__bridge CFDictionaryRef)query, (CFTypeRef *)&result);
    }
    if (status != errSecSuccess) {
        return nil;
    }
    NSString *accessGroup = [(__bridge NSDictionary *)result objectForKey:(__bridge NSString *)kSecAttrAccessGroup];
    NSArray *components = [accessGroup componentsSeparatedByString:@"."];
    NSString *bundleSeedID = [[components objectEnumerator] nextObject];
    CFRelease(result);
    return bundleSeedID;
}

+ (NSString * _Nullable)keychainAccessGroupForBaseAppBundleId:(NSString * _Nonnull)baseAppBundleId {
    NSString *bundleSeedId = [self bundleSeedId];
    if (bundleSeedId.length == 0 || baseAppBundleId.length == 0) {
        return nil;
    }
    return [bundleSeedId stringByAppendingFormat:@".%@", baseAppBundleId];
}

+ (NSData * _Nullable)applicationSecretTag:(bool)isCheckKey {
    if (isCheckKey) {
        return [[telegramApplicationSecretKey stringByAppendingString:@"_check"] dataUsingEncoding:NSUTF8StringEncoding];
    } else {
        return [telegramApplicationSecretKey dataUsingEncoding:NSUTF8StringEncoding];
    }
}

+ (LocalPrivateKey * _Nullable)getApplicationSecretKey:(NSString * _Nonnull)baseAppBundleId isCheckKey:(bool)isCheckKey API_AVAILABLE(ios(10)) {
    NSString *bundleSeedId = [self bundleSeedId];
    if (bundleSeedId == nil) {
        return nil;
    }
    
    NSData *applicationTag = [self applicationSecretTag:isCheckKey];
    NSString *accessGroup = [bundleSeedId stringByAppendingFormat:@".%@", baseAppBundleId];
    
    NSDictionary *query = @{
        (id)kSecClass: (id)kSecClassKey,
        (id)kSecAttrApplicationTag: applicationTag,
        (id)kSecAttrKeyType: (id)kSecAttrKeyTypeECSECPrimeRandom,
        (id)kSecAttrAccessGroup: (id)accessGroup,
        (id)kSecReturnRef: @YES
    };
    SecKeyRef privateKey = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, (CFTypeRef *)&privateKey);
    if (status != errSecSuccess) {
        return nil;
    }
    
    SecKeyRef publicKey = SecKeyCopyPublicKey(privateKey);
    if (!publicKey) {
        if (privateKey) {
            CFRelease(privateKey);
        }
        return nil;
    }
    
    LocalPrivateKey *result = [[LocalPrivateKey alloc] initWithPrivateKey:privateKey publicKey:publicKey];
    
    if (publicKey) {
        CFRelease(publicKey);
    }
    if (privateKey) {
        CFRelease(privateKey);
    }
    
    return result;
}

+ (bool)removeApplicationSecretKey:(NSString * _Nonnull)baseAppBundleId isCheckKey:(bool)isCheckKey API_AVAILABLE(ios(10)) {
    NSString *bundleSeedId = [self bundleSeedId];
    if (bundleSeedId == nil) {
        return nil;
    }
    
    NSData *applicationTag = [self applicationSecretTag:isCheckKey];
    NSString *accessGroup = [bundleSeedId stringByAppendingFormat:@".%@", baseAppBundleId];
    
    NSDictionary *query = @{
        (id)kSecClass: (id)kSecClassKey,
        (id)kSecAttrApplicationTag: applicationTag,
        (id)kSecAttrKeyType: (id)kSecAttrKeyTypeECSECPrimeRandom,
        (id)kSecAttrAccessGroup: (id)accessGroup
    };
    OSStatus status = SecItemDelete((__bridge CFDictionaryRef)query);
    if (status != errSecSuccess) {
        return false;
    }
    return true;
}

+ (LocalPrivateKey * _Nullable)addApplicationSecretKey:(NSString * _Nonnull)baseAppBundleId isCheckKey:(bool)isCheckKey API_AVAILABLE(ios(10)) {
    NSString *bundleSeedId = [self bundleSeedId];
    if (bundleSeedId == nil) {
        return nil;
    }
    
    NSData *applicationTag = [self applicationSecretTag:isCheckKey];
    NSString *accessGroup = [bundleSeedId stringByAppendingFormat:@".%@", baseAppBundleId];
    
    SecAccessControlRef access;
    if (isCheckKey) {
        access = SecAccessControlCreateWithFlags(kCFAllocatorDefault, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, kSecAccessControlPrivateKeyUsage, NULL);
    } else {
        access = SecAccessControlCreateWithFlags(kCFAllocatorDefault, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, kSecAccessControlUserPresence | kSecAccessControlPrivateKeyUsage, NULL);
    }
    NSDictionary *attributes = @{
        (id)kSecAttrKeyType: (id)kSecAttrKeyTypeECSECPrimeRandom,
        (id)kSecAttrKeySizeInBits: @256,
        (id)kSecAttrTokenID: (id)kSecAttrTokenIDSecureEnclave,
        (id)kSecPrivateKeyAttrs: @{
            (id)kSecAttrIsPermanent: @YES,
            (id)kSecAttrApplicationTag: applicationTag,
            (id)kSecAttrAccessControl: (__bridge id)access,
            (id)kSecAttrAccessGroup: (id)accessGroup,
        },
    };
    
    CFErrorRef error = NULL;
    SecKeyRef privateKey = SecKeyCreateRandomKey((__bridge CFDictionaryRef)attributes, &error);
    if (!privateKey) {
        if (access) {
            CFRelease(access);
        }
        
        __unused NSError *err = CFBridgingRelease(error);
        return nil;
    }
    
    SecKeyRef publicKey = SecKeyCopyPublicKey(privateKey);
    if (!publicKey) {
        if (privateKey) {
            CFRelease(privateKey);
        }
        if (access) {
            CFRelease(access);
        }
        
        __unused NSError *err = CFBridgingRelease(error);
        return nil;
    }
    
    LocalPrivateKey *result = [[LocalPrivateKey alloc] initWithPrivateKey:privateKey publicKey:publicKey];
    
    if (publicKey) {
        CFRelease(publicKey);
    }
    if (privateKey) {
        CFRelease(privateKey);
    }
    if (access) {
        CFRelease(access);
    }
    
    return result;
}

static bool readExistingDeviceParameters(const char *path, void *bytes) {
    if (path == NULL || path[0] != '/' || bytes == NULL) {
        return false;
    }
    const int flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK;
    int directory = open(path, flags | O_DIRECTORY);
    if (directory < 0) {
        return false;
    }
    struct stat root = {0}, lock = {0}, file = {0}, current = {0};
    bool result = false;
    int lockFd = openat(directory, ".tempkey.lock", flags);
    // Older, already migrated installations may not have a lock yet.
    // Read only if it stays absent or we can hold a shared lock.
    if (lockFd < 0 ? errno != ENOENT :
        (fstat(lockFd, &lock) != 0 || !S_ISREG(lock.st_mode) || lock.st_nlink != 1 || flock(lockFd, LOCK_SH | LOCK_NB) != 0)) {
        close(directory);
        if (lockFd >= 0) {
            close(lockFd);
        }
        return false;
    }
    int fd = openat(directory, ".tempkey", flags);
    if (fd >= 0 && fstat(directory, &root) == 0 && fstat(fd, &file) == 0 &&
        S_ISREG(file.st_mode) && file.st_nlink == 1 && file.st_size == 48) {
        ssize_t count;
        do {
            count = read(fd, bytes, 48);
        } while (count < 0 && errno == EINTR);
        int status = fstatat(directory, ".tempkey.lock", &current, AT_SYMLINK_NOFOLLOW);
        bool stableLock = lockFd < 0 ? status < 0 && errno == ENOENT :
            status == 0 && current.st_dev == lock.st_dev && current.st_ino == lock.st_ino && current.st_nlink == 1;
        if (count == 48 && stableLock &&
            fstatat(directory, ".tempkey", &current, AT_SYMLINK_NOFOLLOW) == 0 &&
            current.st_dev == file.st_dev && current.st_ino == file.st_ino && current.st_nlink == 1 && current.st_size == 48 &&
            lstat(path, &current) == 0 &&
            current.st_dev == root.st_dev && current.st_ino == root.st_ino) {
            result = true;
        }
    }
    if (fd >= 0) {
        close(fd);
    }
    if (lockFd >= 0) {
        close(lockFd);
    }
    close(directory);
    return result;
}

+ (DeviceSpecificEncryptionParameters * _Nullable)existingDeviceSpecificEncryptionParameters:(NSString * _Nonnull)rootPath {
    // All extensions leave creation and the legacy 32-byte migration to
    // native initialization. A locked store must not look like a fresh one.
    NSMutableData *data = [NSMutableData dataWithLength:48];
    if (!readExistingDeviceParameters(rootPath.fileSystemRepresentation, data.mutableBytes)) {
        return nil;
    }
    return [[DeviceSpecificEncryptionParameters alloc] initWithKey:[data subdataWithRange:NSMakeRange(0, 32)]
                                                             salt:[data subdataWithRange:NSMakeRange(32, 16)]];
}

/* Build201/202 wrote categorical diagnostic receipts into the native root
 * before key creation. Recognize only that exact legacy non-database owner;
 * unknown names, directories, links, oversized data and unreadable entries
 * still fail closed. Do not remove or modify any legacy receipt. */
static bool legacyDiagnosticsOnly(int rootFD) {
    static const char *roles[] = {
        "app.json", "broadcast.json", "notificationContent.json",
        "notificationService.json", "share.json", "widget.json", "siri.json"
    };
    int fd = openat(rootFD, "jerkgram-extension-diagnostics", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return false;
    DIR *dir = fdopendir(fd);
    if (!dir) { close(fd); return false; }
    bool result = false;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(dir);
        if (!entry) { result = errno == 0; break; }
        const char *name = entry->d_name;
        if (!strcmp(name, ".") || !strcmp(name, "..")) continue;
        bool known = false;
        for (size_t i = 0; i < sizeof(roles) / sizeof(roles[0]); i++) {
            if (!strcmp(name, roles[i])) { known = true; break; }
        }
        struct stat state;
        if (!known || fstatat(fd, name, &state, AT_SYMLINK_NOFOLLOW) != 0 ||
            !S_ISREG(state.st_mode) || state.st_nlink != 1 ||
            state.st_size < 0 || state.st_size > 8192) break;
    }
    closedir(dir);
    return result;
}

// A missing key is only a first launch when no account storage exists.
// This slow path is also used for the native 32-byte legacy migration.
static bool mayInitializeDeviceParameters(int directory) {
    int fd = dup(directory);
    if (fd < 0) return false;
    DIR *entries = fdopendir(fd);
    if (entries == NULL) {
        close(fd);
        return false;
    }
    bool fresh = false;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(entries);
        if (entry == NULL) {
            fresh = errno == 0;
            break;
        }
        const char *name = entry->d_name;
        if (!strcmp(name, ".") || !strcmp(name, "..") || !strcmp(name, ".tempkey.lock") ||
            !strcmp(name, "logs") || !strcmp(name, "temp")) continue;
        if (!strcmp(name, "jerkgram-extension-diagnostics") && legacyDiagnosticsOnly(directory)) continue;
        // An unknown owner, a previous key or a database is not a clean install.
        break;
    }
    closedir(entries);
    return fresh;
}

// Never proceed unlocked, even on a busy first launch. Recheck identity
// under the same cross-process lock used by previous versions.
static bool prepareDeviceParameters(const char *path, const char *stage, unsigned char *bytes) {
    if (path == NULL || path[0] != '/' || bytes == NULL || stage == NULL || strchr(stage, '/') != NULL) return false;
    const int flags = O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK;
    int directory = open(path, O_RDONLY | O_DIRECTORY | flags);
    if (directory < 0) return false;
    int lockFd = openat(directory, ".tempkey.lock", O_CREAT | O_RDWR | flags, 0600);
    struct stat lock = {0}, root = {0}, file = {0}, current = {0}, staged = {0};
    int input = -1, output = -1;
    bool success = false, installed = false;
    if (lockFd < 0 || fstat(directory, &root) != 0 || fstat(lockFd, &lock) != 0 ||
        !S_ISREG(lock.st_mode) || lock.st_nlink != 1 || flock(lockFd, LOCK_EX | LOCK_NB) != 0) goto done;
    input = openat(directory, ".tempkey", O_RDONLY | flags);
    if (input >= 0) {
        if (fstat(input, &file) != 0 || !S_ISREG(file.st_mode) || file.st_nlink != 1 ||
            (file.st_size != 32 && file.st_size != 48) || read(input, bytes, (size_t)file.st_size) != file.st_size) goto done;
    } else if (errno != ENOENT || !mayInitializeDeviceParameters(directory)) {
        goto done;
    }
    if (file.st_size != 48) {
        size_t count = (size_t)(48 - file.st_size);
#if defined(__APPLE__)
        if (SecRandomCopyBytes(kSecRandomDefault, count, bytes + file.st_size) != errSecSuccess)
#endif
        {
            arc4random_buf(bytes + file.st_size, count);
        }
        output = openat(directory, stage, O_WRONLY | O_CREAT | O_EXCL | flags, 0600);
        if (output < 0 || fstat(output, &staged) != 0 || write(output, bytes, 48) != 48 || fsync(output) != 0 ||
            fstatat(directory, stage, &current, AT_SYMLINK_NOFOLLOW) != 0 ||
            current.st_dev != staged.st_dev || current.st_ino != staged.st_ino || current.st_nlink != 1 || current.st_size != 48 ||
            lstat(path, &current) != 0 || current.st_dev != root.st_dev || current.st_ino != root.st_ino ||
            fstatat(directory, ".tempkey.lock", &current, AT_SYMLINK_NOFOLLOW) != 0 ||
            current.st_dev != lock.st_dev || current.st_ino != lock.st_ino || current.st_nlink != 1) goto done;
        if (input >= 0) {
            if (fstatat(directory, ".tempkey", &current, AT_SYMLINK_NOFOLLOW) != 0 ||
                current.st_dev != file.st_dev || current.st_ino != file.st_ino || current.st_size != 32 || current.st_nlink != 1) goto done;
        } else if (fstatat(directory, ".tempkey", &current, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT) {
            goto done;
        }
        if (renameat(directory, stage, directory, ".tempkey") != 0) goto done;
        installed = true;
    }
    success = true;
done:
    if (output >= 0) {
        if (!installed && fstatat(directory, stage, &current, AT_SYMLINK_NOFOLLOW) == 0 &&
            current.st_dev == staged.st_dev && current.st_ino == staged.st_ino) {
            unlinkat(directory, stage, 0);
        }
        close(output);
    }
    if (input >= 0) close(input);
    if (lockFd >= 0) close(lockFd);
    close(directory);
    unsigned char verified[48];
    return success && readExistingDeviceParameters(path, verified) && memcmp(verified, bytes, 48) == 0;
}

+ (DeviceSpecificEncryptionParameters * _Nullable)deviceSpecificEncryptionParameters:(NSString * _Nonnull)rootPath baseAppBundleId:(NSString * _Nonnull)baseAppBundleId {
    DeviceSpecificEncryptionParameters *existing = [self existingDeviceSpecificEncryptionParameters:rootPath];
    if (existing != nil) return existing;
    NSMutableData *data = [NSMutableData dataWithLength:48];
    NSString *name = [@".creating-key-" stringByAppendingString:NSUUID.UUID.UUIDString];
    if (!prepareDeviceParameters(rootPath.fileSystemRepresentation, name.fileSystemRepresentation, data.mutableBytes)) {
        return nil;
    }
    return [[DeviceSpecificEncryptionParameters alloc] initWithKey:[data subdataWithRange:NSMakeRange(0, 32)]
                                                             salt:[data subdataWithRange:NSMakeRange(32, 16)]];
}

+ (dispatch_queue_t)encryptionQueue {
    static dispatch_queue_t instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = dispatch_queue_create("encryptionQueue", 0);
    });
    return instance;
}

+ (void)getHardwareEncryptionAvailableWithBaseAppBundleId:(NSString * _Nonnull)baseAppBundleId completion:(void (^)(NSData * _Nullable))completion {
    dispatch_async([self encryptionQueue], ^{
        LocalPrivateKey *checkKey = [self getApplicationSecretKey:baseAppBundleId isCheckKey:true];
        if (checkKey != nil) {
            NSData *sampleData = [checkKey encrypt:[NSData data]];
            if (sampleData == nil) {
                [self removeApplicationSecretKey:baseAppBundleId isCheckKey:false];
                [self removeApplicationSecretKey:baseAppBundleId isCheckKey:true];
            } else {
                NSData *decryptedData = [checkKey decrypt:sampleData cancelled: nil];
                if (decryptedData == nil) {
                    [self removeApplicationSecretKey:baseAppBundleId isCheckKey:false];
                    [self removeApplicationSecretKey:baseAppBundleId isCheckKey:true];
                }
            }
        } else {
            [self removeApplicationSecretKey:baseAppBundleId isCheckKey:false];
            [self removeApplicationSecretKey:baseAppBundleId isCheckKey:true];
        }
        
        LocalPrivateKey *privateKey = [self getApplicationSecretKey:baseAppBundleId isCheckKey:false];
        if (privateKey == nil) {
            [self removeApplicationSecretKey:baseAppBundleId isCheckKey:false];
            [self removeApplicationSecretKey:baseAppBundleId isCheckKey:true];
            privateKey = [self addApplicationSecretKey:baseAppBundleId isCheckKey:false];
            privateKey = [self addApplicationSecretKey:baseAppBundleId isCheckKey:true];
        }
        completion([privateKey getPublicKey]);
    });
}

+ (void)encryptApplicationSecret:(NSData * _Nonnull)secret baseAppBundleId:(NSString * _Nonnull)baseAppBundleId completion:(void (^)(NSData * _Nullable, NSData * _Nullable))completion {
    dispatch_async([self encryptionQueue], ^{
        LocalPrivateKey *privateKey = [self getApplicationSecretKey:baseAppBundleId isCheckKey:false];
        if (privateKey == nil) {
            [self removeApplicationSecretKey:baseAppBundleId isCheckKey:false];
            [self removeApplicationSecretKey:baseAppBundleId isCheckKey:true];
            privateKey = [self addApplicationSecretKey:baseAppBundleId isCheckKey:false];
            privateKey = [self addApplicationSecretKey:baseAppBundleId isCheckKey:true];
        }
        if (privateKey == nil) {
            completion(nil, nil);
            return;
        }
        NSData *result = [privateKey encrypt:secret];
        completion(result, [privateKey getPublicKey]);
    });
}

+ (void)decryptApplicationSecret:(NSData * _Nonnull)secret publicKey:(NSData * _Nonnull)publicKey baseAppBundleId:(NSString * _Nonnull)baseAppBundleId completion:(void (^)(NSData * _Nullable, bool))completion {
    dispatch_async([self encryptionQueue], ^{
        LocalPrivateKey *privateKey = [self getApplicationSecretKey:baseAppBundleId isCheckKey:false];
        if (privateKey == nil) {
            completion(nil, false);
            return;
        }
        if (privateKey == nil) {
            completion(nil, false);
            return;
        }
        NSData *currentPublicKey = [privateKey getPublicKey];
        if (currentPublicKey == nil) {
            completion(nil, false);
            return;
        }
        if (![publicKey isEqualToData:currentPublicKey]) {
            completion(nil, false);
            return;
        }
        bool cancelled = false;
        NSData *result = [privateKey decrypt:secret cancelled:&cancelled];
        completion(result, cancelled);
    });
}

@end
