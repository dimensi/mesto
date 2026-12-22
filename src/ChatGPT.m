#import "ChatGPT.h"
#import "Scan.h"
#import <AppKit/AppKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#import <arpa/inet.h>
#import <poll.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>

// https://developers.openai.com/siwc/token-sharing-open-source/sign-in
// Endpoints from https://auth.openai.com/.well-known/openid-configuration.
// Keep fixed origins, including on refresh. Never follow HTTP redirects with a credential.
static NSString *const issuer = @"https://auth.openai.com";
static NSString *const authorizeURL = @"https://auth.openai.com/api/accounts/authorize";
static NSString *const tokenURL = @"https://auth.openai.com/api/accounts/oauth/token";
static NSString *const revokeURL = @"https://auth.openai.com/api/accounts/oauth/revoke";
static NSString *const jwksURL = @"https://auth.openai.com/.well-known/jwks.json";
static NSString *const resource = @"https://api.openai.com/v1";
static NSString *const scopes = @"openid profile email offline_access resource.invoke chatgpt.tokens.use.direct";
static NSString *const registration = @"dynamic_agent_client";
static NSString *const cancelled = @"Вход отменён.";
static NSString *const keychainError = @"Не удалось открыть запись «Место · ChatGPT» в Связке ключей. Проверьте доступ и повторите в приложении.";
static NSString *const signInAgain = @"Откройте «Место» и войдите в ChatGPT заново.";
static _Atomic(bool) cancelLogin;

void chatPrepareSignIn(void) { atomic_store(&cancelLogin, false); }
void chatCancel(void) { atomic_store(&cancelLogin, true); }

static BOOL fail(NSString **error, NSString *why) {
    if (error) *error = why;
    return NO;
}
static NSString *string(id obj) {
    return [obj isKindOfClass:NSString.class] && [obj length] ? obj : nil;
}
static NSDictionary *dictionary(id obj) {
    return [obj isKindOfClass:NSDictionary.class] ? obj : nil;
}
static NSDictionary *decode(NSData *data) {
    return data.length ? dictionary([NSJSONSerialization JSONObjectWithData:data options:0 error:nil]) : nil;
}
static BOOL isNumber(id value) {
    return [value isKindOfClass:NSNumber.class] &&
        CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID() && isfinite([value doubleValue]);
}
static BOOL validField(NSString *value) {
    if (!string(value) || value.length > 32768) return NO;
    return [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound &&
           [value rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location == NSNotFound;
}
static NSString *url64(NSData *data) {
    NSString *text = [data base64EncodedStringWithOptions:0];
    return [[[text stringByReplacingOccurrencesOfString:@"+" withString:@"-"]
              stringByReplacingOccurrencesOfString:@"/" withString:@"_"]
              stringByReplacingOccurrencesOfString:@"=" withString:@""];
}
static NSData *un64(NSString *text) {
    if (!validField(text) || text.length % 4 == 1) return nil;
    NSString *b64 = [[text stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
                     stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    b64 = [b64 stringByPaddingToLength:(b64.length+3)/4*4 withString:@"=" startingAtIndex:0];
    NSData *bytes = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
    return [url64(bytes) isEqual:text] ? bytes : nil;
}
static NSString *randomText(void) {
    uint8_t bytes[32];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof bytes, bytes) != errSecSuccess) return nil;
    return url64([NSData dataWithBytes:bytes length:sizeof bytes]);
}
static NSString *challenge(NSString *verifier) {
    uint8_t hash[CC_SHA256_DIGEST_LENGTH];
    NSData *bytes = [verifier dataUsingEncoding:NSASCIIStringEncoding];
    CC_SHA256(bytes.bytes, (CC_LONG)bytes.length, hash);
    return url64([NSData dataWithBytes:hash length:sizeof hash]);
}
static NSString *form(NSDictionary *args) {
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    NSMutableArray *pairs = [NSMutableArray array];
    for (NSString *key in args) {
        NSString *value = [args[key] stringByAddingPercentEncodingWithAllowedCharacters:allowed];
        [pairs addObject:[NSString stringWithFormat:@"%@=%@", key, value]];
    }
    return [pairs componentsJoinedByString:@"&"];
}

#pragma mark - One credential record, shared by the GUI and the daily LaunchAgent

// A distinct file descriptor per operation holds the lock across read, refresh
// and replacement, including across processes. This file never contains credentials.
static id withLock(NSString **error, BOOL signingIn, id (^work)(NSString **)) {
    if (error) *error = nil;
    NSString *directory = storePath();
    NSString *path = [directory stringByAppendingPathComponent:@".chatgpt.lock"];
    if (![NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES
           attributes:@{NSFilePosixPermissions:@0700} error:nil]) {
        fail(error, @"Не удалось открыть папку «Место».");
        return nil;
    }
    int fd = open(path.fileSystemRepresentation, O_RDWR|O_CREAT|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK, 0600);
    struct stat st;
    BOOL safe = fd >= 0 && fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == getuid() && st.st_nlink == 1;
    BOOL acquired = NO;
    if (safe) {
        for (unsigned n = 0; n < 200; ++n) {
            if (signingIn && atomic_load(&cancelLogin)) break;
            if (flock(fd, LOCK_EX|LOCK_NB) == 0) { acquired = YES; break; }
            if (errno != EWOULDBLOCK && errno != EINTR) break;
            usleep(100000);
        }
    }
    id result = nil;
    if (acquired) result = work(error);
    else fail(error, signingIn && atomic_load(&cancelLogin) ? cancelled :
             @"Не удалось открыть сеанс ChatGPT. Завершите вход в другом окне и повторите.");
    if (fd >= 0) close(fd);
    return result;
}

#ifndef MESTO_AUTH_TEST
static NSMutableDictionary *itemQuery(void) {
    return [@{(__bridge id)kSecClass:(__bridge id)kSecClassGenericPassword,
              (__bridge id)kSecAttrAccount:@"subscription-v1",
              (__bridge id)kSecAttrService:@"local.mesto.diskreport.chatgpt"} mutableCopy];
}

NSString *chatAccountLabel(void) {
    NSMutableDictionary *q = itemQuery();
    q[(__bridge id)kSecReturnAttributes] = @YES;
    // Ad-hoc signed macOS builds use the local file-based login keychain.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    q[(__bridge id)kSecUseAuthenticationUI] = (__bridge id)kSecUseAuthenticationUIFail;
#pragma clang diagnostic pop
    CFTypeRef answer = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)q, &answer);
    NSDictionary *attrs = CFBridgingRelease(answer);
    NSString *label = string(attrs[(__bridge id)kSecAttrComment]);
    return status == errSecSuccess && [label hasPrefix:@"Аккаунт "] ? label : nil;
}

static BOOL dailyJob(void) {
    return [NSProcessInfo.processInfo.arguments containsObject:@"--daily"];
}
static NSDictionary *readRecord(void) {
    NSMutableDictionary *q = itemQuery();
    q[(__bridge id)kSecReturnData] = @YES;
    if (dailyJob()) {
        // A LaunchAgent must never present an unlock or access prompt. The legacy
        // login keychain controls prompts per process, including for SecItemUpdate.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        if (SecKeychainSetUserInteractionAllowed(false) != errSecSuccess) return nil;
#pragma clang diagnostic pop
    }
    CFTypeRef answer = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)q, &answer);
    NSData *data = CFBridgingRelease(answer);
    if (status == errSecItemNotFound) return @{};
    if (status != errSecSuccess) return nil;
    NSDictionary *record = decode(data);
    return string(record[@"host"]) ? record : nil;
}
static BOOL writeRecord(NSDictionary *record) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:record options:0 error:nil];
    if (!data) return NO;
    NSMutableDictionary *q = itemQuery();
    NSDictionary *values = @{(__bridge id)kSecValueData:data,
                             (__bridge id)kSecAttrLabel:@"Место · ChatGPT",
                             (__bridge id)kSecAttrComment:record[@"active"] ?: @"inactive"};
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)q, (__bridge CFDictionaryRef)values);
    if (status == errSecItemNotFound) {
        [q addEntriesFromDictionary:values];
        status = SecItemAdd((__bridge CFDictionaryRef)q, NULL);
    }
    return status == errSecSuccess;
}
#else
static NSDictionary *readRecord(void);
static BOOL writeRecord(NSDictionary *);
#endif

BOOL chatConnected(void) { return chatAccountLabel() != nil; }

#pragma mark - HTTPS, no persistence, redirects, cookies or authentication dialogs

@interface MestoAuthTransport : NSObject <NSURLSessionTaskDelegate>
@end
@implementation MestoAuthTransport
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSURLRequest *))completionHandler {
    completionHandler(nil);
}
@end

#ifndef MESTO_AUTH_TEST
static NSDictionary *request(NSString *url, NSDictionary *fields, NSInteger *http, BOOL cancellable) {
    *http = 0;
    if (cancellable && atomic_load(&cancelLogin)) return nil;
    BOOL revoking = [url isEqual:revokeURL];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    if (fields) {
        req.HTTPMethod = @"POST";
        [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
        req.HTTPBody = [form(fields) dataUsingEncoding:NSUTF8StringEncoding];
    }
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.HTTPShouldSetCookies = NO;
    config.HTTPCookieStorage = nil;
    config.URLCredentialStorage = nil;
    config.URLCache = nil;
    config.timeoutIntervalForRequest = revoking ? 4 : 12;
    config.timeoutIntervalForResource = revoking ? 5 : 16;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config delegate:[MestoAuthTransport new] delegateQueue:nil];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSInteger status = 0;
    __block NSDictionary *json;
    NSURLSessionTask *task = [session dataTaskWithRequest:req completionHandler:
        ^(NSData *data, NSURLResponse *response, NSError *err) {
            if (!err && [response isKindOfClass:NSHTTPURLResponse.class] && [response.URL isEqual:req.URL]) {
                status = ((NSHTTPURLResponse *)response).statusCode;
                if (data.length <= 512 * 1024) json = decode(data);
            }
            dispatch_semaphore_signal(done);
        }];
    [task resume];
    while (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 100*NSEC_PER_MSEC))) {
        if (cancellable && atomic_load(&cancelLogin) && task.state != NSURLSessionTaskStateCompleted) {
            [session invalidateAndCancel];
            return nil;
        }
    }
    [session finishTasksAndInvalidate];
    *http = status;
    return json;
}
#else
static NSDictionary *request(NSString *, NSDictionary *, NSInteger *, BOOL);
#endif

#pragma mark - Verify the OIDC ID token with Apple's RSA implementation

// SecKeyCreateWithData expects a PKCS#1 public key (sequence of n and e).
static NSData *der(uint8_t tag, NSData *value) {
    NSUInteger length = value.length;
    if (!length || length > UINT16_MAX) return nil;
    uint8_t header[] = {tag, length < 128 ? (uint8_t)length : (length < 256 ? 0x81 : 0x82),
                        (uint8_t)(length < 256 ? length : length >> 8), (uint8_t)length};
    NSMutableData *result = [NSMutableData dataWithBytes:header length:length < 128 ? 2 : length < 256 ? 3 : 4];
    [result appendData:value];
    return result;
}
static NSData *derInteger(NSData *bytes) {
    BOOL needsSignOctet = (((const uint8_t *)bytes.bytes)[0] & 0x80) != 0;
    NSMutableData *positive = [NSMutableData dataWithLength:needsSignOctet ? 1 : 0];
    [positive appendData:bytes];
    return der(0x02, positive);
}
static BOOL signedByKey(NSDictionary *jwk, NSData *message, NSData *signature) {
    if (![jwk[@"kty"] isEqual:@"RSA"] || (jwk[@"use"] && ![jwk[@"use"] isEqual:@"sig"]) ||
        (jwk[@"alg"] && ![jwk[@"alg"] isEqual:@"RS256"])) return NO;
    NSData *n = un64(jwk[@"n"]), *e = un64(jwk[@"e"]);
    if (n.length < 256 || n.length > 1024 || signature.length != n.length || !e.length || e.length > 4) return NO;
    const uint8_t *nb = n.bytes, *eb = e.bytes;
    if (!(nb[0] & 0x80) || !(nb[n.length-1] & 1) || !eb[0] || !(eb[e.length-1] & 1) || (e.length == 1 && eb[0] < 3)) return NO;
    NSMutableData *sequence = [derInteger(n) mutableCopy];
    [sequence appendData:derInteger(e)];
    NSDictionary *attrs = @{(__bridge id)kSecAttrKeyType:(__bridge id)kSecAttrKeyTypeRSA,
                            (__bridge id)kSecAttrKeyClass:(__bridge id)kSecAttrKeyClassPublic};
    SecKeyRef key = SecKeyCreateWithData((__bridge CFDataRef)der(0x30, sequence), (__bridge CFDictionaryRef)attrs, NULL);
    if (!key) return NO;
    BOOL ok = SecKeyVerifySignature(key, kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA256,
                                   (__bridge CFDataRef)message, (__bridge CFDataRef)signature, NULL);
    CFRelease(key);
    return ok;
}
static NSString *verifiedSubject(NSString *jwt, NSString *client, NSString *nonce, NSDictionary *jwks) {
    if (!validField(jwt) || !validField(client) || !validField(nonce)) return nil;
    NSArray *parts = [jwt componentsSeparatedByString:@"."];
    if (parts.count != 3 || ![jwks[@"keys"] isKindOfClass:NSArray.class]) return nil;
    NSDictionary *header = decode(un64(parts[0]));
    NSString *kid = string(header[@"kid"]);
    if (![header[@"alg"] isEqual:@"RS256"] || !kid || header[@"crit"] || header[@"b64"]) return nil;
    NSString *message = [NSString stringWithFormat:@"%@.%@", parts[0], parts[1]];
    NSData *signature = un64(parts[2]);
    NSDictionary *key = nil;
    for (id item in jwks[@"keys"]) {
        if ([dictionary(item)[@"kid"] isEqual:kid]) {
            if (key) return nil;
            key = item;
        }
    }
    if (!signedByKey(key, [message dataUsingEncoding:NSASCIIStringEncoding], signature)) return nil;
    NSDictionary *claims = decode(un64(parts[1]));
    id aud = claims[@"aud"];
    BOOL audienceOK = [aud isEqual:client] || ([aud isKindOfClass:NSArray.class] && [aud containsObject:client] &&
                     ([aud count] == 1 || [claims[@"azp"] isEqual:client]));
    double now = NSDate.date.timeIntervalSince1970;
    if (![claims[@"iss"] isEqual:issuer] || !audienceOK ||
        (claims[@"azp"] && ![claims[@"azp"] isEqual:client]) || ![claims[@"nonce"] isEqual:nonce] ||
        !isNumber(claims[@"exp"]) || [claims[@"exp"] doubleValue] <= now ||
        !isNumber(claims[@"iat"]) || [claims[@"iat"] doubleValue] > now + 60 ||
        (claims[@"nbf"] && (!isNumber(claims[@"nbf"]) || [claims[@"nbf"] doubleValue] > now + 60)) ||
        !validField(claims[@"sub"])) return nil;
    return claims[@"sub"];
}

#pragma mark - IPv4 loopback, one pending login, strict callback

static int listenLocal(NSString **authority) {
    int fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (fd < 0) return -1;
    struct sockaddr_in address = {.sin_len = sizeof address, .sin_family = AF_INET,
                                  .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t size = sizeof address;
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) || fcntl(fd, F_SETFL, O_NONBLOCK) ||
        bind(fd, (struct sockaddr *)&address, size) || getsockname(fd, (struct sockaddr *)&address, &size) ||
        listen(fd, 8)) {
        close(fd);
        return -1;
    }
    *authority = [NSString stringWithFormat:@"127.0.0.1:%u", ntohs(address.sin_port)];
    return fd;
}

// Ignore unsolicited requests, invalid state and browser prefetch. An authenticated
// error or an incomplete callback ends this attempt without exchanging anything.
static NSDictionary *parseCallback(NSString *http, NSString *authority, NSString *state) {
    NSRange end = [http rangeOfString:@"\r\n\r\n"];
    if (!http || end.location == NSNotFound || NSMaxRange(end) != http.length || !validField(state)) return nil;
    NSArray *lines = [[http substringToIndex:end.location] componentsSeparatedByString:@"\r\n"];
    NSArray *requestLine = [lines.firstObject componentsSeparatedByString:@" "];
    if (requestLine.count != 3 || ![requestLine[0] isEqual:@"GET"] || ![requestLine[2] isEqual:@"HTTP/1.1"]) return nil;
    NSString *path = requestLine[1];
    if (![path hasPrefix:@"/auth/callback?"] || [path containsString:@"#"] || !validField(path)) return nil;
    BOOL hostFound = NO;
    for (NSUInteger i = 1; i < lines.count; i++) {
        NSString *line = lines[i];
        NSRange colon = [line rangeOfString:@":"];
        if (!colon.location || colon.location == NSNotFound || [line hasPrefix:@" "] || [line hasPrefix:@"\t"]) return nil;
        NSString *name = [line substringToIndex:colon.location].lowercaseString;
        if (!validField(name) || [name isEqual:@"transfer-encoding"]) return nil;
        NSString *value = [[line substringFromIndex:NSMaxRange(colon)]
                           stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if ([name isEqual:@"content-length"] && ![value isEqual:@"0"]) return nil;
        if ([name isEqual:@"host"]) {
            if (hostFound || ![value isEqual:authority]) return nil;
            hostFound = YES;
        }
    }
    if (!hostFound) return nil;
    NSString *query = [path substringFromIndex:@"/auth/callback?".length];
    NSMutableDictionary *args = [NSMutableDictionary dictionary];
    for (NSString *pair in [query componentsSeparatedByString:@"&"]) {
        NSRange sep = [pair rangeOfString:@"="];
        if (!sep.location || sep.location == NSNotFound) return nil;
        NSString *name = [pair substringToIndex:sep.location].stringByRemovingPercentEncoding;
        NSString *value = [[[pair substringFromIndex:NSMaxRange(sep)] stringByReplacingOccurrencesOfString:@"+" withString:@" "]
                           stringByRemovingPercentEncoding];
        if (!validField(name) || !value || args[name]) return nil;
        args[name] = value;
    }
    if (![args[@"state"] isEqual:state] || (args[@"iss"] && ![args[@"iss"] isEqual:issuer])) return nil;
    if (args[@"error"]) return @{@"error":@"rejected"};
    if (!validField(args[@"code"]) || (args[@"client_id"] && !validField(args[@"client_id"])))
        return @{@"error":@"incomplete"};
    return args;
}
static double uptime(void) { return NSProcessInfo.processInfo.systemUptime; }
static BOOL readable(int fd, double deadline) {
    struct pollfd pending = {.fd = fd, .events = POLLIN};
    while (!atomic_load(&cancelLogin) && uptime() < deadline) {
        int n = poll(&pending, 1, 120);
        if (n > 0) return (pending.revents & POLLIN) != 0;
        if (n < 0 && errno != EINTR) break;
    }
    return NO;
}
static NSDictionary *waitForCallback(int server, NSString *authority, NSString *state, double seconds) {
    double deadline = uptime() + seconds;
    while (readable(server, deadline)) @autoreleasepool {
        struct sockaddr_in peer = {0};
        socklen_t length = sizeof peer;
        int fd = accept(server, (struct sockaddr *)&peer, &length);
        if (fd < 0) continue;
        int yes = 1;
        if (peer.sin_family != AF_INET || peer.sin_addr.s_addr != htonl(INADDR_LOOPBACK) ||
            fcntl(fd, F_SETFD, FD_CLOEXEC) || fcntl(fd, F_SETFL, O_NONBLOCK) ||
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes)) {
            close(fd);
            continue;
        }
        double until = MIN(deadline, uptime() + 2);
        char bytes[16384];
        size_t used = 0;
        while (used < sizeof bytes && readable(fd, until)) {
            ssize_t n = recv(fd, bytes + used, sizeof bytes - used, 0);
            if (n <= 0) break;
            used += n;
            if (memmem(bytes, used, "\r\n\r\n", 4)) break;
        }
        NSString *raw = [[NSString alloc] initWithBytes:bytes length:used encoding:NSISOLatin1StringEncoding];
        NSDictionary *result = parseCallback(raw, authority, state);
        NSString *status = result ? @"200 OK" : @"400 Bad Request";
        NSString *body = result ? @"Ответ получен. Вернитесь в «Место», чтобы проверить результат входа."
                                : @"Ссылка недействительна. Вернитесь в «Место».";
        NSString *page = [NSString stringWithFormat:
            @"HTTP/1.1 %@\r\nConnection: close\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n"
            @"Content-Security-Policy: default-src 'none'; frame-ancestors 'none'\r\n"
            @"Content-Type: text/plain; charset=utf-8\r\nX-Content-Type-Options: nosniff\r\n\r\n%@",status,body];
        NSData *payload = [page dataUsingEncoding:NSUTF8StringEncoding];
        send(fd, payload.bytes, payload.length, 0);
        close(fd);
        if (result) return result;
    }
    return nil;
}

#pragma mark - Profiles

// The single Keychain item contains a stable host identifier and profiles keyed
// by a non-identifying local label. Only one profile can have live tokens.
// Never compare accounts by email, or ship account information in a report.
static NSString *accountName(NSUInteger index) {
    return [NSString stringWithFormat:@"Аккаунт %lu", (unsigned long)(index + 1)];
}
#ifndef MESTO_AUTH_TEST
static NSInteger chooseAccount(NSArray *accounts) {
    if (accounts.count == 0) return 0;
    __block NSInteger choice = -1;
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (atomic_load(&cancelLogin)) return;
        NSAlert *alert = [NSAlert new];
        alert.messageText = @"Войти в ChatGPT";
        alert.informativeText = @"Выберите прежнюю регистрацию или добавьте другой аккаунт или рабочее пространство.";
        NSPopUpButton *picker = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 320, 28) pullsDown:NO];
        for (NSUInteger i = 0; i < accounts.count; ++i) [picker addItemWithTitle:accountName(i)];
        [picker addItemWithTitle:@"Добавить другой аккаунт"];
        [picker selectItemAtIndex:0];
        alert.accessoryView = picker;
        [alert addButtonWithTitle:@"Продолжить"];
        [alert addButtonWithTitle:@"Отмена"];
        if (alert.runModal == NSAlertFirstButtonReturn) choice = picker.indexOfSelectedItem;
    });
    return choice;
}
static BOOL openBrowser(NSURL *url) {
    __block BOOL opened = NO;
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (!atomic_load(&cancelLogin)) opened = [NSWorkspace.sharedWorkspace openURL:url];
    });
    return opened;
}
#else
static NSInteger chooseAccount(NSArray *);
static BOOL openBrowser(NSURL *);
#endif

static void clearSession(NSMutableDictionary *record) {
    [record removeObjectsForKeys:@[@"active", @"access", @"refresh", @"expiry", @"client"]];
}
static BOOL revokeSession(NSString *refresh, NSString *client) {
    if (!validField(refresh) || !validField(client)) return NO;
    NSDictionary *fields = @{@"client_id":client, @"token":refresh, @"token_type_hint":@"refresh_token"};
    for (int i = 0; i < 2; ++i) {
        if (i) usleep(450000);
        NSInteger status;
        request(revokeURL, fields, &status, NO);
        if (status == 200) return YES;
        if (status && status < 500) break;
    }
    return NO;
}
static BOOL directGrant(NSDictionary *tokens) {
    NSString *scope = string(tokens[@"scope"]);
    return [[scope componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
            containsObject:@"chatgpt.tokens.use.direct"];
}
static BOOL install(NSMutableDictionary *record, NSString *label, NSString *client,
                    NSDictionary *tokens, BOOL refresh, NSString **error) {
    NSString *access = string(tokens[@"access_token"]);
    NSString *replacement = string(tokens[@"refresh_token"]);
    NSNumber *duration = tokens[@"expires_in"];
    if (!validField(access) || !validField(replacement) || !isNumber(duration) || duration.doubleValue <= 0 ||
        ![string(tokens[@"token_type"]).lowercaseString isEqual:@"bearer"] ||
        ((!refresh || tokens[@"scope"]) && !directGrant(tokens))) {
        return fail(error, @"ChatGPT не подтвердил разрешение на разбор. Повторите вход.");
    }
    record[@"access"] = access;
    record[@"refresh"] = replacement;
    record[@"expiry"] = @(NSDate.date.timeIntervalSince1970 + duration.doubleValue);
    record[@"active"] = label;
    record[@"client"] = client;
    if (writeRecord(record)) return YES;
    if (refresh) revokeSession(replacement, client);
    return fail(error, keychainError);
}

static BOOL login(NSString **error) {
    if (atomic_load(&cancelLogin)) return fail(error, cancelled);
    NSMutableDictionary *record = [readRecord() mutableCopy];
    if (!record) return fail(error, keychainError);
    if (record[@"refresh"] || record[@"active"])
        return fail(error, @"Для смены аккаунта сначала выйдите из ChatGPT в «Месте».");
    if (!record[@"host"]) {
        record[@"host"] = [@"urn:uuid:" stringByAppendingString:NSUUID.UUID.UUIDString.lowercaseString];
        if (!writeRecord(record)) return fail(error, keychainError);
    }
    if (record[@"accounts"] && ![record[@"accounts"] isKindOfClass:NSArray.class])
        return fail(error, keychainError);
    NSMutableArray *accounts = [record[@"accounts"] mutableCopy] ?: [NSMutableArray array];
    NSInteger selected = chooseAccount(accounts);
    if (selected < 0 || (NSUInteger)selected > accounts.count || atomic_load(&cancelLogin))
        return fail(error, cancelled);
    NSUInteger index = (NSUInteger)selected;
    BOOL initial = index == accounts.count;
    NSDictionary *existing = initial ? nil : dictionary(accounts[index]);
    NSString *known = string(existing[@"client"]);
    if (!initial && (!validField(known) || [known isEqual:registration])) return fail(error, keychainError);
    NSString *state = randomText(), *nonce = randomText(), *verifier = randomText();
    if (!state || !nonce || !verifier) return fail(error, @"Не удалось подготовить безопасный вход.");
    NSString *authority = nil;
    int server = listenLocal(&authority);
    if (server < 0) return fail(error, @"Не удалось открыть локальный адрес для входа. Повторите попытку.");
    NSString *redirect = [NSString stringWithFormat:@"http://%@/auth/callback", authority];
    NSMutableDictionary *params = [@{@"client_id":known ?: registration, @"ext_agent_host_id":record[@"host"],
        @"response_type":@"code", @"redirect_uri":redirect, @"scope":scopes, @"resource":resource,
        @"state":state, @"nonce":nonce, @"code_challenge_method":@"S256", @"code_challenge":challenge(verifier)} mutableCopy];
    if (initial) params[@"agent_name_hint"] = @"Место";
    if ([existing[@"consent"] isEqual:@YES]) params[@"prompt"] = @"consent";
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@?%@", authorizeURL, form(params)]];
    BOOL opened = url && openBrowser(url);
    NSDictionary *callback = opened ? waitForCallback(server, authority, state, 240) : nil;
    close(server);
    if (atomic_load(&cancelLogin)) return fail(error, cancelled);
    if (!opened) return fail(error, @"Не удалось открыть браузер для входа.");
    if (!callback) return fail(error, @"Время входа истекло. Повторите вход в ChatGPT.");
    if (callback[@"error"]) return fail(error, @"ChatGPT не подтвердил вход. Данные замера остались на Mac.");
    NSString *issued = string(callback[@"client_id"]);
    if ((!initial && issued && ![issued isEqual:known]) || (initial && !issued) || [issued isEqual:registration])
        return fail(error, @"ChatGPT не подтвердил регистрацию этого аккаунта.");
    NSString *client = known ?: issued;
    if (initial) {
        // Save the newly issued ID even if the code expires or the network fails.
        // It stays an unverified registration until a signed ID token is checked.
        for (NSDictionary *account in accounts) {
            if ([dictionary(account)[@"client"] isEqual:client])
                return fail(error, @"Этот аккаунт уже добавлен. Повторите вход, выбрав прежнюю регистрацию.");
        }
        [accounts addObject:@{@"client":client}];
        record[@"accounts"] = accounts;
        if (!writeRecord(record)) return fail(error, keychainError);
    }
    NSInteger status;
    NSDictionary *tokens = request(tokenURL, @{@"grant_type":@"authorization_code", @"code":callback[@"code"],
        @"client_id":client, @"redirect_uri":redirect, @"code_verifier":verifier, @"resource":resource}, &status, YES);
    BOOL committed = NO;
    @try {
        if (atomic_load(&cancelLogin)) return fail(error, cancelled);
        if (status != 200 || !string(tokens[@"id_token"]))
            return fail(error, @"Не удалось завершить вход в ChatGPT. Проверьте соединение и повторите вход.");
        NSDictionary *jwks = request(jwksURL, nil, &status, YES);
        if (atomic_load(&cancelLogin)) return fail(error, cancelled);
        NSString *subject = status == 200 ? verifiedSubject(tokens[@"id_token"], client, nonce, jwks) : nil;
        if (!subject || (existing[@"sub"] && ![existing[@"sub"] isEqual:subject]))
            return fail(error, @"Не удалось проверить подпись или аккаунт ChatGPT. Вход не выполнен.");
        BOOL allowed = directGrant(tokens);
        accounts[index] = @{@"client":client, @"sub":subject, @"consent":@(!allowed)};
        record[@"accounts"] = accounts;
        if (!allowed) {
            // Keep the verified profile without a usable token. Request consent
            // again only on the next explicit sign-in for this profile.
            if (!writeRecord(record)) return fail(error, keychainError);
            return fail(error, @"Вход подтверждён, но доступ к тарифу не разрешён. Для разбора войдите снова и разрешите использовать тариф ChatGPT.");
        }
        if (atomic_load(&cancelLogin)) return fail(error, cancelled);
        if (!install(record, accountName(index), client, tokens, NO, error)) return NO;
        if (atomic_load(&cancelLogin)) {
            clearSession(record);
            return fail(error, writeRecord(record) ? cancelled : keychainError);
        }
        committed = YES;
        return YES;
    } @finally {
        // The code exchange may already have created a renewable session by
        // the time the user cancels, ID validation fails or a local write fails.
        if (!committed && validField(tokens[@"refresh_token"])) revokeSession(tokens[@"refresh_token"], client);
    }
}

BOOL chatSignIn(NSString **error) {
    return [withLock(error, YES, ^id(NSString **issue) { return @(login(issue)); }) boolValue];
}

BOOL chatSignOut(NSString **error) {
    return [withLock(error, NO, ^id(NSString **issue) {
        NSMutableDictionary *record = [readRecord() mutableCopy];
        if (!record) return @(fail(issue, keychainError));
        if (!record[@"refresh"] && !record[@"active"]) return @YES;
        BOOL confirmed = revokeSession(record[@"refresh"], record[@"client"]);
        clearSession(record);
        if (!writeRecord(record)) return @(fail(issue, keychainError));
        if (!confirmed && issue) *issue = @"Вы вышли на этом Mac. Сервер не подтвердил отзыв сеанса. Отключите «Место» в настройках ChatGPT, в разделе «Безопасность и вход» → «Вход с ChatGPT».";
        return @YES;
    }) boolValue];
}

NSString *chatAccessToken(NSString **error) {
    return withLock(error, NO, ^id(NSString **issue) {
        NSMutableDictionary *record = [readRecord() mutableCopy];
        if (!record) { fail(issue, keychainError); return nil; }
        NSString *client = string(record[@"client"]);
        if (!validField(client) || !validField(record[@"refresh"]) || !string(record[@"active"])) {
            fail(issue, signInAgain);
            return nil;
        }
        if (isNumber(record[@"expiry"]) && [record[@"expiry"] doubleValue] > NSDate.date.timeIntervalSince1970 + 90
            && validField(record[@"access"])) return record[@"access"];
        NSInteger status;
        NSDictionary *tokens = request(tokenURL, @{@"grant_type":@"refresh_token", @"client_id":client,
            @"refresh_token":record[@"refresh"], @"resource":resource}, &status, NO);
        if (status == 200) {
            if (!tokens[@"scope"] || directGrant(tokens))
                return install(record, record[@"active"], client, tokens, YES, issue) ? record[@"access"] : nil;
            revokeSession(tokens[@"refresh_token"], client);
        } else {
            NSString *code = string(tokens[@"error"]) ?: string(dictionary(tokens[@"error"])[@"code"]);
            NSArray *terminal = @[@"invalid_grant", @"invalid_refresh_token", @"token_expired", @"refresh_token_expired",
                                  @"refresh_token_invalidated", @"refresh_token_reused"];
            if ((status != 400 && status != 401) || ![terminal containsObject:code]) {
                fail(issue, @"Не удалось продлить сеанс ChatGPT. Повторите позже, вход сохранён.");
                return nil;
            }
        }
        clearSession(record);
        fail(issue, writeRecord(record) ? signInAgain : keychainError);
        return nil;
    });
}
