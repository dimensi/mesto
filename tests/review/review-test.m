#import <Foundation/Foundation.h>
#import "Review.h"
#import "ChatGPT.h"
#include <assert.h>

static NSMutableDictionary *settings;
static NSString *scenario, *sent;
static int getCount, posts, reads;
static BOOL connected=YES;
static NSString *const secret=@"FAKE-OAUTH-SECRET";
static NSString *const flag=@"ChatGPTReviewAfterScanV2";
BOOL chatConnected(void) { return connected; }
NSString *chatAccessToken(NSString **issue) {
    reads++;
    if ([scenario isEqual:@"changed"] && reads==2) return @"CHANGED";
    if ([scenario isEqual:@"missing"]) { *issue=@"Проверьте связку ключей."; return nil; }
    return secret;
}

// No access to real defaults or Keychain.
@interface TestPrefs : NSObject
@end
@implementation TestPrefs
+ (TestPrefs *)standardUserDefaults { return [TestPrefs new]; }
- (BOOL)boolForKey:(NSString *)key { return [settings[key] boolValue]; }
- (void)setBool:(BOOL)value forKey:(NSString *)key { settings[key]=@(value); }
@end

@interface Intercept : NSURLProtocol
@end
@interface TestConfiguration : NSURLSessionConfiguration
+ (TestConfiguration *)ephemeralSessionConfiguration;
@end
@implementation TestConfiguration
+ (TestConfiguration *)ephemeralSessionConfiguration {
    NSURLSessionConfiguration *cfg=NSURLSessionConfiguration.ephemeralSessionConfiguration;
    cfg.protocolClasses=@[Intercept.class];
    return (id)cfg;
}
@end
#define NSUserDefaults TestPrefs
#define NSURLSessionConfiguration TestConfiguration
#import "Review.m"
#undef NSURLSessionConfiguration
#undef NSUserDefaults

@implementation Intercept
+ (BOOL)canInitWithRequest:(NSURLRequest *)request { return YES; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)stopLoading { }
- (void)startLoading {
    NSURLRequest *r=self.request;
    NSString *url=r.URL.absoluteString;
    assert([[r valueForHTTPHeaderField:@"Authorization"] isEqual:[@"Bearer " stringByAppendingString:secret]]);
    assert(![r valueForHTTPHeaderField:@"Cookie"]);
    int status=200;
    NSString *s=nil;
    BOOL isPost=[r.HTTPMethod isEqual:@"POST"];
    if (!isPost) {
        assert([r.HTTPMethod isEqual:@"GET"] && [url isEqual:@"https://api.openai.com/v1/models"]);
        assert(!r.HTTPBody && !r.HTTPBodyStream);
        getCount++;
        NSString *visibility=[scenario isEqual:@"hidden"]?@"hide":@"list";
        NSString *level=[scenario isEqual:@"low"]?@"low":@"high";
        s=[NSString stringWithFormat:@"{\"answer\":\"private-file\",\"problem\":\"private-file\",\"models\":[{\"slug\":\"expensive\",\"visibility\":\"list\"},{\"slug\":\"gpt-6-luna\",\"visibility\":\"%@\",\"supported_reasoning_levels\":[{\"effort\":\"%@\"}]},{\"slug\":\"gpt-6.1-terra\",\"visibility\":\"%@\",\"supported_reasoning_levels\":[{\"effort\":\"%@\"}]}]}",visibility,level,visibility,level];
        if ([scenario isEqual:@"nospec"]) s=@"{\"models\":[{\"slug\":\"gpt-6.1-terra\",\"visibility\":\"list\"}]}";
        if ([scenario isEqual:@"fallback"]) s=@"{\"models\":[{\"slug\":\"gpt-6.1-terra\",\"visibility\":\"list\",\"supported_reasoning_levels\":[\"low\"]},{\"slug\":\"gpt-6-luna\",\"visibility\":\"list\",\"supported_reasoning_levels\":[\"high\"]}]}";
        if ([scenario isEqual:@"missingModel"]) s=@"{\"models\":[{\"slug\":\"expensive\",\"visibility\":\"list\"}]}";
        if ([scenario isEqual:@"logout"]) connected=NO;
        if ([scenario isEqual:@"401"]) status=401;
        if ([scenario isEqual:@"redirect"]) status=302;
    } else {
        assert([url isEqual:@"https://api.openai.com/v1/responses"]);
        posts++;
        NSData *body=r.HTTPBody;
        if (!body) {
            NSInputStream *stream=r.HTTPBodyStream;
            [stream open];
            NSMutableData *buf=[NSMutableData data];
            unsigned char bytes[2048];
            NSInteger n;
            while ((n=[stream read:bytes maxLength:sizeof(bytes)])>0) [buf appendBytes:bytes length:n];
            [stream close];
            body=buf;
        }
        NSDictionary *d=json(body);
        NSString *expected=[scenario isEqual:@"fallback"]?@"gpt-6-luna":@"gpt-6.1-terra";
        assert([d[@"model"] isEqual:expected] && [d[@"reasoning"][@"effort"] isEqual:@"high"]);
        assert([d[@"store"] isEqual:@NO] && [d[@"stream"] isEqual:@YES] && d.count==5);
        assert([d[@"input"] count]==1 && [d[@"input"][0][@"role"] isEqual:@"user"]);
        sent=d[@"input"][0][@"content"];
        assert(sent.length && ![sent containsString:@"private-file"] && ![sent containsString:secret]);
        assert(![sent containsString:@"/"] && ![sent containsString:@"fixture"] && ![sent containsString:@"~"]);
        s=@"event: response.output_text.delta\r\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"Верно \"}\r\n\r\n"
          "data: {\"type\":\"response.output_text.delta\",\"delta\":\"готово\"}\n\n";
        if ([scenario isEqual:@"403"]) status=403;
        if ([scenario isEqual:@"429"]) status=429;
        if ([scenario isEqual:@"503"]) status=503;
        if ([scenario isEqual:@"cancel"]) { atomic_store(&stopScan,true);return; }
        if ([scenario isEqual:@"limit"]) s=[s stringByAppendingString:@"data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"subscription_sharing_usage_limit_exceeded\",\"message\":\"private-file\"}}}\n\n"];
        else if ([scenario isEqual:@"unavailable"]) s=[s stringByAppendingString:@"data: {\"type\":\"error\",\"code\":\"subscription_sharing_usage_unavailable\"}\n\n"];
        else if ([scenario isEqual:@"incomplete"]) s=[s stringByAppendingString:@"data: {\"type\":\"response.incomplete\"}\n\n"];
        else if ([scenario isEqual:@"nospec"]) s=[s stringByAppendingString:@"data: {\"type\":\"response.completed\"}\n\n"];
        else if ([scenario isEqual:@"fallback"]) s=[s stringByAppendingString:@"data: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":-3,\"total_tokens\":true,\"output_tokens\":\"bad\",\"output_tokens_details\":{\"reasoning_tokens\":2}}}}\n\n"];
        else if (![scenario isEqual:@"broken"]) s=[s stringByAppendingString:@"data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":1300,\"output_tokens\":650,\"total_tokens\":1950,\"output_tokens_details\":{\"reasoning_tokens\":400,\"other\":\"private-file\"},\"unexpected\":\"private-file\"}}}\n\n"];
    }
    if (status!=200) s=@"{\"detail\":\"FAKE-OAUTH-SECRET /fixture-home/private-file\"}";
    NSHTTPURLResponse *reply=[[NSHTTPURLResponse alloc] initWithURL:r.URL statusCode:status HTTPVersion:@"HTTP/1.1"
        headerFields:@{@"Content-Type":isPost?@"text/event-stream":@"application/json"}];
    [self.client URLProtocol:self didReceiveResponse:reply cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    NSData *data=[s dataUsingEncoding:NSUTF8StringEncoding];
    for (NSUInteger i=0;i<data.length;i+=7)
        [self.client URLProtocol:self didLoadData:[data subdataWithRange:NSMakeRange(i,MIN(7,data.length-i))]];
    [self.client URLProtocolDidFinishLoading:self];
}
@end

static void setup(NSString *mode) {
    scenario=mode;
    connected=YES;
    settings[flag]=@YES;
    atomic_store(&stopScan,false);
    getCount=posts=reads=0;
    sent=nil;
}
int main(void) { @autoreleasepool {
    settings=[@{@"SendSummaryAfterScan":@YES} mutableCopy];
    NSString *error=nil;
    assert([NSProcessInfo.processInfo.environment[@"MESTO_FIXTURE"] hasSuffix:@"/fixture"]);
    assert([storePath() hasSuffix:@"/output"]);
    assert(!automaticReview());
    assert(takeSnapshot(NO,&error));
    assert(!getCount && !posts && !reads && history().count==1);
    setup(@"ok");
    assert(automaticReview());
    assert(takeSnapshot(YES,&error));
    assert(getCount==1 && posts==1 && history().count==2);
    assert([sent containsString:@"ChatGPT · кэш 0.05 (было 0.05, изменение +0.00)"] && [sent containsString:@"Свободно 87.00"]);
    NSArray *rows=history();
    assert([sent isEqual:brief(rows)]);
    assert([rows.lastObject[@"review"][@"answer"] isEqual:@"Верно готово"]);
    NSDictionary *result=rows.lastObject[@"review"];
    assert([result[@"model"] isEqual:@"gpt-6.1-terra"] && [result[@"effort"] isEqual:@"high"]);
    NSDictionary *usage=@{@"input_tokens":@1300,@"output_tokens":@650,@"total_tokens":@1950,@"reasoning_tokens":@400};
    assert([result[@"usage"] isEqual:usage]);
    NSString *report=[NSString stringWithContentsOfFile:reportPath() encoding:NSUTF8StringEncoding error:nil];
    assert([report containsString:@"Верно готово"] && ![report containsString:secret]);
    assert(takeSnapshot(YES,&error));
    assert(getCount==1 && posts==1 && history().count==2);
    printf("PASS: legacy preference ignored, two fixture scans, one automatic POST, no daily duplicate, answer in report\n");
    NSDictionary *bad=@{@"d":@{@"~/Downloads":@"/fixture-home/private-file"}, @"v":@{@"free":@1500000000}, @"m":NSNull.null,@"shared":NSNull.null,@"ts":@"/fixture-home/private-file",@"denied":@[],@"review":@{@"problem":@"private-file"}};
    assert(![brief(@[bad,bad]) containsString:@"private-file"]);
    for (NSString *mode in @[@"401",@"redirect",@"403",@"429",@"503",@"limit",@"unavailable",@"incomplete",@"broken",@"hidden",@"low",@"missingModel",@"logout",@"changed",@"missing",@"cancel",@"nospec",@"fallback"]) {
        setup(mode);
        NSDictionary *review=askChatGPT(@[bad]);
        BOOL paused=[(@[@"401",@"403",@"429",@"limit",@"hidden",@"low",@"missingModel",@"logout",@"changed",@"missing"]) containsObject:mode];
        BOOL beforePost=[(@[@"401",@"redirect",@"hidden",@"low",@"missingModel",@"logout",@"changed",@"missing"]) containsObject:mode];
        assert(getCount==([mode isEqual:@"missing"]?0:1));
        assert(posts==(beforePost?0:1));
        assert([settings[flag] boolValue]!=paused);
        if ([mode isEqual:@"cancel"]) assert(!review);
        else if ([mode isEqual:@"nospec"]) assert([review[@"answer"] isEqual:@"Верно готово"] && !review[@"usage"]);
        else if ([mode isEqual:@"fallback"]) assert([review[@"model"] isEqual:@"gpt-6-luna"] && [review[@"usage"] isEqual:@{@"reasoning_tokens":@2}]);
        else {
            assert(!review[@"answer"] && [review[@"problem"] length]);
            assert(![review[@"problem"] containsString:secret] && ![review[@"problem"] containsString:@"private-file"]);
        }
        printf("PASS: %s\n",mode.UTF8String);
    }
    setup(@"limit");
    assert(!reviewLast(&error));
    assert([history().lastObject[@"review"][@"answer"] isEqual:@"Верно готово"]);
    assert([error containsString:@"лимит"]);
    __block NSURLRequest *next=[NSURLRequest requestWithURL:[NSURL URLWithString:@"https://example.invalid"]];
    [[ReviewRequest new] URLSession:(id)NSNull.null task:(id)NSNull.null willPerformHTTPRedirection:(id)NSNull.null newRequest:next completionHandler:^(NSURLRequest *request) { next=request; }];
    assert(!next);
    printf("PASS: prior answer preserved, redirect blocked\n");
    return 0;
}}
