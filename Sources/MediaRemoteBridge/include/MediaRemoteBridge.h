#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 单个平台当前正在播放的信息(通过系统 MediaRemote 按目标 App 的 bundle id 查询, 不依赖 AppleScript)
@interface ASMediaRemoteResult : NSObject
@property (nonatomic, copy, nullable) NSString *title;
@property (nonatomic, copy, nullable) NSString *artist;
@property (nonatomic, copy, nullable) NSString *album;
@property (nonatomic, copy, nullable) NSString *trackIdentifier;
@property (nonatomic, assign) double duration;
@property (nonatomic, assign) double elapsedTime;
@property (nonatomic, assign) double playbackRate;
@property (nonatomic, assign) BOOL hasInfo;
@property (nonatomic, assign) BOOL playing;
@property (nonatomic, strong, nullable) NSData *artworkData;
@end

/// 面向 QQ 音乐 / 网易云音乐等不提供 AppleScript 接口的播放器。
/// 所有方法都可以在后台线程调用; 查询/发送都会有内部超时, 不会无限阻塞。
@interface ASMediaRemote : NSObject

@property (class, nonatomic, readonly, getter=isAvailable) BOOL available;

/// 查询指定 bundle id 播放器的当前曲目; 超时、App 未注册媒体会话或系统不支持时返回 nil 或 hasInfo=NO。
+ (nullable ASMediaRemoteResult *)queryBundleIdentifier:(NSString *)bundleIdentifier
                                                timeout:(NSTimeInterval)timeout
                                         includeArtwork:(BOOL)includeArtwork
    NS_SWIFT_NAME(query(bundleID:timeout:includeArtwork:));

+ (BOOL)togglePlayPauseForBundleIdentifier:(NSString *)bundleIdentifier NS_SWIFT_NAME(togglePlayPause(bundleID:));
+ (BOOL)playForBundleIdentifier:(NSString *)bundleIdentifier NS_SWIFT_NAME(play(bundleID:));
+ (BOOL)pauseForBundleIdentifier:(NSString *)bundleIdentifier NS_SWIFT_NAME(pause(bundleID:));
+ (BOOL)nextTrackForBundleIdentifier:(NSString *)bundleIdentifier NS_SWIFT_NAME(nextTrack(bundleID:));
+ (BOOL)previousTrackForBundleIdentifier:(NSString *)bundleIdentifier NS_SWIFT_NAME(previousTrack(bundleID:));
+ (BOOL)seekForBundleIdentifier:(NSString *)bundleIdentifier toTime:(NSTimeInterval)time NS_SWIFT_NAME(seek(bundleID:toTime:));

/// 注册系统 Now Playing 变更通知(通过 NSNotificationCenter 的 kMRMediaRemote...DidChangeNotification 派发)
+ (void)registerForNowPlayingNotifications;

@end

NS_ASSUME_NONNULL_END
