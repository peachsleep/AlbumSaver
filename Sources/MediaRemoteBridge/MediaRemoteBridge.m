#import "MediaRemoteBridge.h"
#import <AppKit/AppKit.h>
#import <objc/message.h>
#import <dlfcn.h>

typedef id (*Msg0)(id, SEL);
typedef id (*Msg1)(id, SEL, id);
typedef id (*Msg3)(id, SEL, id, id, id);
typedef void (*ReqInfoFn)(id, SEL, dispatch_queue_t, void (^)(id _Nullable, id _Nullable));
typedef void (*ReqPlayingFn)(id, SEL, dispatch_queue_t, void (^)(BOOL, id _Nullable));
typedef BOOL (*SendToAppFn)(unsigned int, id _Nullable, id _Nullable, id _Nullable, unsigned int, dispatch_queue_t, void (^)(unsigned int, id _Nullable));
typedef void (*RegisterNotificationsFn)(dispatch_queue_t);

static dispatch_once_t gOnce;
static void *gHandle = NULL;
static Class gOriginClass = Nil;
static Class gPlayerClass = Nil;
static Class gPlayerPathClass = Nil;
static Class gRequestClass = Nil;
static SendToAppFn gSendToApp = NULL;
static RegisterNotificationsFn gRegisterNotifications = NULL;
static dispatch_queue_t gCallbackQueue = NULL;

static void ensureLoaded(void) {
    dispatch_once(&gOnce, ^{
        gCallbackQueue = dispatch_queue_create("local.albumsaver.mediaremote.callback", DISPATCH_QUEUE_SERIAL);
        gHandle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW | RTLD_LOCAL);
        if (!gHandle) return;
        gOriginClass = NSClassFromString(@"MROrigin");
        gPlayerClass = NSClassFromString(@"MRPlayer");
        gPlayerPathClass = NSClassFromString(@"MRPlayerPath");
        gRequestClass = NSClassFromString(@"MRNowPlayingRequest");
        gSendToApp = (SendToAppFn)dlsym(gHandle, "MRMediaRemoteSendCommandToApp");
        gRegisterNotifications = (RegisterNotificationsFn)dlsym(gHandle, "MRMediaRemoteRegisterForNowPlayingNotifications");
    });
}

static id makeRequest(NSString *bundleIdentifier) {
    ensureLoaded();
    if (!gOriginClass || !gPlayerClass || !gPlayerPathClass || !gRequestClass) return nil;
    id origin = ((Msg0)objc_msgSend)((id)gOriginClass, sel_registerName("localOrigin"));
    id player = ((Msg0)objc_msgSend)((id)gPlayerClass, sel_registerName("defaultPlayer"));
    id pathAlloc = ((Msg0)objc_msgSend)((id)gPlayerPathClass, sel_registerName("alloc"));
    id path = ((Msg3)objc_msgSend)(pathAlloc, sel_registerName("initWithOrigin:bundleIdentifier:player:"), origin, bundleIdentifier, player);
    if (!path) return nil;
    id reqAlloc = ((Msg0)objc_msgSend)((id)gRequestClass, sel_registerName("alloc"));
    return ((Msg1)objc_msgSend)(reqAlloc, sel_registerName("initWithPlayerPath:"), path);
}

@implementation ASMediaRemoteResult
@end

@interface ASQueryContext : NSObject
@property (nonatomic, strong) ASMediaRemoteResult *result;
@property (nonatomic, strong) dispatch_semaphore_t sem;
@property (nonatomic, assign) int pending;
@property (nonatomic, assign) BOOL writing;
@property (nonatomic, assign) BOOL hasTimestamp;
@property (nonatomic, assign) double timestamp;
@end

@implementation ASQueryContext
@end

static double numberValue(id _Nullable v) {
    if (!v) return 0;
    if ([v isKindOfClass:[NSNumber class]] || [v isKindOfClass:[NSString class]]) {
        return [v doubleValue];
    }
    return 0;
}

static NSString *stringValue(id _Nullable v) {
    if (!v) return nil;
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSNumber class]]) return [v stringValue];
    return nil;
}

@implementation ASMediaRemote

+ (BOOL)isAvailable {
    ensureLoaded();
    return gOriginClass && gPlayerClass && gPlayerPathClass && gRequestClass && gSendToApp;
}

+ (nullable ASMediaRemoteResult *)queryBundleIdentifier:(NSString *)bundleIdentifier
                                                timeout:(NSTimeInterval)timeout
                                         includeArtwork:(BOOL)includeArtwork {
    if (bundleIdentifier.length == 0) return nil;
    id request = makeRequest(bundleIdentifier);
    if (!request) return nil;
    ASQueryContext *ctx = [ASQueryContext new];
    ctx.result = [ASMediaRemoteResult new];
    ctx.sem = dispatch_semaphore_create(0);
    ctx.pending = includeArtwork ? 3 : 2;

    __weak ASMediaRemoteResult *weakResult = nil;
    (void)weakResult;

    ((ReqInfoFn)objc_msgSend)(request, sel_registerName("requestNowPlayingInfoOnQueue:completion:"), gCallbackQueue, ^(id info, id err) {
        if ([info isKindOfClass:[NSDictionary class]]) {
            NSDictionary *d = (NSDictionary *)info;
            ASMediaRemoteResult *r = ctx.result;
            NSString *title = stringValue(d[@"kMRMediaRemoteNowPlayingInfoTitle"]);
            if (title.length > 0) {
                r.hasInfo = YES;
                r.title = title;
                r.artist = stringValue(d[@"kMRMediaRemoteNowPlayingInfoArtist"]) ?: @"";
                r.album = stringValue(d[@"kMRMediaRemoteNowPlayingInfoAlbum"]) ?: @"";
                r.duration = MAX(0, numberValue(d[@"kMRMediaRemoteNowPlayingInfoDuration"]));
                r.elapsedTime = MAX(0, numberValue(d[@"kMRMediaRemoteNowPlayingInfoElapsedTime"]));
                r.playbackRate = numberValue(d[@"kMRMediaRemoteNowPlayingInfoPlaybackRate"]);
                NSString *uid = stringValue(d[@"kMRMediaRemoteNowPlayingInfoContentItemIdentifier"]);
                if (uid.length == 0) uid = stringValue(d[@"kMRMediaRemoteNowPlayingInfoUniqueIdentifier"]);
                r.trackIdentifier = uid;
                id ts = d[@"kMRMediaRemoteNowPlayingInfoTimestamp"];
                if ([ts isKindOfClass:[NSDate class]]) {
                    ctx.timestamp = [(NSDate *)ts timeIntervalSince1970];
                    ctx.hasTimestamp = YES;
                }
                if (includeArtwork) {
                    id art = d[@"kMRMediaRemoteNowPlayingInfoArtworkData"];
                    if ([art isKindOfClass:[NSData class]] && [(NSData *)art length] > 0) {
                        r.artworkData = [(NSData *)art copy];
                    }
                }
            }
        }
        @synchronized (ctx) { ctx.pending -= 1; ctx.writing = NO; }
        dispatch_semaphore_signal(ctx.sem);
    });

    ((ReqPlayingFn)objc_msgSend)(request, sel_registerName("requestIsPlayingOnQueue:completion:"), gCallbackQueue, ^(BOOL playing, id err) {
        @synchronized (ctx) {
            if (err == nil || [err isKindOfClass:[NSNull class]]) {
                ctx.result.playing = playing;
            } else {
                ctx.result.playing = ctx.result.playbackRate > 0.5;
            }
            ctx.pending -= 1;
        }
        dispatch_semaphore_signal(ctx.sem);
    });

    if (includeArtwork) {
        ((ReqInfoFn)objc_msgSend)(request, sel_registerName("requestNowPlayingItemArtworkOnQueue:completion:"), gCallbackQueue, ^(id art, id err) {
            NSData *data = nil;
            if ([art isKindOfClass:[NSData class]]) {
                data = (NSData *)art;
            } else if (art && [art respondsToSelector:sel_registerName("imageData")]) {
                id v = ((Msg0)objc_msgSend)(art, sel_registerName("imageData"));
                if ([v isKindOfClass:[NSData class]]) data = (NSData *)v;
            }
            if (data.length > 0 && data.length <= 16 * 1024 * 1024) {
                @synchronized (ctx) {
                    ctx.result.artworkData = [data copy];
                }
            }
            @synchronized (ctx) { ctx.pending -= 1; }
            dispatch_semaphore_signal(ctx.sem);
        });
    }

    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:MAX(0.05, timeout)];
    while (YES) {
        BOOL finished = NO;
        @synchronized (ctx) { finished = (ctx.pending <= 0); }
        if (finished) break;
        NSTimeInterval remain = [deadline timeIntervalSinceNow];
        if (remain <= 0) break;
        dispatch_semaphore_wait(ctx.sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MIN(remain, 0.05) * NSEC_PER_SEC)));
    }

    ASMediaRemoteResult *out = [ASMediaRemoteResult new];
    @synchronized (ctx) {
        ASMediaRemoteResult *r = ctx.result;
        out.title = r.title;
        out.artist = r.artist;
        out.album = r.album;
        out.trackIdentifier = r.trackIdentifier;
        out.duration = r.duration;
        out.playbackRate = r.playbackRate;
        out.hasInfo = r.hasInfo;
        out.playing = r.hasInfo ? r.playing : NO;
        out.artworkData = r.artworkData;
        double pos = r.elapsedTime;
        if (r.hasInfo && out.playing && ctx.hasTimestamp) {
            double age = [[NSDate date] timeIntervalSince1970] - ctx.timestamp;
            if (age >= 0 && age < 86400) {
                double rate = r.playbackRate > 0 ? r.playbackRate : 1.0;
                pos += age * rate;
            }
        }
        if (out.duration > 0 && pos > out.duration) pos = out.duration;
        out.elapsedTime = MAX(0, pos);
    }
    return out;
}

static BOOL sendCommand(unsigned int command, NSString *bundleIdentifier, NSDictionary * _Nullable options, NSTimeInterval timeout) {
    if (bundleIdentifier.length == 0) return NO;
    ensureLoaded();
    if (!gSendToApp || !gOriginClass) return NO;
    if ([NSRunningApplication runningApplicationsWithBundleIdentifier:bundleIdentifier].count == 0) return NO;
    id origin = ((Msg0)objc_msgSend)((id)gOriginClass, sel_registerName("localOrigin"));
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block BOOL called = NO;
    __block BOOL accepted = NO;
    BOOL sent = gSendToApp(command, options, origin, bundleIdentifier, 0, gCallbackQueue, ^(unsigned int err, id _Nullable statuses) {
        (void)statuses;
        called = YES;
        accepted = (err == 0);
        dispatch_semaphore_signal(sem);
    });
    if (!sent) return NO;
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0.05, timeout) * NSEC_PER_SEC)));
    return called && accepted;
}

+ (BOOL)togglePlayPauseForBundleIdentifier:(NSString *)bundleIdentifier {
    return sendCommand(2, bundleIdentifier, nil, 1.0);
}

+ (BOOL)playForBundleIdentifier:(NSString *)bundleIdentifier {
    return sendCommand(0, bundleIdentifier, nil, 1.0);
}

+ (BOOL)pauseForBundleIdentifier:(NSString *)bundleIdentifier {
    return sendCommand(1, bundleIdentifier, nil, 1.0);
}

+ (BOOL)nextTrackForBundleIdentifier:(NSString *)bundleIdentifier {
    return sendCommand(4, bundleIdentifier, nil, 1.0);
}

+ (BOOL)previousTrackForBundleIdentifier:(NSString *)bundleIdentifier {
    return sendCommand(5, bundleIdentifier, nil, 1.0);
}

+ (BOOL)seekForBundleIdentifier:(NSString *)bundleIdentifier toTime:(NSTimeInterval)time {
    NSDictionary *options = @{ @"kMRMediaRemoteOptionPlaybackPosition": @(MAX(0, time)) };
    return sendCommand(24, bundleIdentifier, options, 1.0);
}

+ (void)registerForNowPlayingNotifications {
    ensureLoaded();
    if (gRegisterNotifications) gRegisterNotifications(dispatch_get_main_queue());
}

@end
