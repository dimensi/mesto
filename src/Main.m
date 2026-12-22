#import <Cocoa/Cocoa.h>
#import <unistd.h>
#import <sys/stat.h>
#import "Review.h"
#import "ChatGPT.h"

static NSString * const label=@"local.mesto.snapshot";
static NSString *agentPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents/local.mesto.snapshot.plist"];
}
static NSDictionary *agent(void) {
    return @{@"Label":label,@"ProgramArguments":@[NSBundle.mainBundle.executablePath,@"--daily"],
             @"StartCalendarInterval":@{@"Hour":@13,@"Minute":@0},@"ProcessType":@"Background",@"Nice":@15};
}
static BOOL launchctl(NSArray *args) {
    NSTask *task=[NSTask new]; task.executableURL=[NSURL fileURLWithPath:@"/bin/launchctl"];
    task.arguments=args; task.standardOutput=NSFileHandle.fileHandleWithNullDevice;
    task.standardError=NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:nil]) return NO;
    [task waitUntilExit]; return task.terminationStatus==0;
}
static NSString *domain(void) { return [NSString stringWithFormat:@"gui/%d",getuid()]; }
static NSString *job(void) { return [domain() stringByAppendingPathComponent:label]; }
static BOOL registered(void) { return launchctl(@[@"print",job()]); }
static NSString *schedule(BOOL on) {
    NSFileManager *fm=NSFileManager.defaultManager;
    NSString *path=agentPath();
    NSDictionary *old=[NSDictionary dictionaryWithContentsOfFile:path];
    if ([fm fileExistsAtPath:path] && (![old[@"Label"] isEqual:label] ||
        ![old[@"ProgramArguments"] isKindOfClass:NSArray.class] ||
        [old[@"ProgramArguments"] count]!=2 || ![old[@"ProgramArguments"][1] isEqual:@"--daily"] ||
        ![old[@"ProgramArguments"][0] isKindOfClass:NSString.class] ||
        ![old[@"ProgramArguments"][0] hasSuffix:@"/Contents/MacOS/Mesto"]))
        return @"Путь расписания занят другим файлом. Изменений нет.";
    if (on && [NSBundle.mainBundle.bundlePath containsString:@"/AppTranslocation/"])
        return @"Переместите «Место» в «Программы» и запустите оттуда, чтобы включить расписание.";
    BOOL loaded=registered();
    if (loaded && !old) return @"Такое имя уже занято в планировщике. Изменений нет.";
    if (loaded && !launchctl(@[@"bootout",job()])) return @"Не удалось отключить текущее расписание.";
    if (!on) {
        if (old && ![fm removeItemAtPath:path error:nil]) return @"Не удалось убрать файл расписания.";
        return nil;
    }
    if (![fm createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil] ||
        ![agent() writeToFile:path atomically:YES] || !launchctl(@[@"bootstrap",domain(),path])) {
        if (old) { [old writeToFile:path atomically:YES]; if (loaded) launchctl(@[@"bootstrap",domain(),path]); }
        else if ([[NSDictionary dictionaryWithContentsOfFile:path] isEqual:agent()]) [fm removeItemAtPath:path error:nil];
        return @"Не удалось включить расписание. Проверьте разрешение фоновых задач в настройках macOS.";
    }
    return nil;
}
static NSString *gb(NSNumber *n) {
    return [[NSString stringWithFormat:@"%.2f ГБ",n.doubleValue/1e9] stringByReplacingOccurrencesOfString:@"." withString:@","];
}
static void setAutomaticReview(BOOL enabled) {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:@"ChatGPTReviewAfterScanV2"];
}

@interface Window : NSObject<NSApplicationDelegate,NSWindowDelegate>
@property(strong) NSWindow *panel;
@property(strong) NSTextField *amount,*info,*state,*account,*hint;
@property(strong) NSButton *scan,*open,*daily,*autoReview,*review,*login;
@property(strong) NSProgressIndicator *progress;
@property(strong) NSTimer *timer;
@property BOOL running,quit,signingIn,signingOut,cancelling,rendering,hasSnapshot;
@end
@implementation Window
- (NSTextField *)text:(NSString *)value frame:(NSRect)frame size:(CGFloat)size bold:(BOOL)b {
    NSTextField *field=[NSTextField wrappingLabelWithString:value];
    field.frame=frame;field.font=[NSFont systemFontOfSize:size weight:b?NSFontWeightSemibold:NSFontWeightRegular];
    field.textColor=b?NSColor.labelColor:NSColor.secondaryLabelColor;
    [self.panel.contentView addSubview:field];return field;
}
- (NSButton *)button:(NSString *)title frame:(NSRect)r action:(SEL)a {
    NSButton *btn=[NSButton buttonWithTitle:title target:self action:a];
    btn.bezelStyle=NSBezelStyleRounded;btn.controlSize=NSControlSizeLarge;btn.frame=r;
    [self.panel.contentView addSubview:btn];return btn;
}
- (void)updateActions {
    BOOL busy=self.running||self.signingIn||self.signingOut||self.rendering;
    BOOL connected=chatConnected();
    self.scan.enabled=self.running?!atomic_load(&stopScan):!busy;
    self.scan.keyEquivalent=busy?@"":@"\r";
    self.open.enabled=!busy && self.hasSnapshot;
    self.daily.enabled=!busy;
    self.autoReview.enabled=connected && !busy;
    self.autoReview.state=automaticReview()?NSControlStateValueOn:NSControlStateValueOff;
    self.review.enabled=connected && self.hasSnapshot && !busy;
    self.login.enabled=!self.cancelling && (!busy || self.signingIn);
    self.login.keyEquivalent=self.signingIn?@"\e":@"";
    self.login.frame=(connected && !self.signingIn)?NSMakeRect(407,155,107,43):NSMakeRect(280,155,234,43);
    self.account.frame=NSMakeRect(32,151,NSMinX(self.login.frame)-43,21);
    if(self.signingIn) {
        self.login.title=@"Отменить вход";
        self.account.stringValue=self.cancelling?@"Отменяю вход…":@"Завершите вход в браузере";
    } else if(self.signingOut) {
        self.login.title=@"Выйти";
        self.account.stringValue=@"Отключаю аккаунт…";
    } else if(connected) {
        self.login.title=@"Выйти";
        NSString *name=chatAccountLabel();
        self.account.stringValue=name.length?[@"Подключён · " stringByAppendingString:name]:@"Подключён";
    } else {
        self.login.title=@"Продолжить с ChatGPT";
        self.account.stringValue=@"Не подключён";
    }
    self.account.toolTip=self.account.stringValue;
    self.hint.stringValue=connected?
        @"Подробный разбор расходует лимит подписки. ChatGPT получит сводку без путей и имён файлов. «Место» не читает ваши чаты.":
        @"Вход через браузер не отправляет замер. Разбор по подписке покажет, что выросло и что стоит проверить. Результат появится в отчёте.";
}
- (void)refresh {
    NSDictionary *s=history().lastObject;
    self.hasSnapshot=(s!=nil);
    self.scan.title=s?@"Новый замер":@"Начать замер";
    self.amount.stringValue=s?[NSString stringWithFormat:@"%@ свободно",gb(s[@"v"][@"free"])]:@"Что занимает место?";
    self.progress.hidden=!s;
    self.progress.indeterminate=NO;
    if (s) {
        NSDate *d=[NSDate dateWithTimeIntervalSince1970:[s[@"ts"] doubleValue]];
        NSDateFormatter *fmt=[NSDateFormatter new];fmt.locale=[NSLocale localeWithLocaleIdentifier:@"ru_RU"];
        fmt.dateFormat=@"d MMMM yyyy, HH:mm";NSString *when=[fmt stringFromDate:d];
        self.info.stringValue=[NSString stringWithFormat:@"Из %@  ·  Последний замер %@",gb(s[@"v"][@"total"]),when];
        double total=[s[@"v"][@"total"] doubleValue],free=[s[@"v"][@"free"] doubleValue];
        self.progress.doubleValue=total>0?(1.-free/total)*100.:0.;
        self.progress.toolTip=[NSString stringWithFormat:@"Занято %@ из %@",gb(@(total-free)),gb(@(total))];
        self.progress.accessibilityLabel=@"Занято на диске";
    } else self.info.stringValue=@"Папки, крупные файлы и кэши на этом Mac";
    self.state.stringValue=s?@"В отчёте видны размеры папок. В разделе «Изменения» можно сравнить замеры.":@"Первый замер займёт несколько минут. Отчёт откроется в браузере. Файлы останутся на месте.";
    [self updateActions];
}
- (void)buildPanel {
    self.panel=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,540,480) styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable backing:NSBackingStoreBuffered defer:NO];
    self.panel.title=@"Место"; self.panel.releasedWhenClosed=NO; self.panel.delegate=self;
    NSImageView *icon=[NSImageView imageViewWithImage:NSApp.applicationIconImage];icon.frame=NSMakeRect(24,388,72,72);
    [self.panel.contentView addSubview:icon];
    self.amount=[self text:@"" frame:NSMakeRect(106,419,414,37) size:26 bold:YES];
    self.info=[self text:@"" frame:NSMakeRect(107,393,408,23) size:13 bold:NO];
    self.progress=[[NSProgressIndicator alloc] initWithFrame:NSMakeRect(32,369,476,12)];
    [self.panel.contentView addSubview:self.progress];
    self.state=[self text:@"" frame:NSMakeRect(32,318,476,40) size:14 bold:NO];
    self.state.accessibilityRole=NSAccessibilityStaticTextRole;
    self.scan=[self button:@"Начать замер" frame:NSMakeRect(26,273,238,43) action:@selector(begin:)];
    self.open=[self button:@"Открыть отчёт" frame:NSMakeRect(271,273,243,43) action:@selector(show:)];
    self.daily=[NSButton checkboxWithTitle:@"Измерять ежедневно в 13:00 по местному времени" target:self action:@selector(toggle:)];
    self.daily.frame=NSMakeRect(30,237,477,26);
    self.daily.state=[NSFileManager.defaultManager fileExistsAtPath:agentPath()]?NSControlStateValueOn:NSControlStateValueOff;
    [self.panel.contentView addSubview:self.daily];

    NSBox *divider=[NSBox new];divider.boxType=NSBoxSeparator;divider.frame=NSMakeRect(32,220,476,1);
    [self.panel.contentView addSubview:divider];
    [self text:@"ChatGPT" frame:NSMakeRect(32,177,235,24) size:18 bold:YES];
    self.account=[self text:@"" frame:NSMakeRect(32,151,235,21) size:13 bold:NO];
    self.account.maximumNumberOfLines=1;self.account.lineBreakMode=NSLineBreakByTruncatingTail;
    self.login=[self button:@"Продолжить с ChatGPT" frame:NSMakeRect(280,155,234,43) action:@selector(authenticate:)];
    self.hint=[self text:@"" frame:NSMakeRect(32,99,476,44) size:13 bold:NO];
    self.review=[self button:@"Разобрать последний замер" frame:NSMakeRect(26,54,298,43) action:@selector(once:)];
    NSButton *usage=[NSButton buttonWithTitle:@"Управлять лимитами" target:self action:@selector(usage:)];
    usage.bordered=NO;usage.contentTintColor=NSColor.linkColor;usage.font=[NSFont systemFontOfSize:13];
    usage.image=[NSImage imageWithSystemSymbolName:@"arrow.up.right" accessibilityDescription:@"Открыть в браузере"];
    usage.imagePosition=NSImageRight;usage.frame=NSMakeRect(332,58,181,34);
    [self.panel.contentView addSubview:usage];
    self.autoReview=[NSButton checkboxWithTitle:@"Разбирать каждый новый замер" target:self action:@selector(changeReview:)];
    self.autoReview.frame=NSMakeRect(30,17,477,26);
    [self.panel.contentView addSubview:self.autoReview];
    [self refresh];
}
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    NSMenu *menu=[NSMenu new];NSMenuItem *item=[NSMenuItem new];[menu addItem:item];item.submenu=[NSMenu new];
    [item.submenu addItemWithTitle:@"Закрыть «Место»" action:@selector(terminate:) keyEquivalent:@"q"];
    NSApp.mainMenu=menu;
    [self buildPanel];[self.panel center];[self.panel makeKeyAndOrderFront:nil];[NSApp activateIgnoringOtherApps:YES];
}
- (void)applicationDidBecomeActive:(NSNotification *)note {
    if(self.panel && !self.running && !self.signingIn && !self.signingOut && !self.rendering && !self.panel.attachedSheet)
        [self refresh];
}
- (void)tell:(NSString *)message {
    NSAlert *a=[NSAlert new];a.messageText=@"Место";a.informativeText=message;
    [a beginSheetModalForWindow:self.panel completionHandler:nil];
}
- (void)usage:(id)sender {
    if (![NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"https://chatgpt.com/settings/usage"]])
        [self tell:@"Откройте https://chatgpt.com/settings/usage в браузере."];
}
- (void)welcome {
    NSUserDefaults *prefs=NSUserDefaults.standardUserDefaults;
    if ([prefs boolForKey:@"ChatGPTWelcomeV2"]) return;
    [prefs setBool:YES forKey:@"ChatGPTWelcomeV2"];
    NSAlert *a=[NSAlert new];a.messageText=@"Подписка ChatGPT подключена";
    a.informativeText=@"Каждый разбор расходует лимит подписки. Изменить лимит можно в настройках ChatGPT. При входе замеры не отправлялись.";
    [a addButtonWithTitle:@"Понятно"];[a addButtonWithTitle:@"Управлять лимитами"];
    [a beginSheetModalForWindow:self.panel completionHandler:^(NSModalResponse r){
        if(r==NSAlertSecondButtonReturn)[self usage:nil];
    }];
}
- (void)authenticate:(id)sender {
    if(self.signingIn) {
        self.cancelling=YES;chatCancel();[self updateActions];return;
    }
    if(self.running || self.signingOut || self.rendering)return;
    BOOL exitAccount=chatConnected();
    // A new connection must never inherit consent from a previous session.
    setAutomaticReview(NO);
    if(!exitAccount)chatPrepareSignIn();
    self.signingIn=!exitAccount;self.signingOut=exitAccount;
    [self updateActions];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
        NSString *error=nil;
        BOOL ok=exitAccount?chatSignOut(&error):chatSignIn(&error);
        dispatch_async(dispatch_get_main_queue(),^{
            BOOL cancelled=self.cancelling;
            self.signingIn=NO;self.signingOut=NO;self.cancelling=NO;
            if(self.quit){[NSApp replyToApplicationShouldTerminate:YES];return;}
            [self refresh];
            if(cancelled && !ok){self.state.stringValue=@"Вход отменён. Замеры остались на Mac.";return;}
            if(error.length || !ok){[self tell:error?:@"Не удалось изменить подключение ChatGPT."];return;}
            if(exitAccount)self.state.stringValue=@"Вы вышли из ChatGPT. Авторазбор выключен, история сохранена.";
            else {[NSApp activateIgnoringOtherApps:YES];[self welcome];}
        });
    });
}
- (void)toggle:(id)sender {
    BOOL on=self.daily.state==NSControlStateValueOn;
    NSString *err=schedule(on);
    self.daily.state=[NSFileManager.defaultManager fileExistsAtPath:agentPath()]?NSControlStateValueOn:NSControlStateValueOff;
    if(err)[self tell:err];else self.state.stringValue=on?@"Фоновый замер включён. Перед перемещением приложения снимите галочку.":@"Фоновый замер выключен. История сохранена.";
}
- (void)openReport {
    if (![NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:reportPath()]])
        [self tell:@"Не удалось открыть HTML в браузере. Отчёт в ~/Library/Application Support/Mesto Local."];
}
- (void)show:(id)sender {
    self.rendering=YES;[self updateActions];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
        NSString *error=nil;BOOL ready=rebuildReport(&error);
        dispatch_async(dispatch_get_main_queue(),^{
            self.rendering=NO;
            if(self.quit){[NSApp replyToApplicationShouldTerminate:YES];return;}
            [self refresh];if(ready)[self openReport];else [self tell:error];
        });
    });
}
- (BOOL)confirmReview:(BOOL)automatic {
    NSAlert *a=[NSAlert new];
    a.messageText=automatic?@"Разбирать каждый новый замер?":@"Разобрать последний замер в ChatGPT?";
    NSString *when=automatic?
        @"После каждого ручного и фонового замера «Место» будет отправлять сводку в OpenAI. Вы можете выключить это в любой момент.":
        @"«Место» один раз отправит сводку в OpenAI. Точный текст есть в отчёте в разделе «Запрос для ИИ».";
    a.informativeText=[when stringByAppendingString:@"\n\nВ сводке только размеры категорий, их изменения и статистика замера. Пути, имена и содержимое файлов не передаются. Доступа к чатам нет.\n\nДля подробного разбора выбрана GPT-6.1 Terra с высоким уровнем рассуждения. Если её нет в списке доступных моделей, запрос получит GPT-6 Luna с тем же уровнем.\n\nРазбор расходует лимит подписки ChatGPT. Результат появится в локальном отчёте."];
    [a addButtonWithTitle:automatic?@"Включить":@"Разобрать"];
    [a addButtonWithTitle:@"Отмена"];
    return [a runModal]==NSAlertFirstButtonReturn;
}
- (void)changeReview:(id)sender {
    BOOL enabled=self.autoReview.state==NSControlStateValueOn;
    if(enabled && (![self confirmReview:YES] || !chatConnected())){[self updateActions];return;}
    setAutomaticReview(enabled);
    self.state.stringValue=enabled?@"Авторазбор включён со следующего замера. Последний замер можно разобрать отдельно.":@"Авторазбор выключен. Новые замеры останутся на Mac.";
}
- (void)once:(id)sender {
    if(self.review.enabled && [self confirmReview:NO] && chatConnected())[self begin:self.review];
}
- (void)begin:(id)sender {
    if (self.running) {atomic_store(&stopScan,true);self.scan.enabled=NO;self.state.stringValue=@"Останавливаю…";return;}
    if (self.signingIn || self.signingOut || self.rendering)return;
    atomic_store(&stopScan,false);atomic_store(&seenItems,0);
    BOOL only=(sender==self.review);
    self.running=YES;self.scan.title=@"Остановить";[self updateActions];
    self.state.stringValue=only?@"Готовлю разбор…":@"Считаю размеры папок…";
    self.progress.indeterminate=YES;self.progress.hidden=NO;self.progress.accessibilityLabel=@"Выполняется";
    self.progress.toolTip=nil;[self.progress startAnimation:self];
    self.timer=[NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer){
        if (!atomic_load(&stopScan)) self.state.stringValue=(only||atomic_load(&reviewing))?@"ChatGPT разбирает сводку…":[NSString stringWithFormat:@"Считаю размеры папок… Проверено около %@ объектов.",[NSNumberFormatter localizedStringFromNumber:@(atomic_load(&seenItems)) numberStyle:NSNumberFormatterDecimalStyle]];
    }];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
        NSString *issue=nil;
        NSDictionary *s=only?reviewLast(&issue):takeSnapshot(NO,&issue);
        dispatch_async(dispatch_get_main_queue(),^{
            self.running=NO;[self.timer invalidate];self.timer=nil;
            [self.progress stopAnimation:self];
            if(self.quit){[NSApp replyToApplicationShouldTerminate:YES];return;}
            [self refresh];
            if(atomic_load(&stopScan)){self.state.stringValue=issue?:@"Остановлено.";return;}
            if(s)[self openReport];
            else if(issue.length)[self tell:issue];
        });
    });
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {return YES;}
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    if(!self.running && !self.signingIn && !self.signingOut && !self.rendering)return NSTerminateNow;
    self.quit=YES;
    if(self.signingIn)chatCancel();
    if(self.running)atomic_store(&stopScan,true);
    return NSTerminateLater;
}
@end
int main(int argc,const char **argv) {
    @autoreleasepool {
        umask(0077);
        if (argc==2 && !strcmp(argv[1],"--daily")) {
            NSString *err=nil;return takeSnapshot(YES,&err)?0:1;
        }
        [NSApplication sharedApplication];[NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        __attribute__((objc_precise_lifetime)) Window *app=[Window new]; NSApp.delegate=app;[NSApp run];
    }
    return 0;
}
