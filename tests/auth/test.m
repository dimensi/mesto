// In-memory HTTP, browser and keychain doubles; only loopback sockets are used.
#define MESTO_AUTH_TEST 1
#import "../../src/ChatGPT.m"
#import <assert.h>

static NSString *sandbox;
NSString *storePath(void) { return sandbox; }
static NSDictionary *record = nil, *params, *jwks;
static NSString *mode = @"", *idForCallback = @"oaiapp_test1", *subject = @"first-user";
static SecKeyRef privateKey;
static NSInteger choice;
static unsigned browsers, exchanges, refreshes, revocations;
NSString *chatAccountLabel(void) { return record[@"active"]; }
static NSDictionary *readRecord(void) { return record ?: @{}; }
static BOOL writeRecord(NSDictionary *newRecord) {
    if ([mode isEqual:@"noWrite"] && newRecord[@"refresh"]) return NO;
    record = decode([NSJSONSerialization dataWithJSONObject:newRecord options:0 error:nil]);
    if ([mode isEqual:@"cancelAtWrite"] && newRecord[@"refresh"]) chatCancel();
    return YES;
}
static NSInteger chooseAccount(NSArray *accounts) { assert(choice <= (NSInteger)accounts.count);return choice; }
static NSString *encode(NSDictionary *json) {
    return url64([NSJSONSerialization dataWithJSONObject:json options:0 error:nil]);
}
static NSDictionary *claims(NSString *nonce, NSString *client) {
    return @{@"sub":subject, @"iss":issuer, @"aud":client, @"exp":@(NSDate.date.timeIntervalSince1970 + 90),
             @"nonce":nonce, @"iat":@(NSDate.date.timeIntervalSince1970)};
}
static NSString *signedID(NSDictionary *data, NSString *alg) {
    NSString *unsignedPart = [NSString stringWithFormat:@"%@.%@", encode(@{@"alg":alg, @"kid":@"test"}), encode(data)];
    NSData *signature = CFBridgingRelease(SecKeyCreateSignature(privateKey, kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA256,
                                        (__bridge CFDataRef)[unsignedPart dataUsingEncoding:NSASCIIStringEncoding], NULL));
    return [unsignedPart stringByAppendingFormat:@".%@", url64(signature)];
}
static void testKeys(void) {
    NSDictionary *settings = @{(__bridge id)kSecAttrKeyType:(__bridge id)kSecAttrKeyTypeRSA,
                               (__bridge id)kSecAttrKeySizeInBits:@2048, (__bridge id)kSecAttrIsPermanent:@NO};
    privateKey = SecKeyCreateRandomKey((__bridge CFDictionaryRef)settings,NULL);
    assert(privateKey);
    SecKeyRef publicKey = SecKeyCopyPublicKey(privateKey);
    NSData *rsa = CFBridgingRelease(SecKeyCopyExternalRepresentation(publicKey, NULL));
    CFRelease(publicKey);
    // Security emits a 2048-bit public key with exponent 65537 as PKCS#1 DER.
    assert(rsa.length == 270);
    NSString *n = url64([rsa subdataWithRange:NSMakeRange(9, 256)]);
    jwks = @{@"keys":@[@{@"kid":@"test",@"alg":@"RS256",@"n":n,@"e":@"AQAB",@"kty":@"RSA",@"use":@"sig"}]};
    NSDictionary *valid = claims(@"nonce", @"client");
    NSString *jwt = signedID(valid, @"RS256");
    assert([verifiedSubject(jwt, @"client", @"nonce", jwks) isEqual:subject]);
    assert(!verifiedSubject(jwt, @"other", @"nonce", jwks));
    assert(!verifiedSubject(jwt, @"client", @"bad", jwks));
    assert(!verifiedSubject(jwt, @"client", @"nonce", @{}));
    assert(!verifiedSubject([jwt stringByAppendingString:@"x"], @"client", @"nonce", jwks));
    assert(!verifiedSubject(signedID(valid, @"none"), @"client", @"nonce", jwks));
    for (NSDictionary *change in @[@{@"exp":@42}, @{@"iss":@"evil"}, @{@"sub":@[]}, @{@"iat":@NO},
                                   @{@"nbf":@9999999999}, @{@"azp":@"evil"}, @{@"aud":@[@"client",@"evil"]}]) {
        NSMutableDictionary *invalid = [valid mutableCopy];
        [invalid addEntriesFromDictionary:change];
        assert(!verifiedSubject(signedID(invalid, @"RS256"), @"client", @"nonce", jwks));
    }
    assert([challenge(@"dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") isEqual:@"E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"]);
    assert([form(@{@"q":@"+&:/? %"}) isEqual:@"q=%2B%26%3A%2F%3F%20%25"]);
    __block BOOL redirectBlocked = NO;
    [[MestoAuthTransport new] URLSession:(NSURLSession *)NSNull.null task:(NSURLSessionTask *)NSNull.null
             willPerformHTTPRedirection:(NSHTTPURLResponse *)NSNull.null newRequest:(NSURLRequest *)NSNull.null
             completionHandler:^(NSURLRequest *next) { redirectBlocked = !next; }];
    assert(redirectBlocked);
}
static NSString *get(NSString *host, NSString *query) {
    return [NSString stringWithFormat:@"GET /auth/callback?%@ HTTP/1.1\r\nHost: %@\r\n\r\n",query,host];
}
static void testCallbacks(void) {
    NSString *host = @"127.0.0.1:9900", *state=@"expect";
    NSDictionary *valid = parseCallback(get(host, @"state=expect&code=test%2Bvalue&client_id=q"), host, state);
    assert([valid[@"code"] isEqual:@"test+value"]);
    assert(parseCallback(get(host, @"state=expect&error=access_denied"), host, state)[@"error"]);
    assert(parseCallback(get(host, @"state=expect"), host, state)[@"error"]);
    for (NSString *bad in @[get(host,@"state=bad&code=x"),get(host,@"state=expect&state=expect&code=x"),
                           get(host,@"code=x"),get(host,@"state=expect&code=a&c%6Fde=b"),get(host,@"state=expect&code=%zz"),
                           get(@"localhost:9900",@"state=expect&code=x"),get(host,@"state=expect&iss=wrong&code=x"),
                           get(@"127.0.0.1:9900\r\nHost: 127.0.0.1:9900",@"state=expect&code=x"),
                           @"GET /callback?state=expect&code=x HTTP/1.1\r\nHost: 127.0.0.1:9900\r\n\r\n",
                           @"POST /auth/callback?state=expect&code=x HTTP/1.1\r\nHost: 127.0.0.1:9900\r\n\r\n"])
        assert(!parseCallback(bad, host, state));
    NSString *local;
    int fd = listenLocal(&local);
    assert(fd >= 0);
    assert(!waitForCallback(fd, local, state, 0.05));
    close(fd);
}
static BOOL openBrowser(NSURL *url) {
    ++browsers;
    assert([url.absoluteString hasPrefix:[authorizeURL stringByAppendingString:@"?"]]);
    NSMutableDictionary *args = [NSMutableDictionary dictionary];
    for (NSURLQueryItem *param in [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO].queryItems)
        args[param.name] = param.value;
    assert([args[@"scope"] isEqual:scopes] && [args[@"resource"] isEqual:resource]);
    assert([args[@"code_challenge_method"] isEqual:@"S256"]);
    assert(![params[@"state"] isEqual:args[@"state"]] && ![params[@"nonce"] isEqual:args[@"nonce"]]);
    params = args;
    BOOL initial = [args[@"client_id"] isEqual:registration];
    if (initial) assert([args[@"agent_name_hint"] isEqual:@"Место"]);
    else assert(!args[@"agent_name_hint"]);
    assert([args[@"ext_agent_host_id"] isEqual:record[@"host"]]);
    if ([mode isEqual:@"cancelInBrowser"]) { chatCancel(); return YES; }
    NSURL *redirect = [NSURL URLWithString:params[@"redirect_uri"]];
    assert([redirect.host isEqual:@"127.0.0.1"] && [redirect.path isEqual:@"/auth/callback"]);
    NSString *host = [@"127.0.0.1:" stringByAppendingString:redirect.port.stringValue];
    NSString *query = [@"state=" stringByAppendingString:args[@"state"]];
    if ([mode isEqual:@"denied"]) query = [query stringByAppendingString:@"&error=access_denied"];
    else {
        query = [query stringByAppendingString:@"&code=authorization"];
        if ((initial && ![mode isEqual:@"missingClient"]) || [mode isEqual:@"changedClient"])
            query = [query stringByAppendingFormat:@"&client_id=%@",idForCallback];
    }
    struct sockaddr_in addr = {.sin_family=AF_INET, .sin_port=htons(redirect.port.unsignedShortValue),
                               .sin_addr.s_addr=htonl(INADDR_LOOPBACK)};
    for (NSString *q in @[@"state=untrusted&code=bad",query]) {
        int fd = socket(AF_INET,SOCK_STREAM,IPPROTO_TCP);
        assert(connect(fd,(struct sockaddr *)&addr,sizeof addr)==0);
        NSData *raw = [get(host,q) dataUsingEncoding:NSASCIIStringEncoding];
        assert(send(fd,raw.bytes,raw.length,0) == (ssize_t)raw.length);
        close(fd);
    }
    return YES;
}
static NSDictionary *request(NSString *url, NSDictionary *fields, NSInteger *status, BOOL cancellable) {
    *status = 200;
    if ([url isEqual:jwksURL]) {
        assert(!fields && cancellable);
        if ([mode isEqual:@"cancelAtKeys"]) chatCancel();
        return jwks;
    }
    if ([url isEqual:revokeURL]) {
        ++revocations;
        assert([fields[@"token_type_hint"] isEqual:@"refresh_token"] && fields[@"token"] && fields[@"client_id"]);
        if ([mode isEqual:@"offline"]) *status = 503;
        return nil;
    }
    assert([url isEqual:tokenURL] && !fields[@"client_secret"] && [fields[@"resource"] isEqual:resource]);
    if ([fields[@"grant_type"] isEqual:@"refresh_token"]) {
        ++refreshes;
        assert([fields[@"refresh_token"] isEqual:record[@"refresh"]] && !fields[@"scope"]);
        usleep(80000);
        if ([mode isEqual:@"temp"]) { *status = 503;return nil; }
        if ([mode isEqual:@"expired"]) { *status = 400;return @{@"error":@"invalid_grant"}; }
        return @{@"access_token":@"after", @"refresh_token":@"rotation", @"expires_in":@3600, @"token_type":@"Bearer"};
    }
    ++exchanges;
    assert([fields[@"grant_type"] isEqual:@"authorization_code"] && [fields[@"code"] isEqual:@"authorization"]);
    assert([fields[@"redirect_uri"] isEqual:params[@"redirect_uri"]]);
    assert([challenge(fields[@"code_verifier"]) isEqual:params[@"code_challenge"]]);
    assert(![fields[@"client_id"] isEqual:registration]);
    if ([mode isEqual:@"invalidCode"]) { *status=400;return @{@"error":@"invalid_grant"}; }
    if ([mode isEqual:@"cancelAtToken"]) chatCancel();
    return @{@"access_token":@"access", @"refresh_token":@"renewable", @"expires_in":@3600, @"token_type":@"Bearer",
             @"scope":[mode isEqual:@"deniedPlan"] ? @"openid email" : scopes,
             @"id_token":signedID(claims(params[@"nonce"],fields[@"client_id"]),@"RS256")};
}
static void loginCase(NSString *scenario, BOOL success) {
    mode = scenario;
    NSString *error = nil;
    chatPrepareSignIn();
    if ([mode isEqual:@"preCancel"]) chatCancel();
    assert(chatSignIn(&error) == success);
    assert((error == nil) == success);
}
static void expire(void) {
    NSMutableDictionary *stale = [record mutableCopy];
    stale[@"expiry"] = @1;
    writeRecord(stale);
}
static void runCases(void) {
    NSString *err;
    assert(!chatConnected() && !chatAccessToken(&err) && err);
    loginCase(@"preCancel", NO);
    assert(browsers == 0 && !record);
    loginCase(@"cancelInBrowser", NO);
    loginCase(@"missingClient", NO);
    loginCase(@"denied", NO);
    assert(exchanges == 0);
    loginCase(@"invalidCode", NO);
    assert([record[@"accounts"][0][@"client"] isEqual:idForCallback]);
    NSString *host = record[@"host"];
    for (NSString *which in @[@"cancelAtToken",@"cancelAtKeys",@"cancelAtWrite",@"noWrite",@"deniedPlan"]) {
        unsigned before = revocations;
        loginCase(which, NO);
        assert(!chatConnected() && revocations == before + 1);
    }
    loginCase(@"success", YES);
    assert([params[@"prompt"] isEqual:@"consent"] && [chatAccountLabel() isEqual:@"Аккаунт 1"]);
    assert([chatAccessToken(&err) isEqual:@"access"] && !err);
    loginCase(@"noSwitch", NO);
    assert(chatConnected());
    expire();
    mode = @"temp";
    assert(!chatAccessToken(&err) && err && chatConnected());
    unsigned count = refreshes;
    mode = @"success";
    dispatch_apply(6,dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^(size_t index){
        @autoreleasepool { assert([chatAccessToken(NULL) isEqual:@"after"]); }
    });
    assert(refreshes == count + 1 && [record[@"refresh"] isEqual:@"rotation"]);
    expire();
    mode = @"expired";
    assert(!chatAccessToken(&err) && err && !chatConnected());
    subject = @"other-user";
    loginCase(@"wrongUser",NO);
    idForCallback = @"oaiapp_test2";
    loginCase(@"changedClient",NO);
    choice = 1;
    loginCase(@"newAccount",YES);
    assert([chatAccountLabel() isEqual:@"Аккаунт 2"]);
    mode = @"offline";
    unsigned before = revocations;
    assert(chatSignOut(&err) && err && !chatConnected() && revocations == before + 2);
    assert(!record[@"access"] && !record[@"refresh"] && [record[@"host"] isEqual:host]);
    assert([record[@"accounts"] count] == 2 && [record[@"accounts"][0][@"sub"] isEqual:@"first-user"]);
    choice = 0;
    subject = @"first-user";
    loginCase(@"returning", YES);
    assert([record[@"client"] isEqual:@"oaiapp_test1"] && [record[@"host"] isEqual:host]);
    assert(chatSignOut(&err) && !err && !chatConnected());
}
int main(void) {
    @autoreleasepool {
        sandbox = [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        testKeys();
        testCallbacks();
        runCases();
        CFRelease(privateKey);
        [NSFileManager.defaultManager removeItemAtPath:sandbox error:nil];
        printf("PASS mock SIWC: RSA, PKCE, redirects, loopback, revoke, cancel, profiles, parallel refresh (%u browser, %u exchanges, %u refreshes, %u revocations)\n", browsers, exchanges, refreshes, revocations);
    }
    return 0;
}
