// Lockscreen Restore iOS 18.0-18.1 Port  (companion tweak, v0.2)
//
// Diagnostics only. It changes no behaviour. It writes to
//   /var/mobile/Library/LockScreenRestore/port.log
// what LockScreenRestore is doing when
//   1. a live wallpaper is touched and held (does the player start?),
//   2. wallpapers are listed / downloaded from GitHub (what comes back?).

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <substrate.h>

static NSString *const kLogPath = @"/var/mobile/Library/LockScreenRestore/port.log";

#pragma mark - Logging

static void LSRLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void LSRLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[LSRPort] %@", msg);

    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("lsrport.log", DISPATCH_QUEUE_SERIAL);
    });
    NSString *proc = [[NSProcessInfo processInfo] processName];
    dispatch_async(q, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:[kLogPath stringByDeletingLastPathComponent]
      withIntermediateDirectories:YES attributes:nil error:nil];
        NSDictionary *attrs = [fm attributesOfItemAtPath:kLogPath error:nil];
        if ([attrs fileSize] > 512 * 1024) [fm removeItemAtPath:kLogPath error:nil];

        NSString *line = [NSString stringWithFormat:@"%@ [%@] %@\n", [NSDate date], proc, msg];
        NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:kLogPath];
        if (!h) {
            [line writeToFile:kLogPath atomically:NO encoding:NSUTF8StringEncoding error:nil];
            return;
        }
        [h seekToEndOfFile];
        [h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [h closeFile];
    });
}

static id LSRIvar(id obj, const char *name) {
    if (!obj) return nil;
    Ivar iv = class_getInstanceVariable([obj class], name);
    return iv ? object_getIvar(obj, iv) : nil;
}

#pragma mark - Snapshot of LockScreenRestore's files

static void LSRSnapshot(NSString *tag) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *roots = @[@"/var/mobile/Library/Caches/LockScreenRestore",
                       @"/var/mobile/Library/LockScreenRestore"];
    for (NSString *root in roots) {
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:root isDirectory:&isDir] || !isDir) {
            LSRLog(@"[%@] %@ does not exist", tag, root);
            continue;
        }
        NSUInteger n = 0;
        NSMutableString *out = [NSMutableString string];
        for (NSString *rel in [fm enumeratorAtPath:root]) {
            if ([rel isEqualToString:@"port.log"]) continue;
            NSDictionary *a = [fm attributesOfItemAtPath:[root stringByAppendingPathComponent:rel] error:nil];
            if ([a.fileType isEqualToString:NSFileTypeDirectory]) continue;
            if (n < 60) [out appendFormat:@"\n    %@ (%llu bytes)", rel, a.fileSize];
            n++;
        }
        LSRLog(@"[%@] %@: %lu files%@", tag, root, (unsigned long)n, out);
    }

    NSData *d = [NSData dataWithContentsOfFile:@"/var/mobile/Library/Caches/LockScreenRestore/tree.json"];
    if (d) {
        NSUInteger hn = MIN(d.length, (NSUInteger)300);
        NSUInteger tn = MIN(d.length, (NSUInteger)160);
        NSString *head = [[NSString alloc] initWithData:[d subdataWithRange:NSMakeRange(0, hn)]
                                               encoding:NSUTF8StringEncoding];
        NSString *tail = [[NSString alloc] initWithData:[d subdataWithRange:NSMakeRange(d.length - tn, tn)]
                                               encoding:NSUTF8StringEncoding];
        LSRLog(@"[%@] tree.json %lu bytes\n    starts: %@\n    ends: %@",
               tag, (unsigned long)d.length, head ?: @"<not text>", tail ?: @"<not text>");
    } else {
        LSRLog(@"[%@] tree.json not present", tag);
    }
}

#pragma mark - Network tracking (works for any NSURLSession task style)

static const void *kLoggedKey = &kLoggedKey;

static BOOL LSRWatchedURL(NSURL *url) {
    NSString *host = url.host.lowercaseString;
    return [host isEqualToString:@"api.github.com"] ||
           [host hasSuffix:@"githubusercontent.com"] ||
           [host isEqualToString:@"github.com"];
}

static void LSRTrackTask(NSURLSessionTask *t) {
    NSURL *u = t.originalRequest.URL ?: t.currentRequest.URL;
    if (!u || !LSRWatchedURL(u)) return;
    if (objc_getAssociatedObject(t, kLoggedKey)) return;
    objc_setAssociatedObject(t, kLoggedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    LSRLog(@"task resume %@", u.absoluteString);
    void (^check)(NSString *) = ^(NSString *when) {
        NSHTTPURLResponse *r = [t.response isKindOfClass:[NSHTTPURLResponse class]]
                                   ? (NSHTTPURLResponse *)t.response : nil;
        LSRLog(@"task %@ %@ state=%ld status=%ld error=%@ bytes=%lld/%lld rateRemaining=%@",
               when, u.absoluteString, (long)t.state, (long)r.statusCode, t.error,
               t.countOfBytesReceived, t.countOfBytesExpectedToReceive,
               r.allHeaderFields[@"x-ratelimit-remaining"]);
    };
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{ check(@"after 3s"); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{ check(@"after 20s"); });
}

@interface __NSCFLocalSessionTask : NSURLSessionTask
@end

%group NET

%hook NSURLSessionTask
- (void)resume {
    %orig;
    LSRTrackTask(self);
}
%end

%hook __NSCFLocalSessionTask
- (void)resume {
    %orig;
    LSRTrackTask(self);
}
%end

%end // NET

#pragma mark - LockScreenRestore's own live wallpaper classes

static void LSRDumpClass(const char *name) {
    Class c = objc_getClass(name);
    if (!c) {
        LSRLog(@"class %s NOT FOUND (LockScreenRestore not loaded in this process?)", name);
        return;
    }
    NSMutableArray *methods = [NSMutableArray array];
    unsigned int n = 0;
    Method *ml = class_copyMethodList(c, &n);
    for (unsigned int i = 0; i < n; i++) [methods addObject:NSStringFromSelector(method_getName(ml[i]))];
    free(ml);
    NSMutableArray *ivars = [NSMutableArray array];
    Ivar *il = class_copyIvarList(c, &n);
    for (unsigned int i = 0; i < n; i++) [ivars addObject:[NSString stringWithUTF8String:ivar_getName(il[i])]];
    free(il);
    LSRLog(@"class %s : %s\n    methods: %@\n    ivars: %@", name,
           class_getName(class_getSuperclass(c)),
           [methods componentsJoinedByString:@", "], [ivars componentsJoinedByString:@", "]);
}

static void LSRLogPlayer(id view, NSString *why) {
    id player = LSRIvar(view, "_player");
    id url = LSRIvar(view, "_videoURL");
    if ([player isKindOfClass:[AVPlayer class]]) {
        AVPlayer *p = player;
        LSRLog(@"%@: rate=%.2f itemStatus=%ld itemError=%@ url=%@ fileExists=%d",
               why, p.rate, (long)p.currentItem.status, p.currentItem.error, url,
               [url isKindOfClass:[NSURL class]]
                   ? (int)[[NSFileManager defaultManager] fileExistsAtPath:[(NSURL *)url path]] : -1);
    } else {
        LSRLog(@"%@: no AVPlayer yet (player=%@ url=%@)", why, player, url);
    }
}

static void (*orig_playVideo)(id, SEL);
static void new_playVideo(id self, SEL _cmd) {
    LSRLog(@"playVideo called on %@", self);
    orig_playVideo(self, _cmd);
    LSRLogPlayer(self, @"playVideo immediately");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 700 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        LSRLogPlayer(self, @"playVideo +0.7s");
    });
}

static void (*orig_stopVideo)(id, SEL);
static void new_stopVideo(id self, SEL _cmd) {
    LSRLog(@"stopVideo called");
    orig_stopVideo(self, _cmd);
}

static void (*orig_handlePress)(id, SEL, id);
static void new_handlePress(id self, SEL _cmd, id g) {
    LSRLog(@"handlePress: state=%ld", [g respondsToSelector:@selector(state)] ? (long)[(UIGestureRecognizer *)g state] : -1L);
    orig_handlePress(self, _cmd, g);
}

static void (*orig_pressed)(id, SEL, id);
static void new_pressed(id self, SEL _cmd, id g) {
    LSRLog(@"_pressed: state=%ld", [g respondsToSelector:@selector(state)] ? (long)[(UIGestureRecognizer *)g state] : -1L);
    orig_pressed(self, _cmd, g);
}

static void LSRHook(const char *cls, SEL sel, IMP repl, IMP *orig) {
    Class c = objc_getClass(cls);
    if (!c || !class_getInstanceMethod(c, sel)) {
        LSRLog(@"hook skipped: -[%s %@] does not exist", cls, NSStringFromSelector(sel));
        return;
    }
    MSHookMessageEx(c, sel, repl, orig);
    LSRLog(@"hooked -[%s %@]", cls, NSStringFromSelector(sel));
}

static void LSRInstallLiveHooks(void) {
    LSRDumpClass("LSRLiveWallpaperView");
    LSRDumpClass("LSRWallpaperPressHandler");
    LSRHook("LSRLiveWallpaperView", @selector(playVideo), (IMP)new_playVideo, (IMP *)&orig_playVideo);
    LSRHook("LSRLiveWallpaperView", @selector(stopVideo), (IMP)new_stopVideo, (IMP *)&orig_stopVideo);
    LSRHook("LSRWallpaperPressHandler", @selector(handlePress:), (IMP)new_handlePress, (IMP *)&orig_handlePress);
    LSRHook("LSRWallpaperPressHandler", @selector(_pressed:), (IMP)new_pressed, (IMP *)&orig_pressed);
}

#pragma mark - Init

%ctor {
    NSString *proc = [[NSProcessInfo processInfo] processName];
    if (![proc isEqualToString:@"SpringBoard"] && ![proc isEqualToString:@"Preferences"]) return;

    LSRLog(@"v0.2 loaded in %@ (iOS %@)", proc, [[UIDevice currentDevice] systemVersion]);
    %init(NET);

    // LockScreenRestore loads after this tweak, so wait for its classes to exist.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        LSRInstallLiveHooks();
        LSRSnapshot(@"t+3s");
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        LSRSnapshot(@"t+30s");
    });
}
