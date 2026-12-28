#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

/// rPlayer-route VR pipeline: own FFmpeg demux
/// (libavformat from MPVKit) + VideoToolbox hardware decode
/// (libavcodec hwaccel) vending NV12 CVPixelBuffers zero-copy
/// to the existing Metal panorama shader. Audio is decoded
/// with libswresample into AVAudioEngine and is the master
/// clock for video frame selection. Only used while VR is on;
/// normal playback keeps the system/VLC/mpv kernels (mpv and
/// VLC already embed FFmpeg decoding, so a direct-FF normal
/// kernel would duplicate them without subtitles/PiP —
/// see docs/FF-NORMAL-PLAYBACK-EVAL.md).
///
/// Frame economy (1.8.166, rPlayer-class capacity model):
/// decode is paced by consumption + the audio clock, at most
/// 2 queued frames + 1 current = 3 resident; the source frame
/// is NOT downscaled by default (presentation cost is capped
/// by the Metal drawable size instead) — width caps
/// 4096/3072/2048 are only budget/thermal/memory-warning
/// fallback tiers. Presentation fps (30, 20 when hot) drives
/// decode-side thinning: a 59fps source is not decoded in
/// full for a 30fps presentation tier.
@interface PBVRFFmpegPlayer : NSObject

@property (nonatomic, readonly) double currentTime;
@property (nonatomic, readonly) double duration;
@property (nonatomic, readonly) BOOL isPlaying;
@property (nonatomic, readonly) BOOL isBuffering;
@property (nonatomic, readonly, nullable) NSString *errorText;
@property (nonatomic, readonly) BOOL hasVideoOutput;
@property (nonatomic, readonly) int videoWidth;
@property (nonatomic, readonly) int videoHeight;
@property (nonatomic, readonly) double frameRate;
@property (nonatomic, readonly, nullable) NSString *codecName;
@property (nonatomic, readonly) long long bytesRead;
@property (nonatomic, readonly) long long framesDecoded;
/// Frames thinned away before enqueue (presentation-tier
/// thinning + queue overflow), for diagnostics.
@property (nonatomic, readonly) long long framesDropped;
@property (nonatomic, readonly) BOOL hardwareDecoded;
/// Monotonic sequence of the current frame (0 = none).
/// VT recycles CVPixelBuffer objects, so identity alone
/// cannot distinguish a re-vended frame from a recycled
/// surface carrying a new frame.
@property (nonatomic, readonly) long long currentFrameSequence;
/// Active width cap tier: 0 = full source width (default),
/// otherwise 4096/3072/2048 fallback tier.
@property (nonatomic, readonly) int scaleCapWidth;
/// Human-readable quality-tier notice (budget estimate /
/// downgrade reason), nil until stream info is known.
@property (nonatomic, readonly, nullable) NSString *qualityNotice;
/// Audio track ids are stream indices; names for the menu.
@property (nonatomic, readonly) NSArray<NSNumber *> *audioTrackIDs;
@property (nonatomic, readonly) NSArray<NSString *> *audioTrackNames;

- (void)loadURL:(NSURL *)url
        headers:(NSDictionary<NSString *, NSString *> *)headers
        startAt:(double)startAt;
- (void)play;
- (void)pause;
- (void)seekTo:(double)seconds;
- (void)setRate:(float)rate;
- (void)selectAudioTrack:(int)streamIndex;
/// Presentation tier from the Metal view (30 normal,
/// 20 thermal). Decode thinning + non-reference skip
/// follow it, so decode work matches what is shown.
- (void)setPresentationFPS:(int)fps;

/// Pure policy helpers (unit-tested off device).
/// NV12 resident estimate: width*height*1.5*frames.
+ (long long)residentBytesWithWidth:(int)width
                             height:(int)height
                             frames:(int)frames;
/// Width cap tier for a memory budget: 0 when the full
/// frame fits, else the widest of 4096/3072/2048 that does.
+ (int)scaleCapWithWidth:(int)width
                  height:(int)height
             budgetBytes:(long long)budgetBytes;
/// Presentation thinning: drop a decoded frame that lands
/// well inside the previous kept frame's display interval.
+ (BOOL)shouldDropFrameWithPTS:(double)pts
                 lastKeptPTS:(double)lastKeptPTS
                  presentFPS:(double)presentFPS
                        rate:(double)rate;
/// Latest frame due at the audio clock (NV12, IOSurface when
/// hardware decoded). Main thread, non-blocking.
- (nullable CVPixelBufferRef)nextPanoramaFrame CF_RETURNS_RETAINED;
- (void)teardown;

@end

NS_ASSUME_NONNULL_END
