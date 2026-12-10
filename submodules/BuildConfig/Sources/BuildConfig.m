#import <BuildConfig/BuildConfig.h>
#import "JerkgramNativeKeyFile.h"

#include <errno.h>
#include <fcntl.h>
#include <sys/file.h>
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
        _apiHash = @(APP_CONFIG_API_HASH);
        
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

static bool fillNativeKeyRandom(uint8_t *bytes, size_t count) {
    // Preserve the pre-existing native random generation fallback.
    if (SecRandomCopyBytes(kSecRandomDefault, count, bytes) != errSecSuccess) {
        arc4random_buf(bytes, count);
    }
    return true;
}

+ (DeviceSpecificEncryptionParameters * _Nullable)deviceSpecificEncryptionParameters:(NSString * _Nonnull)rootPath baseAppBundleId:(NSString * _Nonnull)baseAppBundleId {
    (void)baseAppBundleId;
    NSError *error = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:rootPath withIntermediateDirectories:YES attributes:nil error:&error]) {
        return nil;
    }
    uint8_t bytes[48];
    if (!JerkgramLoadNativeKeyFile(rootPath.fileSystemRepresentation, bytes, fillNativeKeyRandom)) {
        // Never rotate or overwrite an inaccessible native owner.
        NSLog(@"Native database key unavailable; existing storage preserved");
        return nil;
    }
    NSData *key = [NSData dataWithBytes:bytes length:32];
    NSData *salt = [NSData dataWithBytes:bytes + 32 length:16];
    return [[DeviceSpecificEncryptionParameters alloc] initWithKey:key salt:salt];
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


static NSString *JerkgramDiagnosticsDirectory(NSString *sharedContainerPath) {
    // Diagnostics can run before the native database key exists. Keep their
    // independent owner outside telegram-data so logging cannot provision it.
    return [sharedContainerPath stringByAppendingPathComponent:@"jerkgram-extension-diagnostics"];
}

static NSString *JerkgramResolvedDiagnosticsGroup(void) {
    NSMutableArray<NSURL *> *profileURLs = [[NSMutableArray alloc] init];
    NSURL *bundleURL = NSBundle.mainBundle.bundleURL;
    [profileURLs addObject:[bundleURL URLByAppendingPathComponent:@"embedded.mobileprovision"]];
    NSURL *containingApp = bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent;
    if ([containingApp.pathExtension isEqualToString:@"app"]) {
        [profileURLs addObject:[containingApp URLByAppendingPathComponent:@"embedded.mobileprovision"]];
    }
    for (NSURL *profileURL in profileURLs) {
        NSData *data = [NSData dataWithContentsOfURL:profileURL];
        if (data == nil) {
            continue;
        }
        NSString *text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
        NSRange start = [text rangeOfString:@"<plist"];
        NSRange end = [text rangeOfString:@"</plist>" options:NSBackwardsSearch];
        if (start.location == NSNotFound || end.location == NSNotFound || start.location >= end.location) {
            continue;
        }
        NSRange range = NSMakeRange(start.location, NSMaxRange(end) - start.location);
        NSData *plistData = [[text substringWithRange:range] dataUsingEncoding:NSUTF8StringEncoding];
        id root = [NSPropertyListSerialization propertyListWithData:plistData options:0 format:nil error:nil];
        id entitlements = [root isKindOfClass:NSDictionary.class] ? root[@"Entitlements"] : nil;
        id rawGroups = [entitlements isKindOfClass:NSDictionary.class] ? entitlements[@"com.apple.security.application-groups"] : nil;
        if (![rawGroups isKindOfClass:NSArray.class]) continue;
        NSMutableArray<NSString *> *groups = [[NSMutableArray alloc] init];
        for (id value in rawGroups) {
            if ([value isKindOfClass:NSString.class] && [value length] > 0) [groups addObject:value];
        }
        NSString *fallback = [@"group." stringByAppendingString:NSBundle.mainBundle.bundleIdentifier ?: @""];
        if ([groups containsObject:fallback]) {
            return fallback;
        }
        NSArray<NSString *> *roleOne = [groups filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *value, NSDictionary *_) {
            return [value hasSuffix:@".1"];
        }]];
        if (roleOne.count == 1) {
            return roleOne.firstObject;
        }
        if (groups.count == 1) {
            return groups.firstObject;
        }
    }
    return [@"group." stringByAppendingString:NSBundle.mainBundle.bundleIdentifier ?: @""];
}

static NSString *JerkgramKnownDiagnosticString(id value, NSArray<NSString *> *allowed) {
    return [value isKindOfClass:NSString.class] && [allowed containsObject:value] ? value : @"unknown";
}

static NSDictionary *JerkgramCategoricalExtensionRecord(NSDictionary *record) {
    NSString *process = JerkgramKnownDiagnosticString(record[@"process"], @[@"app", @"broadcast", @"notificationContent", @"notificationService", @"share", @"widget", @"siri"]);
    NSString *stage = JerkgramKnownDiagnosticString(record[@"stage"], @[@"account", @"broadcastCoordination", @"container", @"encryption", @"profile", @"root"]);
    NSString *detail = JerkgramKnownDiagnosticString(record[@"detail"], @[@"account metadata owner initialized", @"account-backed implementation initialization", @"containerURL resolved", @"coordination selector ready", @"encryption parameters ready", @"selected app-group identifier", @"telegram-data root ready"]);
    NSString *classification = JerkgramKnownDiagnosticString(record[@"containerClass"], @[@"missing", @"shared", @"processLocal", @"other"]);
    if ([classification isEqualToString:@"unknown"] && [record[@"sharedContainerPath"] isKindOfClass:NSString.class]) {
        classification = [BuildConfig jerkgramExtensionContainerClassificationForPath:record[@"sharedContainerPath"]];
    }
    id group = record[@"groupPresent"];
    BOOL groupPresent = [group isKindOfClass:NSNumber.class] ? [group boolValue] :
        ([record[@"appGroupIdentifier"] isKindOfClass:NSString.class] && [record[@"appGroupIdentifier"] length] != 0);
    return @{@"schemaVersion": @2, @"process": process, @"stage": stage, @"groupPresent": @(groupPresent),
        @"containerClass": classification, @"detail": detail};
}

@implementation BuildConfig (JerkgramExtensionDiagnostics)

+ (void)jerkgramRecordExtensionDiagnosticWithProcess:(NSString *)process
    stage:(NSString *)stage
    appGroupIdentifier:(NSString *)appGroupIdentifier
    sharedContainerPath:(NSString *)sharedContainerPath
    detail:(NSString *)detail {
    NSDictionary *record = JerkgramCategoricalExtensionRecord(@{
        @"process": process ?: @"unknown", @"stage": stage ?: @"unknown",
        @"groupPresent": @(appGroupIdentifier.length != 0),
        @"containerClass": [self jerkgramExtensionContainerClassificationForPath:sharedContainerPath],
        @"detail": detail ?: @"unknown"
    });
    NSLog(@"[JerkgramExtension] %@ %@ container=%@", record[@"process"], record[@"stage"], record[@"containerClass"]);
    if (sharedContainerPath.length == 0) return;
    // Owned bounded diagnostics only. The group/path is required to locate
    // the local owner, never copied to a diagnostic value or external report.
    NSString *directory = JerkgramDiagnosticsDirectory(sharedContainerPath);
    NSFileManager *manager = NSFileManager.defaultManager;
    [manager createDirectoryAtPath:directory withIntermediateDirectories:YES
        attributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication} error:nil];
    NSURL *directoryURL = [NSURL fileURLWithPath:directory isDirectory:YES];
    [directoryURL setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    NSData *json = [NSJSONSerialization dataWithJSONObject:record options:NSJSONWritingSortedKeys error:nil];
    NSString *name = [record[@"process"] stringByAppendingPathExtension:@"json"];
    NSURL *fileURL = [directoryURL URLByAppendingPathComponent:name];
    [json writeToURL:fileURL options:(NSDataWritingAtomic | NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication) error:nil];
    [fileURL setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
}

+ (NSString *)jerkgramExtensionDiagnosticsReport {
    NSString *group = JerkgramResolvedDiagnosticsGroup();
    NSURL *container = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group];
    if (container == nil) return @"{\"schemaVersion\":2,\"error\":\"shared-container-unavailable\"}";
    NSURL *directory = [NSURL fileURLWithPath:JerkgramDiagnosticsDirectory(container.path) isDirectory:YES];
    NSURL *legacyDirectory = [container URLByAppendingPathComponent:@"telegram-data/jerkgram-extension-diagnostics" isDirectory:YES];
    NSMutableArray *records = [[NSMutableArray alloc] init];
    // Read only the known finite per-role files. Sanitize older schema-1
    // records rather than exposing historic group/path/detail values.
    for (NSString *role in @[@"app", @"broadcast", @"notificationContent", @"notificationService", @"share", @"widget", @"siri"]) {
        // Prefer a current receipt. Fall back to the old location per role
        // without moving, deleting, or modifying legacy files.
        for (NSURL *owner in @[directory, legacyDirectory]) {
            NSDictionary *ownerValues = [owner resourceValuesForKeys:@[NSURLIsDirectoryKey, NSURLIsSymbolicLinkKey] error:nil];
            if (![ownerValues[NSURLIsDirectoryKey] boolValue] || [ownerValues[NSURLIsSymbolicLinkKey] boolValue]) continue;
            NSURL *url = [owner URLByAppendingPathComponent:[role stringByAppendingPathExtension:@"json"]];
            NSDictionary *values = [url resourceValuesForKeys:@[NSURLIsRegularFileKey, NSURLIsSymbolicLinkKey, NSURLFileSizeKey] error:nil];
            if (![values[NSURLIsRegularFileKey] boolValue] || [values[NSURLIsSymbolicLinkKey] boolValue] || [values[NSURLFileSizeKey] unsignedLongLongValue] > 8192) continue;
            NSData *data = [NSData dataWithContentsOfURL:url];
            if (data.length == 0 || data.length > 8192) continue;
            id raw = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([raw isKindOfClass:NSDictionary.class]) {
                [records addObject:JerkgramCategoricalExtensionRecord(raw)];
                break;
            }
        }
    }
    NSDictionary *report = @{@"schemaVersion": @2, @"containerClass": [self jerkgramExtensionContainerClassificationForPath:container.path], @"records": records};
    NSData *json = [NSJSONSerialization dataWithJSONObject:report options:(NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys) error:nil];
    return [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] ?: @"{}";
}


+ (NSString *)jerkgramExtensionContainerClassificationForPath:(NSString *)path {
    if (path.length == 0) {
        return @"missing";
    }
    if ([path containsString:@"/Containers/Shared/AppGroup/"]) {
        return @"shared";
    }
    if ([path hasSuffix:@"/Documents/AppGroup"] || [path containsString:@"/Documents/AppGroup/"]) {
        return @"processLocal";
    }
    return @"other";
}

+ (NSString *)jerkgramExtensionBoundarySummaryWithProcess:(NSString *)process
    stage:(NSString *)stage
    path:(NSString *)path {
    NSString *classification = [self jerkgramExtensionContainerClassificationForPath:path];
    NSString *safeProcess = process.length == 0 ? @"extension" : process;
    NSString *safeStage = stage.length == 0 ? @"unknown" : stage;
    return [NSString stringWithFormat:
        @"Jerkgram %@: %@ failed (container=%@). Open the main app once, then retry. If this remains processLocal, the signer isolated the App Group.",
        safeProcess, safeStage, classification];
}

@end
