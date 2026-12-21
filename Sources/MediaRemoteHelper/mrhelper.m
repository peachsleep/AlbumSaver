#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <stdio.h>

// 这个文件会被单独编译成 libMRRead.bundle, 由 /usr/bin/perl 通过 DynaLoader 加载运行。
// 原因: macOS 15.4 起, 普通进程直接调用 MediaRemote 读取正在播放信息会返回
// "Operation not permitted"; 系统自带的 /usr/bin/perl 以 com.apple.* 身份运行,
// 在其中加载本 bundle 并调用 MediaRemote 就能正常读取 QQ音乐 / 网易云音乐 的曲目与封面。
// 协议: stdin 每行一条命令, stdout 每行一条 JSON 回复。
//   info <bundleID>  -> 当前曲目信息(不含封面)
//   art  <bundleID>  -> 当前曲目信息 + artworkData(base64)
//   ping             -> {"ok":true}

typedef id (*Msg0)(id, SEL);
typedef id (*Msg1)(id, SEL, id);
typedef id (*Msg3)(id, SEL, id, id, id);
typedef void (*ReqInfoFn)(id, SEL, dispatch_queue_t, void (^)(id _Nullable, id _Nullable));
typedef void (*ReqPlayingFn)(id, SEL, dispatch_queue_t, void (^)(BOOL, id _Nullable));

static NSString *StringValue(id _Nullable v) {
    if (!v) return @"";
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSNumber class]]) return [v stringValue];
    return @"";
}

static double NumberValue(id _Nullable v) {
    if (!v) return 0;
    if ([v isKindOfClass:[NSNumber class]] || [v isKindOfClass:[NSString class]]) return [v doubleValue];
    return 0;
}

@interface MRHContext : NSObject
@property (nonatomic, strong) NSMutableDictionary *out;
@property (nonatomic, strong) dispatch_semaphore_t sem;
@property (nonatomic, assign) int pending;
@property (nonatomic, assign) BOOL hasTimestamp;
@property (nonatomic, assign) double timestamp;
@property (nonatomic, assign) BOOL playingErr;
@property (nonatomic, assign) BOOL playingValue;
@property (nonatomic, assign) BOOL includeArtwork;
@end
@implementation MRHContext
@end

static void WaitContext(MRHContext *ctx, NSTimeInterval timeout) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (YES) {
        @synchronized (ctx) { if (ctx.pending <= 0) break; }
        NSTimeInterval remain = [deadline timeIntervalSinceNow];
        if (remain <= 0) break;
        dispatch_semaphore_wait(ctx.sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MIN(remain, 0.03) * NSEC_PER_SEC)));
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
    }
}

static NSDictionary *Query(NSString *bundle, BOOL includeArtwork) {
    void *h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW | RTLD_LOCAL);
    Class O = NSClassFromString(@"MROrigin");
    Class P = NSClassFromString(@"MRPlayer");
    Class PP = NSClassFromString(@"MRPlayerPath");
    Class R = NSClassFromString(@"MRNowPlayingRequest");
    if (!h || !O || !P || !PP || !R) return @{@"hasInfo": @NO, @"error": @"unavailable"};
    id origin = ((Msg0)objc_msgSend)((id)O, sel_registerName("localOrigin"));
    id player = ((Msg0)objc_msgSend)((id)P, sel_registerName("defaultPlayer"));
    id pathAlloc = ((Msg0)objc_msgSend)((id)PP, sel_registerName("alloc"));
    id path = ((Msg3)objc_msgSend)(pathAlloc, sel_registerName("initWithOrigin:bundleIdentifier:player:"), origin, bundle, player);
    id reqAlloc = ((Msg0)objc_msgSend)((id)R, sel_registerName("alloc"));
    id req = ((Msg1)objc_msgSend)(reqAlloc, sel_registerName("initWithPlayerPath:"), path);
    if (!req) return @{@"hasInfo": @NO, @"error": @"noreq"};

    MRHContext *ctx = [MRHContext new];
    ctx.out = [NSMutableDictionary dictionary];
    ctx.sem = dispatch_semaphore_create(0);
    ctx.pending = 2 + (includeArtwork ? 1 : 0);
    ctx.includeArtwork = includeArtwork;
    dispatch_queue_t q = dispatch_get_main_queue();

    ((ReqInfoFn)objc_msgSend)(req, sel_registerName("requestNowPlayingInfoOnQueue:completion:"), q, ^(id info, id err) {
        if ([info isKindOfClass:[NSDictionary class]]) {
            NSDictionary *d = (NSDictionary *)info;
            NSString *title = StringValue(d[@"kMRMediaRemoteNowPlayingInfoTitle"]);
            if (title.length > 0) {
                ctx.out[@"hasInfo"] = @YES;
                ctx.out[@"title"] = title;
                ctx.out[@"artist"] = StringValue(d[@"kMRMediaRemoteNowPlayingInfoArtist"]);
                ctx.out[@"album"] = StringValue(d[@"kMRMediaRemoteNowPlayingInfoAlbum"]);
                ctx.out[@"duration"] = @(MAX(0, NumberValue(d[@"kMRMediaRemoteNowPlayingInfoDuration"])));
                ctx.out[@"elapsedTime"] = @(MAX(0, NumberValue(d[@"kMRMediaRemoteNowPlayingInfoElapsedTime"])));
                ctx.out[@"playbackRate"] = @(NumberValue(d[@"kMRMediaRemoteNowPlayingInfoPlaybackRate"]));
                NSString *uid = StringValue(d[@"kMRMediaRemoteNowPlayingInfoContentItemIdentifier"]);
                if (uid.length == 0) uid = StringValue(d[@"kMRMediaRemoteNowPlayingInfoUniqueIdentifier"]);
                ctx.out[@"trackIdentifier"] = uid;
                id ts = d[@"kMRMediaRemoteNowPlayingInfoTimestamp"];
                if ([ts isKindOfClass:[NSDate class]]) {
                    ctx.timestamp = [(NSDate *)ts timeIntervalSince1970];
                    ctx.hasTimestamp = YES;
                }
                if (includeArtwork) {
                    id art = d[@"kMRMediaRemoteNowPlayingInfoArtworkData"];
                    if ([art isKindOfClass:[NSData class]] && [(NSData *)art length] > 0) {
                        ctx.out[@"artworkData"] = [(NSData *)art base64EncodedStringWithOptions:0];
                    }
                }
            }
        } else {
            ctx.out[@"hasInfo"] = @NO;
            if (err) ctx.out[@"error"] = [err description] ?: @"";
        }
        @synchronized (ctx) { ctx.pending -= 1; }
        dispatch_semaphore_signal(ctx.sem);
    });

    ((ReqPlayingFn)objc_msgSend)(req, sel_registerName("requestIsPlayingOnQueue:completion:"), q, ^(BOOL playing, id err) {
        @synchronized (ctx) {
            ctx.playingValue = playing;
            ctx.playingErr = (err != nil);
        }
        @synchronized (ctx) { ctx.pending -= 1; }
        dispatch_semaphore_signal(ctx.sem);
    });

    if (includeArtwork) {
        ((ReqInfoFn)objc_msgSend)(req, sel_registerName("requestNowPlayingItemArtworkOnQueue:completion:"), q, ^(id art, id err) {
            NSData *data = nil;
            if ([art isKindOfClass:[NSData class]]) {
                data = (NSData *)art;
            } else if (art && [art respondsToSelector:sel_registerName("imageData")]) {
                id v = ((Msg0)objc_msgSend)(art, sel_registerName("imageData"));
                if ([v isKindOfClass:[NSData class]]) data = (NSData *)v;
            }
            if (data.length > 0 && data.length <= 16 * 1024 * 1024 && !ctx.out[@"artworkData"]) {
                ctx.out[@"artworkData"] = [data base64EncodedStringWithOptions:0];
            }
            @synchronized (ctx) { ctx.pending -= 1; }
            dispatch_semaphore_signal(ctx.sem);
        });
    }

    WaitContext(ctx, includeArtwork ? 1.2 : 0.75);

    NSMutableDictionary *out = [ctx.out mutableCopy];
    BOOL hasInfo = [out[@"hasInfo"] boolValue];
    if (!hasInfo) {
        return @{@"hasInfo": @NO,
                 @"playing": @NO,
                 @"error": out[@"error"] ?: @"no info"};
    }
    BOOL playing;
    if (ctx.playingErr) {
        playing = [out[@"playbackRate"] doubleValue] > 0.5;
    } else {
        playing = ctx.playingValue;
    }
    out[@"playing"] = @(playing);
    if (playing && ctx.hasTimestamp) {
        double age = [[NSDate date] timeIntervalSince1970] - ctx.timestamp;
        if (age >= 0 && age < 86400) {
            double rate = [out[@"playbackRate"] doubleValue];
            if (rate <= 0) rate = 1.0;
            double pos = [out[@"elapsedTime"] doubleValue] + age * rate;
            double dur = [out[@"duration"] doubleValue];
            if (dur > 0 && pos > dur) pos = dur;
            out[@"elapsedTime"] = @(MAX(0, pos));
        }
    }
    return out;
}

static NSDictionary *NowPlayingPID(void) {
    void *h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW | RTLD_LOCAL);
    typedef void (*GetPidFn)(dispatch_queue_t, void (^)(int));
    GetPidFn fn = h ? (GetPidFn)dlsym(h, "MRMediaRemoteGetNowPlayingApplicationPID") : NULL;
    if (!fn) return @{@"pid": @(-1)};
    dispatch_queue_t q = dispatch_queue_create("local.albumsaver.nowpid", DISPATCH_QUEUE_SERIAL);
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block int pid = -1;
    fn(q, ^(int p) {
        pid = p;
        dispatch_semaphore_signal(sem);
    });
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)));
    return @{@"pid": @(pid)};
}

__attribute__((visibility("default")))
void xs_run(void) {
    @autoreleasepool {
        char line[2048];
        while (fgets(line, sizeof line, stdin)) {
            @autoreleasepool {
                NSString *cmd = [[NSString stringWithUTF8String:line]
                    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                NSArray<NSString *> *parts = [cmd componentsSeparatedByString:@" "];
                NSDictionary *res;
                if (parts.count >= 2 && [parts[0] isEqualToString:@"info"]) {
                    res = Query(parts[1], NO);
                } else if (parts.count >= 2 && [parts[0] isEqualToString:@"art"]) {
                    res = Query(parts[1], YES);
                } else if ([cmd isEqualToString:@"now"]) {
                    res = NowPlayingPID();
                } else if ([cmd isEqualToString:@"ping"]) {
                    res = @{@"ok": @YES};
                } else {
                    res = @{@"hasInfo": @NO, @"error": @"bad command"};
                }
                NSData *d = [NSJSONSerialization dataWithJSONObject:res options:0 error:nil];
                if (!d) d = [@"{\"hasInfo\":false}" dataUsingEncoding:NSUTF8StringEncoding];
                fwrite(d.bytes, 1, d.length, stdout);
                fputc('\n', stdout);
                fflush(stdout);
            }
        }
    }
}
