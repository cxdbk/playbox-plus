#import "VRFFmpegPlayer.h"
#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <UIKit/UIKit.h>
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>
#include <libswresample/swresample.h>
#include <stdatomic.h>
#include <errno.h>
#include <limits.h>

/// Link anchors (1.8.290): -Wl,-u anchors in
/// project.yml were satisfied by VLCKit's dynamic
/// FFmpeg copy, so MPVKit's static https/tls
/// protocol objects were dead-stripped and every
/// https open failed Protocol not found (packaging
/// gate CI339/340). A used reference from an app
/// object makes these undefined at link start;
/// MPVKit is listed before VLCKit, so the static
/// archive members win and stay rooted.
extern const char ff_https_protocol;
extern const char ff_tls_protocol;
extern const char ff_http_protocol;
extern const char ff_tcp_protocol;
extern const char ff_gnutls_init;
__attribute__((used))
static const void *const PBFFmpegProtocolAnchors[] = {
    &ff_https_protocol, &ff_tls_protocol,
    &ff_http_protocol, &ff_tcp_protocol,
    &ff_gnutls_init,
};

/// Private negotiation hook: get_format learns the
/// real bit depth from the decoder's format list
/// (the SPS-derived software formats), which is
/// authoritative where codecpar->format is not —
/// containers routinely leave codecpar format
/// AV_PIX_FMT_NONE (or 8-bit) for HEVC Main10, and
/// every memory estimate keyed off codecpar then
/// assumed NV12 for a P010 stream.
@interface PBVRFFmpegPlayer (PBVRNegotiation)
- (void)noteNegotiatedBytesPerPixelX2:(int)value;
@end

static enum AVPixelFormat PBVRGetFormat(AVCodecContext *ctx,
                                        const enum AVPixelFormat *fmts) {
    // Depth from the software formats on offer: a
    // Main10 SPS offers yuv420p10le/p010le beside
    // videotoolbox; an 8-bit SPS offers yuv420p/nv12.
    // This list, not codecpar, decides whether VT
    // must vend P010 ('x420') or NV12 ('420v').
    BOOL tenBit = NO;
    NSMutableString *offered = [NSMutableString string];
    for (const enum AVPixelFormat *p = fmts;
         *p != AV_PIX_FMT_NONE; p++) {
        const char *name = av_get_pix_fmt_name(*p);
        [offered appendFormat:@"%s%s", offered.length ? "," : "",
         name ?: "?"];
        const AVPixFmtDescriptor *desc = av_pix_fmt_desc_get(*p);
        if (desc && !(desc->flags & AV_PIX_FMT_FLAG_HWACCEL) &&
            desc->comp[0].depth > 8)
            tenBit = YES;
    }
    enum AVPixelFormat swFormat = tenBit
        ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12;
    NSLog(@"[PBVR] get_format fmts=%@ sw_pix_fmt=%s "
          @"pix_fmt=%s profile=%d %dx%d range=%d -> "
          @"hw sw_format=%s",
          offered,
          av_get_pix_fmt_name(ctx->sw_pix_fmt) ?: "?",
          av_get_pix_fmt_name(ctx->pix_fmt) ?: "?",
          ctx->profile, ctx->width, ctx->height,
          ctx->color_range,
          av_get_pix_fmt_name(swFormat) ?: "?");
    for (const enum AVPixelFormat *p = fmts; *p != AV_PIX_FMT_NONE; p++) {
        if (*p != AV_PIX_FMT_VIDEOTOOLBOX) continue;
        if (!ctx->hw_device_ctx) {
            AVBufferRef *dev = NULL;
            if (av_hwdevice_ctx_create(
                    &dev, AV_HWDEVICE_TYPE_VIDEOTOOLBOX,
                    NULL, NULL, 0) < 0)
                break; // software fallback below
            ctx->hw_device_ctx = dev;
        }
        // Pin the VT destination format explicitly via
        // hw_frames_ctx instead of relying on FFmpeg's
        // videotoolbox_best_pixel_format(sw_pix_fmt)
        // at hwaccel init: sw_pix_fmt is only as good
        // as the negotiation that set it, and a stale
        // NV12 frames context surviving a renegotiation
        // to Main10 makes VT dither/truncate to NV12
        // (or, sampled as the wrong depth downstream,
        // the green/purple mosaic). Reuse the frames
        // context only when format and size still
        // match; replace it when they do not.
        AVHWFramesContext *existing = ctx->hw_frames_ctx
            ? (AVHWFramesContext *)ctx->hw_frames_ctx->data
            : NULL;
        if (existing && existing->sw_format == swFormat &&
            existing->width == ctx->width &&
            existing->height == ctx->height) {
            [(__bridge PBVRFFmpegPlayer *)ctx->opaque
                noteNegotiatedBytesPerPixelX2:tenBit ? 6 : 3];
            return *p;
        }
        AVBufferRef *frames = NULL;
        int ret = avcodec_get_hw_frames_parameters(
            ctx, ctx->hw_device_ctx,
            AV_PIX_FMT_VIDEOTOOLBOX, &frames);
        if (ret >= 0 && frames) {
            AVHWFramesContext *hwFrames =
                (AVHWFramesContext *)frames->data;
            hwFrames->format = AV_PIX_FMT_VIDEOTOOLBOX;
            hwFrames->sw_format = swFormat;
            hwFrames->width = ctx->width;
            hwFrames->height = ctx->height;
            ret = av_hwframe_ctx_init(frames);
            if (ret >= 0) {
                av_buffer_unref(&ctx->hw_frames_ctx);
                ctx->hw_frames_ctx = frames;
                [(__bridge PBVRFFmpegPlayer *)ctx->opaque
                    noteNegotiatedBytesPerPixelX2:
                        tenBit ? 6 : 3];
                NSLog(@"[PBVR] get_format hw_frames_ctx "
                      @"sw_format=%s %dx%d",
                      av_get_pix_fmt_name(swFormat) ?: "?",
                      ctx->width, ctx->height);
                return *p;
            }
            av_buffer_unref(&frames);
        }
        // Frames-parameters path unavailable: keep the
        // device-only route (FFmpeg derives the VT
        // destination from sw_pix_fmt). The first-frame
        // OSType log shows what VT actually vended.
        NSLog(@"[PBVR] get_format hw_frames_parameters "
              @"failed ret=%d, device-only VT", ret);
        av_buffer_unref(&ctx->hw_frames_ctx);
        [(__bridge PBVRFFmpegPlayer *)ctx->opaque
            noteNegotiatedBytesPerPixelX2:tenBit ? 6 : 3];
        return *p;
    }
    // Software fallback: prefer planar 420 so the NV12 pack
    // below stays a plain plane copy + UV interleave.
    for (const enum AVPixelFormat *p = fmts; *p != AV_PIX_FMT_NONE; p++) {
        if (*p == AV_PIX_FMT_YUV420P || *p == AV_PIX_FMT_NV12 ||
            *p == AV_PIX_FMT_YUVJ420P ||
            *p == AV_PIX_FMT_YUV420P10LE ||
            *p == AV_PIX_FMT_P010LE) return *p;
    }
    return fmts[0];
}

@interface PBVRFrameBox : NSObject
@property (nonatomic) double pts;
@property (nonatomic) long long seq;
@property (nonatomic) long long bytes;
@property (nonatomic) CVPixelBufferRef buffer;
@end
@implementation PBVRFrameBox
- (void)dealloc { if (_buffer) CVPixelBufferRelease(_buffer); }
@end

/// One compressed video packet waiting for the video
/// decode thread. Demux and video decode run on
/// separate threads (see decodeLoop): demux paces
/// itself by the audio clock / packet-queue bound
/// only, so scheduling audio never waits behind an
/// 8K VideoToolbox decode burst, and video decode
/// paces itself by the presentation queue only, so
/// demuxing ~1-2s ahead for audio does not decode
/// (and drop) a second of 8K frames to get there.
/// Compressed packets are ~100KB where a decoded
/// 8K P010 surface is ~96MiB, so a 2.5s packet
/// queue costs megabytes, not resident frames.
@interface PBVRPacketBox : NSObject
@property (nonatomic) AVPacket *packet;
@property (nonatomic) int generation;
@end
@implementation PBVRPacketBox
- (void)dealloc { if (_packet) av_packet_free(&_packet); }
@end

/// One coalesced PCM buffer ready for the player
/// node but possibly deferred by the scheduled-
/// ahead cap (see drainDeferredAudio). endPTS is
/// the content PTS just past its last sample on
/// the audio timeline (silence included), so the
/// cap and the cushion are accounted in PTS, not
/// in cumulative frames against a movable clock
/// base. Guarded by _lock once queued.
@interface PBVRPCMBox : NSObject
@property (nonatomic) AVAudioPCMBuffer *buffer;
@property (nonatomic) long long frames;
@property (nonatomic) double endPTS;
@property (nonatomic) int generation;
@end
@implementation PBVRPCMBox
@end

@interface PBVRFFmpegPlayer () {
    AVFormatContext *_fmt;
    AVCodecContext *_vctx;
    AVCodecContext *_actx;
    SwrContext *_swr;
    int _videoStream;
    int _audioStream;
    atomic_bool _abort;
    atomic_bool _playing;
    atomic_bool _buffering;
    atomic_bool _eof;
    double _seekRequest;      // -1 = none, guarded by _lock
    int _audioSwitchRequest;  // -1 = none, guarded by _lock
    // Atomic mirror for the FFmpeg interrupt
    // callback: a seek tap while av_read_frame is
    // blocked on the network/local IO must break
    // the read so the loop head consumes the seek
    // now, not whenever the read eventually
    // returns (三内核全景拖进度条卡死: panorama
    // always runs this pipeline, and the seek
    // request sat unprocessed behind a blocked
    // read with the picture frozen).
    atomic_bool _seekPending;
    NSLock *_lock;
    NSMutableArray<PBVRFrameBox *> *_frames; // guarded by _lock
    PBVRFrameBox *_currentFrame;             // guarded by _lock
    // Seek keeps the old frame on screen (no black
    // flash) but marks it stale: presenter/decoders
    // must not treat it as the seek landing frame.
    BOOL _currentFrameStale;                 // guarded by _lock
    double _seekDiscardUntilPTS; // fwd-seek target, -1 off
    double _seekDiscardArmedAt;  // wall time discard armed
    double _seekIOStartedAt;     // av_seek_frame start, 0 off
    BOOL _seekAudioPadPending;   // 0.2s silence pre-pad
    // Audio hold reasons (PBVRAudioHoldReason bits)
    // + per-reason start wall times. _audioHolding
    // is the derived reasons!=0 cache for readers
    // outside the demux thread. Demux thread owns
    // transitions (setAudioHoldReasons:atWall:).
    PBVRAudioHoldReason _audioHoldReasons;
    double _prebufferHoldSince;
    double _preOutputHoldSince;
    double _videoLagHoldSince;
    BOOL _preOutputHoldEscaped; // timeout latch
    double _videoLagCooldownUntil; // after escape
    // Adaptive prebuffer cushion (demux thread):
    // consecutive underrun re-holds escalate the
    // release cushion; reset on seek / 20s clean.
    long long _prebufferUnderrunStreak;
    double _lastPrebufferUnderrunAt;
    double _duration;
    double _clockBasePTS;     // PTS at audio sample 0
    double _pausedClock;      // frozen clock while paused
    BOOL _hasAudioClock;
    float _rate;
    AVAudioEngine *_engine;
    AVAudioPlayerNode *_node;
    AVAudioUnitTimePitch *_pitch;
    AVAudioFormat *_audioFormat;
    double _lastPlayerSampleRate; // diag: pt.sampleRate
    BOOL _nodeConnected; // graph built at least once
    // PCM frames actually handed to the node since
    // the last node stop (anchor math only; the
    // cushion is end-PTS accounted below, because
    // this count against a re-anchored clock base
    // is what made audioAhead虚高/negative).
    long long _scheduledFrames; // guarded by _lock
    // Coalesced PCM awaiting scheduleBuffer (demux
    // thread only): AAC frames are ~21ms, and queueing
    // dozens of 21ms buffers through the time-pitch
    // unit underran on any decode/network hiccup.
    AVAudioPCMBuffer *_pcmPending;
    int _pcmPendingFrames;
    // Coalesced buffers ready for the node, held
    // back by the scheduled-ahead cap in the
    // scheduling path itself (drainDeferredAudio).
    // Guarded by _lock (buffer-completion handlers
    // drain from the audio thread).
    NSMutableArray<PBVRPCMBox *> *_pcmDeferred;
    long long _deferredAudioFrames; // guarded by _lock
    // End PTS (audio timeline, silence included)
    // of everything appended: node-scheduled +
    // deferred + coalescing pending. audioAhead =
    // this - clock. _nodeScheduledEndPTS is the
    // end of what the node itself holds, for the
    // scheduling cap. Both guarded by _lock.
    double _scheduledAudioEndPTS;
    BOOL _hasScheduledAudioEndPTS;
    double _nodeScheduledEndPTS;
    BOOL _hasNodeScheduledEndPTS;
    // Source-PTS -> audio-timeline offset after a
    // discontinuity jump (demux thread): a >3s /
    // backward jump rebases onto the queued end
    // instead of inflating the cushion by the jump.
    double _audioTimelineOffset;
    // Resampler input as actually decoded (demux
    // thread): built/rebuilt from the first frame
    // and on any mid-stream format change, never
    // from codecpar — see ensureResamplerForFrame:.
    int _swrInRate;
    int _swrInFormat;
    AVChannelLayout _swrInLayout;
    BOOL _swrInLayoutValid;
    int _audioSrcChannels;    // diag, demux-written
    BOOL _audioAnchorPending; // first frame sets base
    BOOL _audioHolding;       // derived: reasons != none
    BOOL _resamplerFailed;    // latch: no per-frame retry
    double _nextAudioPTS;     // expected next frame PTS
    atomic_llong _audioUnderruns;
    // Compressed video packet queue between the demux
    // thread (producer) and the video decode thread
    // (consumer), guarded by _packetLock. _generation
    // bumps on every seek so packets/frames from
    // before the seek can never land after it.
    NSLock *_packetLock;
    NSMutableArray<PBVRPacketBox *> *_videoPackets;
    long long _videoPacketBytes;
    atomic_int _generation;
    atomic_bool _demuxEOF;
    // Serialises _vctx use: video decode thread vs
    // doSeek's flush on the demux thread.
    NSLock *_videoCodecLock;
    dispatch_semaphore_t _videoThreadDone;
    int _decodingGeneration; // video thread only
    BOOL _started;
    VTPixelTransferSessionRef _transfer;
    CVPixelBufferPoolRef _scalePool;
    int _scaleW, _scaleH;
    OSType _scaleFormat;
    long long _frameSeqCounter;   // decode thread
    long long _currentFrameSeq;   // guarded by _lock
    int _bytesPerPixelX2;         // 3 = NV12, 6 = P010
    OSType _loggedFrameFormat;    // last first-frame-logged OSType
    // Frame-economy policy (1.8.166). Caps are widths,
    // 0 = no cap; the effective cap is the narrowest
    // nonzero constraint. Guarded by _lock.
    atomic_int _presentFPS;   // presentation tier, default 30
    int _appliedPresentFPS;   // decode thread only
    int _budgetCapWidth;      // pre-decode budget estimate
    int _thermalCapWidth;     // serious/critical heat
    int _memoryCapWidth;      // memory-warning escalation
    int _autoCapWidth;        // sustained-lag auto downgrade
    atomic_llong _resyncCount;
    NSString *_lastResyncEvent; // guarded by _lock
    atomic_llong _clockFreezeCount;
    NSString *_lastClockFreezeEvent; // guarded by _lock
    atomic_llong _seekEventCount;
    NSString *_lastSeekEvent; // guarded by _lock
    // Generation whose first packet must flush
    // the video codec ON THE VIDEO THREAD.
    // doSeek used to flush under _videoCodecLock
    // on the demux thread: while VT was busy
    // with an 8K packet that wait froze demux+
    // audio+clock behind the decode (drag =
    // whole app卡死, 1.8.264). -1 = none.
    atomic_int _flushGeneration;
    double _seekStartedAt; // demux, for event timing
    double _seekFrameTarget; // guarded by _lock, -1 none
    int _userCapWidth;        // -1 none, 0 full, >0 cap
    int _scaleCapWidth;       // effective cap
    long long _queueByteCap;  // queue safety net (bytes)
    BOOL _budgetDone;
    double _lastKeptPTS;      // thinning, decode thread
    double _lastLagLogAt;     // decode thread
    BOOL _catchupSkip;        // skip_nonref while behind
    double _catchupSkipSince; // wall time skip turned on
    // Stable-降帧 sync policy (2026-12-31周期卡):
    // audio-clock correction permille (1000 = 1.0,
    // floor 940), demux thread updates at 1Hz,
    // applyPitchGraph reads it on any thread.
    atomic_int _clockCorrectionPermille;
    double _lastClockCorrectionAt; // demux thread
    // Vend-ahead mode after a resync jump past
    // the clock; guarded by _lock (present vends,
    // decode thread enters, seek/pause clear).
    BOOL _aheadVendMode;
    double _wallStart;        // no-audio clock fallback
    double _lastMemoryWarningAt; // escalation cooldown/recovery
    double _lastDemuxPTS;     // content pos demux reached (-1 none)
    double _demuxAnchorPTS;   // first packet PTS this load/seek (-1 none)
    double _lastNodePlayAssertAt; // demux thread: node play re-assert
    atomic_bool _tornDown;
    double _lastDecodedAt;    // wall time, stall watchdog
    // Decode frontier shared with the demux thread
    // for the video-lag hold: max packet PTS the
    // video thread has submitted (not resync-
    // discarded), and max PTS actually decoded.
    // Guarded by _lock; reset on seek.
    double _decodeFrontierPTS;
    BOOL _hasDecodeFrontierPTS;
    double _lastDecodedPTS;
    BOOL _hasLastDecodedPTS;
    // Decode PTS-progress rate sampler (demux
    // thread): content seconds decoded per wall
    // second, EMA over >=0.5s windows.
    double _decodeRateSamplePTS;
    double _decodeRateSampleAt;
    double _decodePTSRate;
    BOOL _hasDecodePTSRate;
    double _lastStallLogAt;
    double _lastClockValue;   // frozen-audio-clock watchdog
    double _lastClockAdvanceAt;
    double _lastClockRestartAt;
    atomic_llong _sendFailures; // demux + video threads
    int _readErrorStreak;     // decode thread only
    double _lastReadErrorLogAt;
    // First-frame stall diagnostics + seek landing
    // (2026-12-30 timeout-no-frame log). _stage is
    // guarded by _lock; the rest are decode-thread
    // only except _loadStartedAt (set in loadURL).
    atomic_llong _packetsRead;
    NSString *_stage;
    double _loadStartedAt;
    int _openAttempt;
    double _startTimeOffset;  // container start_time (s)
    double _seekVerifyTarget; // -1 = no startAt seek
    int _seekRetries;
    BOOL _seekVerified;
}
- (void)configureAudioSession:(NSString *)why;
- (void)applyPitchGraph;
- (void)refreshScaleCapLocked:(NSString *)reason;
- (void)noteResyncEvent:(NSString *)event;
- (void)noteClockFreezeEvent:(NSString *)event;
- (void)noteSeekEvent:(NSString *)event;
- (void)setAudioHoldReasons:(PBVRAudioHoldReason)reasons
                     atWall:(double)wallNow;
- (double)audioAheadWithClock:(double)clock;
- (void)noteAudioAppendedEndingAtPTS:(double)endPTS;
- (void)drainDeferredAudio;
- (void)flushPendingAudio;
- (void)updateDecodeRateAtWall:(double)wallNow;
@end

@implementation PBVRFFmpegPlayer {
    NSString *_errorText;
    int _videoWidth, _videoHeight;
    double _frameRate;
    NSString *_codecName;
    atomic_llong _bytesRead;
    NSArray<NSNumber *> *_audioTrackIDs;
    NSArray<NSString *> *_audioTrackNames;
    BOOL _hasVideoOutput;
    atomic_llong _framesDecoded;
    atomic_llong _framesDropped;
    BOOL _hardwareDecoded;
    NSString *_qualityNotice;
}

/// Resident-frame target: 2 queued + 1 current. An 8K
/// NV12 frame is ~50MB, so 3 resident ≈ 150MB; the old
/// 12-frame queue was ~600MB and jetsammed in ~15s.
static const int kPBVRResidentFrames = 3;
static const NSUInteger kPBVRQueueCap = 2;
/// 1.8.170: 8K first run relaunched after ~14s at
/// 29-30fps (later runs sustained). Resident estimate
/// ignored VT decoder DPB surfaces + old backend +
/// Metal drawable, so large frames queue only 1
/// (1 queued + 1 current = 2 resident ~96MB at 8K).

- (instancetype)init {
    if ((self = [super init])) {
        _lock = [NSLock new];
        _packetLock = [NSLock new];
        _videoCodecLock = [NSLock new];
        _videoPackets = [NSMutableArray array];
        atomic_init(&_generation, 0);
        atomic_init(&_demuxEOF, false);
        atomic_init(&_sendFailures, 0);
        _frames = [NSMutableArray array];
        _videoStream = -1; _audioStream = -1;
        _seekRequest = -1; _audioSwitchRequest = -1;
        _rate = 1.0f;
        _audioTrackIDs = @[]; _audioTrackNames = @[];
        atomic_init(&_abort, false);
        atomic_init(&_playing, false);
        atomic_init(&_buffering, true);
        atomic_init(&_eof, false);
        atomic_init(&_bytesRead, 0);
        atomic_init(&_packetsRead, 0);
        _stage = @"init";
        _seekVerifyTarget = -1;
        atomic_init(&_framesDecoded, 0);
        atomic_init(&_framesDropped, 0);
        atomic_init(&_audioUnderruns, 0);
        atomic_init(&_resyncCount, 0);
        atomic_init(&_clockFreezeCount, 0);
        _seekDiscardUntilPTS = -1;
        atomic_store(&_flushGeneration, -1);
        _seekFrameTarget = -1;
        _prebufferHoldSince =
            [NSDate timeIntervalSinceReferenceDate];
        atomic_init(&_clockCorrectionPermille, 1000);
        // Prebuffer before 1st play; the pre-output
        // reason joins once the cushion is ready
        // but no frame has vended yet.
        _audioHoldReasons = PBVRAudioHoldReasonPrebuffer;
        _audioHolding = YES;
        _pcmDeferred = [NSMutableArray array];
        _audioAnchorPending = YES;
        _nextAudioPTS = -1;
        _swrInFormat = -1;
        _lastDemuxPTS = -1;
        _demuxAnchorPTS = -1;
        atomic_init(&_tornDown, false);
        _lastDecodedAt = [NSDate timeIntervalSinceReferenceDate];
        _lastClockAdvanceAt = _lastDecodedAt;
        // Default 60 until the Metal view reports the
        // real tier: this pipeline is created and
        // starts decoding while the panorama view is
        // still bound to the outgoing backend, so a
        // 30 default thinned (and formerly
        // skip_nonref'd) a 59.94fps source to 30
        // during startup, and the tier only corrected
        // after the swap. syncDrawableSize drops it
        // to 30/20 when source/thermal require.
        atomic_init(&_presentFPS, 60);
        _appliedPresentFPS = -1;
        _lastKeptPTS = -1;
        _queueByteCap = 192LL * 1024 * 1024;
        _userCapWidth = -1;
        _bytesPerPixelX2 = 3;
        // Memory pressure: drop queued frames at once and
        // escalate the width-cap tier for the session.
        // 8K NV12 is ~50MB/frame; a professional VR
        // pipeline (rPlayer class) keeps a tiny bounded
        // queue and sheds frames under pressure instead
        // of being jetsammed (1.8.164: 8192x4096 ran
        // ~15s then the app relaunched).
        [[NSNotificationCenter defaultCenter]
            addObserver:self
               selector:@selector(memoryWarning)
                   name:UIApplicationDidReceiveMemoryWarningNotification
                 object:nil];
        [[NSNotificationCenter defaultCenter]
            addObserver:self
               selector:@selector(thermalChanged)
                   name:NSProcessInfoThermalStateDidChangeNotification
                 object:nil];
        // AVAudioEngine stops itself when the hardware
        // configuration changes (route/sample-rate:
        // headphones, Bluetooth) and the session is
        // interrupted by calls/Siri; nothing restarted
        // it, so audio died and the master clock froze
        // until the watchdog fell back to silent wall
        // clock. Restart + resume in the handler.
        [[NSNotificationCenter defaultCenter]
            addObserver:self
               selector:@selector(audioEngineConfigChanged:)
                   name:AVAudioEngineConfigurationChangeNotification
                 object:nil];
        [[NSNotificationCenter defaultCenter]
            addObserver:self
               selector:@selector(audioSessionInterrupted:)
                   name:AVAudioSessionInterruptionNotification
                 object:nil];
    }
    return self;
}

- (double)duration { return _duration; }
- (BOOL)isPlaying { return atomic_load(&_playing) && !atomic_load(&_eof); }
- (BOOL)isBuffering { return atomic_load(&_buffering); }
- (NSString *)errorText { return _errorText; }
- (BOOL)hasVideoOutput { return _hasVideoOutput; }
- (int)videoWidth { return _videoWidth; }
- (int)videoHeight { return _videoHeight; }
- (double)frameRate { return _frameRate; }
- (NSString *)codecName { return _codecName; }
- (long long)bytesRead { return atomic_load(&_bytesRead); }
- (long long)packetsRead { return atomic_load(&_packetsRead); }
- (void)setStage:(NSString *)stage {
    [_lock lock]; _stage = stage; [_lock unlock];
    NSLog(@"[PBVR] stage=%@ elapsed=%.1fs bytes=%lld "
          @"packets=%lld decoded=%lld", stage,
          _loadStartedAt > 0
              ? [NSDate timeIntervalSinceReferenceDate]
                    - _loadStartedAt : 0,
          atomic_load(&_bytesRead),
          atomic_load(&_packetsRead),
          atomic_load(&_framesDecoded));
}
- (NSString *)diagnosticText {
    [_lock lock];
    NSString *stage = _stage;
    double frontierPTS = _hasDecodeFrontierPTS
        ? _decodeFrontierPTS : -1;
    NSUInteger deferredCount = _pcmDeferred.count;
    [_lock unlock];
    double elapsed = _loadStartedAt > 0
        ? [NSDate timeIntervalSinceReferenceDate]
              - _loadStartedAt : 0;
    return [NSString stringWithFormat:
        @"stage=%@ attempt=%d elapsed=%.1fs bytes=%lld "
        @"packets=%lld decoded=%lld dropped=%lld "
        @"demuxPTS=%.1f clock=%.1f startOffset=%.1f "
        @"seekTarget=%.1f seekRetries=%d playing=%d "
        @"audioClock=%d engine=%d queued=%lu "
        @"audioAhead=%.2fs syncLag=%.2fs skipNonRef=%d "
        @"pktQueue=%lldKB "
        @"resyncs=%lld "
        @"audioSrc=%dHz/%dch/fmt%d hold=%d reasons=%ld "
        @"frontier=%.2f decodeRate=%.2f deferred=%lu "
        @"underruns=%lld "
        @"pitchRate=%.2f bypass=%d pitchAttached=%d "
        @"clockCorr=%.3f aheadVend=%d "
        @"sessionRate=%.0f playerRate=%.0f",
        stage ?: @"?", _openAttempt, elapsed,
        atomic_load(&_bytesRead),
        atomic_load(&_packetsRead),
        atomic_load(&_framesDecoded),
        atomic_load(&_framesDropped),
        _lastDemuxPTS, [self currentTime],
        _startTimeOffset, _seekVerifyTarget, _seekRetries,
        atomic_load(&_playing), _hasAudioClock,
        _engine ? _engine.isRunning : NO,
        (unsigned long)_frames.count,
        [self audioAheadSeconds],
        _currentFrame
            ? [self currentTime] - _currentFrame.pts : -1,
        _catchupSkip,
        [self videoPacketQueueBytes] / 1024,
        atomic_load(&_resyncCount),
        _swrInRate, _audioSrcChannels, _swrInFormat,
        _audioHolding, (long)_audioHoldReasons,
        frontierPTS,
        _hasDecodePTSRate ? _decodePTSRate : -1,
        (unsigned long)deferredCount,
        atomic_load(&_audioUnderruns),
        _pitch ? _pitch.rate : _rate,
        _pitch ? _pitch.bypass : NO,
        (_pitch && _engine && _pitch.engine == _engine),
        [self clockCorrection], _aheadVendMode,
        AVAudioSession.sharedInstance.sampleRate,
        _lastPlayerSampleRate];
}
- (long long)framesDecoded { return atomic_load(&_framesDecoded); }
- (long long)framesDropped { return atomic_load(&_framesDropped); }
- (BOOL)hardwareDecoded { return _hardwareDecoded; }
- (int)presentFPS { return atomic_load(&_presentFPS); }
- (long long)currentFrameSequence {
    [_lock lock]; long long seq = _currentFrameSeq;
    [_lock unlock]; return seq;
}
- (int)scaleCapWidth {
    [_lock lock]; int cap = _scaleCapWidth; [_lock unlock];
    return cap;
}
- (NSString *)qualityNotice { return _qualityNotice; }

+ (long long)residentBytesWithWidth:(int)width
                             height:(int)height
                             frames:(int)frames {
    return [self residentBytesWithWidth:width
                                 height:height
                                 frames:frames
                       bytesPerPixelX2:3];
}

+ (long long)residentBytesWithWidth:(int)width
                             height:(int)height
                             frames:(int)frames
                   bytesPerPixelX2:(int)bytesPerPixelX2 {
    if (width <= 0 || height <= 0 || frames <= 0 ||
        bytesPerPixelX2 <= 0) return 0;
    return (long long)width * height
        * bytesPerPixelX2 / 2 * frames;
}

+ (int)scaleCapWithWidth:(int)width
                  height:(int)height
             budgetBytes:(long long)budgetBytes {
    return [self scaleCapWithWidth:width
                            height:height
                       budgetBytes:budgetBytes
                  bytesPerPixelX2:3
                    residentFrames:kPBVRResidentFrames];
}

+ (int)scaleCapWithWidth:(int)width
                  height:(int)height
             budgetBytes:(long long)budgetBytes
        bytesPerPixelX2:(int)bytesPerPixelX2
          residentFrames:(int)residentFrames {
    if (width <= 0 || height <= 0 || budgetBytes <= 0)
        return 0;
    if ([self residentBytesWithWidth:width height:height
                              frames:residentFrames
                    bytesPerPixelX2:bytesPerPixelX2]
            <= budgetBytes)
        return 0; // full source width fits the budget
    const int tiers[] = {4096, 3072, 2048};
    for (int i = 0; i < 3; i++) {
        int cap = tiers[i];
        if (cap >= width) continue;
        int th = MAX(2, height * cap / width);
        if ([self residentBytesWithWidth:cap height:th
                                  frames:residentFrames
                        bytesPerPixelX2:bytesPerPixelX2]
                <= budgetBytes)
            return cap;
    }
    return width > 2048 ? 2048 : 0;
}

+ (BOOL)shouldDropLateFrameWithLag:(double)lag
                       queuedCount:(long long)queuedCount
                        currentPTS:(double)currentPTS
                             clock:(double)clock
                        hasCurrent:(BOOL)hasCurrent {
    if (lag <= 0.35) return NO;
    // A fresher frame is already waiting: this one
    // can never be shown in order, drop it.
    if (queuedCount > 0) return YES;
    // Nothing queued and nothing (or only something
    // staler) on screen: keep it, or the picture
    // freezes while decode runs below realtime.
    // Realtime catch-up is the decoder's job
    // (skip_nonref), not this drop's.
    if (!hasCurrent) return NO;
    // Incoming PTS is clock - lag. Drop only when it
    // does not advance past what is on screen
    // (showing it would rewind the picture); a late
    // frame still newer than the current one is the
    // only progress available below realtime.
    return clock - lag <= currentPTS;
}

+ (BOOL)shouldSkipNonRefWithLag:(double)lag
                     presentFPS:(double)presentFPS
                      sourceFPS:(double)sourceFPS
               currentlySkipping:(BOOL)skipping {
    // Tier well below source (30 on 59.94, 20 on
    // 59.94 thermal): the thinned-away frames must
    // not be decoded in full first — post-decode
    // thinning at 8K59.94 still paid ~42ms of VT
    // time per source frame and kept only ~24/s,
    // so PTS advanced at 0.4x realtime behind the
    // audio clock (1.8.236: decoded 22-25/s,
    // present 23-28, dropped少, audio ahead).
    // 1.8.295: tier below source no longer
    // forces skip. Full-rate decode is tried
    // first on every tier; only measured lag
    // engages non-reference dropping.
    (void)presentFPS; (void)sourceFPS;
    if (skipping) {
        // Hysteresis (1.8.240): release only when
        // frames arrive 0.3s AHEAD of the clock.
        // Releasing at lag<=0 re-entered full
        // decode the moment one frame touched the
        // clock, lag regrew, resync discarded
        // hundreds of packets — the periodic
        // 播几秒卡几秒 cycle (dropped +243 in one
        // window, present 2fps).
        return lag > -0.3;
    }
    return lag > 0.25;
}

+ (BOOL)shouldResyncWithFrontierLag:(double)lag
                   sustainedSeconds:(double)sustained
            secondsSinceLastResync:(double)since {
    // Stable tier30/skip_nonref playback idles at
    // 0.5-0.8s displayed lag on 8K59.94 P010
    // (frontier PTS lag similar); anything at or
    // below 1.6s is that operating envelope plus
    // jitter, never a reason to discard to a
    // keyframe and freeze on its future PTS.
    if (lag <= 1.6) return NO;
    // Emergency desync (stall / decode collapse):
    // bypass the cooldown, but still require a
    // brief sustain so a seek transient or one
    // reorder-window packet cannot trigger it.
    if (lag > 4.0) return sustained >= 0.25;
    return sustained >= 1.0 && since >= 12.0;
}

+ (double)clockCorrectionForLag:(double)lag
              currentCorrection:(double)current {
    // 3840 local log: decode fell to 0.5x, lag grew
    // 0.44s/s; 0.94 floor + 0.004/s ramp could never
    // catch up (syncLag 3.33 -> resync 6.08).
    double floor = lag > 1.2 ? 0.90 : 0.94;
    double target = 1.0 - MIN(1.0 - floor,
        MAX(0.0, lag - 0.12) * 0.10);
    double cur = MIN(1.0, MAX(floor, current));
    // Engage faster than release (1.8.293 log:
    // lag ~0.34, correction crawling 0.004/s to
    // ~0.97 over ~8s, then releasing at the same
    // rate as lag cleared — a ~10s slow/fast
    // cycle under the picture). 0.008/s engage
    // at real lag settles in ~4s; 0.002/s
    // release holds the matched tempo instead
    // of hunting around it. Still <=0.8%/s
    // tempo change, inaudible through pitch.
    double step = lag > 0.8 ? 0.012
        : lag > 0.25 ? 0.008 : 0.004;
    if (target < cur) return MAX(target, cur - step);
    return MIN(target, cur + 0.002);
}

+ (BOOL)shouldVendAheadWithQueuedPTS:(double)queuedPTS
                               clock:(double)clock
                          currentPTS:(double)currentPTS
                          hasCurrent:(BOOL)hasCurrent
                           aheadMode:(BOOL)aheadMode {
    if (queuedPTS < 0 || queuedPTS <= clock)
        return NO;
    // Already vending ahead: keep vending on
    // arrival until the clock catches up
    // (shouldExitAheadModeWithLag:), however far
    // ahead the landing was. Capping here froze
    // the picture on the jumped-to frame while
    // decode pacing (queued future frame) also
    // stopped: decoded=0, present 2fps.
    if (aheadMode) return YES;
    // Frozen/stale picture and only a future
    // frame queued: jump to it instead of
    // holding the stale frame until its PTS,
    // even when the landing is >3s ahead
    // (syncLag=-10.69s window, 2026-12-31 log).
    // A fresh picture waits for the PTS.
    return hasCurrent && clock - currentPTS > 0.5;
}

+ (BOOL)shouldExitAheadModeWithLag:(double)lag {
    return lag >= -0.10;
}

+ (double)decodeAheadToleranceWithAheadMode:(BOOL)aheadMode {
    return aheadMode ? 3.0 : 0.40;
}

- (double)clockCorrection {
    return atomic_load(&_clockCorrectionPermille)
        / 1000.0;
}

+ (BOOL)shouldDropFrameWithPTS:(double)pts
                 lastKeptPTS:(double)lastKeptPTS
                  presentFPS:(double)presentFPS
                        rate:(double)rate {
    if (lastKeptPTS < 0 || presentFPS <= 0) return NO;
    if (pts < lastKeptPTS) return NO; // seeked backwards
    // Display interval in content seconds; 0.85 slack so
    // a source at exactly the presentation rate (30->30)
    // keeps every frame while 59.94->30 keeps every 2nd
    // and 59.94->20 (thermal) every 3rd.
    double interval = MAX(rate, 0.1) / presentFPS;
    return pts - lastKeptPTS < interval * 0.85;
}
+ (int)memoryCapAfterWarningCurrent:(int)current
                        videoWidth:(int)videoWidth {
    if (videoWidth > 0 && videoWidth <= 2048) return current;
    return current == 0 ? 4096
        : current > 3072 ? 3072 : 2048;
}

+ (int)memoryCapAfterRecovery:(int)current {
    return current == 0 ? 0
        : current < 3072 ? 3072
        : current < 4096 ? 4096 : 0;
}

+ (BOOL)shouldBackpressureDemuxPTS:(double)demuxPTS
                             clock:(double)clock {
    // Demux must never run more than 2.5 content-seconds
    // past the presentation clock, whatever the video
    // queue looks like. The old backpressure required a
    // full queue (or a queued future frame): once lag-drop
    // emptied the queue — or send_packet started failing
    // EAGAIN and video packets were discarded — demux ran
    // away at network speed scheduling audio PCM buffers
    // without bound (footprint 3.2GB, 1.8.186 iPhone log).
    return demuxPTS >= 0 && demuxPTS - clock > 2.5;
}

+ (BOOL)shouldBackpressureDemuxPTS:(double)demuxPTS
                             clock:(double)clock
                    hasVideoOutput:(BOOL)hasVideoOutput {
    if (!hasVideoOutput) return NO;
    return [self shouldBackpressureDemuxPTS:demuxPTS
                                      clock:clock];
}

+ (BOOL)shouldBackpressurePreOutputWithDemuxPTS:(double)demuxPTS
                                     anchorPTS:(double)anchorPTS
                                hasVideoOutput:(BOOL)hasVideoOutput
                                   holdEscaped:(BOOL)holdEscaped {
    if (hasVideoOutput || holdEscaped ||
        anchorPTS < 0 || demuxPTS < 0)
        return NO;
    // Single condition, aligned with the 2.5s
    // demux hard bound: span alone paces demux
    // before the first frame, however small the
    // compressed packet queue still is.
    return demuxPTS - anchorPTS > 2.5;
}

+ (double)normalizedPTS:(double)pts offset:(double)offset {
    return pts - offset;
}

+ (BOOL)shouldBackpressurePacketQueueBytes:(long long)bytes
                               audioAhead:(double)audioAhead {
    // Soft byte bound on the compressed video packet
    // queue (64MiB ≈ 2.5s even at ~200Mbps). It only
    // paces demux when audio already has >0.5s
    // scheduled: below that, demux must keep reading
    // to reach the next audio packets or the master
    // clock starves — the exact audio卡顿 this queue
    // exists to fix. The 2.5s demuxPTS hard bound
    // still caps total run-ahead either way.
    return bytes > 64LL * 1024 * 1024 && audioAhead > 0.5;
}

+ (int)seekLandingActionForPTS:(double)pts
                        target:(double)target
                       retries:(int)retries {
    if (target <= 1) return 0;
    if (pts >= target - 10) return 0;
    return retries < 1 ? 1 : 2;
}

+ (double)audioAheadWithScheduledEndPTS:(double)endPTS
                                  clock:(double)clock
                        hasScheduledEnd:(BOOL)hasEnd {
    if (!hasEnd) return 0;
    return endPTS - clock;
}

+ (double)maxScheduledAudioAheadSeconds {
    return 2.0;
}

+ (BOOL)shouldScheduleAudioWithNodeAhead:(double)nodeAhead
                           chunkDuration:(double)chunkDuration {
    if (chunkDuration <= 0) return NO;
    double cap = [self maxScheduledAudioAheadSeconds];
    if (nodeAhead + chunkDuration <= cap) return YES;
    // One oversized chunk into a dry queue: the
    // alternative is deferring it forever, since
    // the clock cannot drain what was never
    // scheduled.
    return nodeAhead <= 0.05 && chunkDuration > cap;
}

+ (double)prebufferReleaseSecondsAfterUnderruns:
    (long long)underruns {
    if (underruns <= 0) return 0.35;
    return MIN(1.4, 0.35 + 0.35 * (double)underruns);
}

+ (BOOL)shouldHoldPrebufferWithAhead:(double)audioAhead
                             holding:(BOOL)holding
                                 eof:(BOOL)eof
                          demuxAhead:(double)demuxAhead
                         heldSeconds:(double)heldSeconds
                                rate:(double)rate {
    return [self shouldHoldPrebufferWithAhead:audioAhead
                                      holding:holding
                                          eof:eof
                                   demuxAhead:demuxAhead
                                  heldSeconds:heldSeconds
                                         rate:rate
                               releaseSeconds:0.35];
}

+ (BOOL)shouldHoldPrebufferWithAhead:(double)audioAhead
                             holding:(BOOL)holding
                                 eof:(BOOL)eof
                          demuxAhead:(double)demuxAhead
                         heldSeconds:(double)heldSeconds
                                rate:(double)rate
                      releaseSeconds:(double)releaseSeconds {
    if (eof) return NO; // play the tail out
    if (holding) {
        // Release only with a real cushion; at 2x the
        // same content seconds are half the wall time.
        double release = MAX(0.35, releaseSeconds)
            * MIN(2.0, MAX(1.0, rate));
        if (audioAhead >= release) return NO;
        // Silent-stretch escape, sustained only:
        // demux raced >2s past the clock and the
        // demuxed window extends >1.5s past the
        // scheduled audio end, yet 1.5s of holding
        // formed no cushion — there is no audio in
        // that window to wait for. Demux-ahead
        // alone (a local file reaches it in
        // milliseconds, heldSeconds ~0) must never
        // release the gate.
        if (heldSeconds >= 1.5 && demuxAhead > 2.0 &&
            demuxAhead - audioAhead > 1.5)
            return NO;
        return YES;
    }
    // Re-hold just before the queue runs dry, not
    // after: once the node renders silence its
    // timeline has already drifted from content.
    return audioAhead <= 0.05;
}

+ (BOOL)shouldHoldPreOutputWithHasVideoOutput:(BOOL)hasVideoOutput
                                   audioAhead:(double)audioAhead
                                  heldSeconds:(double)heldSeconds
                                      escaped:(BOOL)escaped
                                          eof:(BOOL)eof
                                         rate:(double)rate {
    if (hasVideoOutput || escaped || eof) return NO;
    // Cushion not ready: prebuffer owns the hold
    // and this reason's timeout has not started.
    double release = 0.35 * MIN(2.0, MAX(1.0, rate));
    if (audioAhead < release) return NO;
    // Timeout escape: first frame gets 4s of
    // frozen clock after the cushion is ready;
    // beyond that, play audio and let the frame
    // land late rather than freeze forever.
    return heldSeconds < 4.0;
}

+ (BOOL)shouldHoldForVideoLagWithFrontierLag:(double)frontierLag
                                 hasFrontier:(BOOL)hasFrontier
                                  displayLag:(double)displayLag
                                  hasDisplay:(BOOL)hasDisplay
                                  decodeRate:(double)decodeRate
                               hasDecodeRate:(BOOL)hasDecodeRate
                                playbackRate:(double)playbackRate
                                     holding:(BOOL)holding
                                         eof:(BOOL)eof
                                 heldSeconds:(double)heldSeconds {
    if (eof) return NO;
    if (!hasFrontier && !hasDisplay) return NO;
    double lag = hasFrontier ? frontierLag : displayLag;
    double rate = MAX(0.1, playbackRate);
    if (holding) {
        // Escape: a decode that cannot catch up in
        // 4s of frozen clock is collapsed, not
        // merely behind; caller cools down before
        // re-holding so audio moves in between.
        if (heldSeconds >= 4.0) return NO;
        if (lag <= 0.15 &&
            (!hasDisplay || displayLag <= 0.35))
            return NO;
        // Decode now closing the gap at/above
        // playback rate: release early, clock
        // correction absorbs the rest.
        if (hasDecodeRate && decodeRate >= rate &&
            lag <= 0.5)
            return NO;
        return YES;
    }
    if (lag > 1.0) return YES;
    if (hasDisplay && displayLag > 1.0 &&
        (!hasFrontier || frontierLag > 0.35))
        return YES;
    // Frontier trailing and decode PTS progress
    // below playback: lag grows every second the
    // clock runs, however fresh the vended
    // (possibly vend-ahead) picture looks.
    return lag > 0.35 && hasDecodeRate &&
        decodeRate < 0.85 * rate;
}

+ (double)audioClockBaseForFramePTS:(double)pts
                    scheduledFrames:(long long)frames {
    return [self audioClockBaseForFramePTS:pts
                           scheduledFrames:frames
                                sampleRate:48000.0];
}
+ (double)audioClockBaseForFramePTS:(double)pts
                    scheduledFrames:(long long)frames
                         sampleRate:(double)sampleRate {
    double rate = sampleRate > 0 ? sampleRate : 48000.0;
    return pts - (double)frames / rate;
}
+ (double)secondsForSampleTime:(long long)sampleTime
                    sampleRate:(double)sampleRate {
    double rate = sampleRate > 0 ? sampleRate : 48000.0;
    return (double)sampleTime / rate;
}
+ (double)reanchoredClockBaseForClock:(double)clock
                           sampleTime:(long long)sampleTime
                           sampleRate:(double)sampleRate {
    return clock - [self secondsForSampleTime:sampleTime
                                   sampleRate:sampleRate];
}

- (long long)audioUnderruns {
    return atomic_load(&_audioUnderruns);
}
- (double)currentFramePTS {
    [_lock lock];
    // Stale pre-seek frame: no sync meaning.
    double pts = (_currentFrame && !_currentFrameStale)
        ? _currentFrame.pts : -1;
    [_lock unlock];
    return pts;
}
- (BOOL)catchupSkipActive { return _catchupSkip; }
- (long long)queuedFrameCount {
    [_lock lock];
    long long count = (long long)_frames.count;
    [_lock unlock];
    return count;
}
- (long long)resyncCount {
    return atomic_load(&_resyncCount);
}
- (NSString *)lastResyncEvent {
    [_lock lock];
    NSString *event = _lastResyncEvent;
    [_lock unlock];
    return event;
}
- (void)noteResyncEvent:(NSString *)event {
    atomic_fetch_add(&_resyncCount, 1);
    [_lock lock];
    _lastResyncEvent = event;
    [_lock unlock];
    NSLog(@"[PBVR] %@", event);
}
- (long long)clockFreezeCount {
    return atomic_load(&_clockFreezeCount);
}
- (NSString *)lastClockFreezeEvent {
    [_lock lock];
    NSString *event = _lastClockFreezeEvent;
    [_lock unlock];
    return event;
}
- (void)noteClockFreezeEvent:(NSString *)event {
    atomic_fetch_add(&_clockFreezeCount, 1);
    [_lock lock];
    _lastClockFreezeEvent = event;
    [_lock unlock];
    NSLog(@"[PBVR] %@", event);
}
- (long long)seekEventCount {
    return atomic_load(&_seekEventCount);
}
- (NSString *)lastSeekEvent {
    [_lock lock];
    NSString *event = _lastSeekEvent;
    [_lock unlock];
    return event;
}
- (void)noteSeekEvent:(NSString *)event {
    atomic_fetch_add(&_seekEventCount, 1);
    [_lock lock];
    _lastSeekEvent = event;
    [_lock unlock];
    NSLog(@"[PBVR] %@", event);
}
- (void)failSeekStall {
    [self noteSeekEvent:
        @"VR seek stall watchdog: no new frame "
        @"after drag, failing pipeline for fallback"];
    [self fail:@"VR拖动后无新帧，已回退原内核"];
}
+ (int)clockFreezeActionWithFrozenSeconds:(double)frozen
                              holdReasons:(PBVRAudioHoldReason)reasons
                               demuxAhead:(double)demuxAhead
                            hasAudioClock:(BOOL)hasAudioClock
                                  playing:(BOOL)playing {
    if (!playing || !hasAudioClock) return 0;
    // Intentional freeze (pre-output / video-lag):
    // the breaker must not restart the node or
    // fall back to wall clock under it — that is
    // what打掉 the deliberate hold and let the
    // clock run away from a collapsing decode.
    // Those reasons carry their own timeouts.
    if (reasons & (PBVRAudioHoldReasonPreOutput |
                   PBVRAudioHoldReasonVideoLag))
        return 0;
    if (reasons & PBVRAudioHoldReasonPrebuffer) {
        // Cushion should form in <1s; holding
        // >2.5s with content demuxed past the
        // clock is a dead audio path. Network
        // starvation (demux not ahead) never
        // breaks, however long it lasts.
        if (demuxAhead <= 0.5) return 0;
        if (frozen >= 4.0) return 2;
        if (frozen >= 2.5) return 1;
        return 0;
    }
    if (frozen >= 3.0) return 2;
    if (frozen >= 1.5) return 1;
    return 0;
}
+ (BOOL)shouldDiscardPreSeekFrameWithPTS:(double)pts
                                  target:(double)target {
    if (target <= 0) return NO;
    return pts < target - 0.08;
}

/// Decode-and-discard wall-clock cap: at 8K59.94
/// decode runs ~24fps, so a 2-5s GOP remainder
/// froze picture+audio+clock for 5-12s after a
/// forward drag (1.8.258 卡死). Past 0.8s of
/// discarding, abandon the exact landing and
/// show the latest decoded frame instead.
+ (BOOL)shouldAbandonSeekDiscardArmedAt:(double)armedAt
                                    now:(double)now {
    if (armedAt <= 0) return NO;
    return now - armedAt > 0.8;
}
- (int)applyAutoDowngrade {
    [_lock lock];
    // Ladder must skip rungs >= source width:
    // 3840 source previously got 4096>=3840 and
    // downgrade was a no-op forever.
    int rungs[] = {4096, 3072, 2048};
    int next = _autoCapWidth;
    for (int i = 0; i < 3; i++) {
        if (rungs[i] < (_autoCapWidth == 0 ? INT_MAX : _autoCapWidth) &&
            (_videoWidth <= 0 || rungs[i] < _videoWidth)) {
            next = rungs[i]; break;
        }
    }
    _autoCapWidth = next;
    _qualityNotice = nil;
    [self refreshScaleCapLocked:@"解码持续跟不上自动降档"];
    int cap = _scaleCapWidth;
    [_lock unlock];
    NSLog(@"[PBVR] auto downgrade cap=%d", cap);
    return cap;
}

/// Configure + activate the audio session BEFORE
/// the engine graph is built/connected or
/// restarted (1.8.236). The old order connected
/// the node first and activated the session
/// after, so a hardware-rate switch on activation
/// (44.1k route vs 48k PCM) landed mid-graph and
/// the mixer could reinterpret the buffers
/// (变调）. Preferred 48k is a request, not a
/// guarantee; the real session/player rates are
/// logged and the clock divides by the player
/// time's own rate.
- (void)configureAudioSession:(NSString *)why {
    AVAudioSession *session = AVAudioSession.sharedInstance;
    NSError *err = nil;
    if (![session setCategory:AVAudioSessionCategoryPlayback
                        error:&err]) {
        NSLog(@"[PBVR] audio session category (%@) "
              @"failed: %@", why, err);
    }
    [session setPreferredSampleRate:48000 error:nil];
    // ~20ms IO buffer instead of the ~5-10ms
    // default: under 8K decode + Metal load the
    // render callback missed the smaller quantum
    // and the node glitched. Only raise, never
    // shrink another kernel's larger setting.
    if (session.preferredIOBufferDuration < 0.02)
        [session setPreferredIOBufferDuration:0.02
                                        error:nil];
    err = nil;
    if (![session setActive:YES error:&err]) {
        NSLog(@"[PBVR] audio session activate (%@) "
              @"failed: %@", why, err);
    }
    NSLog(@"[PBVR] audio session configured (%@) "
          @"sessionRate=%.0f ioBuffer=%.3fs",
          why, session.sampleRate,
          session.IOBufferDuration);
}

/// Engine stopped by a hardware configuration
/// change, or session interruption ended:
/// reactivate the session first, restart the
/// engine, then RE-ANCHOR the master clock
/// (1.8.236): the node timeline may reset or
/// jump across the stop/start, and restarting
/// without re-anchoring left clock and content
/// offset by that jump (audio at the wrong
/// position/rate against the picture). Capture
/// the clock before, set base = captured - node
/// seconds after, resume only if playback wants
/// it and the rebuffer gate is not holding.
- (void)restartAudioEngineIfNeeded:(NSString *)why {
    if (!_engine || atomic_load(&_abort)) return;
    // Node can stall while engine reports
    // running; a true stop+start is the only
    // recovery (2026-12-31 freeze).
    if (_engine.isRunning) [_engine stop];
    double clockBefore = [self currentTime];
    double baseBefore = _clockBasePTS;
    [self configureAudioSession:why];
    NSError *err = nil;
    if (![_engine startAndReturnError:&err]) {
        NSLog(@"[PBVR] audio engine restart (%@) "
              @"failed: %@", why, err);
        return;
    }
    if (_hasAudioClock && _node) {
        AVAudioTime *t = _node.lastRenderTime;
        AVAudioTime *pt = (t && t.isSampleTimeValid)
            ? [_node playerTimeForNodeTime:t] : nil;
        if (pt) {
            _lastPlayerSampleRate = pt.sampleRate;
            _clockBasePTS = [PBVRFFmpegPlayer
                reanchoredClockBaseForClock:clockBefore
                                 sampleTime:(long long)pt.sampleTime
                                 sampleRate:pt.sampleRate];
        } else {
            // No valid node time yet: anchor on the
            // captured clock so the first rendered
            // sample continues from it instead of
            // from a stale base.
            _clockBasePTS = clockBefore;
        }
        _pausedClock = clockBefore;
        _wallStart = [NSDate timeIntervalSinceReferenceDate];
        NSLog(@"[PBVR] audio clock reanchored (%@) "
              @"clock=%.2f base %.2f->%.2f "
              @"playerRate=%.0f sessionRate=%.0f",
              why, clockBefore, baseBefore,
              _clockBasePTS, _lastPlayerSampleRate,
              AVAudioSession.sharedInstance.sampleRate);
    }
    NSLog(@"[PBVR] audio engine restarted (%@) "
          @"sessionRate=%.0f", why,
          AVAudioSession.sharedInstance.sampleRate);
    if (atomic_load(&_playing) && !_audioHolding)
        [_node play];
}
- (void)audioEngineConfigChanged:(NSNotification *)note {
    if (note.object && note.object != _engine) return;
    [self restartAudioEngineIfNeeded:@"config-change"];
}
- (void)audioSessionInterrupted:(NSNotification *)note {
    NSNumber *type = note.userInfo[
        AVAudioSessionInterruptionTypeKey];
    if (type.unsignedIntegerValue
            != AVAudioSessionInterruptionTypeEnded)
        return;
    NSNumber *options = note.userInfo[
        AVAudioSessionInterruptionOptionKey];
    if (!(options.unsignedIntegerValue
            & AVAudioSessionInterruptionOptionShouldResume))
        return;
    [self restartAudioEngineIfNeeded:@"interruption-ended"];
}

- (NSArray<NSNumber *> *)audioTrackIDs { return _audioTrackIDs; }
- (NSArray<NSString *> *)audioTrackNames { return _audioTrackNames; }

/// Single writer for hold-reason transitions
/// (demux thread, plus init/doSeek/fallback on
/// that same thread): stamps each newly active
/// reason's start, keeps the derived _audioHolding
/// cache in sync, and gives the clock-freeze
/// breaker a fresh grace period when an
/// intentional freeze ends — otherwise the
/// prebuffer reason that outlives a video-lag /
/// pre-output escape would instantly trip the
/// breaker on freeze time that was deliberate.
- (void)setAudioHoldReasons:(PBVRAudioHoldReason)reasons
                     atWall:(double)wallNow {
    PBVRAudioHoldReason old = _audioHoldReasons;
    if (reasons == old) {
        _audioHolding = reasons !=
            PBVRAudioHoldReasonNone;
        return;
    }
    if ((reasons & PBVRAudioHoldReasonPrebuffer) &&
        !(old & PBVRAudioHoldReasonPrebuffer))
        _prebufferHoldSince = wallNow;
    if ((reasons & PBVRAudioHoldReasonPreOutput) &&
        !(old & PBVRAudioHoldReasonPreOutput))
        _preOutputHoldSince = wallNow;
    if ((reasons & PBVRAudioHoldReasonVideoLag) &&
        !(old & PBVRAudioHoldReasonVideoLag))
        _videoLagHoldSince = wallNow;
    PBVRAudioHoldReason intentional =
        PBVRAudioHoldReasonPreOutput |
        PBVRAudioHoldReasonVideoLag;
    if ((old & intentional) &&
        !(reasons & intentional)) {
        _lastClockAdvanceAt = wallNow;
        if (reasons & PBVRAudioHoldReasonPrebuffer)
            _prebufferHoldSince = wallNow;
    }
    if (old != PBVRAudioHoldReasonNone &&
        reasons == PBVRAudioHoldReasonNone) {
        _lastClockAdvanceAt = wallNow;
        _lastClockValue = [self currentTime];
    }
    _audioHoldReasons = reasons;
    _audioHolding = reasons != PBVRAudioHoldReasonNone;
}

/// Cushion from end-PTS accounting (node +
/// deferred + pending, silence included) against
/// a caller-supplied clock snapshot.
- (double)audioAheadWithClock:(double)clock {
    [_lock lock];
    double endPTS = _scheduledAudioEndPTS;
    BOOL hasEnd = _hasScheduledAudioEndPTS;
    [_lock unlock];
    return [PBVRFFmpegPlayer
        audioAheadWithScheduledEndPTS:endPTS
                                clock:clock
                      hasScheduledEnd:hasEnd];
}

- (double)audioAheadSeconds {
    if (!_hasAudioClock) return 0;
    return [self audioAheadWithClock:[self currentTime]];
}

/// Record appended PCM/silence ending at endPTS
/// on the audio timeline. Called as samples land
/// in the coalescing pending buffer (not at
/// scheduleBuffer time), so pending silence and
/// PCM count toward the cushion and the cap.
- (void)noteAudioAppendedEndingAtPTS:(double)endPTS {
    [_lock lock];
    _scheduledAudioEndPTS = endPTS;
    _hasScheduledAudioEndPTS = YES;
    [_lock unlock];
}

/// Decode PTS-progress rate sampler (demux
/// thread): content seconds decoded per wall
/// second over >=0.5s windows, EMA-smoothed. A
/// resync/seek jump (>3 content seconds in one
/// window) invalidates the sample instead of
/// reading as infinite decode speed.
- (void)updateDecodeRateAtWall:(double)wallNow {
    [_lock lock];
    double decodedPTS = _lastDecodedPTS;
    BOOL hasDecoded = _hasLastDecodedPTS;
    [_lock unlock];
    if (!hasDecoded) {
        _decodeRateSampleAt = 0;
        _hasDecodePTSRate = NO;
        return;
    }
    if (_decodeRateSampleAt <= 0 ||
        decodedPTS < _decodeRateSamplePTS) {
        _decodeRateSamplePTS = decodedPTS;
        _decodeRateSampleAt = wallNow;
        _hasDecodePTSRate = NO;
        return;
    }
    double dt = wallNow - _decodeRateSampleAt;
    if (dt < 0.5) return;
    double dpts = decodedPTS - _decodeRateSamplePTS;
    _decodeRateSamplePTS = decodedPTS;
    _decodeRateSampleAt = wallNow;
    if (dpts > 3.0) {
        _hasDecodePTSRate = NO;
        return;
    }
    double instant = dpts / dt;
    _decodePTSRate = _hasDecodePTSRate
        ? 0.5 * _decodePTSRate + 0.5 * instant
        : instant;
    _hasDecodePTSRate = YES;
}
- (long long)videoPacketQueueBytes {
    [_packetLock lock];
    long long bytes = _videoPacketBytes;
    [_packetLock unlock];
    return bytes;
}

- (double)audioClock {
    if (!_hasAudioClock || !_node) {
        // No audio track: wall-clock fallback so frame
        // selection and backpressure still advance
        // instead of freezing on the paused clock.
        if (!atomic_load(&_playing) || _wallStart <= 0)
            return _pausedClock;
        double now = [NSDate timeIntervalSinceReferenceDate];
        return _clockBasePTS + (now - _wallStart) * _rate;
    }
    AVAudioTime *t = _node.lastRenderTime;
    if (!t || !t.isSampleTimeValid) return _clockBasePTS;
    AVAudioTime *pt = [_node playerTimeForNodeTime:t];
    if (!pt) return _clockBasePTS;
    // Divide by the player time's OWN sample rate
    // (1.8.236): hardcoding 48000 skewed the clock
    // 8.8% on a 44.1k route. scheduledFrames stay
    // 48k PCM frames (resampler output) — that is
    // a different count from node sampleTime.
    _lastPlayerSampleRate = pt.sampleRate;
    return _clockBasePTS + [PBVRFFmpegPlayer
        secondsForSampleTime:(long long)pt.sampleTime
                  sampleRate:pt.sampleRate];
}

/// Seconds the node timeline has already rendered
/// (including underrun silence), 0 if unknown.
/// Divided by the player time's own sampleRate:
/// the raw sampleTime is in that rate's units, and
/// comparing/dividing it as 48k PCM frames (the
/// old anchor math) mis-anchored the clock by the
/// rate ratio on a 44.1k route whenever the node
/// had rendered silence before the first frame.
- (double)nodeRenderedSeconds {
    if (!_node) return 0;
    AVAudioTime *t = _node.lastRenderTime;
    if (!t || !t.isSampleTimeValid) return 0;
    AVAudioTime *pt = [_node playerTimeForNodeTime:t];
    if (!pt) return 0;
    return [PBVRFFmpegPlayer
        secondsForSampleTime:(long long)pt.sampleTime
                  sampleRate:pt.sampleRate];
}

- (double)currentTime {
    if (!atomic_load(&_playing)) return _pausedClock;
    double c = [self audioClock];
    return MAX(0, c);
}

static int PBVRInterrupt(void *opaque) {
    PBVRFFmpegPlayer *self = (__bridge PBVRFFmpegPlayer *)opaque;
    if (atomic_load(&self->_abort)) return 1;
    // A pending seek breaks a blocked read/seek so
    // the demux loop head processes it immediately.
    // The request is consumed (flag cleared) before
    // doSeek runs, so this never aborts the seek
    // it is servicing; a newer tap during doSeek
    // aborts the stale seek and wins.
    if (atomic_load(&self->_seekPending)) return 1;
    // Seek IO hard deadline: av_seek_frame on a
    // range-refusing/slow source (or FileProvider
    // IPC) blocked the demux+audio thread for
    // rw_timeout-scale seconds with the picture
    // frozen. Abort at 3s; landing verify/retry
    // in decodeLoop recovers from the failure.
    if (self->_seekIOStartedAt > 0 &&
        [NSDate timeIntervalSinceReferenceDate]
            - self->_seekIOStartedAt > 2.0)
        return 1;
    // First-frame total deadline: rw_timeout only
    // bounds inactivity, so a trickling second
    // connection (old kernel still holding the
    // first) could keep open/find_stream_info/read
    // busy past the 25s kernel-switch window and
    // surface as a bare "timeout no frame" with no
    // error. Interrupt at 22s so the failure names
    // its stage and falls back inside the window.
    // After the first frame there is no deadline:
    // mid-playback stalls are buffering, not failure.
    if (!self->_hasVideoOutput && self->_loadStartedAt > 0) {
        double elapsed = [NSDate
            timeIntervalSinceReferenceDate]
            - self->_loadStartedAt;
        // No packet yet at 22s: open/probe is stuck,
        // fail inside the switch window. Packets
        // flowing but no frame yet: allow the
        // progress-aware switch deadline its 45s
        // hard cap.
        if (elapsed > 45) return 1;
        if (elapsed > 22 &&
            atomic_load(&self->_packetsRead) == 0)
            return 1;
    }
    return 0;
}

/// Recompute the effective width cap from the budget /
/// thermal / memory constraints (narrowest nonzero wins)
/// and refresh the quality notice. Caller holds _lock,
/// except the notice/log which are safe to do inside.
- (void)refreshScaleCapLocked:(NSString *)reason {
    int cap = 0;
    // User quality tier: 原画/均衡 (0) bypass the
    // budget-estimate downscale so source stays
    // full width; 流畅 (>0) caps explicitly.
    // Memory/thermal safety caps always apply.
    int budget = _userCapWidth >= 0 ? 0 : _budgetCapWidth;
    int user = _userCapWidth > 0 ? _userCapWidth : 0;
    const int constraints[] = {budget, user,
                               _thermalCapWidth,
                               _memoryCapWidth,
                               _autoCapWidth};
    for (int i = 0; i < 5; i++) {
        if (constraints[i] > 0 &&
            (cap == 0 || constraints[i] < cap))
            cap = constraints[i];
    }
    if (cap == _scaleCapWidth && _qualityNotice) return;
    _scaleCapWidth = cap;
    if (cap > 0) {
        _qualityNotice = [NSString stringWithFormat:
            @"VR画质兜底档：%@，宽度上限%d（源%dx%d）",
            reason, cap, _videoWidth, _videoHeight];
    } else if (_videoWidth > 0) {
        // Depth-aware estimate with the real resident
        // count (queue cap + current). The old notice
        // always used the NV12 formula at 3 frames:
        // an 8192x4096 P010 stream logged 144MB while
        // its frames are 96MiB each — the number that
        // made a 10-bit stream look like NV12 in the
        // 1.8.171 device log.
        int resident = [self residentFrameCount];
        long long est = [PBVRFFmpegPlayer
            residentBytesWithWidth:_videoWidth
                            height:_videoHeight
                            frames:resident
                   bytesPerPixelX2:_bytesPerPixelX2];
        _qualityNotice = [NSString stringWithFormat:
            @"VR原画直采 %dx%d %@，驻留%d帧预估%.0fMB",
            _videoWidth, _videoHeight,
            _bytesPerPixelX2 > 3 ? @"P010" : @"NV12",
            resident, est / 1048576.0];
    }
    NSLog(@"[PBVR] scale cap %d (%@) notice=%@",
          cap, reason, _qualityNotice ?: @"-");
}

/// Real resident count: queueCap (2) + current (1).
/// This used to claim 2 for large frames while
/// queueCap already allowed 2 queued — the estimate
/// undercounted an 8K P010 stream by a full 96MiB
/// surface (192MiB logged, 288MiB resident).
- (int)residentFrameCount {
    return (int)[self queueCap] + 1;
}

- (NSUInteger)queueCap {
    // P010 planes are 16-bit: 3 bytes/px, double the
    // NV12 estimate the old code used for every format
    // (8K frame ~100MB, not ~50MB — jetsam math).
    long long frameBytes = (long long)_videoWidth
        * _videoHeight * _bytesPerPixelX2 / 2;
    // 2 queued even for 8K: queue=1 starved on any
    // network/decode jitter (present 10-47fps,
    // decoded 14-35 in 1.8.182 log) and the picture
    // crawled in slow motion. Byte cap + lag-drop
    // below bound memory/lateness instead.
    return frameBytes > 25LL * 1024 * 1024
        ? 2 : kPBVRQueueCap;
}

/// Pre-decode memory budget: estimate resident bytes
/// at the negotiated depth and real resident count
/// before the decode loop starts and pick the width
/// tier up front instead of reacting to a jetsam.
/// Budget scales with physical memory, clamped
/// 128-192MiB: 8192x4096 P010 resides 3 frames
/// (~288MiB), so without a user quality choice it
/// drops to the 4096 tier; 均衡/原画 bypass this
/// estimate explicitly. Re-runs when
/// get_format / the first frame corrects the depth
/// codecpar misreported (see noteNegotiated...).
- (void)computeBudgetForWidth:(int)w height:(int)h {
    if (_budgetDone || w <= 0 || h <= 0) return;
    _budgetDone = YES;
    unsigned long long phys =
        NSProcessInfo.processInfo.physicalMemory;
    long long budget = (long long)(phys / 32);
    budget = MAX(128LL * 1024 * 1024,
                 MIN(192LL * 1024 * 1024, budget));
    long long frameBytes = (long long)w * h
        * _bytesPerPixelX2 / 2;
    int resident = (int)[self queueCap] + 1;
    [_lock lock];
    // Queue byte cap must admit the 2 queued frames
    // queueCap promises: at budget=phys/32 (~182MiB
    // on a 6GB iPhone) two 8K P010 frames (192MiB)
    // silently trimmed the queue back to 1 and
    // starved presentation on any jitter.
    _queueByteCap = MAX(budget,
        MIN(frameBytes * 2, 256LL * 1024 * 1024));
    _budgetCapWidth = [PBVRFFmpegPlayer
        scaleCapWithWidth:w height:h
              budgetBytes:budget
         bytesPerPixelX2:_bytesPerPixelX2
           residentFrames:resident];
    [self refreshScaleCapLocked:@"内存预算预估超限"];
    [_lock unlock];
    long long est = [PBVRFFmpegPlayer
        residentBytesWithWidth:w height:h
                        frames:resident
              bytesPerPixelX2:_bytesPerPixelX2];
    NSLog(@"[PBVR] budget %dx%d %@ fps%.2f frame%.1fMB "
          @"resident%d est%.1fMB budget%.1fMB cap%d "
          @"present%d",
          w, h, _bytesPerPixelX2 > 3 ? @"P010" : @"NV12",
          _frameRate,
          (double)w * h * _bytesPerPixelX2 / 2 / 1048576.0,
          resident, est / 1048576.0,
          budget / 1048576.0, _budgetCapWidth,
          atomic_load(&_presentFPS));
}

/// get_format negotiated a depth codecpar may have
/// misreported: adopt it, and if the budget tier was
/// already chosen under the wrong depth, re-choose
/// it before frames start queueing at that tier.
- (void)noteNegotiatedBytesPerPixelX2:(int)value {
    if (value <= 0 || value == _bytesPerPixelX2) return;
    NSLog(@"[PBVR] depth corrected bytesPerPixelX2 "
          @"%d -> %d (%@)", _bytesPerPixelX2, value,
          value > 3 ? @"P010" : @"NV12");
    _bytesPerPixelX2 = value;
    if (_budgetDone && _videoWidth > 0) {
        _budgetDone = NO;
        // Force the quality notice to refresh even
        // when the cap itself does not change.
        [_lock lock]; _qualityNotice = nil; [_lock unlock];
        [self computeBudgetForWidth:_videoWidth
                             height:_videoHeight];
    }
}

- (void)memoryWarning {
    double now = [NSDate timeIntervalSinceReferenceDate];
    [_lock lock];
    if (_frames.count > 1)
        [_frames removeObjectsInRange:
            NSMakeRange(0, _frames.count - 1)];
    // Escalate at most one tier per 15s, and recover
    // one tier per quiet minute (decode loop). The old
    // policy escalated on EVERY warning and never
    // de-escalated: iOS fires warnings in bursts, so
    // three warnings inside a second walked the cap
    // full -> 4096 -> 3072 -> 2048 and pinned it there
    // for the session — 均衡/原画 both stuck at 2048
    // (1.8.186 iPhone log). A user quality re-choice
    // also clears the memory cap (setUserScaleCapWidth).
    BOOL escalate = now - _lastMemoryWarningAt >= 15;
    _lastMemoryWarningAt = now;
    if (escalate) {
        _memoryCapWidth = [PBVRFFmpegPlayer
            memoryCapAfterWarningCurrent:_scaleCapWidth
                              videoWidth:_videoWidth];
    }
    [self refreshScaleCapLocked:@"内存警告"];
    int cap = _memoryCapWidth;
    [_lock unlock];
    NSLog(@"[PBVR] memory warning: queue trimmed, "
          @"escalate=%d memoryCap=%d", escalate, cap);
}

/// Step the memory cap back up after a quiet minute
/// with no further warnings (one tier per minute).
/// Called from the decode loop; cheap when inactive.
- (void)recoverMemoryCapIfQuiet {
    double now = [NSDate timeIntervalSinceReferenceDate];
    [_lock lock];
    if (_memoryCapWidth &&
        now - _lastMemoryWarningAt >= 60) {
        _memoryCapWidth = [PBVRFFmpegPlayer
            memoryCapAfterRecovery:_memoryCapWidth];
        _lastMemoryWarningAt = now; // next step in 60s
        [self refreshScaleCapLocked:@"内存恢复"];
        NSLog(@"[PBVR] memory cap recovered to %d",
              _memoryCapWidth);
    }
    [_lock unlock];
}

- (void)thermalChanged {
    NSProcessInfoThermalState state =
        NSProcessInfo.processInfo.thermalState;
    [_lock lock];
    // Heat is a fallback tier only (the drawable cap +
    // 20fps presentation already shed GPU cost); when
    // the device cools, full width returns unless the
    // budget/memory tiers still bind.
    // Serious is routine under sustained decode on
    // iPhone, not an emergency: it already sheds via
    // the 30fps tier + smaller drawable, so no width
    // cap. The old stack (tier20 + drawable x0.66 +
    // cap4096 at serious, then memory bursts pinning
    // 2048) triple-shed one signal (1.8.186 log:
    // thermal2 tier20 cap2048 present2fps). Only
    // critical caps width, and only to 4096.
    _thermalCapWidth =
        state == NSProcessInfoThermalStateCritical
            ? 4096 : 0;
    [self refreshScaleCapLocked:@"设备发热"];
    [_lock unlock];
}

/// Downscale ONLY in a fallback tier (budget/thermal/
/// memory). Default is full source width zero-copy:
/// rPlayer-class pipelines do not hard-cap at 4096 —
/// presentation cost is bounded by the capped Metal
/// drawable, and memory by the 3-frame resident limit.
/// VTPixelTransferSession into a pooled NV12 buffer.
- (CVPixelBufferRef)downscaleIfNeeded:(CVPixelBufferRef)src {
    int w = (int)CVPixelBufferGetWidth(src);
    int h = (int)CVPixelBufferGetHeight(src);
    [_lock lock]; int cap = _scaleCapWidth; [_lock unlock];
    if (cap <= 0 || w <= cap) return src;
    int tw = cap, th = MAX(2, (h * cap / w) & ~1);
    if (!_transfer)
        VTPixelTransferSessionCreate(kCFAllocatorDefault,
                                     &_transfer);
    if (!_transfer) return src;
    OSType srcFormat = CVPixelBufferGetPixelFormatType(src);
    if (!_scalePool || _scaleW != tw || _scaleH != th
        || _scaleFormat != srcFormat) {
        if (_scalePool) CFRelease(_scalePool);
        _scalePool = NULL; _scaleW = tw; _scaleH = th;
        _scaleFormat = srcFormat;
        // Same format as the source (P010 stays P010,
        // limited stays limited): converting to 8-bit
        // full-range here while the shader negotiated
        // from attachments was a colour-shift path.
        NSDictionary *attrs = @{
            (id)kCVPixelBufferWidthKey: @(tw),
            (id)kCVPixelBufferHeightKey: @(th),
            (id)kCVPixelBufferPixelFormatTypeKey:
                @(srcFormat),
            (id)kCVPixelBufferMetalCompatibilityKey: @YES,
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        };
        // Cap the pool: uncapped, it caches every buffer
        // ever concurrently alive for the session, so a
        // downstream retain spike (texture cache, GPU
        // backlog) permanently grows it. Exhaustion
        // drops the frame (below) instead of allocating
        // yet another surface.
        NSDictionary *poolAttrs = @{
            @"CVPixelBufferPoolMaximumBufferCount": @4,
        };
        CVPixelBufferPoolCreate(kCFAllocatorDefault,
            (__bridge CFDictionaryRef)poolAttrs,
            (__bridge CFDictionaryRef)attrs, &_scalePool);
        NSLog(@"[PBVR] downscale %dx%d -> %dx%d", w, h, tw, th);
    }
    if (!_scalePool) {
        NSLog(@"[PBVR] downscale pool create failed "
              @"%dx%d -> %dx%d, keeping full width",
              w, h, tw, th);
        return src;
    }
    CVPixelBufferRef dst = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(
            kCFAllocatorDefault, _scalePool, &dst)
            != kCVReturnSuccess || !dst) {
        // Pool exhausted: downstream still holds all 4
        // surfaces. Drop this frame (caller counts it)
        // rather than vending the full-width source,
        // which defeated the cap and piled 8K surfaces
        // into the queue under exactly the memory
        // pressure the cap exists for.
        CVPixelBufferRelease(src);
        return NULL;
    }
    CVBufferPropagateAttachments(src, dst);
    OSStatus transferStatus =
        VTPixelTransferSessionTransferImage(
            _transfer, src, dst);
    if (transferStatus != noErr) {
        // Silent fallback to the full-width frame hid
        // whether the P010 transfer path works at
        // all on device; log it (once per failure is
        // noisy, but a failing transfer is exactly
        // the state a device log must show).
        NSLog(@"[PBVR] downscale transfer failed "
              @"status=%d %dx%d -> %dx%d, keeping "
              @"full width",
              (int)transferStatus, w, h, tw, th);
        CVPixelBufferRelease(dst);
        return src;
    }
    // Propagate again after the transfer: the
    // transfer session may stamp its own colour
    // attachments on dst, and the shader negotiates
    // matrix/range from dst's attachments.
    CVBufferPropagateAttachments(src, dst);
    CVPixelBufferRelease(src);
    return dst;
}

- (void)loadURL:(NSURL *)url
        headers:(NSDictionary<NSString *, NSString *> *)headers
        startAt:(double)startAt {
    // One pipeline instance, one demux thread: a
    // duplicate load (double VR entry tap reaching
    // here twice) would spawn a second demux+decode
    // pair on the same _fmt/_vctx ivars — two 8K
    // pipelines resident is the jetsam shape in the
    // 2026-12-30 mpv VR log (footprint ~1.2GB, app
    // relaunched seconds later). Callers recreate
    // the backend for a genuinely new load.
    if (_started) {
        NSLog(@"[PBVR] duplicate load ignored");
        return;
    }
    _pausedClock = startAt;
    _clockBasePTS = startAt;
    _wallStart = [NSDate timeIntervalSinceReferenceDate];
    _loadStartedAt = _wallStart;
    _seekVerifyTarget = startAt > 1 ? startAt : -1;
    _seekRetries = 0;
    _seekVerified = startAt <= 1;
    [self setStage:@"load"];
    _started = YES;
    atomic_store(&_playing, true);
    NSString *path = url.isFileURL ? url.path : url.absoluteString;
    NSString *ua = headers[@"User-Agent"] ?: headers[@"user-agent"];
    NSMutableString *headerStr = [NSMutableString string];
    [headers enumerateKeysAndObjectsUsingBlock:
        ^(NSString *k, NSString *v, BOOL *stop) {
            // UA goes through the user_agent option
            // only (KSOptions.userAgent): sending it
            // in the headers block too put two
            // User-Agent lines on the request, which
            // some CDNs reject or throttle. VLC, which
            // played the same URL in ~2s, sends UA only.
            if ([k caseInsensitiveCompare:@"User-Agent"]
                    == NSOrderedSame)
                return;
            [headerStr appendFormat:@"%@: %@\r\n", k, v];
        }];
    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        [self runDemux:path headers:headerStr userAgent:ua startAt:startAt];
    }];
    thread.name = @"pb-vr-ffmpeg";
    thread.qualityOfService = NSQualityOfServiceUserInteractive;
    [thread start];
}

- (void)fail:(NSString *)message {
    _errorText = [NSString stringWithFormat:@"%@ [%@]",
                  message, [self diagnosticText]];
    atomic_store(&_buffering, false);
    NSLog(@"[PBVR] %@", _errorText);
}

- (AVCodecContext *)openDecoder:(AVStream *)stream video:(BOOL)video {
    const AVCodec *codec = avcodec_find_decoder(stream->codecpar->codec_id);
    if (!codec) return NULL;
    AVCodecContext *ctx = avcodec_alloc_context3(codec);
    if (!ctx) return NULL;
    if (avcodec_parameters_to_context(ctx, stream->codecpar) < 0) {
        avcodec_free_context(&ctx); return NULL;
    }
    ctx->thread_count = video ? 1 : 0; // VT hw: frame threading halves 3840 decode // hw decode: frame threading only piles up 8K surfaces
    if (video) {
        ctx->get_format = PBVRGetFormat;
        // get_format reports the negotiated depth
        // back through opaque (see PBVRGetFormat).
        ctx->opaque = (__bridge void *)self;
        // 8K-class source: skip_nonref from the
        // FIRST frame (1.8.240). Starting unskipped
        // decoded full 59.94fps until lag built and
        // handleVideoFrame engaged skip — by then
        // syncLag was already ~0.7s. Reference
        // frames always decode, so the prediction
        // chain is never touched; hysteresis
        // (lag < -0.3) releases it if the source
        // proves sustainable (e.g. 原画 tier60).
        // 1.8.295: decode every picture from the
        // first frame, 8K included. skip_nonref
        // engages only on measured lag
        // (handleVideoFrame), so a device that
        // can sustain full rate is never capped
        // at reference pictures (~30/s) up front.
        ctx->skip_frame = AVDISCARD_NONE;
        _catchupSkip = NO;
        // Low-delay: VT returns frames sooner instead
        // of holding a deep DPB reorder queue that
        // starves the 1-deep presentation queue.
        ctx->flags |= AV_CODEC_FLAG_LOW_DELAY;
    }
    if (avcodec_open2(ctx, codec, NULL) < 0) {
        avcodec_free_context(&ctx); return NULL;
    }
    return ctx;
}

/// Make the graph match _rate: time-pitch unit
/// inserted (rate != 1, pitch 0 cents) or node
/// direct to mixer (1x). Called from setupAudio
/// (entering VR, possibly already non-1x) and
/// setRate (rate changed mid-VR).
- (void)applyPitchGraph {
    if (!_pitch || !_engine || !_node) return;
    // Serialised: setRate (main), setupAudio and
    // the 1Hz clock-correction update (demux
    // thread) can all land here; graph build must
    // not interleave.
    @synchronized (self) {
    // Effective tempo = user rate x sync
    // correction (<=1, floor 0.94). The node
    // timeline is the master clock, so easing
    // the tempo eases the clock with the audio
    // content — A/V stay locked while video
    // catches up, no resync jump needed.
    float effective = _rate *
        (float)[self clockCorrection];
    _pitch.rate = effective;
    _pitch.pitch = 0; // cents: never shift pitch
    BOOL wantPitch = fabsf(effective - 1.0f) >= 0.002f;
    if (!_nodeConnected) {
        // Build the graph ONCE with the time-pitch
        // unit always attached (bypassed at 1x).
        // The old shape inserted/removed the unit
        // whenever the clock correction crossed
        // 1.0 (0.996 in the frozen windows of the
        // 2026-12-31 log): disconnecting the player
        // node's output mid-playback can stop it
        // rendering, playerTime (the master clock)
        // freezes, the queued future frame then
        // paces decode to a halt and presentation
        // falls to the 2fps heartbeat until the
        // watchdog re-plays the node seconds later
        // — the periodic freeze. Rate/bypass writes
        // on an attached unit are the only updates
        // after this build; no graph surgery while
        // playing, ever.
        if (_pitch.engine != _engine)
            [_engine attachNode:_pitch];
        [_engine connect:_node to:_pitch
                  format:_audioFormat];
        [_engine connect:_pitch
                      to:_engine.mainMixerNode
                  format:_audioFormat];
        _nodeConnected = YES;
        NSLog(@"[PBVR] audio graph built "
              @"node->pitch->mixer rate=%.3f",
              effective);
    }
    _pitch.bypass = !wantPitch;
    } // @synchronized
}

/// 1Hz audio-clock correction update (demux
/// thread, from decodeLoop): ease the audio
/// tempo down while the displayed frame trails
/// the clock, back to the user rate as lag
/// clears. Only with a real audio clock and a
/// frame on screen; ahead-mode (picture ahead
/// of the clock after a resync jump) reads as
/// negative lag and releases the correction.
- (void)updateClockCorrectionWithClock:(double)clock {
    double now = [NSDate timeIntervalSinceReferenceDate];
    if (now - _lastClockCorrectionAt < 1.0) return;
    _lastClockCorrectionAt = now;
    if (!_hasAudioClock || !_hasVideoOutput ||
        !atomic_load(&_playing) || _audioHolding)
        return;
    [_lock lock];
    double currentPTS = (_currentFrame
        && !_currentFrameStale)
        ? _currentFrame.pts : -1;
    [_lock unlock];
    if (currentPTS < 0) return;
    double lag = clock - currentPTS;
    double next = [PBVRFFmpegPlayer
        clockCorrectionForLag:lag
            currentCorrection:[self clockCorrection]];
    int permille = (int)lround(next * 1000.0);
    int prev = atomic_load(&_clockCorrectionPermille);
    if (permille == prev) return;
    atomic_store(&_clockCorrectionPermille, permille);
    NSLog(@"[PBVR] clock correction %.3f lag=%.2fs",
          next, lag);
    [self applyPitchGraph];
}

- (BOOL)setupAudio:(AVStream *)stream {
    _actx = [self openDecoder:stream video:NO];
    if (!_actx) return NO;
    _resamplerFailed = NO;
    // No resampler here: codecpar is a container hint,
    // not the decoded truth. HE-AAC SBR doubles the
    // rate (codecpar 24k, frames 48k), parametric
    // stereo doubles channels (codecpar mono, frames
    // stereo), codecpar format is often NONE, and
    // layouts may be unspecified — keying swresample
    // off any of those resamples at the wrong rate /
    // reads the wrong planes (变声, garble, or swr
    // init failure = silent VR). The resampler is
    // built from the first decoded frame and rebuilt
    // on format change (ensureResamplerForFrame:),
    // the audio analogue of get_format for video.
    // The old code also forced _actx->sample_rate =
    // codecpar, corrupting every later rate use.
    NSLog(@"[PBVR] audio codecpar hint rate=%d "
          @"channels=%d fmt=%d (frame decides)",
          stream->codecpar->sample_rate,
          stream->codecpar->ch_layout.nb_channels,
          stream->codecpar->format);
    if (!_engine) {
        // Session FIRST, graph second (1.8.236):
        // category/preferred-rate/activate before
        // any node is attached or connected, so a
        // hardware-rate switch on activation cannot
        // land mid-graph and reinterpret the PCM.
        [self configureAudioSession:@"setup"];
        _engine = [AVAudioEngine new];
        _node = [AVAudioPlayerNode new];
        _pitch = [AVAudioUnitTimePitch new];
        _audioFormat = [[AVAudioFormat alloc]
            initWithCommonFormat:AVAudioPCMFormatFloat32
                      sampleRate:48000 channels:2 interleaved:NO];
        [_engine attachNode:_node];
        // Graph is built once, node->pitch->mixer,
        // pitch bypassed at 1x (see applyPitchGraph:
        // no disconnect/reconnect surgery while
        // playing). setRate may have run before the
        // engine existed; the stored rate is applied
        // to the unit here.
        [self applyPitchGraph];
        [_engine prepare];
    } else if (!_engine.isRunning) {
        // Audio-track switch / restart on an
        // existing graph: session before start,
        // graph shape re-asserted for the rate.
        [self configureAudioSession:@"setup-restart"];
        [self applyPitchGraph];
    }
    NSError *err = nil;
    if (!_engine.isRunning && ![_engine startAndReturnError:&err]) {
        NSLog(@"[PBVR] audio engine start failed: %@", err);
        return NO;
    }
    // Preferred 48k is a request, not a guarantee
    // (Bluetooth routes run 44.1k): the mixer SRCs
    // 48k buffers to the hardware rate, which is
    // pitch-correct, but log the real rate so a
    // device log can separate route SRC from a
    // resampler fault.
    NSLog(@"[PBVR] audio engine running sessionRate=%.0f "
          @"ioBuffer=%.3fs pitchRate=%.2f bypass=%d "
          @"pitchAttached=%d rate=%.2f",
          AVAudioSession.sharedInstance.sampleRate,
          AVAudioSession.sharedInstance.IOBufferDuration,
          _pitch.rate, _pitch.bypass,
          (_pitch.engine == _engine), _rate);
    _hasAudioClock = YES;
    return YES;
}

- (void)runDemux:(NSString *)path headers:(NSString *)headers
       userAgent:(NSString *)ua startAt:(double)startAt {
    _fmt = avformat_alloc_context();
    if (!_fmt) { [self fail:@"VR解码初始化失败"]; return; }
    _fmt->interrupt_callback.callback = PBVRInterrupt;
    _fmt->interrupt_callback.opaque = (__bridge void *)self;
    // https open failed on device with plain
    // Input/output error (1.8.160 log) while mpv
    // played the same URL: retry ladder — full
    // headers, then no custom headers (a malformed
    // header block kills the request), then
    // tls_verify off (CDN cert chains the bundled
    // FFmpeg cannot verify). Log scheme/host and
    // header keys only, never values.
    NSURL *u = [NSURL URLWithString:path];
    NSLog(@"[PBVR] open %@://%@ headers=%lu ua=%d",
          u.scheme ?: @"?", u.host ?: @"-",
          (unsigned long)headers.length, ua.length > 0);
    int ret = -1;
    for (int attempt = 0; attempt < 3 && ret < 0; attempt++) {
        if (attempt > 0) {
            avformat_free_context(_fmt);
            _fmt = avformat_alloc_context();
            if (!_fmt) break;
            _fmt->interrupt_callback.callback = PBVRInterrupt;
            _fmt->interrupt_callback.opaque =
                (__bridge void *)self;
        }
        _openAttempt = attempt;
        [self setStage:[NSString stringWithFormat:
            @"open%d", attempt]];
        AVDictionary *opts = NULL;
        if (attempt == 0 && headers.length)
            av_dict_set(&opts, "headers",
                        headers.UTF8String, 0);
        if (ua.length)
            av_dict_set(&opts, "user_agent",
                        ua.UTF8String, 0);
        // KSPlayer/rPlayer FFROptions defaults
        // (binary strings + KSOptions init):
        // scan_all_pmts/auto_convert/fps_probe_size
        // keep find_stream_info from reading deep
        // into the stream to estimate fps, and
        // multiple_requests keeps one persistent
        // HTTP connection for probe/seek range
        // requests instead of a fresh TCP/TLS per
        // seek — on a CDN already holding the old
        // kernel's connection, extra connections
        // are what gets throttled/queued.
        av_dict_set(&opts, "scan_all_pmts", "1", 0);
        av_dict_set(&opts, "auto_convert", "0", 0);
        av_dict_set(&opts, "fps_probe_size", "3", 0);
        av_dict_set(&opts, "multiple_requests", "1", 0);
        av_dict_set(&opts, "reconnect", "1", 0);
        av_dict_set(&opts, "reconnect_streamed", "1", 0);
        // Probe caps: FFmpeg defaults are 5MB /
        // 5s of content. At a throttled second
        // connection that alone can eat the whole
        // 25s switch window before any frame
        // exists (rw_timeout only bounds gaps).
        // 2MiB / 3s still finds tracks in MP4/MKV/
        // TS/HLS headers; fps comes from
        // avg/r_frame_rate + codecpar fallbacks.
        av_dict_set(&opts, "probesize",
                    startAt > 1 ? "524288" : "2097152", 0);
        // Mounted local file (FileProvider IPC):
        // 1MiB reads instead of small round-trips,
        // seek lands faster.
        if ([u.scheme isEqualToString:@"file"])
            av_dict_set(&opts, "buffer_size",
                        "1048576", 0);
        else if ([u.scheme hasPrefix:@"http"])
            av_dict_set(&opts, "buffer_size",
                        "262144", 0);
        av_dict_set(&opts, "analyzeduration",
                    startAt > 1 ? "1000000" : "3000000", 0);
        // Ladder budget inside the 22s first-frame
        // deadline: 10s full headers (KS default),
        // then 6s + 6s fallbacks. The old 3x15s
        // ladder outlived the 25s switch timeout,
        // so it never surfaced an error at all.
        av_dict_set(&opts, "rw_timeout",
                    attempt == 0 ? "10000000" : "6000000",
                    0);
        // Whitelist must cover nested protocols
        // (HLS segments/keys, async/cache/httpproxy
        // wrappers); KSPlayer leaves it unset for
        // exactly this reason. Ours omitted them,
        // so a wrapped/segmented https source could
        // stall or fail where mpv/VLC played.
        av_dict_set(&opts, "protocol_whitelist",
                    "file,http,https,tcp,tls,crypto,data,"
                    "async,cache,httpproxy,udp,rtp", 0);
        if (attempt == 2)
            av_dict_set(&opts, "tls_verify", "0", 0);
        ret = avformat_open_input(&_fmt, path.UTF8String,
                                  NULL, &opts);
        av_dict_free(&opts);
        NSLog(@"[PBVR] open attempt %d ret %d",
              attempt, ret);
    }
    if (ret < 0) {
        char buf[256]; av_strerror(ret, buf, sizeof(buf));
        [self fail:[NSString stringWithFormat:
            @"VR管线打不开地址（%s），已回退原内核", buf]];
        [self cleanupFFmpeg]; return;
    }
    [self setStage:@"probe"];
    if (avformat_find_stream_info(_fmt, NULL) < 0) {
        [self fail:@"VR管线读不到流信息，已回退原内核"];
        [self cleanupFFmpeg]; return;
    }
    // Absolute-PTS containers (TS/HLS start_time
    // often 3600s+): normalise every PTS compared
    // against the relative clock by this offset.
    // Without it demuxPTS-clock was ~3600s, the
    // hard backpressure bound slept forever, and
    // no frame ever vended.
    _startTimeOffset = _fmt->start_time != AV_NOPTS_VALUE
        ? (double)_fmt->start_time / AV_TIME_BASE : 0;
    [self setStage:@"streams"];
    _duration = _fmt->duration > 0
        ? (double)_fmt->duration / AV_TIME_BASE : 0;
    _videoStream = av_find_best_stream(_fmt, AVMEDIA_TYPE_VIDEO,
                                       -1, -1, NULL, 0);
    _audioStream = av_find_best_stream(_fmt, AVMEDIA_TYPE_AUDIO,
                                       -1, _videoStream, NULL, 0);
    if (_videoStream < 0) {
        [self fail:@"VR管线没有视频轨，已回退原内核"];
        [self cleanupFFmpeg]; return;
    }
    // Audio track menu data.
    NSMutableArray *ids = [NSMutableArray array];
    NSMutableArray *names = [NSMutableArray array];
    for (unsigned i = 0; i < _fmt->nb_streams; i++) {
        AVStream *s = _fmt->streams[i];
        if (s->codecpar->codec_type != AVMEDIA_TYPE_AUDIO) continue;
        [ids addObject:@(i)];
        AVDictionaryEntry *lang =
            av_dict_get(s->metadata, "language", NULL, 0);
        AVDictionaryEntry *title =
            av_dict_get(s->metadata, "title", NULL, 0);
        const char *codec = avcodec_get_name(s->codecpar->codec_id);
        [names addObject:[NSString stringWithFormat:@"音轨%lu %@%@%@",
            (unsigned long)ids.count, codec ? @(codec) : @"",
            lang ? [NSString stringWithFormat:@" %@", @(lang->value)] : @"",
            title ? [NSString stringWithFormat:@" %@", @(title->value)] : @""]];
    }
    _audioTrackIDs = ids; _audioTrackNames = names;

    AVStream *vs = _fmt->streams[_videoStream];
    _vctx = [self openDecoder:vs video:YES];
    if (!_vctx) {
        [self fail:@"VR管线视频解码器打开失败，已回退原内核"];
        [self cleanupFFmpeg]; return;
    }
    _videoWidth = vs->codecpar->width;
    _videoHeight = vs->codecpar->height;
    // Source rate drives the presentation tier (60
    // only above 40fps): try every rate the container
    // offers before giving up, and log them all — a
    // 59.94 stream whose metadata reads 0/29.97 pins
    // the tier at 30 and thins half the frames away.
    AVRational fr = av_guess_frame_rate(_fmt, vs, NULL);
    _frameRate = fr.den ? (double)fr.num / fr.den : 0;
    if (_frameRate <= 0 && vs->avg_frame_rate.den)
        _frameRate = av_q2d(vs->avg_frame_rate);
    if (_frameRate <= 0 && vs->r_frame_rate.den)
        _frameRate = av_q2d(vs->r_frame_rate);
    if (_frameRate <= 0 && vs->codecpar->framerate.den)
        _frameRate = av_q2d(vs->codecpar->framerate);
    const char *cn = avcodec_get_name(vs->codecpar->codec_id);
    _codecName = cn ? @(cn) : nil;
    // Bit depth drives every memory estimate: 10-bit
    // sources decode to P010 (3B/px), not NV12
    // (1.5B/px). codecpar->format is unreliable for
    // this (containers leave it NONE/8-bit on HEVC
    // Main10), so also honour the profile; get_format
    // and the first frame's OSType correct it again
    // from the SPS / the actual VT surface.
    const AVPixFmtDescriptor *desc =
        av_pix_fmt_desc_get(vs->codecpar->format);
    if ((desc && desc->comp[0].depth > 8) ||
        (vs->codecpar->codec_id == AV_CODEC_ID_HEVC &&
         vs->codecpar->profile == AV_PROFILE_HEVC_MAIN_10))
        _bytesPerPixelX2 = 6;
    NSLog(@"[PBVR] source %dx%d codec=%s profile=%d "
          @"level=%d pixfmt=%s depth=%d assumed=%@ "
          @"fps=%.2f avg=%d/%d r=%d/%d par=%d/%d "
          @"range=%d primaries=%d trc=%d colorspace=%d",
          _videoWidth, _videoHeight, cn ?: "?",
          vs->codecpar->profile, vs->codecpar->level,
          av_get_pix_fmt_name(vs->codecpar->format) ?: "none",
          desc ? desc->comp[0].depth : 0,
          _bytesPerPixelX2 > 3 ? @"P010" : @"NV12",
          _frameRate,
          vs->avg_frame_rate.num, vs->avg_frame_rate.den,
          vs->r_frame_rate.num, vs->r_frame_rate.den,
          vs->codecpar->framerate.num,
          vs->codecpar->framerate.den,
          vs->codecpar->color_range,
          vs->codecpar->color_primaries,
          vs->codecpar->color_trc,
          vs->codecpar->color_space);
    // 8K >40fps: default tier30 before the Metal
    // view reports quality (均衡 default; 原画
    // raises it to 60 when the view binds). Tier60
    // here decoded ~28/s and lag/resync cycled.
    // 1.8.295: 8K >40fps keeps the 60 tier the
    // view set; no width-based default shed.
    // Budget estimate + tier choice BEFORE decoding.
    [self computeBudgetForWidth:_videoWidth
                         height:_videoHeight];
    // Thermal state at load: the change notification
    // only fires on transitions, so a device already
    // serious/critical when VR opens was never capped
    // (or, after cooling, never uncapped) until the
    // next transition.
    [self thermalChanged];
    if (_audioStream >= 0) {
        if (![self setupAudio:_fmt->streams[_audioStream]]) {
            _audioStream = -1; _hasAudioClock = NO;
        }
    }
    if (startAt > 1) [self doSeek:startAt];
    // Video decode on its own thread from here on:
    // this (demux) thread only reads packets and
    // decodes/schedules audio, so audio scheduling
    // never queues behind 8K VT decode bursts.
    _videoThreadDone = dispatch_semaphore_create(0);
    NSThread *videoThread = [[NSThread alloc]
        initWithBlock:^{ [self videoDecodeLoop]; }];
    videoThread.name = @"pb-vr-video";
    videoThread.qualityOfService =
        NSQualityOfServiceUserInteractive;
    [videoThread start];
    // Hold timers start at demux, not at load:
    // open/probe time must not consume the
    // prebuffer silent-escape or breaker grace
    // before a single packet could form a cushion.
    _prebufferHoldSince =
        [NSDate timeIntervalSinceReferenceDate];
    _lastClockAdvanceAt = _prebufferHoldSince;
    [self decodeLoop];
    // Demux exited (abort/fail): stop the video
    // thread and join it before freeing codecs it
    // may still be decoding into.
    atomic_store(&_abort, true);
    dispatch_semaphore_wait(_videoThreadDone,
                            DISPATCH_TIME_FOREVER);
    [self cleanupFFmpeg];
}

- (void)doSeek:(double)seconds {
    if (!_fmt) return;
    // Seek target is an absolute PTS: relative
    // position + container start_time. Seeking to
    // the bare relative value in a start_time=3600
    // container lands at the beginning, and the
    // landing check in decodeLoop then has to
    // recover. Return value was ignored, so a
    // failed range seek was indistinguishable
    // from a slow network in the log.
    // Forward seek: arm decode-and-discard of
    // pre-target frames/audio (landing keyframe
    // can sit seconds early) and a 0.2s silence
    // pad before the first post-seek audio, so
    // VT gets a head start and the node does not
    // clip the first samples. Backward/initial
    // seeks show the landing frame as poster.
    double clockBeforeSeek = [self currentTime];
    _seekStartedAt =
        [NSDate timeIntervalSinceReferenceDate];
    [self noteSeekEvent:[NSString stringWithFormat:
        @"VR seek start from=%.1fs to=%.1fs "
        @"playing=%d hasOutput=%d",
        clockBeforeSeek, seconds,
        atomic_load(&_playing), _hasVideoOutput]];
    // Discard-to-target only for short hops:
    // 8K long-GOP discard at frozen decode
    // rates took tens of seconds (拖动加载
    // 不动). Long seeks land on the keyframe
    // and show it immediately (mpv keyframes
    // tradeoff), clock rebases on landing.
    // 1.8.282: wide sources never decode-and-discard.
    // 8K59.94 discard after a 5s drag froze with no
    // landing frame and ~988MB footprint until the
    // app restarted (1.8.281 iPad log). Land on the
    // keyframe, show it, rebase clock on landing.
    _seekDiscardUntilPTS =
        (_videoWidth < 4096
         && seconds > clockBeforeSeek + 1.0
         && seconds - clockBeforeSeek <= 30.0)
        ? seconds : -1;
    _seekDiscardArmedAt = _seekDiscardUntilPTS > 0
        ? [NSDate timeIntervalSinceReferenceDate] : 0;
    _seekAudioPadPending = YES;
    int64_t ts = (int64_t)((seconds + _startTimeOffset)
                           * AV_TIME_BASE);
    _seekIOStartedAt =
        [NSDate timeIntervalSinceReferenceDate];
    int seekRet = av_seek_frame(_fmt, -1, ts,
                                AVSEEK_FLAG_BACKWARD);
    _seekIOStartedAt = 0;
    [self noteSeekEvent:[NSString stringWithFormat:
        @"VR seek av_seek_frame to=%.1fs ret=%d "
        @"io=%.2fs discardUntil=%.1f",
        seconds, seekRet,
        [NSDate timeIntervalSinceReferenceDate]
            - _seekStartedAt,
        _seekDiscardUntilPTS]];
    [self setStage:seekRet < 0 ? @"seek-failed" : @"seek"];
    // Invalidate everything queued/decoding from
    // before the seek BEFORE flushing: generation
    // bump + packet-queue clear first, then flush
    // the video codec under its lock (the video
    // thread may be mid-decode of a pre-seek packet;
    // its frame is dropped by the generation check
    // in handleVideoFrame).
    int newGeneration =
        atomic_fetch_add(&_generation, 1) + 1;
    atomic_store(&_flushGeneration, newGeneration);
    [_lock lock];
    _seekFrameTarget = seconds;
    [_lock unlock];
    atomic_store(&_demuxEOF, false);
    [_packetLock lock];
    [_videoPackets removeAllObjects];
    _videoPacketBytes = 0;
    [_packetLock unlock];
    // Video codec flush happens on the video
    // thread before its first packet of this
    // generation (see _flushGeneration): waiting
    // for _videoCodecLock here froze demux/audio
    // behind a busy 8K VT decode on every drag.
    if (_actx) avcodec_flush_buffers(_actx);
    // Resampler delay line holds pre-seek samples:
    // without a reset they are prepended to the
    // post-seek audio (click/echo of the old spot).
    if (_swr) { swr_close(_swr); swr_init(_swr); }
    // Unscheduled coalesced PCM is pre-seek audio.
    _pcmPending = nil;
    _pcmPendingFrames = 0;
    _nextAudioPTS = -1;
    _audioTimelineOffset = 0;
    _audioAnchorPending = YES;
    _resamplerFailed = NO; // one retry per seek
    [_lock lock];
    [_frames removeAllObjects];
    // Keep the old frame on screen until the
    // first post-seek frame vends (clearing it
    // flashed black for the whole seek decode);
    // stale marks it not-the-landing-frame for
    // the presenter and the paused poster gate.
    _currentFrameStale = _currentFrame != nil;
    _scheduledFrames = 0;
    // Deferred PCM + end-PTS accounting are
    // pre-seek timeline: clear both, or the new
    // position inherits the old cushion figure.
    [_pcmDeferred removeAllObjects];
    _deferredAudioFrames = 0;
    _hasScheduledAudioEndPTS = NO;
    _hasNodeScheduledEndPTS = NO;
    _hasDecodeFrontierPTS = NO;
    _hasLastDecodedPTS = NO;
    _aheadVendMode = NO;
    [_lock unlock];
    _decodeRateSampleAt = 0;
    _hasDecodePTSRate = NO;
    _videoLagCooldownUntil = 0;
    _prebufferUnderrunStreak = 0;
    // A seek before the first frame gets a fresh
    // pre-output hold window for its landing.
    if (!_hasVideoOutput) _preOutputHoldEscaped = NO;
    [_node stop];
    _clockBasePTS = seconds;
    _pausedClock = seconds;
    _wallStart = [NSDate timeIntervalSinceReferenceDate];
    _lastKeptPTS = -1;
    _lastDemuxPTS = -1;
    _demuxAnchorPTS = -1;
    _lastDecodedAt = _wallStart;
    _lastClockAdvanceAt = _wallStart;
    atomic_store(&_eof, false);
    // Do not play the node here: it would render
    // silence into an empty queue and its timeline
    // (the master clock) would run ahead of the
    // first scheduled sample. The decodeLoop
    // prebuffer gate plays it once ~0.75s of PCM
    // is scheduled (and, pre-first-frame, the
    // pre-output gate keeps holding until the
    // frame lands); node stop above reset its
    // sample time, so the anchor stays exact.
    _audioHoldReasons = PBVRAudioHoldReasonNone;
    [self setAudioHoldReasons:PBVRAudioHoldReasonPrebuffer
                       atWall:_wallStart];
    atomic_store(&_buffering,
                 atomic_load(&_playing));
    // Fresh position, fresh sync estimate: do
    // not carry a slowed tempo across a seek.
    atomic_store(&_clockCorrectionPermille, 1000);
    [self applyPitchGraph];
}

- (void)decodeLoop {
    AVPacket *pkt = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    BOOL nodePlaying = NO;
    while (!atomic_load(&_abort)) {
        // Seek / audio-switch requests from the main thread.
        [_lock lock];
        double seek = _seekRequest; _seekRequest = -1;
        int aswitch = _audioSwitchRequest; _audioSwitchRequest = -1;
        [_lock unlock];
        if (seek >= 0) atomic_store(&_seekPending, false);
        if (aswitch >= 0 && aswitch != _audioStream &&
            (unsigned)aswitch < _fmt->nb_streams) {
            if (_actx) avcodec_free_context(&_actx);
            if (_swr) swr_free(&_swr);
            _swrInLayoutValid = NO;
            _audioStream = [self setupAudio:_fmt->streams[aswitch]]
                ? aswitch : -1;
            seek = [self currentTime];
        }
        if (seek >= 0) {
            _seekVerifyTarget = seek > 1 ? seek : -1;
            _seekRetries = 0;
            _seekVerified = seek <= 1;
            [self doSeek:seek];
            nodePlaying = NO; // gate replays after cushion
        }
        // Presentation-tier policy: post-decode
        // thinning in handleVideoFrame, plus decoder
        // skip_frame=AVDISCARD_NONREF when the tier
        // is below the source rate or decode lags
        // the audio clock (shouldSkipNonRefWithLag:).
        // In the native HEVC decoder the skip check
        // runs before hwaccel submission and only
        // drops pictures nothing references, so it
        // cannot corrupt the prediction chain. It
        // was disabled while the花屏 hunt was open;
        // the format path is now device-verified
        // (P010 correct, no purple, 1.8.236), and
        // without it an 8K59.94 stream decoding
        // ~24/s can never advance PTS in realtime:
        // post-decode thinning alone still pays full
        // VT cost for every thinned-away frame, so
        // the picture fell 0.6-1.2s behind the audio
        // (the old lag tolerances) in slow motion.
        // Hysteresis + a minimum on-time in
        // handleVideoFrame keep toggles rare.
        int presentFPS = atomic_load(&_presentFPS);
        if (_vctx && presentFPS != _appliedPresentFPS) {
            _appliedPresentFPS = presentFPS;
            NSLog(@"[PBVR] present %dfps source %.2ffps "
                  @"skipNonRef=0 thinPostDecode=%d",
                  presentFPS, _frameRate,
                  _frameRate > presentFPS * 1.4);
        }
        [self recoverMemoryCapIfQuiet];
        double clock = [self currentTime];
        [self updateClockCorrectionWithClock:clock];
        double wallNow = [NSDate timeIntervalSinceReferenceDate];
        if (atomic_load(&_playing)) {
            if (fabs(clock - _lastClockValue) > 0.001) {
                _lastClockValue = clock;
                _lastClockAdvanceAt = wallNow;
            } else {
                // Clock-freeze circuit breaker (see
                // clockFreezeAction...): an intentional
                // pre-output / video-lag freeze never
                // breaks — restarting the node at
                // 2.5s and falling back to wall clock
                // at 4s打掉 the deliberate hold and
                // let audio run away from a collapsing
                // decode (1.8.247: ahead=7.13s at
                // t=0, decoded=8, dropped=92). Only a
                // prebuffer freeze with content demuxed
                // past the clock (dead audio path) or
                // an unheld frozen clock (dead node)
                // breaks. Events drain into AppLog
                // via VRBackend.
                double frozen =
                    (_audioHoldReasons &
                     PBVRAudioHoldReasonPrebuffer) &&
                    !(_audioHoldReasons &
                      (PBVRAudioHoldReasonPreOutput |
                       PBVRAudioHoldReasonVideoLag))
                    ? wallNow - _prebufferHoldSince
                    : wallNow - _lastClockAdvanceAt;
                double demuxAhead = _lastDemuxPTS >= 0
                    ? _lastDemuxPTS - clock : 0;
                int action = [PBVRFFmpegPlayer
                    clockFreezeActionWithFrozenSeconds:frozen
                                           holdReasons:_audioHoldReasons
                                            demuxAhead:demuxAhead
                                         hasAudioClock:_hasAudioClock
                                               playing:YES];
                if (action == 1 &&
                    wallNow - _lastClockRestartAt > 2) {
                    _lastClockRestartAt = wallNow;
                    [self noteClockFreezeEvent:
                        [NSString stringWithFormat:
                            @"VR clock frozen at %.2fs "
                            @"for %.1fs, restarting "
                            @"node/engine",
                            clock, frozen]];
                    // Session-first restart + clock
                    // re-anchor, same as config change.
                    [self restartAudioEngineIfNeeded:
                        @"clock-watchdog"];
                    if (_engine && _engine.isRunning
                        && !_audioHolding)
                        [_node play];
                } else if (action == 2) {
                    // Restart did not revive it (or
                    // the hold gate deadlocked): fall
                    // back to wall clock rebased at
                    // the frozen PTS. Silent-but-
                    // moving beats a frozen picture
                    // pacing decode to a halt at peak
                    // footprint until jetsam.
                    [self noteClockFreezeEvent:
                        [NSString stringWithFormat:
                            @"VR clock freeze breaker: "
                            @"wall-clock fallback at "
                            @"%.2fs frozen=%.1fs "
                            @"reasons=%ld demuxAhead=%.2fs",
                            clock, frozen,
                            (long)_audioHoldReasons,
                            demuxAhead]];
                    _hasAudioClock = NO;
                    [self setAudioHoldReasons:
                        PBVRAudioHoldReasonNone
                                       atWall:wallNow];
                    _clockBasePTS = clock;
                    _pausedClock = clock;
                    _wallStart = wallNow;
                    _lastClockAdvanceAt = wallNow;
                    _lastClockValue = clock;
                }
            }
            if (wallNow - _lastDecodedAt > 3 &&
                wallNow - _lastStallLogAt > 5) {
                _lastStallLogAt = wallNow;
                [_lock lock];
                NSUInteger q = _frames.count;
                [_lock unlock];
                NSLog(@"[PBVR] decode stall: no frame for "
                      @"%.1fs clock=%.2f queued=%lu "
                      @"demuxPTS=%.2f decoded=%lld "
                      @"dropped=%lld sendFail=%lld cap=%d "
                      @"tier=%d",
                      wallNow - _lastDecodedAt, clock,
                      (unsigned long)q, _lastDemuxPTS,
                      atomic_load(&_framesDecoded),
                      atomic_load(&_framesDropped),
                      atomic_load(&_sendFailures),
                      [self scaleCapWidth],
                      atomic_load(&_presentFPS));
            }
        }
        // Cushion by end-PTS accounting (node +
        // deferred + pending, silence included),
        // never cumulative frames against the
        // movable clock base. No audio clock: 999
        // sentinel, demux paces on demuxPTS instead.
        double audioAhead = _hasAudioClock
            ? [self audioAheadWithClock:clock] : 999;
        [self updateDecodeRateAtWall:wallNow];
        if (!atomic_load(&_playing)) {
            if (nodePlaying) { [_node pause]; nodePlaying = NO; }
            // Paused: prefetch ~1s of audio + the
            // packets the video thread needs for one
            // poster frame, then stop. A seek resets
            // scheduled/demuxPTS, which reopens this.
            // No-audio sources pace on demuxPTS instead
            // (audioAhead is 999 there).
            if ((_hasAudioClock && audioAhead > 1.0) ||
                (!_hasAudioClock && _lastDemuxPTS >= 0 &&
                 _lastDemuxPTS - clock > 1.0)) {
                [self flushPendingAudio];
                atomic_store(&_buffering, false);
                [NSThread sleepForTimeInterval:0.05];
                continue;
            }
        } else {
            // Audio hold gates, one reason each:
            // prebuffer (cushion), pre-output (first
            // frame not vended yet — this is what
            // freezes the clock before the first
            // frame; the old display-lag hold was
            // gated on hasVideoOutput and never
            // fired there), video-lag (decode
            // frontier trailing at a decode rate
            // that cannot close the gap — display
            // lag alone never fired under
            // vend-ahead, which pins syncLag ~0).
            // Holding pauses the node, freezing
            // playerTime (the master clock), while
            // demux/decode catch up.
            double demuxAhead = _lastDemuxPTS >= 0
                ? _lastDemuxPTS - clock : 0;
            BOOL eof = atomic_load(&_demuxEOF);
            PBVRAudioHoldReason oldReasons =
                _audioHoldReasons;
            PBVRAudioHoldReason reasons =
                PBVRAudioHoldReasonNone;
            double curPTS = [self currentFramePTS];
            BOOL hasDisplay = curPTS >= 0;
            double displayLag = hasDisplay
                ? clock - curPTS : 0;
            [_lock lock];
            BOOL hasFrontier = _hasDecodeFrontierPTS;
            double frontierLag = hasFrontier
                ? clock - _decodeFrontierPTS : 0;
            [_lock unlock];
            if (_hasAudioClock && _node) {
                double prebufferHeld =
                    (oldReasons &
                     PBVRAudioHoldReasonPrebuffer)
                    ? wallNow - _prebufferHoldSince : 0;
                // 20s without a re-hold: the thin
                // 0.35 cushion is proven again.
                if (_prebufferUnderrunStreak > 0 &&
                    !(oldReasons &
                      PBVRAudioHoldReasonPrebuffer) &&
                    wallNow - _lastPrebufferUnderrunAt
                        > 20.0)
                    _prebufferUnderrunStreak = 0;
                if ([PBVRFFmpegPlayer
                        shouldHoldPrebufferWithAhead:audioAhead
                                             holding:(oldReasons &
                                                 PBVRAudioHoldReasonPrebuffer) != 0
                                                 eof:eof
                                          demuxAhead:demuxAhead
                                         heldSeconds:prebufferHeld
                                                rate:_rate
                                      releaseSeconds:
                        [PBVRFFmpegPlayer
                            prebufferReleaseSecondsAfterUnderruns:
                                _prebufferUnderrunStreak]])
                    reasons |= PBVRAudioHoldReasonPrebuffer;
                double preOutputHeld =
                    (oldReasons &
                     PBVRAudioHoldReasonPreOutput)
                    ? wallNow - _preOutputHoldSince : 0;
                if ([PBVRFFmpegPlayer
                        shouldHoldPreOutputWithHasVideoOutput:_hasVideoOutput
                                                   audioAhead:audioAhead
                                                  heldSeconds:preOutputHeld
                                                      escaped:_preOutputHoldEscaped
                                                          eof:eof
                                                         rate:_rate]) {
                    reasons |= PBVRAudioHoldReasonPreOutput;
                } else if (!_hasVideoOutput &&
                           !_preOutputHoldEscaped &&
                           (oldReasons &
                            PBVRAudioHoldReasonPreOutput) &&
                           preOutputHeld >= 4.0) {
                    // Timeout escape, latched: play
                    // audio, span backpressure lifts,
                    // frame lands late.
                    _preOutputHoldEscaped = YES;
                    NSLog(@"[PBVR] pre-output hold "
                          @"timeout escape ahead=%.2fs "
                          @"demuxAhead=%.2fs",
                          audioAhead, demuxAhead);
                }
                double videoLagHeld =
                    (oldReasons &
                     PBVRAudioHoldReasonVideoLag)
                    ? wallNow - _videoLagHoldSince : 0;
                BOOL videoLag = _hasVideoOutput &&
                    wallNow >= _videoLagCooldownUntil &&
                    [PBVRFFmpegPlayer
                        shouldHoldForVideoLagWithFrontierLag:frontierLag
                                                 hasFrontier:hasFrontier
                                                  displayLag:displayLag
                                                  hasDisplay:hasDisplay
                                                  decodeRate:_decodePTSRate
                                               hasDecodeRate:_hasDecodePTSRate
                                                playbackRate:_rate *
                                                    [self clockCorrection]
                                                     holding:(oldReasons &
                                                         PBVRAudioHoldReasonVideoLag) != 0
                                                         eof:eof
                                                 heldSeconds:videoLagHeld];
                if (videoLag) {
                    reasons |= PBVRAudioHoldReasonVideoLag;
                } else if ((oldReasons &
                            PBVRAudioHoldReasonVideoLag) &&
                           videoLagHeld >= 4.0 &&
                           (frontierLag > 0.35 ||
                            displayLag > 0.35) && !eof) {
                    // Escape + cooldown: decode could
                    // not catch up in 4s frozen; let
                    // audio move 2s (resync territory)
                    // before holding again.
                    _videoLagCooldownUntil = wallNow + 2.0;
                    NSLog(@"[PBVR] video-lag hold "
                          @"escape frontierLag=%.2fs "
                          @"decodeRate=%.2f",
                          frontierLag,
                          _hasDecodePTSRate
                              ? _decodePTSRate : -1);
                }
            }
            BOOL hold = reasons != PBVRAudioHoldReasonNone;
            if (reasons != oldReasons) {
                // Only a prebuffer re-hold while the
                // node was playing is an audible
                // underrun; intentional freezes are not.
                if ((reasons & PBVRAudioHoldReasonPrebuffer) &&
                    !(oldReasons &
                      PBVRAudioHoldReasonPrebuffer) &&
                    nodePlaying) {
                    atomic_fetch_add(&_audioUnderruns, 1);
                    _prebufferUnderrunStreak++;
                    _lastPrebufferUnderrunAt = wallNow;
                }
                NSLog(@"[PBVR] audio hold reasons %ld->%ld "
                      @"ahead=%.2fs demuxAhead=%.2fs "
                      @"frontierLag=%.2fs displayLag=%.2fs "
                      @"decodeRate=%.2f underruns=%lld",
                      (long)oldReasons, (long)reasons,
                      audioAhead, demuxAhead,
                      hasFrontier ? frontierLag : -999,
                      hasDisplay ? displayLag : -999,
                      _hasDecodePTSRate
                          ? _decodePTSRate : -1,
                      atomic_load(&_audioUnderruns));
                [self setAudioHoldReasons:reasons
                                   atWall:wallNow];
            }
            if (hold) {
                if (nodePlaying) {
                    [_node pause]; nodePlaying = NO;
                }
                atomic_store(&_buffering, true);
            } else {
                // Re-assert play at 1Hz, not only on
                // the hold->release edge: nodePlaying
                // is a local mirror and desyncs when
                // pause()/silence or an audio-route
                // change stops the node behind the
                // demux thread's back — the gate then
                // believed the node was playing while
                // the master clock sat frozen and the
                // queued future frame paced decode to
                // decoded=0. play on a playing node
                // is a no-op.
                if (_node && (!nodePlaying ||
                    wallNow - _lastNodePlayAssertAt > 1)) {
                    [_node play]; nodePlaying = YES;
                    _lastNodePlayAssertAt = wallNow;
                }
                atomic_store(&_buffering, false);
            }
            // Top the node up from the deferred queue
            // as the clock drains space under the
            // scheduled-ahead cap (completion handlers
            // also drain between demux turns).
            [self drainDeferredAudio];
            // Demux backpressure is by the audio clock
            // and the compressed packet queue ONLY —
            // never by the presentation frame queue.
            // The old single-thread loop slept whenever
            // 2 frames were queued and audioAhead
            // exceeded 0.25s, which pinned scheduled
            // audio at a ~0.25s cushion: any 8K decode
            // burst or network jitter underran the
            // audio node （音频很卡） while the picture
            // repeated its last frame at 27-30fps and
            // looked fine (2026-12-30 VLC VR log:
            // decoded 21-30, present 27-30, audio
            // stuttering). Video packets now queue
            // compressed for the video thread, which
            // paces decode by presentation; demux can
            // hold a real 1-2s audio cushion.
            // Hard bound first: demux/audio may not run
            // away from the clock. Without it,
            // scheduled audio PCM grew unbounded
            // (footprint 3.2GB, 1.8.186 log). The
            // PTS-vs-clock bound still waits for the
            // first frame (a seek landed behind the
            // clock needs demux to run faster than
            // realtime to catch up), but the
            // scheduled-audio bound and the pre-output
            // content-span bound apply from the first
            // packet: exempting everything pre-output
            // let a local 8K file demux 19.52s of PCM
            // + 63MB of packets before the first frame
            // landed (2026-12-31 log), after which the
            // frozen clock + queued future frame
            // deadlocked decode/presentation. The
            // span bound is single-condition now
            // (2.5 content seconds, no packet-byte
            // co-condition that only trips after
            // demux already raced ahead), and the
            // pre-output hold keeps the clock frozen
            // until the first frame instead of
            // releasing at a 0.75s cushion into a
            // decode that is still seconds behind.
            // Its 4s timeout escape lifts both the
            // hold and this span bound, so a sparse
            // audio-only head can still demux to the
            // first video packet. No-audio sources
            // escape the span too (packet-queue byte
            // bound still applies; there is no audio
            // clock to hold).
            if ([PBVRFFmpegPlayer
                    shouldBackpressureDemuxPTS:_lastDemuxPTS
                                         clock:clock
                                hasVideoOutput:_hasVideoOutput] ||
                (_hasAudioClock && audioAhead > 2.0) ||
                [PBVRFFmpegPlayer
                    shouldBackpressurePreOutputWithDemuxPTS:
                        _lastDemuxPTS
                    anchorPTS:_demuxAnchorPTS
                    hasVideoOutput:_hasVideoOutput
                    holdEscaped:_preOutputHoldEscaped ||
                        !_hasAudioClock] ||
                [PBVRFFmpegPlayer
                    shouldBackpressurePacketQueueBytes:
                        [self videoPacketQueueBytes]
                    audioAhead:audioAhead]) {
                // Caught up: hand the node whatever PCM
                // is coalesced instead of holding <85ms
                // back while sleeping.
                [self flushPendingAudio];
                [NSThread sleepForTimeInterval:0.01];
                continue;
            }
        }
        int ret = av_read_frame(_fmt, pkt);
        if (ret < 0 && !_hasVideoOutput &&
            _loadStartedAt > 0 &&
            ([NSDate timeIntervalSinceReferenceDate]
                    - _loadStartedAt > 45 ||
             ([NSDate timeIntervalSinceReferenceDate]
                    - _loadStartedAt > 22 &&
              atomic_load(&_packetsRead) == 0))) {
            // Interrupt deadline hit while reading:
            // fail with the stage named instead of
            // retrying into the switch timeout.
            char buf[128];
            av_strerror(ret, buf, sizeof(buf));
            [self fail:[NSString stringWithFormat:
                @"VR管线首帧超时（%s），已回退原内核", buf]];
            av_packet_unref(pkt);
            break;
        }
        if (ret < 0) {
            if (ret != AVERROR_EOF) {
                // Was silently retried forever: decoded0
                // with no log line naming the read error.
                _readErrorStreak++;
                double now = [NSDate
                    timeIntervalSinceReferenceDate];
                if (now - _lastReadErrorLogAt > 2) {
                    _lastReadErrorLogAt = now;
                    char buf[128];
                    av_strerror(ret, buf, sizeof(buf));
                    NSLog(@"[PBVR] av_read_frame error %d "
                          @"(%s) streak=%d", ret, buf,
                          _readErrorStreak);
                }
            }
            if (ret == AVERROR_EOF) {
                // The video thread drains its decoder
                // once the packet queue empties and
                // only then flips _eof/playing: flipping
                // here would freeze the clock with up
                // to 2.5s of queued video unshown.
                [self flushPendingAudio];
                atomic_store(&_demuxEOF, true);
            }
            av_packet_unref(pkt);
            // Interrupted by a pending seek: go
            // straight to the loop head and seek,
            // no retry sleep. Stay alive for a seek
            // back from the end likewise.
            if (!atomic_load(&_seekPending))
                [NSThread sleepForTimeInterval:0.1];
            continue;
        }
        _readErrorStreak = 0;
        atomic_fetch_add(&_bytesRead, pkt->size);
        atomic_fetch_add(&_packetsRead, 1);
        // A packet arriving is not "buffered": while
        // the gate holds the node for a cushion the
        // UI must keep showing buffering.
        if (!_audioHolding)
            atomic_store(&_buffering, false);
        if (pkt->pts != AV_NOPTS_VALUE &&
            pkt->stream_index >= 0 &&
            (unsigned)pkt->stream_index < _fmt->nb_streams) {
            double pktPTS = [PBVRFFmpegPlayer
                normalizedPTS:pkt->pts * av_q2d(
                    _fmt->streams[pkt->stream_index]
                        ->time_base)
                       offset:_startTimeOffset];
            if (_demuxAnchorPTS < 0)
                _demuxAnchorPTS = pktPTS;
            if (pktPTS > _lastDemuxPTS)
                _lastDemuxPTS = pktPTS;
            if (!_seekVerified) {
                _seekVerified = YES;
                int action = [PBVRFFmpegPlayer
                    seekLandingActionForPTS:pktPTS
                                     target:_seekVerifyTarget
                                    retries:_seekRetries];
                [self noteSeekEvent:[NSString
                    stringWithFormat:
                    @"VR seek landing packet pts=%.1f "
                    @"target=%.1f action=%d after=%.2fs",
                    pktPTS, _seekVerifyTarget, action,
                    [NSDate timeIntervalSinceReferenceDate]
                        - _seekStartedAt]];
                if (action == 1) {
                    // Landed far behind (range seek
                    // refused/ignored): retry once,
                    // now on a warm persistent
                    // connection, then re-verify.
                    _seekRetries++;
                    _seekVerified = NO;
                    av_packet_unref(pkt);
                    [self doSeek:_seekVerifyTarget];
                    continue;
                }
                if (action == 2) {
                    // Still far behind: play from
                    // where we landed. Rebasing the
                    // clock vends a frame now;
                    // lag-dropping until content
                    // caught the old clock in
                    // realtime was the 25s timeout.
                    [_lock lock];
                    // All appended PCM (node +
                    // deferred + pending), matching
                    // the end-PTS accounting.
                    long long scheduled = _scheduledFrames
                        + _deferredAudioFrames
                        + _pcmPendingFrames;
                    [_lock unlock];
                    // Playing from the landing PTS:
                    // pre-target discard no longer
                    // applies.
                    _seekDiscardUntilPTS = -1;
                    _clockBasePTS = pktPTS
                        - (double)scheduled / 48000.0;
                    _pausedClock = pktPTS;
                    _wallStart = [NSDate
                        timeIntervalSinceReferenceDate];
                    _lastDemuxPTS = pktPTS;
                    [self setStage:@"seek-rebased"];
                }
            }
        }
        if (pkt->stream_index == _videoStream) {
            // Queue compressed for the video thread;
            // never decode video on the demux thread.
            AVPacket *clone = av_packet_clone(pkt);
            if (clone) {
                PBVRPacketBox *box = [PBVRPacketBox new];
                box.packet = clone;
                box.generation = atomic_load(&_generation);
                [_packetLock lock];
                [_videoPackets addObject:box];
                _videoPacketBytes += clone->size;
                [_packetLock unlock];
            }
        } else if (pkt->stream_index == _audioStream && _actx) {
            [self decodePacket:pkt context:_actx
                         video:NO frame:frame];
        }
        av_packet_unref(pkt);
    }
    av_packet_free(&pkt);
    av_frame_free(&frame);
}

/// Video decode thread: paced by the presentation
/// queue only (<=2 queued frames, <=0.25s ahead of
/// the clock; +1 current = 3 resident 8K surfaces),
/// or by one poster frame while paused. This is
/// the pacing the old single thread applied to
/// demux itself, which starved audio (see
/// decodeLoop); applied here it only paces decode,
/// while demux/audio run ahead into the compressed
/// packet queue and the node's PCM queue.
- (void)videoDecodeLoop {
    AVFrame *frame = av_frame_alloc();
    BOOL eofDrained = NO;
    int drainedGeneration = -1;
    // Bounded-lag resync state (see packet check
    // below): discarding packets until a keyframe
    // near the audio clock.
    BOOL resyncing = NO;
    int resyncGeneration = -1;
    // Frontier = max packet PTS submitted this
    // generation (display-order content reached,
    // not DTS: B-frame reorder made DTS lag read
    // ~0.27s worse than the picture's real lag
    // and helped trip the old 0.8s resync inside
    // stable playback). Candidate/cooldown state
    // for shouldResyncWithFrontierLag:.
    double frontierPTS = -1;
    double resyncCandidateSince = 0;
    double lastResyncAt = 0;
    while (!atomic_load(&_abort)) {
        double clock = [self currentTime];
        [_lock lock];
        NSUInteger queued = _frames.count;
        // Stale (pre-seek) current does not count:
        // paused seek must still decode its poster.
        BOOL hasCurrent = _currentFrame != nil
            && !_currentFrameStale;
        BOOL aheadMode = _aheadVendMode;
        double lastPTS = queued
            ? _frames.lastObject.pts : clock;
        [_lock unlock];
        BOOL playing = atomic_load(&_playing);
        // Pacing applies before the first frame too:
        // with the clock held at the start PTS,
        // unpaced decode raced through the packet
        // queue dropping queued frames as fast as
        // it made them (dropped=92 in the 1.8.247
        // t=0 window). It cannot deadlock first
        // frame: pacing only sleeps once a frame is
        // already queued ahead of the clock, and
        // B-frame reorder packets decode freely
        // while the queue is empty.
        if (playing &&
            (queued >= [self queueCap] ||
             lastPTS - clock >
                 [PBVRFFmpegPlayer
                     decodeAheadToleranceWithAheadMode:
                         aheadMode])) {
            [NSThread sleepForTimeInterval:0.001];
            continue;
        }
        if (!playing && _hasVideoOutput &&
            (queued >= 1 || hasCurrent)) {
            // Paused with a poster frame up: do not
            // decode ahead (resident surfaces). A seek
            // stales current, reopening this.
            [NSThread sleepForTimeInterval:0.01];
            continue;
        }
        [_packetLock lock];
        PBVRPacketBox *box = _videoPackets.firstObject;
        if (box) {
            [_videoPackets removeObjectAtIndex:0];
            _videoPacketBytes -= box.packet->size;
            if (_videoPacketBytes < 0) _videoPacketBytes = 0;
        }
        [_packetLock unlock];
        if (!box) {
            int generation = atomic_load(&_generation);
            if (atomic_load(&_demuxEOF) &&
                !(eofDrained &&
                  drainedGeneration == generation)) {
                eofDrained = YES;
                drainedGeneration = generation;
                _decodingGeneration = generation;
                [_videoCodecLock lock];
                [self drainDecoder:_vctx frame:frame
                             video:YES];
                [_videoCodecLock unlock];
                atomic_store(&_eof, true);
                atomic_store(&_playing, false);
                _pausedClock = _duration;
            }
            [NSThread sleepForTimeInterval:0.005];
            continue;
        }
        if (box.generation != atomic_load(&_generation))
            continue; // pre-seek packet, box frees it
        if (resyncGeneration != box.generation) {
            resyncing = NO;
            resyncGeneration = box.generation;
            frontierPTS = -1;
            resyncCandidateSince = 0;
        }
        if (!playing && _catchupSkip && _vctx) {
            // Paused poster/seek landing must decode
            // the exact frame, not skip to the next
            // reference picture. Done here (decode
            // thread, before send) rather than in
            // handleVideoFrame, which only runs after
            // a frame already survived the skip.
            _catchupSkip = NO;
            _vctx->skip_frame = AVDISCARD_NONE;
            NSLog(@"[PBVR] catchup skip_nonref off "
                  @"(paused)");
        }
        // Bounded-lag resync, last resort only
        // (shouldResyncWithFrontierLag:): stable
        // tier30/skip_nonref playback of 8K59.94
        // P010 presents 27-30fps at 0.5-0.8s lag —
        // that envelope is absorbed by the audio
        // clock correction, never by discarding
        // to a keyframe (the old DTS>0.8s trigger
        // fired inside it, landed 1.2-2.0s ahead
        // of the clock and froze presentation
        // waiting for that PTS:周期卡). Only
        // sustained frontier PTS lag >1.6s (or
        // >4s emergency) discards to the next
        // keyframe at/after clock-2.0; vend-ahead
        // mode then shows the jumped-to frames on
        // arrival instead of freezing. Never
        // before the first frame (seek landing)
        // or while paused (poster accuracy); the
        // audio hold gate freezes the clock during
        // network stalls, so a stall cannot
        // false-trigger this.
        AVPacket *pkt = box.packet;
        int64_t pktTS = pkt->pts != AV_NOPTS_VALUE
            ? pkt->pts : pkt->dts;
        double pktTime = -1;
        if (pktTS != AV_NOPTS_VALUE &&
            _videoStream >= 0 &&
            (unsigned)_videoStream < _fmt->nb_streams)
            pktTime = [PBVRFFmpegPlayer
                normalizedPTS:pktTS * av_q2d(
                    _fmt->streams[_videoStream]->time_base)
                       offset:_startTimeOffset];
        if (pktTime > frontierPTS)
            frontierPTS = pktTime;
        double frontierLag = frontierPTS >= 0
            ? clock - frontierPTS : -1;
        double wallNow =
            [NSDate timeIntervalSinceReferenceDate];
        if (playing && _hasVideoOutput &&
            frontierLag > 1.6) {
            if (resyncCandidateSince <= 0)
                resyncCandidateSince = wallNow;
        } else {
            resyncCandidateSince = 0;
        }
        double sustained = resyncCandidateSince > 0
            ? wallNow - resyncCandidateSince : 0;
        double sinceResync = lastResyncAt > 0
            ? wallNow - lastResyncAt : 1e9;
        if (!resyncing && playing && _hasVideoOutput &&
            [PBVRFFmpegPlayer
                shouldResyncWithFrontierLag:frontierLag
                           sustainedSeconds:sustained
                    secondsSinceLastResync:sinceResync]) {
            resyncing = YES;
            lastResyncAt = wallNow;
            resyncCandidateSince = 0;
            // Do NOT clear queued frames (1.8.240):
            // they keep vending while packets discard
            // to the keyframe, so the picture moves
            // instead of hard-freezing on one frame.
            [_lock lock];
            NSUInteger queuedKept = _frames.count;
            [_lock unlock];
            [self noteResyncEvent:[NSString
                stringWithFormat:
                @"VR resync enter frontier=%.2f "
                @"clock=%.2f lag=%.2fs skipNonRef=%d "
                @"queuedKept=%lu",
                frontierPTS, clock, frontierLag,
                _catchupSkip,
                (unsigned long)queuedKept]];
        }
        if (resyncing) {
            // Accept a keyframe up to 2.0s behind
            // the clock (was 0.8): discarding to
            // clock-0.8 threw away a whole GOP
            // (dropped +243) and froze; decoding
            // from clock-2.0 with skip_nonref
            // catches up in ~1s of content.
            BOOL accept = (pkt->flags & AV_PKT_FLAG_KEY) &&
                pktTime >= clock - 2.0;
            if (!accept) {
                atomic_fetch_add(&_framesDropped, 1);
                continue; // box frees the packet
            }
            // Jumped ahead of the clock: vend the
            // coming frames on arrival (ahead
            // mode) instead of freezing until
            // their PTS is due.
            BOOL jumpAhead = pktTime - clock > 0.25;
            if (jumpAhead) {
                [_lock lock];
                _aheadVendMode = YES;
                [_lock unlock];
            }
            [self noteResyncEvent:[NSString
                stringWithFormat:
                @"VR resync keyframe pts=%.2f "
                @"clock=%.2f lag=%.2fs aheadVend=%d",
                pktTime, clock, clock - pktTime,
                jumpAhead]];
            // Skip stays ON after resync: turning it
            // off here re-entered full decode and
            // the lag/resync cycle repeated seconds
            // later. Hysteresis (lag < -0.3) is the
            // only release.
            if (_vctx) {
                _catchupSkip = YES;
                _catchupSkipSince =
                    [NSDate timeIntervalSinceReferenceDate];
                _vctx->skip_frame = AVDISCARD_NONREF;
            }
        }
        _decodingGeneration = box.generation;
        // Shared decode frontier for the demux
        // thread's video-lag hold: packets actually
        // submitted, not resync-discarded ones
        // (discards would fake the frontier caught
        // up while nothing decoded).
        if (pktTime >= 0 &&
            box.generation == atomic_load(&_generation)) {
            [_lock lock];
            if (!_hasDecodeFrontierPTS ||
                pktTime > _decodeFrontierPTS) {
                _decodeFrontierPTS = pktTime;
                _hasDecodeFrontierPTS = YES;
            }
            [_lock unlock];
        }
        [_videoCodecLock lock];
        if (box.generation == atomic_load(&_generation)) {
            if (atomic_load(&_flushGeneration)
                    == box.generation) {
                atomic_store(&_flushGeneration, -1);
                if (_vctx) {
                    avcodec_flush_buffers(_vctx);
                    if (_seekDiscardUntilPTS > 0
                        && atomic_load(&_playing)) {
                        _vctx->skip_frame =
                            AVDISCARD_NONREF;
                        _catchupSkip = YES;
                        _catchupSkipSince = [NSDate
                            timeIntervalSinceReferenceDate];
                    }
                }
                [self noteSeekEvent:
                    @"VR seek codec flushed on "
                    @"video thread"];
            }
            if (resyncing) {
                // Clean reference chain from the
                // keyframe; pre-resync DPB frames
                // must never vend after the jump.
                if (_vctx) avcodec_flush_buffers(_vctx);
                resyncing = NO;
                _lastKeptPTS = -1;
            }
            [self decodePacket:box.packet context:_vctx
                         video:YES frame:frame];
        }
        [_videoCodecLock unlock];
    }
    av_frame_free(&frame);
    if (_videoThreadDone)
        dispatch_semaphore_signal(_videoThreadDone);
}

/// Send one packet, draining on EAGAIN and retrying
/// the SAME packet (it is not consumed on EAGAIN).
/// The old code only received inside `send >= 0`: once
/// the decoder filled (VT output surfaces all retained
/// downstream), every send returned EAGAIN, receive was
/// never called again, and decode stalled permanently
/// — decoded0, dropped frozen, while demux kept
/// discarding video packets and scheduling audio
/// (1.8.186 iPhone log). This is the stall root cause.
- (void)decodePacket:(AVPacket *)pkt
             context:(AVCodecContext *)ctx
               video:(BOOL)video
               frame:(AVFrame *)frame {
    if (!ctx) return;
    int ret = avcodec_send_packet(ctx, pkt);
    if (ret == AVERROR(EAGAIN)) {
        [self receiveFrames:ctx video:video frame:frame];
        ret = avcodec_send_packet(ctx, pkt);
    }
    if (ret < 0) {
        long long failures =
            atomic_fetch_add(&_sendFailures, 1) + 1;
        if (failures % 100 == 1) {
            char buf[128];
            av_strerror(ret, buf, sizeof(buf));
            NSLog(@"[PBVR] send_packet %@ error %d (%s) "
                  @"failures=%lld",
                  video ? @"video" : @"audio", ret, buf,
                  failures);
        }
        return;
    }
    [self receiveFrames:ctx video:video frame:frame];
}

- (void)receiveFrames:(AVCodecContext *)ctx
                video:(BOOL)video
                frame:(AVFrame *)frame {
    while (avcodec_receive_frame(ctx, frame) >= 0) {
        if (video) [self handleVideoFrame:frame];
        else [self handleAudioFrame:frame];
        av_frame_unref(frame);
    }
}

- (void)drainDecoder:(AVCodecContext *)ctx frame:(AVFrame *)frame
               video:(BOOL)video {
    if (!ctx) return;
    avcodec_send_packet(ctx, NULL);
    while (avcodec_receive_frame(ctx, frame) >= 0) {
        if (video) [self handleVideoFrame:frame];
        av_frame_unref(frame);
    }
}

- (double)ptsOf:(AVFrame *)frame stream:(int)index {
    int64_t ts = frame->best_effort_timestamp;
    if (ts == AV_NOPTS_VALUE) ts = frame->pts;
    if (ts == AV_NOPTS_VALUE) return [self currentTime];
    return [PBVRFFmpegPlayer
        normalizedPTS:ts * av_q2d(
            _fmt->streams[index]->time_base)
               offset:_startTimeOffset];
}

static NSString *PBVRFourCC(OSType type) {
    char buf[5] = {
        (char)((type >> 24) & 0xff),
        (char)((type >> 16) & 0xff),
        (char)((type >> 8) & 0xff),
        (char)(type & 0xff), 0 };
    for (int i = 0; i < 4; i++)
        if (buf[i] < 0x20 || buf[i] >= 0x7f)
            return [NSString stringWithFormat:
                @"0x%08x", (unsigned)type];
    return @(buf);
}

/// Depth implied by a biplanar OSType, 0 when the
/// format is not one the panorama shader samples.
static int PBVRDepthForOSType(OSType type) {
    switch (type) {
    case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
    case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
        return 8;
    case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
    case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
        return 10;
    default:
        return 0;
    }
}

/// Stamp colour attachments the shader negotiates
/// from (matrix/primaries/transfer) when VT/FFmpeg
/// left them off the surface: untagged, the shader
/// defaults to BT.709, which colour-shifts a
/// BT.2020 source. Existing attachments win.
- (void)stampColorAttachments:(CVPixelBufferRef)buffer {
    if (!_vctx) return;
    CFStringRef matrix = NULL, primaries = NULL,
                transfer = NULL;
    switch (_vctx->colorspace) {
    case AVCOL_SPC_BT2020_NCL:
    case AVCOL_SPC_BT2020_CL:
        matrix = kCVImageBufferYCbCrMatrix_ITU_R_2020;
        break;
    case AVCOL_SPC_BT709:
        matrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2;
        break;
    case AVCOL_SPC_SMPTE170M:
    case AVCOL_SPC_BT470BG:
        matrix = kCVImageBufferYCbCrMatrix_ITU_R_601_4;
        break;
    default: break;
    }
    switch (_vctx->color_primaries) {
    case AVCOL_PRI_BT2020:
        primaries = kCVImageBufferColorPrimaries_ITU_R_2020;
        break;
    case AVCOL_PRI_BT709:
        primaries = kCVImageBufferColorPrimaries_ITU_R_709_2;
        break;
    case AVCOL_PRI_SMPTE432:
        primaries = kCVImageBufferColorPrimaries_P3_D65;
        break;
    default: break;
    }
    switch (_vctx->color_trc) {
    case AVCOL_TRC_SMPTE2084:
        transfer =
            kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ;
        break;
    case AVCOL_TRC_ARIB_STD_B67:
        transfer =
            kCVImageBufferTransferFunction_ITU_R_2100_HLG;
        break;
    case AVCOL_TRC_BT709:
        transfer =
            kCVImageBufferTransferFunction_ITU_R_709_2;
        break;
    case AVCOL_TRC_IEC61966_2_1:
        transfer = kCVImageBufferTransferFunction_sRGB;
        break;
    default: break;
    }
    struct { CFStringRef key; CFStringRef value; } stamps[] = {
        { kCVImageBufferYCbCrMatrixKey, matrix },
        { kCVImageBufferColorPrimariesKey, primaries },
        { kCVImageBufferTransferFunctionKey, transfer },
    };
    for (int i = 0; i < 3; i++) {
        if (!stamps[i].value) continue;
        CFTypeRef existing = CVBufferCopyAttachment(
            buffer, stamps[i].key, NULL);
        if (existing) { CFRelease(existing); continue; }
        CVBufferSetAttachment(buffer, stamps[i].key,
                              stamps[i].value,
                              kCVAttachmentMode_ShouldPropagate);
    }
}

/// First frame (and any later format change): log
/// what the decoder actually vended — OSType,
/// plane strides, depth, colour attachments — not
/// what the pipeline assumed. This is the line
/// that distinguishes P010-as-NV12 sampling from a
/// stale binary/log segment in a device log.
- (void)logFrameFormatIfChanged:(CVPixelBufferRef)buffer
                          frame:(AVFrame *)frame {
    OSType type = CVPixelBufferGetPixelFormatType(buffer);
    if (type == _loggedFrameFormat) return;
    BOOL first = _loggedFrameFormat == 0;
    _loggedFrameFormat = type;
    size_t planes = CVPixelBufferGetPlaneCount(buffer);
    NSString *matrix = CFBridgingRelease(
        CVBufferCopyAttachment(
            buffer, kCVImageBufferYCbCrMatrixKey, NULL));
    NSString *primaries = CFBridgingRelease(
        CVBufferCopyAttachment(
            buffer, kCVImageBufferColorPrimariesKey, NULL));
    NSString *transfer = CFBridgingRelease(
        CVBufferCopyAttachment(
            buffer, kCVImageBufferTransferFunctionKey, NULL));
    AVHWFramesContext *hwFrames =
        (_vctx && _vctx->hw_frames_ctx)
        ? (AVHWFramesContext *)_vctx->hw_frames_ctx->data
        : NULL;
    NSLog(@"[PBVR] %@ frame %dx%d ostype='%@' depth=%d "
          @"planes=%zu strideY=%zu strideUV=%zu "
          @"planeY=%zux%zu planeUV=%zux%zu hw=%d "
          @"avFormat=%s sw_pix_fmt=%s hwSwFormat=%s "
          @"range=%d matrix=%@ primaries=%@ transfer=%@ "
          @"present=%d cap=%d",
          first ? @"first" : @"format-change",
          (int)CVPixelBufferGetWidth(buffer),
          (int)CVPixelBufferGetHeight(buffer),
          PBVRFourCC(type), PBVRDepthForOSType(type),
          planes,
          planes > 0
              ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
              : CVPixelBufferGetBytesPerRow(buffer),
          planes > 1
              ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
              : 0,
          planes > 0
              ? CVPixelBufferGetWidthOfPlane(buffer, 0) : 0,
          planes > 0
              ? CVPixelBufferGetHeightOfPlane(buffer, 0) : 0,
          planes > 1
              ? CVPixelBufferGetWidthOfPlane(buffer, 1) : 0,
          planes > 1
              ? CVPixelBufferGetHeightOfPlane(buffer, 1) : 0,
          _hardwareDecoded,
          av_get_pix_fmt_name(frame->format) ?: "?",
          _vctx ? (av_get_pix_fmt_name(_vctx->sw_pix_fmt)
                       ?: "?") : "?",
          hwFrames
              ? (av_get_pix_fmt_name(hwFrames->sw_format)
                     ?: "?") : "none",
          frame->color_range,
          matrix ?: @"-", primaries ?: @"-",
          transfer ?: @"-",
          atomic_load(&_presentFPS), [self scaleCapWidth]);
    if (PBVRDepthForOSType(type) == 0 &&
        type != kCVPixelFormatType_32BGRA)
        NSLog(@"[PBVR] WARNING unsupported panorama "
              @"OSType='%@': shader will refuse it",
              PBVRFourCC(type));
}

- (void)handleVideoFrame:(AVFrame *)frame {
    // Decoded from a pre-seek packet while doSeek
    // flushed on the demux thread: never enqueue it
    // after the seek cleared the queue.
    if (_decodingGeneration != atomic_load(&_generation))
        return;
    double pts = [self ptsOf:frame stream:_videoStream];
    // Forward-seek decode-and-discard: frames
    // before the target were decoded only to
    // keep the reference chain; showing them
    // plays old content fast-forward under
    // audio already at the target. The kept
    // stale frame covers the screen meanwhile.
    if ([PBVRFFmpegPlayer
            shouldDiscardPreSeekFrameWithPTS:pts
                                      target:
                                        _seekDiscardUntilPTS]) {
        double discardNow =
            [NSDate timeIntervalSinceReferenceDate];
        if (![PBVRFFmpegPlayer
                shouldAbandonSeekDiscardArmedAt:
                    _seekDiscardArmedAt
                                            now:discardNow]) {
            atomic_fetch_add(&_framesDropped, 1);
            _lastDecodedAt = discardNow;
            return;
        }
        // Cap hit: show this frame and let audio
        // schedule from here (same var gates audio
        // discard) instead of freezing until the
        // exact target decodes.
        [self noteSeekEvent:[NSString
            stringWithFormat:
            @"VR seek discard abandoned pts=%.1f "
            @"target=%.1f after=%.2fs",
            pts, _seekDiscardUntilPTS,
            discardNow - _seekDiscardArmedAt]];
        _seekDiscardUntilPTS = -1;
        _seekDiscardArmedAt = 0;
    }
    if (_seekDiscardUntilPTS > 0)
        _seekDiscardUntilPTS = -1; // reached target
    // Keyframe landing behind the seek target: rebase
    // the clock to this frame instead of lag-dropping
    // every frame while waiting to catch the target.
    [_lock lock];
    double seekTarget = _seekFrameTarget;
    [_lock unlock];
    if (seekTarget >= 0 && pts < seekTarget - 0.35) {
        _clockBasePTS = pts;
        _pausedClock = pts;
        _wallStart = [NSDate timeIntervalSinceReferenceDate];
        [self noteSeekEvent:[NSString stringWithFormat:
            @"VR seek clock rebased pts=%.1f target=%.1f",
            pts, seekTarget]];
    }
    CVPixelBufferRef buffer = NULL;
    atomic_fetch_add(&_framesDecoded, 1);
    _lastDecodedAt = [NSDate timeIntervalSinceReferenceDate];
    // Decoded-PTS progress for the demux thread's
    // decode-rate sampler (video-lag hold trigger).
    // Counted before thinning/lag-drop: skipped
    // non-reference pictures never reach here, so
    // kept-frame PTS advance is the real rate.
    [_lock lock];
    if (!_hasLastDecodedPTS || pts > _lastDecodedPTS) {
        _lastDecodedPTS = pts;
        _hasLastDecodedPTS = YES;
    }
    [_lock unlock];
    if (frame->format == AV_PIX_FMT_VIDEOTOOLBOX && frame->data[3]) {
        _hardwareDecoded = YES;
        // Zero-copy: the decoder's NV12 IOSurface as-is.
        buffer = (CVPixelBufferRef)frame->data[3];
        CVPixelBufferRetain(buffer);
    } else {
        buffer = [self packNV12:frame];
        if (!buffer) return;
    }
    // Actual surface format wins over every earlier
    // assumption (codecpar, profile, get_format):
    // stamp missing colour attachments, correct the
    // depth/budget if VT vended the other depth, and
    // log the first frame's OSType/stride/depth.
    [self stampColorAttachments:buffer];
    int actualDepth = PBVRDepthForOSType(
        CVPixelBufferGetPixelFormatType(buffer));
    if (actualDepth > 0)
        [self noteNegotiatedBytesPerPixelX2:
            actualDepth > 8 ? 6 : 3];
    [self logFrameFormatIfChanged:buffer frame:frame];
    // Dimensions may only be known from the first frame
    // (codecpar 0): run the budget estimate then.
    if (!_budgetDone) {
        _videoWidth = frame->width;
        _videoHeight = frame->height;
        [self computeBudgetForWidth:frame->width
                             height:frame->height];
    }
    // Realtime catch-up (宁丢帧不慢动作), audio
    // clock is master: lag = clock - frame PTS.
    // The old tolerances (skip at lag>0.6, drop at
    // lag>1.2) designed in 0.6-1.2s of lip-sync
    // error whenever decode ran below the source
    // rate — exactly the 1.8.236 report (audio
    // ahead, picture slow, dropped少). Now:
    // skip_nonref engages at lag>0.12 (or whenever
    // the tier is below the source rate, so
    // thinned-away frames are never decoded in
    // full), and a decoded frame >0.35s late drops
    // when something fresher exists. Frames ahead
    // of the clock wait in the queue and vend at
    // their PTS in nextPanoramaFrame.
    double clock = [self currentTime];
    double lag = clock - pts;
    BOOL playing = atomic_load(&_playing);
    if (_vctx) {
        // Paused: never skip — a seek poster frame
        // must be the landing frame, not the next
        // reference frame after it.
        BOOL wantSkip = playing &&
            [PBVRFFmpegPlayer
                shouldSkipNonRefWithLag:lag
                             presentFPS:atomic_load(&_presentFPS)
                              sourceFPS:_frameRate
                       currentlySkipping:_catchupSkip];
        double wallNow =
            [NSDate timeIntervalSinceReferenceDate];
        if (wantSkip && !_catchupSkip) {
            _catchupSkip = YES;
            _catchupSkipSince = wallNow;
            _vctx->skip_frame = AVDISCARD_NONREF;
            NSLog(@"[PBVR] catchup skip_nonref on "
                  @"lag=%.2fs tier=%d source=%.2ffps",
                  lag, atomic_load(&_presentFPS),
                  _frameRate);
        } else if (!wantSkip && _catchupSkip &&
                   (wallNow - _catchupSkipSince >= 2.0 ||
                    !playing)) {
            // Minimum 2s on-time: releasing the
            // instant lag touches 0 re-enters full
            // decode, falls behind again in ~0.2s
            // at 8K59.94, and flaps the VT session's
            // picture set mid-GOP.
            _catchupSkip = NO;
            _vctx->skip_frame = AVDISCARD_NONE;
            NSLog(@"[PBVR] catchup skip_nonref off "
                  @"lag=%.2fs tier=%d source=%.2ffps",
                  lag, atomic_load(&_presentFPS),
                  _frameRate);
        }
    }
    // Never lag-drop before the first frame is out:
    // a seek landing at an earlier keyframe (long
    // GOP) or a refused range seek then dropped
    // every frame while audio-clock backpressure
    // paced demux to realtime, so hasVideoOutput
    // stayed false for ~startAt seconds and the
    // switch timed out. Vend the landing frame;
    // catch-up dropping applies from frame two.
    if (playing && _hasVideoOutput && lag > 0.35) {
        [_lock lock];
        long long queuedLate = (long long)_frames.count;
        double currentPTS = (_currentFrame
            && !_currentFrameStale)
            ? _currentFrame.pts : -1;
        BOOL hasCurrent = _currentFrame != nil
            && !_currentFrameStale;
        [_lock unlock];
        if ([PBVRFFmpegPlayer
                shouldDropLateFrameWithLag:lag
                               queuedCount:queuedLate
                                currentPTS:currentPTS
                                     clock:clock
                                hasCurrent:hasCurrent]) {
            CVPixelBufferRelease(buffer);
            atomic_fetch_add(&_framesDropped, 1);
            double now = [NSDate timeIntervalSinceReferenceDate];
            if (now - _lastLagLogAt > 2) {
                _lastLagLogAt = now;
                NSLog(@"[PBVR] lag drop pts=%.2f clock=%.2f lag=%.2fs dropped=%lld",
                      pts, clock, lag,
                      atomic_load(&_framesDropped));
            }
            return;
        }
    }
    // Presentation thinning BEFORE downscale/enqueue:
    // a 59.94fps source on the 30fps tier keeps every
    // 2nd frame (20fps thermal: every 3rd), so queue,
    // transfer and GPU costs match what is shown.
    // Never thin into an empty queue (stall/seek must
    // always have a frame to show).
    [_lock lock]; NSUInteger queuedNow = _frames.count;
    [_lock unlock];
    if (queuedNow > 0 &&
        [PBVRFFmpegPlayer shouldDropFrameWithPTS:pts
                                   lastKeptPTS:_lastKeptPTS
                                    presentFPS:atomic_load(&_presentFPS)
                                          rate:_rate]) {
        CVPixelBufferRelease(buffer);
        atomic_fetch_add(&_framesDropped, 1);
        return;
    }
    _lastKeptPTS = pts;
    buffer = [self downscaleIfNeeded:buffer];
    if (!buffer) { // scale pool exhausted: frame dropped
        atomic_fetch_add(&_framesDropped, 1);
        return;
    }
    PBVRFrameBox *box = [PBVRFrameBox new];
    box.pts = pts; box.buffer = buffer;
    box.seq = ++_frameSeqCounter;
    long long actualBytes = 0;
    size_t planeCount = CVPixelBufferGetPlaneCount(buffer);
    if (planeCount) {
        for (size_t i = 0; i < planeCount; i++)
            actualBytes += (long long)
                CVPixelBufferGetBytesPerRowOfPlane(buffer, i)
                * CVPixelBufferGetHeightOfPlane(buffer, i);
    } else {
        actualBytes = (long long)
            CVPixelBufferGetBytesPerRow(buffer)
            * CVPixelBufferGetHeight(buffer);
    }
    box.bytes = actualBytes;
    [_lock lock];
    if (_decodingGeneration != atomic_load(&_generation)) {
        // Seek landed while this frame was being
        // prepared (entry check passed, then doSeek
        // bumped the generation and cleared the
        // queue): enqueueing it now would plant a
        // stale-timeline frame — possibly ~10s
        // ahead of the new clock — as the queued
        // frame that paces decode to a halt while
        // the presenter waits for its PTS. Box
        // dealloc releases the buffer.
        [_lock unlock];
        atomic_fetch_add(&_framesDropped, 1);
        return;
    }
    [_frames addObject:box];
    if (_seekFrameTarget >= 0) {
        double target = _seekFrameTarget;
        _seekFrameTarget = -1;
        [_lock unlock];
        [self noteSeekEvent:[NSString
            stringWithFormat:
            @"VR seek first frame pts=%.1f "
            @"target=%.1f after=%.2fs",
            pts, target,
            [NSDate timeIntervalSinceReferenceDate]
                - _seekStartedAt]];
        [_lock lock];
    }
    // Resident cap: 2 queued + 1 current = 3 frames.
    // Byte cap (the pre-decode budget) is the safety
    // net behind it. Drop oldest first; the old
    // 12-frame queue at 8192x4096 meant ~600MB of
    // queued IOSurfaces -> jetsam after ~15s.
    while (_frames.count > [self queueCap]) {
        [_frames removeObjectAtIndex:0];
        atomic_fetch_add(&_framesDropped, 1);
    }
    while (_frames.count > 1) {
        long long bytes = 0;
        for (PBVRFrameBox *f in _frames)
            bytes += f.bytes;
        if (bytes <= _queueByteCap) break;
        [_frames removeObjectAtIndex:0];
        atomic_fetch_add(&_framesDropped, 1);
    }
    [_lock unlock];
    if (!_hasVideoOutput) [self setStage:@"first-frame"];
    _hasVideoOutput = YES;
    _videoWidth = frame->width;
    _videoHeight = frame->height;
}

/// Software-decode path only: pack YUV420P/NV12 planes into
/// an NV12 pixel buffer (the shader's native input).
- (CVPixelBufferRef)packNV12:(AVFrame *)frame {
    int w = frame->width, h = frame->height;
    if (w <= 0 || h <= 0) return NULL;
    BOOL tenBit = frame->format == AV_PIX_FMT_YUV420P10LE
        || frame->format == AV_PIX_FMT_P010LE;
    BOOL fullRange = frame->color_range == AVCOL_RANGE_JPEG;
    OSType formatType = tenBit
        ? (fullRange
            ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        : (fullRange
            ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    NSDictionary *attrs = @{
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    CVPixelBufferRef buffer = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, w, h,
            formatType,
            (__bridge CFDictionaryRef)attrs, &buffer) != kCVReturnSuccess)
        return NULL;
    CVPixelBufferLockBaseAddress(buffer, 0);
    uint8_t *yDst = CVPixelBufferGetBaseAddressOfPlane(buffer, 0);
    size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0);
    // 10-bit planes are 16-bit samples: copying w bytes
    // (the old code) packed half a row of garbage — the
    // software-path twin of the P010-as-NV12花屏.
    int sampleBytes = tenBit ? 2 : 1;
    for (int row = 0; row < h; row++)
        memcpy(yDst + row * yStride,
               frame->data[0] + row * frame->linesize[0],
               w * sampleBytes);
    uint8_t *uvDst = CVPixelBufferGetBaseAddressOfPlane(buffer, 1);
    size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1);
    if (frame->format == AV_PIX_FMT_P010LE) {
        for (int row = 0; row < h / 2; row++)
            memcpy(uvDst + row * uvStride,
                   frame->data[1] + row * frame->linesize[1],
                   w * 2);
    } else if (frame->format == AV_PIX_FMT_YUV420P10LE
               && frame->data[1] && frame->data[2]) {
        // Planar 10-bit (low bits) -> P010 (high bits).
        for (int row = 0; row < h / 2; row++) {
            uint16_t *u = (uint16_t *)(frame->data[1]
                + row * frame->linesize[1]);
            uint16_t *v = (uint16_t *)(frame->data[2]
                + row * frame->linesize[2]);
            uint16_t *d = (uint16_t *)(uvDst + row * uvStride);
            for (int col = 0; col < w / 2; col++) {
                d[col * 2] = u[col] << 6;
                d[col * 2 + 1] = v[col] << 6;
            }
        }
        // Luma likewise needs the <<6 shift into P010.
        for (int row = 0; row < h; row++) {
            uint16_t *d = (uint16_t *)(yDst + row * yStride);
            for (int col = 0; col < w; col++)
                d[col] = d[col] << 6;
        }
    } else if (frame->format == AV_PIX_FMT_NV12) {
        for (int row = 0; row < h / 2; row++)
            memcpy(uvDst + row * uvStride,
                   frame->data[1] + row * frame->linesize[1], w);
    } else if (frame->data[1] && frame->data[2]) {
        for (int row = 0; row < h / 2; row++) {
            uint8_t *u = frame->data[1] + row * frame->linesize[1];
            uint8_t *v = frame->data[2] + row * frame->linesize[2];
            uint8_t *d = uvDst + row * uvStride;
            for (int col = 0; col < w / 2; col++) {
                d[col * 2] = u[col]; d[col * 2 + 1] = v[col];
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    return buffer;
}

/// Move the coalesced PCM into the deferred queue
/// and drain what the scheduled-ahead cap allows.
/// Called when ~85ms has accumulated, and by the
/// demux loop whenever it is about to sleep
/// (caught up / EOF) so a partial buffer is never
/// held back while the node drains toward
/// underrun. Demux thread.
- (void)flushPendingAudio {
    if (!_pcmPending || _pcmPendingFrames <= 0 || !_node) {
        _pcmPending = nil;
        _pcmPendingFrames = 0;
        return;
    }
    _pcmPending.frameLength = _pcmPendingFrames;
    PBVRPCMBox *box = [PBVRPCMBox new];
    box.buffer = _pcmPending;
    box.frames = _pcmPendingFrames;
    box.generation = atomic_load(&_generation);
    [_lock lock];
    // Pending samples were end-PTS accounted as
    // they were appended (silence included); the
    // box ends where the timeline currently ends.
    box.endPTS = _hasScheduledAudioEndPTS
        ? _scheduledAudioEndPTS
        : [self currentTime]
            + (double)_pcmPendingFrames / 48000.0;
    [_pcmDeferred addObject:box];
    _deferredAudioFrames += box.frames;
    [_lock unlock];
    _pcmPending = nil;
    _pcmPendingFrames = 0;
    [self drainDeferredAudio];
}

/// Hand deferred PCM to the node under the hard
/// scheduled-ahead cap, enforced HERE in the
/// scheduling path — not only at the demux loop
/// head, which one packet emitting many audio
/// frames (or gap-silence insertion) bypasses
/// entirely. Anything past the cap stays deferred
/// (counted in the end-PTS cushion, so demux
/// backpressure still sees it) and drains as the
/// clock advances: demux loop turns plus each
/// buffer's completion handler, so a network
/// stall blocking av_read_frame cannot strand
/// the cushion behind a draining node. Any
/// thread; queue/accounting under _lock, the
/// scheduleBuffer call itself outside it.
- (void)drainDeferredAudio {
    if (!_node || atomic_load(&_abort)) return;
    while (YES) {
        double clock = [self currentTime];
        [_lock lock];
        PBVRPCMBox *box = _pcmDeferred.firstObject;
        if (!box) {
            [_lock unlock];
            return;
        }
        if (box.generation != atomic_load(&_generation)) {
            // Pre-seek PCM that outlived the seek
            // clear (completion-handler race).
            [_pcmDeferred removeObjectAtIndex:0];
            _deferredAudioFrames -= box.frames;
            [_lock unlock];
            continue;
        }
        double nodeAhead = _hasNodeScheduledEndPTS
            ? _nodeScheduledEndPTS - clock : 0;
        double chunkDuration =
            (double)box.frames / 48000.0;
        if (![PBVRFFmpegPlayer
                shouldScheduleAudioWithNodeAhead:nodeAhead
                                   chunkDuration:chunkDuration]) {
            [_lock unlock];
            return;
        }
        [_pcmDeferred removeObjectAtIndex:0];
        _deferredAudioFrames -= box.frames;
        _scheduledFrames += box.frames;
        _nodeScheduledEndPTS = box.endPTS;
        _hasNodeScheduledEndPTS = YES;
        [_lock unlock];
        __weak typeof(self) weakSelf = self;
        [_node scheduleBuffer:box.buffer
            completionHandler:^{
                [weakSelf drainDeferredAudio];
            }];
    }
}

/// Build/rebuild the resampler from the decoded
/// frame's real rate/layout/format. Demux thread.
///
/// ROOT CAUSE of VR 变声+卡 (1.8.232 device): the old
/// resampler output AV_SAMPLE_FMT_FLT — packed/
/// interleaved float — into a non-interleaved
/// AVAudioPCMBuffer, passing floatChannelData[0]/[1]
/// as if they were planes. swresample honours the
/// format, not the pointer count: it wrote L,R,L,R…
/// interleaved into channel 0 only (2*got floats,
/// overflowing the channel allocation on the
/// oversized-frame path) and never touched channel
/// 1. The node then played channel 0's interleaved
/// sequence as a mono stream — speech at double
/// rate/pitch in one ear, silence/garbage in the
/// other, chopped at every buffer boundary. Output
/// must be AV_SAMPLE_FMT_FLTP (planar) to match
/// floatChannelData planes.
///
/// Input side likewise comes from the frame, not
/// codecpar (HE-AAC SBR/PS doubling, NONE format,
/// unspecified layout — see setupAudio:).
- (BOOL)ensureResamplerForFrame:(AVFrame *)frame {
    int rate = frame->sample_rate > 0
        ? frame->sample_rate
        : (_actx ? _actx->sample_rate : 0);
    int format = frame->format;
    AVChannelLayout layout = {0};
    if (frame->ch_layout.nb_channels > 0) {
        if (av_channel_layout_copy(&layout,
                                   &frame->ch_layout) < 0)
            return NO;
    } else if (_actx &&
               _actx->ch_layout.nb_channels > 0) {
        if (av_channel_layout_copy(&layout,
                                   &_actx->ch_layout) < 0)
            return NO;
    }
    if (layout.nb_channels <= 0 || rate <= 0 ||
        format < 0) {
        av_channel_layout_uninit(&layout);
        return NO;
    }
    if (layout.order == AV_CHANNEL_ORDER_UNSPEC) {
        int channels = layout.nb_channels;
        av_channel_layout_uninit(&layout);
        av_channel_layout_default(&layout, channels);
    }
    if (_swr && _swrInLayoutValid &&
        _swrInRate == rate && _swrInFormat == format &&
        av_channel_layout_compare(&_swrInLayout,
                                  &layout) == 0) {
        av_channel_layout_uninit(&layout);
        return YES;
    }
    // Format changed (or first frame): already-
    // converted PCM stays valid, hand it over, then
    // rebuild. The old delay line (~ms) is dropped
    // with the old context rather than converted
    // under the wrong input description.
    [self flushPendingAudio];
    if (_swr) swr_free(&_swr);
    AVChannelLayout outLayout = AV_CHANNEL_LAYOUT_STEREO;
    int ret = swr_alloc_set_opts2(
        &_swr, &outLayout, AV_SAMPLE_FMT_FLTP, 48000,
        &layout, (enum AVSampleFormat)format, rate,
        0, NULL);
    if (ret >= 0 && _swr) {
        // 5.1->stereo downmix must not clip: normalise
        // rematrix coefficients to max 1.0 instead of
        // letting centre+fronts sum past full scale
        // (distortion read as 变声 on loud dialogue).
        av_opt_set_double(_swr, "rematrix_maxval",
                          1.0, 0);
        ret = swr_init(_swr);
    }
    if (ret < 0 || !_swr) {
        NSLog(@"[PBVR] audio resampler init failed "
              @"rate=%d channels=%d fmt=%s ret=%d",
              rate, layout.nb_channels,
              av_get_sample_fmt_name(
                  (enum AVSampleFormat)format) ?: "?",
              ret);
        if (_swr) swr_free(&_swr);
        av_channel_layout_uninit(&layout);
        _swrInLayoutValid = NO;
        _resamplerFailed = YES;
        // Silent-but-moving beats a frozen clock:
        // demux pacing falls back to demuxPTS and
        // the wall clock, rebased at the current
        // position (an unrebased wall clock would
        // jump by the whole session length).
        double clock = [self currentTime];
        _hasAudioClock = NO;
        [self setAudioHoldReasons:PBVRAudioHoldReasonNone
                           atWall:[NSDate
                               timeIntervalSinceReferenceDate]];
        _clockBasePTS = clock;
        _pausedClock = clock;
        _wallStart = [NSDate timeIntervalSinceReferenceDate];
        return NO;
    }
    if (_swrInLayoutValid)
        av_channel_layout_uninit(&_swrInLayout);
    av_channel_layout_copy(&_swrInLayout, &layout);
    av_channel_layout_uninit(&layout);
    _swrInLayoutValid = YES;
    _swrInRate = rate;
    _swrInFormat = format;
    _hasAudioClock = YES; // seek-retry recovery
    _audioSrcChannels = _swrInLayout.nb_channels;
    NSLog(@"[PBVR] audio resampler in=%dHz/%dch/%s "
          @"out=48000Hz/2ch/fltp",
          rate, _audioSrcChannels,
          av_get_sample_fmt_name(
              (enum AVSampleFormat)format) ?: "?");
    return YES;
}

/// Schedule silence (timestamp-gap filler / seek
/// pad) through the same coalescing buffer and
/// end-PTS accounting as PCM, so the clock stays
/// aligned with content PTS across a
/// discontinuity and pending silence counts
/// toward the cushion and the scheduling cap
/// from the moment it is appended — gap silence
/// used to schedule with no cap and no accounting
/// until flush. endingAtPTS is the timeline PTS
/// just past the silence (the next audio frame's
/// start). Demux thread.
- (void)scheduleSilenceFrames:(long long)frames
                endingAtPTS:(double)endingAtPTS {
    const int capacity = 8192;
    long long remaining = frames;
    while (remaining > 0 && _node) {
        if (!_pcmPending) {
            _pcmPending = [[AVAudioPCMBuffer alloc]
                initWithPCMFormat:_audioFormat
                    frameCapacity:capacity];
            _pcmPendingFrames = 0;
            if (!_pcmPending ||
                !_pcmPending.floatChannelData) {
                _pcmPending = nil;
                return;
            }
        }
        int chunk = (int)MIN(remaining,
            (long long)(capacity - _pcmPendingFrames));
        memset(_pcmPending.floatChannelData[0]
                   + _pcmPendingFrames,
               0, chunk * sizeof(float));
        memset(_pcmPending.floatChannelData[1]
                   + _pcmPendingFrames,
               0, chunk * sizeof(float));
        _pcmPendingFrames += chunk;
        remaining -= chunk;
        [self noteAudioAppendedEndingAtPTS:
            endingAtPTS - (double)remaining / 48000.0];
        if (_pcmPendingFrames >= 4096)
            [self flushPendingAudio];
    }
}

- (void)handleAudioFrame:(AVFrame *)frame {
    if (!_node || frame->nb_samples <= 0 ||
        _resamplerFailed)
        return;
    if (![self ensureResamplerForFrame:frame]) return;
    int srcRate = _swrInRate;
    // Frame PTS validity: ptsOf: substitutes the
    // clock for NOPTS, which would fake an anchor /
    // gap. Only a real timestamp may anchor or gap.
    int64_t ts = frame->best_effort_timestamp;
    if (ts == AV_NOPTS_VALUE) ts = frame->pts;
    BOOL hasPTS = ts != AV_NOPTS_VALUE &&
        _audioStream >= 0 &&
        (unsigned)_audioStream < _fmt->nb_streams;
    double framePTS = hasPTS
        ? [PBVRFFmpegPlayer
              normalizedPTS:ts * av_q2d(
                  _fmt->streams[_audioStream]->time_base)
                     offset:_startTimeOffset]
        : -1;
    // Forward-seek: audio before the target is
    // discarded with the video (anchor then sits
    // on the first at/after-target sample).
    if (hasPTS && _seekDiscardUntilPTS > 0 &&
        framePTS < _seekDiscardUntilPTS - 0.05) {
        _nextAudioPTS = framePTS
            + (double)frame->nb_samples / srcRate;
        return;
    }
    if (hasPTS && _seekAudioPadPending) {
        // 0.2s silence pad ahead of the first
        // post-seek audio: the anchor math counts
        // scheduled frames, so the clock starts
        // 0.2s before this sample — VT decode
        // head start, no clipped first samples,
        // A/V sync unchanged. End-PTS accounted
        // as pending silence ending at framePTS.
        _seekAudioPadPending = NO;
        [self scheduleSilenceFrames:9600
                      endingAtPTS:framePTS]; // 0.2s @48k
    }
    if (hasPTS && _audioAnchorPending) {
        [_lock lock];
        long long scheduled = _scheduledFrames
            + _deferredAudioFrames;
        [_lock unlock];
        // If the node already rendered silence past
        // the scheduled count (first audio arrived
        // late, gate escaped), anchor against the
        // rendered position or the clock stays
        // offset by that silence forever.
        // Scheduled/deferred/pending are 48k PCM
        // frames; the rendered position is seconds
        // at the player time's own rate — compare
        // in seconds, not raw sample counts.
        double timelineSeconds = MAX(
            (double)(scheduled + _pcmPendingFrames)
                / 48000.0,
            [self nodeRenderedSeconds]);
        _clockBasePTS = [PBVRFFmpegPlayer
            audioClockBaseForFramePTS:framePTS
                      scheduledFrames:(long long)llround(
                          timelineSeconds * 48000.0)];
        _audioAnchorPending = NO;
        NSLog(@"[PBVR] audio clock anchored pts=%.2f "
              @"base=%.2f", framePTS, _clockBasePTS);
    } else if (hasPTS && _nextAudioPTS >= 0) {
        double gap = framePTS - _nextAudioPTS;
        if (gap > 0.25 && gap <= 3.0) {
            // Timestamp discontinuity (segment join,
            // dropped packets): concatenated PCM
            // would pull every later sample — and
            // the clock — gap-seconds ahead of the
            // video. Fill with silence instead,
            // end-PTS accounted and cap-deferred
            // like any other PCM.
            NSLog(@"[PBVR] audio PTS gap %.2fs at "
                  @"%.2f, inserting silence",
                  gap, framePTS);
            [self scheduleSilenceFrames:
                (long long)llround(gap * 48000.0)
                          endingAtPTS:framePTS +
                              _audioTimelineOffset];
        } else if (gap < -0.25 || gap > 3.0) {
            // Backward/huge jump without a seek:
            // accept the new position for gap
            // purposes; do not drop audio waiting
            // for PTS to catch up. The audio
            // timeline rebases onto the queued end
            // (offset below), so the jump does not
            // inflate the cushion accounting by
            // seconds of content that is not PCM.
            [_lock lock];
            double queuedEnd = _hasScheduledAudioEndPTS
                ? _scheduledAudioEndPTS : framePTS;
            [_lock unlock];
            _audioTimelineOffset = queuedEnd - framePTS;
            NSLog(@"[PBVR] audio PTS jump %.2fs at "
                  @"%.2f (expected %.2f)",
                  gap, framePTS, _nextAudioPTS);
        }
    }
    // This frame's start on the audio timeline
    // (source PTS + discontinuity offset; no-PTS
    // frames continue from the queued end).
    double timelineStartPTS;
    if (hasPTS) {
        timelineStartPTS = framePTS + _audioTimelineOffset;
    } else {
        [_lock lock];
        timelineStartPTS = _hasScheduledAudioEndPTS
            ? _scheduledAudioEndPTS : [self currentTime];
        [_lock unlock];
    }
    if (hasPTS)
        _nextAudioPTS = framePTS
            + (double)frame->nb_samples / srcRate;
    else if (_nextAudioPTS >= 0)
        _nextAudioPTS +=
            (double)frame->nb_samples / srcRate;
    int outSamples = (int)av_rescale_rnd(
        swr_get_delay(_swr, srcRate) + frame->nb_samples,
        48000, srcRate, AV_ROUND_UP);
    if (outSamples <= 0) return;
    // Coalesce ~21ms AAC frames into ~85ms buffers
    // (4096 frames @48kHz) before scheduleBuffer:
    // dozens of tiny buffers queued through the
    // time-pitch unit glitched on any hiccup, and
    // each scheduleBuffer is node-queue churn on
    // the demux thread. Capacity 8192 leaves room
    // for a resampler-delay burst on top.
    const int capacity = 8192;
    if (outSamples > capacity) {
        // Oversized single frame: flush, convert at
        // exact size, then through the same
        // deferred queue + cap as coalesced PCM —
        // the old direct scheduleBuffer here had
        // no ahead cap at all.
        [self flushPendingAudio];
        AVAudioPCMBuffer *pcm = [[AVAudioPCMBuffer alloc]
            initWithPCMFormat:_audioFormat
                frameCapacity:outSamples];
        if (!pcm || !pcm.floatChannelData) return;
        uint8_t *out[2] = {
            (uint8_t *)pcm.floatChannelData[0],
            (uint8_t *)pcm.floatChannelData[1] };
        int got = swr_convert(_swr, out, outSamples,
                              (const uint8_t **)frame->data,
                              frame->nb_samples);
        if (got < 0) {
            NSLog(@"[PBVR] swr_convert error %d", got);
            return;
        }
        if (got == 0) return; // held in delay line
        pcm.frameLength = got;
        double endPTS = timelineStartPTS
            + (double)got / 48000.0;
        [self noteAudioAppendedEndingAtPTS:endPTS];
        PBVRPCMBox *box = [PBVRPCMBox new];
        box.buffer = pcm;
        box.frames = got;
        box.endPTS = endPTS;
        box.generation = atomic_load(&_generation);
        [_lock lock];
        [_pcmDeferred addObject:box];
        _deferredAudioFrames += got;
        [_lock unlock];
        [self drainDeferredAudio];
        return;
    }
    if (_pcmPending &&
        _pcmPendingFrames + outSamples > capacity)
        [self flushPendingAudio];
    if (!_pcmPending) {
        _pcmPending = [[AVAudioPCMBuffer alloc]
            initWithPCMFormat:_audioFormat
                frameCapacity:capacity];
        _pcmPendingFrames = 0;
        if (!_pcmPending || !_pcmPending.floatChannelData) {
            _pcmPending = nil;
            return;
        }
    }
    uint8_t *out[2] = {
        (uint8_t *)(_pcmPending.floatChannelData[0]
                    + _pcmPendingFrames),
        (uint8_t *)(_pcmPending.floatChannelData[1]
                    + _pcmPendingFrames) };
    int got = swr_convert(_swr, out,
                          capacity - _pcmPendingFrames,
                          (const uint8_t **)frame->data,
                          frame->nb_samples);
    if (got < 0) {
        NSLog(@"[PBVR] swr_convert error %d", got);
        return;
    }
    if (got == 0) return; // held in delay line
    _pcmPendingFrames += got;
    // Pending PCM counts toward the cushion/cap
    // now, not at flush: end PTS of what was
    // just appended on the audio timeline.
    [self noteAudioAppendedEndingAtPTS:
        timelineStartPTS + (double)got / 48000.0];
    if (_pcmPendingFrames >= 4096)
        [self flushPendingAudio];
}

- (CVPixelBufferRef)nextPanoramaFrame {
    double clock = [self currentTime];
    // Show the frame whose PTS is due within half a
    // display interval: the old fixed +40ms showed
    // frames up to 2.4 intervals early at the 60
    // tier (video ahead of audio by up to 40ms on
    // top of every other offset). Half-interval is
    // the standard nearest-frame choice; frames
    // further ahead wait in the queue for their PTS.
    double tolerance = 0.5 /
        MAX(10.0, (double)atomic_load(&_presentFPS));
    [_lock lock];
    // Advance to the latest frame due at the audio clock;
    // drop everything older (late frames are worse than
    // skipped frames for panorama smoothness).
    // Latest due frame wins; intermediate due frames
    // are dropped, never played out late (slow-mo),
    // and counted — uncounted, the diag log read
    // dropped少 while frames were being skipped here.
    long long dueCount = 0;
    while (_frames.count &&
           _frames.firstObject.pts <= clock + tolerance) {
        dueCount++;
        _currentFrame = _frames.firstObject;
        _currentFrameStale = NO;
        _currentFrameSeq = _currentFrame.seq;
        [_frames removeObjectAtIndex:0];
    }
    if (dueCount > 1)
        atomic_fetch_add(&_framesDropped, dueCount - 1);
    if (dueCount == 0 && _frames.count &&
        _currentFrameStale) {
        // Seek landing frame queued but not due:
        // replace the kept pre-seek frame now
        // instead of holding old content until
        // its PTS (ahead mode until clock catches
        // up, same as a resync jump).
        if (_frames.count > 1)
            atomic_fetch_add(&_framesDropped,
                             _frames.count - 1);
        _currentFrame = _frames.lastObject;
        _currentFrameStale = NO;
        _currentFrameSeq = _currentFrame.seq;
        [_frames removeAllObjects];
        if (_currentFrame.pts - clock > 0.25)
            _aheadVendMode = YES;
    } else if (dueCount == 0 && _frames.count &&
        [PBVRFFmpegPlayer
            shouldVendAheadWithQueuedPTS:
                _frames.lastObject.pts
                                   clock:clock
                              currentPTS:_currentFrame
                                  ? _currentFrame.pts : -1
                              hasCurrent:_currentFrame != nil
                               aheadMode:_aheadVendMode]) {
        // Resync jump / stale picture: show the
        // newest queued frame now instead of
        // freezing on the stale frame until the
        // future PTS is due (周期卡). Stay in
        // ahead mode until the clock catches up.
        _aheadVendMode = YES;
        if (_frames.count > 1)
            atomic_fetch_add(&_framesDropped,
                             _frames.count - 1);
        _currentFrame = _frames.lastObject;
        _currentFrameStale = NO;
        _currentFrameSeq = _currentFrame.seq;
        [_frames removeAllObjects];
    }
    if (!_currentFrame && _frames.count) {
        // Nothing due yet (start/seek): show the first frame
        // rather than a transparent layer. A landing
        // frame ahead of the clock enters ahead
        // mode so decode/presentation keep flowing.
        _currentFrame = _frames.firstObject;
        _currentFrameStale = NO;
        _currentFrameSeq = _currentFrame.seq;
        [_frames removeObjectAtIndex:0];
        if (_currentFrame.pts - clock > 0.25)
            _aheadVendMode = YES;
    }
    if (_aheadVendMode && _currentFrame &&
        [PBVRFFmpegPlayer shouldExitAheadModeWithLag:
            clock - _currentFrame.pts]) {
        _aheadVendMode = NO;
    }
    CVPixelBufferRef buffer = _currentFrame.buffer;
    if (buffer) CVPixelBufferRetain(buffer);
    [_lock unlock];
    return buffer;
}

- (void)play {
    // Rebase only the no-audio wall clock at the resume
    // point; the audio clock's base must not move (the
    // node's sample time already froze during pause).
    if (!_hasAudioClock) _clockBasePTS = _pausedClock;
    _wallStart = [NSDate timeIntervalSinceReferenceDate];
    atomic_store(&_playing, true);
    atomic_store(&_eof, false);
    // Resume the node now, not on the demux loop's
    // next turn (which may be blocked in a read):
    // a delayed resume/pause is how the outgoing
    // kernel's cushion overlapped the incoming
    // one （双声）. The rebuffer gate still wins.
    if (_node && !_audioHolding) [_node play];
}
- (void)pause {
    [_lock lock]; _aheadVendMode = NO; [_lock unlock];
    _pausedClock = [self currentTime];
    atomic_store(&_playing, false);
    // Silence synchronously: only flipping the
    // flag left up to ~2s of scheduled PCM playing
    // out while the next kernel started.
    [_node pause];
}
- (void)setPresentationFPS:(int)fps {
    atomic_store(&_presentFPS, MAX(10, MIN(60, fps)));
}
- (void)setUserScaleCapWidth:(int)width {
    [_lock lock];
    // An explicit quality choice (均衡<->原画 both map
    // to width 0, so width alone cannot detect the
    // re-choice) clears the memory-warning cap: the
    // user tapping a quality tier must be able to get
    // full width back instead of staying pinned at
    // 2048. Callers dedupe unchanged quality, so this
    // does not fire on thermal tier changes.
    if (_userCapWidth != width || _memoryCapWidth
        || _autoCapWidth) {
        _userCapWidth = width;
        _memoryCapWidth = 0;
        _autoCapWidth = 0;
        _qualityNotice = nil;
        [self refreshScaleCapLocked:
            width > 0 ? @"用户流畅档" : @"用户原画/均衡档"];
    }
    [_lock unlock];
}
- (void)seekTo:(double)seconds {
    [_lock lock]; _seekRequest = MAX(0, seconds); [_lock unlock];
    atomic_store(&_seekPending, true);
    _pausedClock = MAX(0, seconds);
}
- (void)setRate:(float)rate {
    if (!_hasAudioClock && atomic_load(&_playing)) {
        _pausedClock = [self currentTime];
        _clockBasePTS = _pausedClock;
        _wallStart = [NSDate timeIntervalSinceReferenceDate];
    }
    _rate = rate;
    // Engine may not exist yet (rate chosen before
    // entering VR): applyPitchGraph no-ops then,
    // and setupAudio applies the stored rate when
    // it builds the graph.
    [self applyPitchGraph];
}
- (void)selectAudioTrack:(int)streamIndex {
    [_lock lock]; _audioSwitchRequest = streamIndex; [_lock unlock];
}

- (void)cleanupFFmpeg {
    // Video decode thread owns _transfer/_scalePool
    // (created and used in downscaleIfNeeded) and is
    // joined before this runs: release them here,
    // not in teardown on the main thread, where
    // releasing raced an in-flight transfer (UAF).
    [_packetLock lock];
    [_videoPackets removeAllObjects];
    _videoPacketBytes = 0;
    [_packetLock unlock];
    _pcmPending = nil;
    _pcmPendingFrames = 0;
    [_lock lock];
    [_pcmDeferred removeAllObjects];
    _deferredAudioFrames = 0;
    _hasScheduledAudioEndPTS = NO;
    _hasNodeScheduledEndPTS = NO;
    [_lock unlock];
    if (_transfer) { CFRelease(_transfer); _transfer = NULL; }
    if (_scalePool) { CFRelease(_scalePool); _scalePool = NULL; }
    if (_vctx) avcodec_free_context(&_vctx);
    if (_actx) avcodec_free_context(&_actx);
    if (_swr) swr_free(&_swr);
    if (_swrInLayoutValid) {
        av_channel_layout_uninit(&_swrInLayout);
        _swrInLayoutValid = NO;
    }
    if (_fmt) avformat_close_input(&_fmt);
}

- (void)teardown {
    if (atomic_exchange(&_tornDown, true)) return;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    atomic_store(&_abort, true);
    atomic_store(&_playing, false);
    // Silence synchronously (pause is cheap), but
    // never stop the engine or release the resident
    // 8K surfaces on the caller's thread: exit runs
    // this from onDisappear on the main thread, and
    // engine stop + releasing 3x~96MiB IOSurfaces
    // under _lock (video thread may be enqueueing,
    // presenter vending) is the exit-page freeze
    // shape. The demux/video threads already exit
    // asynchronously on _abort and join off-main;
    // engine stop and frame release join them.
    [_node pause];
    [_lock lock];
    NSArray<PBVRFrameBox *> *frames = [_frames copy];
    PBVRFrameBox *current = _currentFrame;
    [_frames removeAllObjects];
    _currentFrame = nil;
    [_lock unlock];
    AVAudioPlayerNode *node = _node;
    AVAudioEngine *engine = _engine;
    dispatch_async(
        dispatch_get_global_queue(
            QOS_CLASS_USER_INITIATED, 0), ^{
        [node stop];
        [engine stop];
        // Release resident surfaces off-main.
        (void)frames;
        (void)current;
    });
}

@end
