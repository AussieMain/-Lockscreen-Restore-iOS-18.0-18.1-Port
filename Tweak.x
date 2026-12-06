// Lockscreen Restore iOS 18.0-18.1 Port  (companion tweak, v0.1)
//
// 1. SpringBoard: inspects and repairs the lock screen's own press-and-hold
//    gesture (_posterSwitcherGestureRecognizer) and logs why hold-to-edit fails.
// 2. Preferences (Settings): logs every wallpaper download request/response
//    to GitHub so we can see exactly why "Download Failed" happens.
//
// Log file: /var/mobile/Library/LockScreenRestore/port.log
// Kill switch for the gesture repair: create an empty file
//   /var/mobile/Documents/lsrport-no-heal
// (logging stays on).

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static NSString *const kLogPath = @"/var/mobile/Library/LockScreenRestore/port.log";
static NSString *const kNoHealPath = @"/var/mobile/Documents/lsrport-no-heal";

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

#pragma mark - SpringBoard: hold-to-edit

@interface CSCoverSheetViewController : UIViewController
- (void)_setupPosterSwitcherGestureRecognizer;
@end

@interface CSPosterSwitcherActivationManager : NSObject
@end

static BOOL gInspecting = NO;

static void LSRInspect(UIViewController *vc, NSString *why) {
    if (gInspecting) return;
    gInspecting = YES;

    UILongPressGestureRecognizer *g = LSRIvar(vc, "_posterSwitcherGestureRecognizer");
    LSRLog(@"[%@] gesture=%@ gestureView=%@ enabled=%d minDuration=%.2f delegate=%@ vcView=%@ window=%@",
           why, g, g.view, g.enabled, g.minimumPressDuration, g.delegate, vc.view, vc.view.window);

    BOOL heal = ![[NSFileManager defaultManager] fileExistsAtPath:kNoHealPath];
    if (heal) {
        if (!g && [vc respondsToSelector:@selector(_setupPosterSwitcherGestureRecognizer)]) {
            LSRLog(@"gesture missing, running _setupPosterSwitcherGestureRecognizer");
            [(CSCoverSheetViewController *)vc _setupPosterSwitcherGestureRecognizer];
            g = LSRIvar(vc, "_posterSwitcherGestureRecognizer");
        }
        if (g) {
            if (!g.enabled) {
                g.enabled = YES;
                LSRLog(@"re-enabled gesture");
            }
            if (g.view != vc.view && vc.view) {
                LSRLog(@"gesture was on %@, moving to the cover sheet view", g.view);
                [g.view removeGestureRecognizer:g];
                [vc.view addGestureRecognizer:g];
            }
            if (g.minimumPressDuration > 0.8) {
                LSRLog(@"minimumPressDuration %.2f -> 0.5", g.minimumPressDuration);
                g.minimumPressDuration = 0.5;
            }
        }
    }
    gInspecting = NO;
}

%group SB

%hook CSCoverSheetViewController

- (void)_setupPosterSwitcherGestureRecognizer {
    %orig;
    LSRInspect(self, @"setup");
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    LSRInspect(self, @"viewDidAppear");
}

- (void)_handlePosterSwitcherActivation:(UILongPressGestureRecognizer *)activation {
    LSRLog(@"activation gesture state=%ld location=%@",
           (long)activation.state,
           NSStringFromCGPoint([activation locationInView:activation.view]));
    %orig;
}

%end

%hook CSPosterSwitcherActivationManager

- (void)activateWithHandler:(id)handler onFailure:(id)failure {
    LSRLog(@"activation manager: activateWithHandler called");
    %orig;
}

- (void)_failActivationWithReason:(unsigned long long)reason completion:(id)completion {
    LSRLog(@"activation manager: FAILED reason=%llu", reason);
    %orig;
}

- (void)_presentCoachingMessage:(unsigned long long)message {
    LSRLog(@"activation manager: coaching message=%llu", message);
    %orig;
}

%end

%end // SB

#pragma mark - Settings: download logging

static BOOL LSRWatchedURL(NSURL *url) {
    NSString *host = url.host.lowercaseString;
    return [host isEqualToString:@"api.github.com"] ||
           [host hasSuffix:@"githubusercontent.com"] ||
           [host isEqualToString:@"github.com"];
}

static void LSRLogResponse(NSString *tag, NSURL *url, NSURLResponse *resp, NSError *err, NSData *body) {
    NSInteger code = -1;
    NSString *remaining = nil, *reset = nil;
    if ([resp isKindOfClass:[NSHTTPURLResponse class]]) {
        NSHTTPURLResponse *h = (NSHTTPURLResponse *)resp;
        code = h.statusCode;
        remaining = h.allHeaderFields[@"x-ratelimit-remaining"];
        reset = h.allHeaderFields[@"x-ratelimit-reset"];
    }
    NSString *snippet = @"";
    if (body.length && code != 200) {
        NSData *part = [body subdataWithRange:NSMakeRange(0, MIN(body.length, (NSUInteger)300))];
        snippet = [[NSString alloc] initWithData:part encoding:NSUTF8StringEncoding] ?: @"<binary>";
    }
    LSRLog(@"%@ %@ -> status=%ld error=%@ rateRemaining=%@ rateReset=%@ body=%@",
           tag, url.absoluteString, (long)code, err, remaining, reset, snippet);
}

%group NET

%hook NSURLSession

- (NSURLSessionDownloadTask *)downloadTaskWithURL:(NSURL *)url
                                completionHandler:(void (^)(NSURL *, NSURLResponse *, NSError *))handler {
    if (!LSRWatchedURL(url) || !handler) return %orig;
    LSRLog(@"download start %@", url.absoluteString);
    return %orig(url, ^(NSURL *location, NSURLResponse *resp, NSError *err) {
        NSData *body = nil;
        if (location && [resp isKindOfClass:[NSHTTPURLResponse class]] &&
            ((NSHTTPURLResponse *)resp).statusCode != 200) {
            body = [NSData dataWithContentsOfURL:location];
        }
        LSRLogResponse(@"download done", url, resp, err, body);
        handler(location, resp, err);
    });
}

- (NSURLSessionDataTask *)dataTaskWithURL:(NSURL *)url
                        completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))handler {
    if (!LSRWatchedURL(url) || !handler) return %orig;
    LSRLog(@"request start %@", url.absoluteString);
    return %orig(url, ^(NSData *data, NSURLResponse *resp, NSError *err) {
        LSRLogResponse(@"request done", url, resp, err, data);
        handler(data, resp, err);
    });
}

- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request
                            completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))handler {
    if (!LSRWatchedURL(request.URL) || !handler) return %orig;
    LSRLog(@"request start %@", request.URL.absoluteString);
    return %orig(request, ^(NSData *data, NSURLResponse *resp, NSError *err) {
        LSRLogResponse(@"request done", request.URL, resp, err, data);
        handler(data, resp, err);
    });
}

%end

%end // NET

#pragma mark - Init

%ctor {
    NSString *proc = [[NSProcessInfo processInfo] processName];
    if ([proc isEqualToString:@"SpringBoard"]) {
        LSRLog(@"loaded in SpringBoard (iOS %@)", [[UIDevice currentDevice] systemVersion]);
        %init(SB);
    } else if ([proc isEqualToString:@"Preferences"]) {
        LSRLog(@"loaded in Settings");
        %init(NET);
    }
}
