#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

/// rPlayer-route VR pipeline (batch 1): own FFmpeg demux
/// (libavformat from MPVKit) + VideoToolbox hardware decode
/// (libavcodec hwaccel) vending NV12 CVPixelBuffers zero-copy
/// to the existing Metal panorama shader. Audio is decoded
/// with libswresample into AVAudioEngine and is the master
/// clock for video frame selection. Only used while VR is on;
/// normal playback keeps the system/VLC/mpv kernels.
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
@property (nonatomic, readonly) BOOL hardwareDecoded;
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
/// Latest frame due at the audio clock (NV12, IOSurface when
/// hardware decoded). Main thread, non-blocking.
- (nullable CVPixelBufferRef)nextPanoramaFrame CF_RETURNS_NOT_RETAINED;
- (void)teardown;

@end

NS_ASSUME_NONNULL_END
