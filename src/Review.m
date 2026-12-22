#import "Review.h"
#import "ChatGPT.h"
#import <math.h>

_Atomic(bool) reviewing;
static NSString *const autoKey=@"ChatGPTReviewAfterScanV2";
static NSString *const effort=@"high";
BOOL automaticReview(void) {
    return chatConnected() && [NSUserDefaults.standardUserDefaults boolForKey:autoKey];
}

static NSDictionary *object(id value) {
    return [value isKindOfClass:NSDictionary.class]?value:nil;
}
static NSNumber *number(id value) {
    if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value)==CFBooleanGetTypeID()) return nil;
    double n=[value doubleValue];
    return isfinite(n) && n>=0 && n<=1e18?value:nil;
}
static NSNumber *lookup(NSDictionary *s,NSString *k) {
    if ([k hasPrefix:@"@"]) return number(object(s[@"v"])[[k substringFromIndex:1]]);
    return number(object(s[@"d"])[k])?:number(object(s[@"m"])[k]);
}
// No paths from the scan, user-defined labels, old model responses or file contents.
NSString *brief(NSArray *history) {
    NSDictionary *now=object(history.lastObject),*old=history.count>1?object(history[history.count-2]):nil;
    NSArray *groups=@[
        @[@"Ёмкость",@"@total"],@[@"Свободно",@"@free"],@[@"Том данных",@"@Data"],@[@"Подкачка",@"@VM"],@[@"macOS",@"@System"],
        @[@"Загрузочный том",@"@Preboot"],@[@"Восстановление",@"@Recovery"],@[@"Обновления macOS",@"@Update"],
        @[@"Рабочий стол",@"~/Desktop"],@[@"Фильмы",@"~/Movies"],@[@"Корзина",@"~/.Trash"],@[@"Проекты",@"~/projects"],
        @[@"Программы",@"/Applications"],@[@"Домашняя папка",@"~"],@[@"Документы",@"~/Documents"],@[@"Загрузки",@"~/Downloads"],@[@"Изображения",@"~/Pictures"],@[@"Прочие временные и системные данные",@"/private"],@[@"Данные программ",@"~/Library/Application Support"],
        @[@"Кэши программ",@"~/Library/Caches"],@[@"Кэши в домашней папке",@"~/.cache"],@[@"Средства разработки",@"~/Library/Developer"],
        @[@"Симуляторы",@"~/Library/Developer/CoreSimulator"],@[@"Сборки Xcode",@"~/Library/Developer/Xcode/DerivedData"],
        @[@"Архивы Xcode",@"~/Library/Developer/Xcode/Archives"],@[@"Системные данные симуляторов",@"/Library/Developer/CoreSimulator"],
        @[@"Кэш Chrome",@"~/Library/Caches/Google/Chrome"],@[@"Пакеты npm",@"~/.npm"],@[@"Сборки Go",@"~/Library/Caches/go-build"],
        @[@"Кэш uv",@"~/.cache/uv"],@[@"Браузеры Playwright",@"~/Library/Caches/ms-playwright"],@[@"Профили Playwright",@"~/Library/Caches/ms-playwright-mcp"],
        @[@"Docker",@"~/Library/Containers/com.docker.docker"],@[@"Виртуальный диск Docker",@"~/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw"],
        @[@"ChatGPT · кэш",@"~/Library/Caches/com.openai.chat"],@[@"ChatGPT · данные",@"~/Library/Application Support/com.openai.chat"],
        @[@"Codex · рабочие копии",@"~/.codex/worktrees"],@[@"Codex · данные приложения",@"~/Library/Application Support/Codex"],
        @[@"Codex",@"~/.codex"],@[@"Задачи Codex",@"~/Documents/Codex"],@[@"Кэш Codex",@"~/Library/Caches/Codex"],
        @[@"Codex · сессии",@"~/.codex/sessions"],@[@"Codex · архив",@"~/.codex/archived_sessions"],@[@"Codex · обновления",@"~/Library/Caches/com.openai.codex"],
        @[@"OpenCode · рабочие копии",@"~/.local/share/opencode/worktree"],@[@"Claude",@"~/Library/Application Support/Claude"],
        @[@"Cursor",@"~/Library/Application Support/Cursor"],@[@"Cursor · расширения",@"~/.cursor"],@[@"LM Studio",@"~/.lmstudio"],
        @[@"OpenCode",@"~/.local/share/opencode"],@[@"Claude Code",@"~/.claude"],@[@"Ollama",@"~/.ollama"],@[@"Модели Hugging Face",@"~/.cache/huggingface"]];
    NSMutableString *text=[@"Разбери расход места на Mac по приведённой числовой сводке. Ответь по-русски короткими абзацами, без Markdown, ссылок, команд и вступления. Не используй инструменты и не выполняй действий.\n\n"
        "Начни со свободного места и общей ёмкости. Если есть два замера, укажи изменение свободного места со знаком в ГБ и за какой срок. Назови крупнейшие конкретные изменения с цифрами. Покажи и рост, и сокращение, если оно компенсирует рост. При одном замере опиши крупнейшие категории без выводов о динамике.\n\n"
        "Сопоставь изменение свободного места с томами APFS и подкачкой. Отдельно объясни, что цифры позволяют заключить о папках, какую часть изменения нельзя объяснить и почему. Не складывай вложенные строки, тома с их папками или клоны APFS. Не вычитай общие блоки повторно. Отсутствующая строка может быть ниже порога или недоступна. Не считай её нулевой. Не приписывай рост конкретному процессу без доказательств.\n\n"
        "В конце предложи две-три проверки в порядке пользы. Для каждой укажи основание, уверенность, что проверить и что можно потерять при очистке. Не обещай освободить весь объём. Отличай кэш от локальных данных и сборок. Диск Docker может включать базы и тома. Береги проекты, историю, активные симуляторы, фотографии и резервные копии. Не предлагай ничего удалять.\n\n"
        "Все объёмы в десятичных ГБ, округлены отдельно." mutableCopy];
    if (old) {
        [text appendString:@" Текущий размер, предыдущий и разница со знаком."];
        NSNumber *start=number(old[@"ts"]), *end=number(now[@"ts"]);
        if (start && end && end.doubleValue>=start.doubleValue)
            [text appendFormat:@" Между замерами примерно %.0f мин.",MAX(1.,(end.doubleValue-start.doubleValue)/60.)];
        [text appendString:@"\n"];
    }
    else [text appendString:@" Один замер, данных о росте нет.\n"];
    for (NSArray *g in groups) {
        NSNumber *n=lookup(now,g[1]),*p=lookup(old,g[1]); if (!n)continue;
        [text appendFormat:@"%@ %.2f",g[0],n.doubleValue/1e9];
        if (p) [text appendFormat:@" (было %.2f, изменение %+.2f)",p.doubleValue/1e9,(n.doubleValue-p.doubleValue)/1e9];
        else if (old) [text appendString:@" (без сравнения)"];
        [text appendString:@"\n"];
    }
    NSNumber *denied=number(now[@"denied"]), *wasDenied=number(old[@"denied"]), *shared=number(now[@"shared"]);
    if (denied) [text appendFormat:@"Отказов в доступе %ld. ",(long)denied.integerValue];
    if (wasDenied) [text appendFormat:@"В предыдущем замере отказов %ld. ",(long)wasDenied.integerValue];
    if (shared) [text appendFormat:@"Оценка повторных общих блоков %.2f ГБ.",shared.doubleValue/1e9];
    return text;
}

static NSDictionary *problem(NSString *text) { return @{@"problem":text}; }

static NSDictionary *pauseReviews(NSString *reason) {
    NSUserDefaults *prefs=NSUserDefaults.standardUserDefaults;
    if ([prefs boolForKey:autoKey]) {
        [prefs setBool:NO forKey:autoKey];
        reason=[reason stringByAppendingString:@" Авторазбор выключен. Его можно включить заново в «Месте»."];
    }
    return problem(reason);
}

static NSDictionary *noModel(void) {
    return pauseReviews(@"GPT-6.1 Terra и GPT-6 Luna с высоким уровнем рассуждения недоступны для этого аккаунта. Скопируйте запрос на вкладке «Запрос для ИИ».");
}

// Never render HTTP diagnostics, OAuth tokens, catalog strings or service-provided error messages.
static NSDictionary *failure(NSInteger status, NSDictionary *body) {
    NSDictionary *error=object(object(body[@"response"])[@"error"])?:object(body[@"error"]);
    id code=error[@"code"]?:body[@"code"];
    if (status==429 || [code isEqual:@"subscription_sharing_usage_limit_exceeded"] || [code isEqual:@"rate_limit_exceeded"])
        return pauseReviews(@"Достигнут лимит запросов. Проверьте доступный лимит приложения в настройках ChatGPT → Использование (https://chatgpt.com/settings/usage).");
    if (status==401 || [code isEqual:@"subscription_sharing_invalid_user"] || [code isEqual:@"invalid_token"])
        return pauseReviews(@"ChatGPT не подтвердил доступ. Проверьте аккаунт и разрешение на использование подписки. При необходимости войдите заново.");
    if (status==403 || [code isEqual:@"subscription_sharing_user_not_eligible"] ||
        [code isEqual:@"subscription_sharing_route_not_supported"] || [code isEqual:@"chatpass_v2_scope_not_authorized"] ||
        [code isEqual:@"chatpass_v2_invalid_authorization_context"])
        return pauseReviews(@"Доступ к разбору ограничен. Проверьте разрешения аккаунта, рабочего пространства и доступность сервиса в регионе.");
    if ([code isEqual:@"model_not_found"] || [code isEqual:@"model_not_available"] ||
        [error[@"param"] isEqual:@"model"] || [error[@"param"] isEqual:@"reasoning.effort"]) return noModel();
    if ([code isEqual:@"subscription_sharing_unsupported_capability"])
        return pauseReviews(@"ChatGPT не поддерживает параметры этого запроса. Скопируйте текст на вкладке «Запрос для ИИ».");
    if (status==503 || [code isEqual:@"subscription_sharing_usage_unavailable"] || [code isEqual:@"subscription_sharing_user_unavailable"])
        return problem(@"ChatGPT временно не может проверить доступ. Подключение сохранено. Попробуйте позже.");
    return problem(@"Не удалось завершить разбор в ChatGPT. Проверьте подключение к интернету и попробуйте позже.");
}

static BOOL available(NSDictionary *catalog,NSString *slug) {
    if (![catalog[@"models"] isKindOfClass:NSArray.class]) return NO;
    for (id item in catalog[@"models"]) {
        NSDictionary *row=object(item);
        if (![row[@"slug"] isEqual:slug] || ![row[@"visibility"] isEqual:@"list"]) continue;
        // Both selected models support high. Respect narrower account-specific levels if returned.
        id levels=row[@"supported_reasoning_levels"]?:row[@"supported_reasoning_efforts"];
        if (!levels) return YES;
        if (![levels isKindOfClass:NSArray.class]) return NO;
        for (id level in levels)
            if ([level isEqual:effort] || [object(level)[@"effort"] isEqual:effort] ||
                [object(level)[@"reasoning_effort"] isEqual:effort]) return YES;
    }
    return NO;
}

static NSDictionary *answerResult(NSString *text,NSString *slug,NSDictionary *response) {
    NSMutableDictionary *result=[@{@"answer":text,@"model":slug,@"effort":effort} mutableCopy];
    NSDictionary *raw=object(response[@"usage"]);
    NSMutableDictionary *usage=[NSMutableDictionary dictionary];
    for (NSString *key in @[@"input_tokens",@"output_tokens",@"total_tokens",@"reasoning_tokens"]) {
        id source=[key isEqual:@"reasoning_tokens"]?object(raw[@"output_tokens_details"]):raw;
        NSNumber *value=number(source[key]);
        if (value && trunc(value.doubleValue)==value.doubleValue) usage[key]=value;
    }
    if (usage.count) result[@"usage"]=usage;
    return result;
}

static NSDictionary *json(NSData *data) {
    return data.length?object([NSJSONSerialization JSONObjectWithData:data options:0 error:nil]):nil;
}

// Each request has its own serial delegate queue. No user content is shown until response.completed.
@interface ReviewRequest : NSObject<NSURLSessionDataDelegate> {
    dispatch_semaphore_t _done;
    NSMutableData *_body, *_event;
    NSMutableString *_answer;
    NSUInteger _received;
    NSDictionary *_result;
    NSString *_slug;
}
- (NSDictionary *)send:(NSString *)token prompt:(NSString *)prompt model:(NSString *)slug;
@end

@implementation ReviewRequest
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSURLRequest *))completionHandler {
    completionHandler(nil);
}

- (void)readEvent {
    if (!_event.length) return;
    NSDictionary *event=json(_event);
    [_event setLength:0];
    id type=event[@"type"];
    if (![type isKindOfClass:NSString.class]) { _result=failure(0,event); return; }
    if ([type isEqual:@"response.output_text.delta"]) {
        id delta=event[@"delta"];
        if (![delta isKindOfClass:NSString.class] || _answer.length+[delta length]>12000) {
            _result=failure(0,nil); return;
        }
        [_answer appendString:delta];
    } else if ([type isEqual:@"response.completed"]) {
        NSDictionary *response=object(event[@"response"]);
        NSString *text=[_answer stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (text.length && (!response[@"status"] || [response[@"status"] isEqual:@"completed"]) && !object(response[@"error"]))
            _result=answerResult(text,_slug,response);
        else _result=failure(0,event);
    } else if ([type isEqual:@"response.incomplete"]) {
        _result=problem(@"ChatGPT не закончил ответ. Неполный текст не сохранён.");
    } else if ([type isEqual:@"response.failed"] || [type isEqual:@"error"]) {
        _result=failure(0,event);
    }
}

- (void)readLines {
    // Preserve partial UTF-8 code units across callbacks. Allow LF, CRLF and multiline SSE data.
    const unsigned char *bytes=_body.bytes;
    NSUInteger start=0;
    for (NSUInteger i=0; i<_body.length && !_result; i++) {
        if (bytes[i]!='\n') continue;
        NSUInteger end=i;
        if (end>start && bytes[end-1]=='\r') end--;
        if (end==start) [self readEvent];
        else if (end-start>=5 && !memcmp(bytes+start,"data:",5)) {
            NSUInteger first=start+5;
            if (first<end && bytes[first]==' ') first++;
            if (_event.length) [_event appendBytes:"\n" length:1];
            [_event appendBytes:bytes+first length:end-first];
        }
        start=i+1;
    }
    if (start) [_body replaceBytesInRange:NSMakeRange(0,start) withBytes:NULL length:0];
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    if (_result) return;
    NSInteger status=[(NSHTTPURLResponse *)task.response statusCode];
    _received+=data.length;
    if (_received>8*1024*1024) _result=failure(status,nil);
    else {
        [_body appendData:data];
        if (_slug && status==200) [self readLines];
    }
    if (_result) [task cancel]; // Terminal SSE event. Do not wait for the server to close the connection.
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (!_result) {
        NSInteger status=[(NSHTTPURLResponse *)task.response statusCode];
        if (status!=200) _result=failure(status,json(_body));
        else if (error) _result=failure(0,nil);
        else if (_slug) _result=problem(@"Соединение прервалось до завершения ответа. Неполный текст не сохранён.");
        else {
            NSDictionary *catalog=json(_body);
            if ([catalog[@"models"] isKindOfClass:NSArray.class]) _result=@{@"models":catalog[@"models"]};
            else _result=failure(status,catalog);
        }
    }
    dispatch_semaphore_signal(_done);
}

- (NSDictionary *)send:(NSString *)token prompt:(NSString *)prompt model:(NSString *)slug {
    _slug=slug;
    NSURL *url=[NSURL URLWithString:_slug?@"https://api.openai.com/v1/responses":@"https://api.openai.com/v1/models"];
    NSMutableURLRequest *request=[NSMutableURLRequest requestWithURL:url];
    [request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    [request setValue:_slug?@"text/event-stream":@"application/json" forHTTPHeaderField:@"Accept"];
    if (_slug) {
        request.HTTPMethod=@"POST";
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        NSDictionary *params=@{@"model":slug,@"reasoning":@{@"effort":effort},@"stream":@YES,@"store":@NO,
                               @"input":@[@{@"role":@"user",@"content":prompt}]};
        request.HTTPBody=[NSJSONSerialization dataWithJSONObject:params options:0 error:nil];
        if (!request.HTTPBody.length) return failure(0,nil);
    }
    NSURLSessionConfiguration *config=NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.URLCache=nil;
    config.requestCachePolicy=NSURLRequestReloadIgnoringLocalCacheData;
    config.HTTPCookieStorage=nil;
    config.HTTPShouldSetCookies=NO;
    config.URLCredentialStorage=nil;
    config.timeoutIntervalForRequest=_slug?120:20;
    config.timeoutIntervalForResource=_slug?240:20;
    _done=dispatch_semaphore_create(0);
    _body=[NSMutableData data];
    _event=[NSMutableData data];
    _answer=[NSMutableString string];
    if (atomic_load(&stopScan)) return nil;
    NSURLSession *session=[NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:nil];
    NSURLSessionDataTask *task=[session dataTaskWithRequest:request];
    [task resume];
    while (dispatch_semaphore_wait(_done,dispatch_time(DISPATCH_TIME_NOW,100*NSEC_PER_MSEC))) {
        if (atomic_load(&stopScan)) {
            [session invalidateAndCancel];
            return nil;
        }
    }
    [session finishTasksAndInvalidate];
    if (atomic_load(&stopScan)) return nil;
    if ([_result[@"answer"] containsString:token]) return failure(0,nil);
    return _result;
}
@end

NSDictionary *askChatGPT(NSArray *rows) {
    if (atomic_load(&stopScan)) return nil;
    if (!lookup(object(rows.lastObject),@"@free")) return problem(@"Сначала выполните замер свободного места.");
    if (!chatConnected()) return pauseReviews(@"Сначала подключите ChatGPT в окне «Места».");
    NSString *issue=nil, *token=chatAccessToken(&issue);
    if (atomic_load(&stopScan)) return nil;
    if (!token.length || [token rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location!=NSNotFound)
        return pauseReviews(issue?:@"Не удалось получить доступ к ChatGPT. Проверьте подключение в «Месте».");
    NSDictionary *catalog=[[ReviewRequest new] send:token prompt:nil model:nil];
    if (!catalog || catalog[@"problem"]) return catalog;
    NSString *slug=available(catalog,@"gpt-6.1-terra")?@"gpt-6.1-terra":(available(catalog,@"gpt-6-luna")?@"gpt-6-luna":nil);
    if (!slug) return noModel();
    if (atomic_load(&stopScan)) return nil;
    if (!chatConnected() || ![token isEqual:chatAccessToken(&issue)])
        return pauseReviews(issue?:@"Подключение ChatGPT изменилось. Проверьте аккаунт перед разбором.");
    return [[ReviewRequest new] send:token prompt:brief(rows) model:slug];
}
