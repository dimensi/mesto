#import "Scan.h"
#import "Review.h"
#import <fts.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <sys/attr.h>
#import <sys/mount.h>
#import <unistd.h>
#import <errno.h>

_Atomic(bool) stopScan;
_Atomic(uint64_t) seenItems;
static NSString * const dataVolume=@"/System/Volumes/Data";
static NSString *rootPath(void) {
#ifdef MESTO_FIXTURE
    return NSProcessInfo.processInfo.environment[@"MESTO_FIXTURE"] ?: dataVolume;
#else
    return dataVolume;
#endif
}
NSString *storePath(void) {
#ifdef MESTO_FIXTURE
    NSString *out=NSProcessInfo.processInfo.environment[@"MESTO_OUTPUT"];
    if (out) return out;
#endif
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Mesto Local"];
}
NSString *reportPath(void){ return [storePath() stringByAppendingPathComponent:@"Отчёт.html"]; }
static NSString *stamp(NSString *format, NSDate *d) {
    NSDateFormatter *f=[NSDateFormatter new]; f.locale=[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    f.dateFormat=format; return [f stringFromDate:d];
}
static NSDictionary *disk(NSArray *args) {
    NSTask *tool=[NSTask new]; tool.executableURL=[NSURL fileURLWithPath:@"/usr/sbin/diskutil"];
    tool.arguments=args;
    NSPipe *pipe=NSPipe.pipe; tool.standardOutput=pipe; tool.standardError=NSFileHandle.fileHandleWithNullDevice;
    if (![tool launchAndReturnError:nil]) return nil;
    NSData *data=[pipe.fileHandleForReading readDataToEndOfFile]; [tool waitUntilExit];
    if (tool.terminationStatus) return nil;
    id row=[NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil];
    return [row isKindOfClass:NSDictionary.class]?row:nil;
}
NSDictionary *capacity(void) {
    NSDictionary *info=disk(@[@"info",@"-plist",dataVolume]);
    NSString *ref=info[@"APFSContainerReference"];
    if (ref) for (NSDictionary *c in disk(@[@"apfs",@"list",@"-plist"])[@"Containers"]) {
        if (![ref isEqual:c[@"ContainerReference"]] || !c[@"CapacityCeiling"] || !c[@"CapacityFree"]) continue;
        NSMutableDictionary *v=[@{@"total":c[@"CapacityCeiling"],@"free":c[@"CapacityFree"],@"VM":@0,@"System":@0,@"Preboot":@0,@"Recovery":@0,@"Update":@0} mutableCopy];
        for(NSDictionary *vol in c[@"Volumes"]) {
            NSString *key=[vol[@"DeviceIdentifier"] isEqual:info[@"DeviceIdentifier"]]?@"Data":[vol[@"Roles"] firstObject];
            if (key && [@[@"Data",@"VM",@"System",@"Preboot",@"Recovery",@"Update"] containsObject:key])
                v[key]=@([v[key] longLongValue]+[vol[@"CapacityInUse"] longLongValue]);
        }
        if (v[@"Data"]) return v;
    }
    struct statfs f;
    if (statfs(dataVolume.fileSystemRepresentation,&f)!=0 || !f.f_blocks) return nil;
    return @{@"total":@(f.f_blocks*(uint64_t)f.f_bsize),@"free":@(f.f_bavail*(uint64_t)f.f_bsize),@"fallback":@YES};
}
static NSString *compact(const char *path, NSUInteger prefix, NSString *home) {
    NSString *s=[NSString stringWithUTF8String:path];
    if (!s || s.length<=prefix) return @"/";
    s=[s substringFromIndex:prefix];
    if ([s isEqual:home] || [s hasPrefix:[home stringByAppendingString:@"/"]])
        return [@"~" stringByAppendingString:[s substringFromIndex:home.length]];
    return s;
}
// Check only large, completely shared files with matching clone ID, allocation and length.
static BOOL repeated(FTSENT *e, NSMutableSet *known) {
    struct stat *s=e->fts_statp;
    if (s->st_nlink!=1 || s->st_blocks<1024) return NO;
    struct attrlist a={.bitmapcount=ATTR_BIT_MAP_COUNT,.forkattr=ATTR_CMNEXT_PRIVATESIZE|ATTR_CMNEXT_CLONEID};
    struct __attribute__((packed,aligned(4))) { uint32_t len; uint64_t own,clone; } out={0};
    if (getattrlist(e->fts_accpath,&a,&out,sizeof(out),FSOPT_NOFOLLOW|FSOPT_ATTR_CMN_EXTENDED)!=0
        || out.len!=sizeof(out) || out.own || !out.clone) return NO;
    uint64_t key[]={out.clone,(uint64_t)s->st_size,(uint64_t)s->st_blocks};
    NSData *k=[NSData dataWithBytes:key length:sizeof(key)];
    if ([known containsObject:k]) return YES;
    [known addObject:k]; return NO;
}
static NSDictionary *measure(BOOL daily, NSString **error) {
    NSDate *start=[NSDate date];
    NSString *root=rootPath(),*home=NSHomeDirectory();
    NSMutableDictionary *dirs=[NSMutableDictionary dictionary],*files=[NSMutableDictionary dictionary];
    NSMutableSet *links=[NSMutableSet set],*clones=[NSMutableSet set];
    char *args[]={strdup(root.fileSystemRepresentation),NULL};
    FTS *tree=fts_open(args,FTS_PHYSICAL|FTS_XDEV|FTS_NOCHDIR,NULL);
    free(args[0]);
    if (!tree) { *error=@"Не удалось открыть том данных.";return nil; }
    int denied=0,missed=0; int64_t shared=0; uint64_t count=0; dev_t device=0;
    BOOL failed=NO;
    // Keep a folder's own block count comparable to du, record shared bytes separately.
    while (!failed && !atomic_load_explicit(&stopScan,memory_order_relaxed)) {
        errno=0; FTSENT *e=fts_read(tree);
        if (!e) { failed=errno!=0;break; }
        if ((++count&4095)==0) atomic_store(&seenItems,count);
        if (e->fts_info==FTS_DNR || e->fts_info==FTS_ERR || e->fts_info==FTS_NS || e->fts_info==FTS_DC) {
            if (!e->fts_level) failed=YES;
            else if (e->fts_errno==EACCES || e->fts_errno==EPERM) denied++;
            else missed++;
            continue;
        }
        struct stat *st=e->fts_statp;
        if (!st) continue;
        if (!e->fts_level) device=st->st_dev;
        if (st->st_dev!=device) continue;
        if (e->fts_info==FTS_D) { e->fts_number=0; continue; }
        int64_t bytes=(int64_t)st->st_blocks*512;
        if (e->fts_info==FTS_DP) {
            bytes+=e->fts_number;
            if (e->fts_level<=10 && (bytes>=48000000 || e->fts_level<2 || !strcmp(e->fts_name,"DerivedData") ||
               !strcmp(e->fts_name,".codex") || !strcmp(e->fts_name,"Codex") || !strcmp(e->fts_name,"opencode"))) {
                @autoreleasepool { dirs[compact(e->fts_path,root.length,home)]=@(bytes); }
            }
        } else if (e->fts_info==FTS_F) {
            if (st->st_nlink>1) {
                NSNumber *inode=@(st->st_ino);
                if ([links containsObject:inode]) continue;
                [links addObject:inode];
            }
            if (bytes>=524288) @autoreleasepool {
                if (repeated(e,clones)) shared+=bytes;
                if (bytes>=250000000 || !strcmp(e->fts_name,"Docker.raw") || !strcmp(e->fts_name,"Docker.qcow2") ||
                    !strcmp(e->fts_name,"thread_history_1.sqlite") || !strcmp(e->fts_name,"disk.raw") ||
                    !strcmp(e->fts_name,"base.raw")) files[compact(e->fts_path,root.length,home)]=@(bytes);
            }
        }
        if (e->fts_level>0) e->fts_parent->fts_number+=(long)bytes;
    }
    fts_close(tree);
    if (atomic_load(&stopScan)) { *error=@"Замер остановлен. История сохранена.";return nil; }
    if (failed || ![dirs[@"/"] longLongValue]) { *error=@"Не удалось измерить том данных. Проверьте доступ к диску.";return nil; }
    NSDictionary *v=capacity();
    if (!v) { *error=@"Не удалось узнать ёмкость диска.";return nil; }
    NSDate *end=[NSDate date];
    return @{@"t":stamp(@"yyyy-MM-dd HH:mm:ss",end),@"ts":@([end timeIntervalSince1970]),@"v":v,
       @"d":dirs,@"m":files,@"shared":@(shared),@"denied":@(denied),@"missed":@(missed),@"daily":@(daily),
       @"elapsed":@((int)[end timeIntervalSinceDate:start])};
}
NSArray *history(void) {
    NSArray *names=[[NSFileManager.defaultManager contentsOfDirectoryAtPath:storePath() error:nil] sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray *rows=[NSMutableArray array];
    for (NSString *name in names.reverseObjectEnumerator) {
        if (![name hasPrefix:@"scan-"] || ![name hasSuffix:@".json"]) continue;
        @autoreleasepool {
            NSData *data=[NSData dataWithContentsOfFile:[storePath() stringByAppendingPathComponent:name]];
            NSDictionary *d=data?[NSJSONSerialization JSONObjectWithData:data options:0 error:nil]:nil;
            if ([d isKindOfClass:NSDictionary.class] && [d[@"d"] isKindOfClass:NSDictionary.class] &&
                [d[@"m"] isKindOfClass:NSDictionary.class] && [d[@"t"] isKindOfClass:NSString.class] &&
                [d[@"v"] isKindOfClass:NSDictionary.class] && [d[@"v"][@"total"] isKindOfClass:NSNumber.class]) {
                NSString *review=[storePath() stringByAppendingPathComponent:[@"analysis-" stringByAppendingString:name]];
                NSData *content=[NSData dataWithContentsOfFile:review];
                id reply=content?[NSJSONSerialization JSONObjectWithData:content options:0 error:nil]:nil;
                NSMutableDictionary *item=[d mutableCopy];item[@"record"]=name;
                // Legacy CLI errors no longer apply. Keep previous answers and all original files.
                if ([reply isKindOfClass:NSDictionary.class] &&
                    ([reply[@"answer"] isKindOfClass:NSString.class] ||
                     ([reply[@"source"] isEqual:@"chatgpt"] && [reply[@"problem"] isKindOfClass:NSString.class])))
                    item[@"review"]=reply;
                [rows insertObject:item atIndex:0];
            }
        }
        if (rows.count>=60) break;
    }
    return rows;
}
static BOOL render(NSArray *rows) {
    NSString *template=[NSString stringWithContentsOfFile:[NSBundle.mainBundle pathForResource:@"report" ofType:@"html"] encoding:NSUTF8StringEncoding error:nil];
    NSMutableArray *payload=[rows mutableCopy];
    if(!payload.count)return NO;
    NSMutableDictionary *latest=[payload.lastObject mutableCopy];
    latest[@"summary"]=brief(rows);
    [latest removeObjectForKey:@"record"];
    payload[payload.count-1]=latest;
    NSData *json=[NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!json || ![template containsString:@"/*DATA*/"]) return NO;
    NSString *safe=[[[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] stringByReplacingOccurrencesOfString:@"<" withString:@"\\u003c"];
    return [[template stringByReplacingOccurrencesOfString:@"/*DATA*/" withString:safe] writeToFile:reportPath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
}
static int lockHistory(NSString **error) {
    int lock=open([storePath() stringByAppendingPathComponent:@"scan.lock"].fileSystemRepresentation,O_CREAT|O_RDWR|O_NOFOLLOW,0600);
    if (lock<0 || flock(lock,LOCK_EX|LOCK_NB)){
        if(lock>=0)close(lock);
        *error=@"История недоступна или уже идёт замер.";return -1;
    }
    return lock;
}
BOOL rebuildReport(NSString **message) {
    int lock=lockHistory(message);
    if (lock<0) return NO;
    @try {
        if (render(history())) return YES;
        *message=@"Не удалось обновить отчёт. Проверьте доступ к истории и свободное место.";
        return NO;
    } @finally {close(lock);}
}
static NSDictionary *attachReview(NSString **error) {
    NSArray *rows=history();
    NSDictionary *last=rows.lastObject;
    if(!last){*error=@"Сначала проведите замер.";return nil;}
    atomic_store(&reviewing,true);
    NSDictionary *result=askChatGPT(rows);
    atomic_store(&reviewing,false);
    if (!result || atomic_load(&stopScan)){*error=@"Разбор остановлен. Замер сохранён.";return nil;}
    NSString *file=[storePath() stringByAppendingPathComponent:[@"analysis-" stringByAppendingString:last[@"record"]]];
    if (!result[@"answer"]) {
        *error=result[@"problem"]?:@"Ответ от ChatGPT не получен. Замер сохранён.";
        if (last[@"review"][@"answer"]) return nil;
    }
    NSMutableDictionary *reply=[result mutableCopy];
    reply[@"source"]=@"chatgpt";
    NSData *data=[NSJSONSerialization dataWithJSONObject:reply options:0 error:nil];
    if (![data writeToFile:file options:NSDataWritingAtomic error:nil] || !render(history())) {
        *error=@"Не удалось сохранить разбор. Сам замер сохранён.";return nil;
    }
    return result[@"answer"]?last:nil;
}
NSDictionary *reviewLast(NSString **error) {
    int lock=lockHistory(error);
    if (lock<0) return nil;
    @try{return attachReview(error);}@finally{close(lock);}
}
NSDictionary *takeSnapshot(BOOL daily, NSString **message) {
    @autoreleasepool {
        if (![NSFileManager.defaultManager createDirectoryAtPath:storePath() withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:nil]) {
            *message=@"Не удалось создать папку истории."; return nil;
        }
        int lock=lockHistory(message);
        if (lock<0) return nil;
        @try {
            if (daily) {
                NSString *today=stamp(@"yyyy-MM-dd",NSDate.date);
                for (NSDictionary *s in history().reverseObjectEnumerator) {
                    if ([s[@"daily"] boolValue] && [s[@"t"] hasPrefix:today]) {
                       if (!render(history())) { *message=@"Не удалось обновить отчёт.";return nil; }
                       return s;
                    }
                }
            }
            NSDictionary *s=measure(daily,message);
            if (!s || atomic_load(&stopScan)) return nil;
            NSData *data=[NSJSONSerialization dataWithJSONObject:s options:0 error:nil];
            NSString *name=[NSString stringWithFormat:@"scan-%013lld-%@.json",llround([s[@"ts"] doubleValue]*1000),NSUUID.UUID.UUIDString];
            if (![data writeToFile:[storePath() stringByAppendingPathComponent:name] options:NSDataWritingAtomic error:nil]) {
                *message=@"Не удалось записать историю. Проверьте свободное место.";return nil;
            }
            if (!render(history())) { *message=@"Замер сохранён, но записать отчёт не удалось.";return nil; }
            if (automaticReview() && !atomic_load(&stopScan))attachReview(message);
            return s;
        } @finally { close(lock); }
    }
}
