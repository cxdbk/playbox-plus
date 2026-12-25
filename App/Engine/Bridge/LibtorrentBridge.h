#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Objective-C interface to the libtorrent-rasterbar C++ engine.
///
/// `LibtorrentBridge.mm` owns an `lt::session`, adds magnet/torrent
/// handles, and forwards `lt::alert` progress to the progress handler
/// below. The native library is built by
/// `scripts/build-libtorrent-ios.sh` into `Vendor/Libtorrent.xcframework`
/// (libtorrent + OpenSSL, static) and linked from `project.yml` together
/// with `SystemConfiguration.framework`; see docs/ENGINE_INTEGRATION.md.
///
/// The interface is intentionally small: session lifecycle, add/pause/resume/
/// remove, and a progress callback. Everything else (DHT, trackers, uTP,
/// metadata exchange) is libtorrent's job.
@interface LibtorrentBridge : NSObject

/// YES when a real libtorrent implementation is linked into the app.
+ (BOOL)isLinked;

/// Why the engine is unavailable, when `isLinked` is NO.
+ (nullable NSString *)unavailableReason;

+ (instancetype)sharedBridge;

/// Called roughly once per second per active torrent once implemented.
/// Keys: taskID (NSString), fractionComplete (NSNumber double),
/// downloadedBytes, downloadRate, uploadRate, peers, seeds (NSNumber).
@property (nonatomic, copy, nullable) void (^progressHandler)(NSDictionary<NSString *, id> *progress);

/// Called when torrent metadata becomes available (magnet metadata
/// exchange finished, or a .torrent file was added). Keys: taskID, name,
/// totalSize, files (array of {index, path, length}).
@property (nonatomic, copy, nullable) void (^metadataHandler)(NSDictionary<NSString *, id> *metadata);

/// Connection diagnostics snapshot for one task (v1.2, for the
/// "0 peers" case): taskID, updatedAt (epoch seconds), dhtNodes
/// (-1 = unknown), dhtBootstrapped, listenPorts, externalIP,
/// portMapping, trackerResults (array of {url, ok, peers, message,
/// updatedAt}; ok/peers absent until that tracker answers),
/// lastPeerError, lastEvent.
@property (nonatomic, copy, nullable) void (^diagnosticsHandler)(NSDictionary<NSString *, id> *diagnostics);

- (BOOL)startSessionWithDownloadDirectory:(NSString *)directory
                                    error:(NSError **)error;
/// Apply the normal or VPN-compatible network profile (v1.3).
/// Call before starting the session and again whenever the VPN
/// state / user setting changes; if the session is already running
/// the new settings are applied live (listen/outgoing interfaces,
/// tracker preference, uTP on/off, timeouts). `interfaceNames` are
/// the detected tunnel interfaces (e.g. utun3) and `tunnelIPv4` the
/// first tunnel IPv4 address, used to bind outgoing TCP peer
/// connections to the tunnel; both may be empty/nil, in which case
/// nothing is bound to a specific interface (auto fallback, so a
/// stale interface name can never break direct downloads).
/// `uploadRateLimit` is bytes/sec: -1 = profile default
/// (direct 1 MB/s, VPN 256 KB/s), 0 = unlimited.
- (void)applyNetworkProfileWithVPNCompat:(BOOL)vpnCompat
                         interfaceNames:(NSArray<NSString *> *)interfaceNames
                             tunnelIPv4:(nullable NSString *)tunnelIPv4
                        uploadRateLimit:(NSInteger)uploadRateLimit;
- (BOOL)addMagnetURI:(NSString *)magnetURI
              taskID:(NSString *)taskID
               error:(NSError **)error;
- (BOOL)addTorrentFileAtPath:(NSString *)path
                      taskID:(NSString *)taskID
                       error:(NSError **)error;
/// Restricts downloading to the given file indexes (nil = all files).
/// Remembered and applied when magnet metadata arrives.
- (void)setFilePrioritiesForTaskID:(NSString *)taskID
                   selectedIndexes:(nullable NSArray<NSNumber *> *)selectedIndexes
    NS_SWIFT_NAME(setFilePriorities(forTaskID:selectedIndexes:));
- (void)pauseTaskWithID:(NSString *)taskID;
- (void)resumeTaskWithID:(NSString *)taskID;
/// Force a fresh tracker announce + DHT announce and resume the task
/// ("重新找源"). Returns NO when the task is not in the session yet.
- (BOOL)forceReannounceTaskWithID:(NSString *)taskID;
- (void)removeTaskWithID:(NSString *)taskID deleteFiles:(BOOL)deleteFiles;

/// Streaming (play while downloading): prepares sequential download for
/// one file inside the torrent and returns {filePath, fileSize, index}.
/// Prioritises the head pieces (container headers) and tail pieces (MP4
/// moov atom is often at the end). Fails if metadata has not arrived yet.
- (nullable NSDictionary<NSString *, id> *)prepareStreamingForTaskID:(NSString *)taskID
                                                           fileIndex:(NSInteger)fileIndex
                                                               error:(NSError **)error;

/// YES when every piece covering [offset, offset+length) of the file is
/// downloaded and hash-checked, i.e. safe to read from disk.
- (BOOL)isRangeAvailableForTaskID:(NSString *)taskID
                        fileIndex:(NSInteger)fileIndex
                           offset:(int64_t)offset
                           length:(int64_t)length;

/// Moves the sequential-download window / piece deadlines to cover the
/// given file range (called by the local HTTP server as AVPlayer reads
/// and seeks).
- (void)prioritizeRangeForTaskID:(NSString *)taskID
                       fileIndex:(NSInteger)fileIndex
                          offset:(int64_t)offset
                          length:(int64_t)length;

@end

NS_ASSUME_NONNULL_END
