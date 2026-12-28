#import "VRFFmpegPlayer.h"
#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <UIKit/UIKit.h>
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libswresample/swresample.h>
#include <stdatomic.h>

static enum AVPixelFormat PBVRGetFormat(AVCodecContext *ctx,
                                        const enum AVPixelFormat *fmts) {
    for (const enum AVPixelFormat *p = fmts; *p != AV_PIX_FMT_NONE; p++) {
        if (*p == AV_PIX_FMT_VIDEOTOOLBOX) {
            AVBufferRef *dev = NULL;
            if (av_hwdevice_ctx_create(&dev, AV_HWDEVICE_TYPE_VIDEOTOOLBOX,
                                       NULL, NULL, 0) >= 0) {
                ctx->hw_device_ctx = dev;
                return *p;
            }
        }
    }
    // Software fallback: prefer planar 420 so the NV12 pack
    // below stays a plain plane copy + UV interleave.
    for (const enum AVPixelFormat *p = fmts; *p != AV_PIX_FMT_NONE; p++) {
        if (*p == AV_PIX_FMT_YUV420P || *p == AV_PIX_FMT_NV12 ||
            *p == AV_PIX_FMT_YUVJ420P) return *p;
    }
    return fmts[0];
}

@interface PBVRFrameBox : NSObject
@property (nonatomic) double pts;
@property (nonatomic) CVPixelBufferRef buffer;
@end
@implementation PBVRFrameBox
- (void)dealloc { if (_buffer) CVPixelBufferRelease(_buffer); }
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
    NSLock *_lock;
    NSMutableArray<PBVRFrameBox *> *_frames; // guarded by _lock
    PBVRFrameBox *_currentFrame;             // guarded by _lock
    double _duration;
    double _clockBasePTS;     // PTS at audio sample 0
    double _pausedClock;      // frozen clock while paused
    BOOL _hasAudioClock;
    float _rate;
    AVAudioEngine *_engine;
    AVAudioPlayerNode *_node;
    AVAudioUnitTimePitch *_pitch;
    AVAudioFormat *_audioFormat;
    long long _scheduledFrames; // guarded by _lock
    BOOL _started;
    VTPixelTransferSessionRef _transfer;
    CVPixelBufferPoolRef _scalePool;
    int _scaleW, _scaleH;
}
@end

@implementation PBVRFFmpegPlayer {
    NSString *_errorText;
    int _videoWidth, _videoHeight;
    double _frameRate;
    NSString *_codecName;
    long long _bytesRead;
    NSArray<NSNumber *> *_audioTrackIDs;
    NSArray<NSString *> *_audioTrackNames;
    BOOL _hasVideoOutput;
    long long _framesDecoded;
    BOOL _hardwareDecoded;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = [NSLock new];
        _frames = [NSMutableArray array];
        _videoStream = -1; _audioStream = -1;
        _seekRequest = -1; _audioSwitchRequest = -1;
        _rate = 1.0f;
        _audioTrackIDs = @[]; _audioTrackNames = @[];
        atomic_init(&_abort, false);
        atomic_init(&_playing, false);
        atomic_init(&_buffering, true);
        atomic_init(&_eof, false);
        // Memory pressure: drop queued frames at once.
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
- (long long)bytesRead { return _bytesRead; }
- (long long)framesDecoded { return _framesDecoded; }
- (BOOL)hardwareDecoded { return _hardwareDecoded; }
- (NSArray<NSNumber *> *)audioTrackIDs { return _audioTrackIDs; }
- (NSArray<NSString *> *)audioTrackNames { return _audioTrackNames; }

- (double)audioClock {
    if (!_hasAudioClock || !_node) return _pausedClock;
    AVAudioTime *t = _node.lastRenderTime;
    if (!t || !t.isSampleTimeValid) return _clockBasePTS;
    AVAudioTime *pt = [_node playerTimeForNodeTime:t];
    if (!pt) return _clockBasePTS;
    return _clockBasePTS + (double)pt.sampleTime / 48000.0;
}

- (double)currentTime {
    if (!atomic_load(&_playing)) return _pausedClock;
    double c = [self audioClock];
    return MAX(0, c);
}

static int PBVRInterrupt(void *opaque) {
    PBVRFFmpegPlayer *self = (__bridge PBVRFFmpegPlayer *)opaque;
    return atomic_load(&self->_abort) ? 1 : 0;
}

- (void)memoryWarning {
    [_lock lock];
    if (_frames.count > 1)
        [_frames removeObjectsInRange:
            NSMakeRange(0, _frames.count - 1)];
    [_lock unlock];
    NSLog(@"[PBVR] memory warning: frame queue trimmed");
}

/// Cap the panorama texture at 4096 wide (rPlayer-class
/// pipelines do not sample 8K textures on a phone GPU:
/// bandwidth + decoder pool pressure). Downscale via
/// VTPixelTransferSession into a pooled NV12 buffer;
/// 8192x4096 -> 4096x2048 quarters frame memory.
- (CVPixelBufferRef)downscaleIfNeeded:(CVPixelBufferRef)src {
    int w = (int)CVPixelBufferGetWidth(src);
    int h = (int)CVPixelBufferGetHeight(src);
    if (w <= 4096) return src;
    int tw = 4096, th = MAX(2, h * 4096 / w);
    if (!_transfer)
        VTPixelTransferSessionCreate(kCFAllocatorDefault,
                                     &_transfer);
    if (!_transfer) return src;
    if (!_scalePool || _scaleW != tw || _scaleH != th) {
        if (_scalePool) CFRelease(_scalePool);
        _scalePool = NULL; _scaleW = tw; _scaleH = th;
        NSDictionary *attrs = @{
            (id)kCVPixelBufferWidthKey: @(tw),
            (id)kCVPixelBufferHeightKey: @(th),
            (id)kCVPixelBufferPixelFormatTypeKey:
                @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
            (id)kCVPixelBufferMetalCompatibilityKey: @YES,
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        };
        CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL,
            (__bridge CFDictionaryRef)attrs, &_scalePool);
        NSLog(@"[PBVR] downscale %dx%d -> %dx%d", w, h, tw, th);
    }
    if (!_scalePool) return src;
    CVPixelBufferRef dst = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(
            kCFAllocatorDefault, _scalePool, &dst)
            != kCVReturnSuccess || !dst)
        return src;
    if (VTPixelTransferSessionTransferImage(
            _transfer, src, dst) != noErr) {
        CVPixelBufferRelease(dst);
        return src;
    }
    CVPixelBufferRelease(src);
    return dst;
}

- (void)loadURL:(NSURL *)url
        headers:(NSDictionary<NSString *, NSString *> *)headers
        startAt:(double)startAt {
    _pausedClock = startAt;
    _clockBasePTS = startAt;
    _started = YES;
    atomic_store(&_playing, true);
    NSString *path = url.isFileURL ? url.path : url.absoluteString;
    NSMutableString *headerStr = [NSMutableString string];
    [headers enumerateKeysAndObjectsUsingBlock:
        ^(NSString *k, NSString *v, BOOL *stop) {
            [headerStr appendFormat:@"%@: %@\r\n", k, v];
        }];
    NSString *ua = headers[@"User-Agent"] ?: headers[@"user-agent"];
    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        [self runDemux:path headers:headerStr userAgent:ua startAt:startAt];
    }];
    thread.name = @"pb-vr-ffmpeg";
    thread.qualityOfService = NSQualityOfServiceUserInitiated;
    [thread start];
}

- (void)fail:(NSString *)message {
    _errorText = message;
    atomic_store(&_buffering, false);
    NSLog(@"[PBVR] %@", message);
}

- (AVCodecContext *)openDecoder:(AVStream *)stream video:(BOOL)video {
    const AVCodec *codec = avcodec_find_decoder(stream->codecpar->codec_id);
    if (!codec) return NULL;
    AVCodecContext *ctx = avcodec_alloc_context3(codec);
    if (!ctx) return NULL;
    if (avcodec_parameters_to_context(ctx, stream->codecpar) < 0) {
        avcodec_free_context(&ctx); return NULL;
    }
    ctx->thread_count = video ? 2 : 0; // hw decode: frame threading only piles up 8K surfaces
    if (video) ctx->get_format = PBVRGetFormat;
    if (avcodec_open2(ctx, codec, NULL) < 0) {
        avcodec_free_context(&ctx); return NULL;
    }
    return ctx;
}

- (BOOL)setupAudio:(AVStream *)stream {
    _actx = [self openDecoder:stream video:NO];
    if (!_actx) return NO;
    AVChannelLayout outLayout = AV_CHANNEL_LAYOUT_STEREO;
    int ret = swr_alloc_set_opts2(&_swr, &outLayout, AV_SAMPLE_FMT_FLT,
        48000, &_actx->ch_layout, _actx->sample_fmt,
        _actx->sample_rate, 0, NULL);
    if (ret < 0 || swr_init(_swr) < 0) return NO;
    if (!_engine) {
        _engine = [AVAudioEngine new];
        _node = [AVAudioPlayerNode new];
        _pitch = [AVAudioUnitTimePitch new];
        _pitch.rate = _rate;
        _audioFormat = [[AVAudioFormat alloc]
            initWithCommonFormat:AVAudioPCMFormatFloat32
                      sampleRate:48000 channels:2 interleaved:NO];
        [_engine attachNode:_node];
        [_engine attachNode:_pitch];
        [_engine connect:_node to:_pitch format:_audioFormat];
        [_engine connect:_pitch to:_engine.mainMixerNode
                  format:_audioFormat];
        AVAudioSession *session = AVAudioSession.sharedInstance;
        [session setCategory:AVAudioSessionCategoryPlayback error:nil];
        [session setActive:YES error:nil];
    }
    NSError *err = nil;
    if (!_engine.isRunning && ![_engine startAndReturnError:&err]) {
        NSLog(@"[PBVR] audio engine start failed: %@", err);
        return NO;
    }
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
        AVDictionary *opts = NULL;
        if (attempt == 0 && headers.length)
            av_dict_set(&opts, "headers",
                        headers.UTF8String, 0);
        if (ua.length)
            av_dict_set(&opts, "user_agent",
                        ua.UTF8String, 0);
        av_dict_set(&opts, "reconnect", "1", 0);
        av_dict_set(&opts, "reconnect_streamed", "1", 0);
        av_dict_set(&opts, "reconnect_delay_max", "5", 0);
        av_dict_set(&opts, "rw_timeout", "15000000", 0);
        av_dict_set(&opts, "protocol_whitelist",
                    "file,http,https,tcp,tls,crypto,data", 0);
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
    if (avformat_find_stream_info(_fmt, NULL) < 0) {
        [self fail:@"VR管线读不到流信息，已回退原内核"];
        [self cleanupFFmpeg]; return;
    }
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
    AVRational fr = av_guess_frame_rate(_fmt, vs, NULL);
    _frameRate = fr.den ? (double)fr.num / fr.den : 0;
    const char *cn = avcodec_get_name(vs->codecpar->codec_id);
    _codecName = cn ? @(cn) : nil;
    if (_audioStream >= 0) {
        if (![self setupAudio:_fmt->streams[_audioStream]]) {
            _audioStream = -1; _hasAudioClock = NO;
        }
    }
    if (startAt > 1) [self doSeek:startAt];
    [self decodeLoop];
    [self cleanupFFmpeg];
}

- (void)doSeek:(double)seconds {
    if (!_fmt) return;
    int64_t ts = (int64_t)(seconds * AV_TIME_BASE);
    av_seek_frame(_fmt, -1, ts, AVSEEK_FLAG_BACKWARD);
    if (_vctx) avcodec_flush_buffers(_vctx);
    if (_actx) avcodec_flush_buffers(_actx);
    [_lock lock];
    [_frames removeAllObjects];
    _currentFrame = nil;
    _scheduledFrames = 0;
    [_lock unlock];
    [_node stop];
    _clockBasePTS = seconds;
    _pausedClock = seconds;
    atomic_store(&_eof, false);
    if (atomic_load(&_playing) && _node) [_node play];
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
        if (aswitch >= 0 && aswitch != _audioStream &&
            (unsigned)aswitch < _fmt->nb_streams) {
            if (_actx) avcodec_free_context(&_actx);
            if (_swr) swr_free(&_swr);
            _audioStream = [self setupAudio:_fmt->streams[aswitch]]
                ? aswitch : -1;
            seek = [self currentTime];
        }
        if (seek >= 0) { [self doSeek:seek]; nodePlaying = atomic_load(&_playing); }
        if (!atomic_load(&_playing)) {
            if (nodePlaying) { [_node pause]; nodePlaying = NO; }
            [NSThread sleepForTimeInterval:0.05];
            continue;
        }
        if (!nodePlaying && _node) { [_node play]; nodePlaying = YES; }
        // Backpressure: don't run minutes ahead of the clock.
        [_lock lock];
        NSUInteger queued = _frames.count;
        long long scheduled = _scheduledFrames;
        [_lock unlock];
        double ahead = _hasAudioClock
            ? (double)scheduled / 48000.0 -
              ([self audioClock] - _clockBasePTS) : 0;
        if (queued > 4 || ahead > 1.0) {
            [NSThread sleepForTimeInterval:0.01];
            continue;
        }
        int ret = av_read_frame(_fmt, pkt);
        if (ret < 0) {
            if (ret == AVERROR_EOF) {
                [self drainDecoder:_vctx frame:frame video:YES];
                atomic_store(&_eof, true);
                atomic_store(&_playing, false);
                _pausedClock = _duration;
            }
            av_packet_unref(pkt);
            [NSThread sleepForTimeInterval:0.1];
            if (atomic_load(&_eof)) {
                // Stay alive for a seek back from the end.
                [_lock lock]; BOOL pending = _seekRequest >= 0; [_lock unlock];
                if (!pending) continue;
            }
            continue;
        }
        _bytesRead += pkt->size;
        atomic_store(&_buffering, false);
        if (pkt->stream_index == _videoStream) {
            if (avcodec_send_packet(_vctx, pkt) >= 0) {
                while (avcodec_receive_frame(_vctx, frame) >= 0) {
                    [self handleVideoFrame:frame];
                    av_frame_unref(frame);
                }
            }
        } else if (pkt->stream_index == _audioStream && _actx) {
            if (avcodec_send_packet(_actx, pkt) >= 0) {
                while (avcodec_receive_frame(_actx, frame) >= 0) {
                    [self handleAudioFrame:frame];
                    av_frame_unref(frame);
                }
            }
        }
        av_packet_unref(pkt);
    }
    av_packet_free(&pkt);
    av_frame_free(&frame);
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
    return ts * av_q2d(_fmt->streams[index]->time_base);
}

- (void)handleVideoFrame:(AVFrame *)frame {
    double pts = [self ptsOf:frame stream:_videoStream];
    CVPixelBufferRef buffer = NULL;
    _framesDecoded++;
    if (frame->format == AV_PIX_FMT_VIDEOTOOLBOX && frame->data[3]) {
        _hardwareDecoded = YES;
        // Zero-copy: the decoder's NV12 IOSurface as-is.
        buffer = (CVPixelBufferRef)frame->data[3];
        CVPixelBufferRetain(buffer);
    } else {
        buffer = [self packNV12:frame];
        if (!buffer) return;
    }
    buffer = [self downscaleIfNeeded:buffer];
    PBVRFrameBox *box = [PBVRFrameBox new];
    box.pts = pts; box.buffer = buffer;
    [_lock lock];
    [_frames addObject:box];
    // Byte-capped queue (~96MB): drop oldest first.
    // The old 12-frame cap at 8192x4096 meant ~600MB
    // of queued IOSurfaces -> jetsam after ~15s.
    while (_frames.count > 1) {
        long long bytes = 0;
        for (PBVRFrameBox *f in _frames)
            bytes += (long long)CVPixelBufferGetWidth(f.buffer)
                   * CVPixelBufferGetHeight(f.buffer) * 3 / 2;
        if (bytes <= 96LL * 1024 * 1024) break;
        [_frames removeObjectAtIndex:0];
    }
    [_lock unlock];
    _hasVideoOutput = YES;
    _videoWidth = frame->width;
    _videoHeight = frame->height;
}

/// Software-decode path only: pack YUV420P/NV12 planes into
/// an NV12 pixel buffer (the shader's native input).
- (CVPixelBufferRef)packNV12:(AVFrame *)frame {
    int w = frame->width, h = frame->height;
    if (w <= 0 || h <= 0) return NULL;
    NSDictionary *attrs = @{
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    CVPixelBufferRef buffer = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, w, h,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            (__bridge CFDictionaryRef)attrs, &buffer) != kCVReturnSuccess)
        return NULL;
    CVPixelBufferLockBaseAddress(buffer, 0);
    uint8_t *yDst = CVPixelBufferGetBaseAddressOfPlane(buffer, 0);
    size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0);
    for (int row = 0; row < h; row++)
        memcpy(yDst + row * yStride,
               frame->data[0] + row * frame->linesize[0], w);
    uint8_t *uvDst = CVPixelBufferGetBaseAddressOfPlane(buffer, 1);
    size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1);
    if (frame->format == AV_PIX_FMT_NV12) {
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

- (void)handleAudioFrame:(AVFrame *)frame {
    if (!_swr || !_node) return;
    int outSamples = (int)av_rescale_rnd(
        swr_get_delay(_swr, _actx->sample_rate) + frame->nb_samples,
        48000, _actx->sample_rate, AV_ROUND_UP);
    AVAudioPCMBuffer *pcm = [[AVAudioPCMBuffer alloc]
        initWithPCMFormat:_audioFormat frameCapacity:outSamples];
    uint8_t *out[2] = { (uint8_t *)pcm.floatChannelData[0],
                        (uint8_t *)pcm.floatChannelData[1] };
    int got = swr_convert(_swr, out, outSamples,
                          (const uint8_t **)frame->data,
                          frame->nb_samples);
    if (got <= 0) return;
    pcm.frameLength = got;
    [_lock lock]; _scheduledFrames += got; [_lock unlock];
    [_node scheduleBuffer:pcm completionHandler:nil];
}

- (CVPixelBufferRef)nextPanoramaFrame {
    double clock = [self currentTime];
    [_lock lock];
    // Advance to the latest frame due at the audio clock;
    // drop everything older (late frames are worse than
    // skipped frames for panorama smoothness).
    while (_frames.count &&
           _frames.firstObject.pts <= clock + 0.04) {
        _currentFrame = _frames.firstObject;
        [_frames removeObjectAtIndex:0];
    }
    if (!_currentFrame && _frames.count) {
        // Nothing due yet (start/seek): show the first frame
        // rather than a transparent layer.
        _currentFrame = _frames.firstObject;
        [_frames removeObjectAtIndex:0];
    }
    CVPixelBufferRef buffer = _currentFrame.buffer;
    if (buffer) CVPixelBufferRetain(buffer);
    [_lock unlock];
    return buffer;
}

- (void)play {
    atomic_store(&_playing, true);
    atomic_store(&_eof, false);
}
- (void)pause {
    _pausedClock = [self currentTime];
    atomic_store(&_playing, false);
}
- (void)seekTo:(double)seconds {
    [_lock lock]; _seekRequest = MAX(0, seconds); [_lock unlock];
    _pausedClock = MAX(0, seconds);
}
- (void)setRate:(float)rate {
    _rate = rate;
    if (_pitch) _pitch.rate = rate;
}
- (void)selectAudioTrack:(int)streamIndex {
    [_lock lock]; _audioSwitchRequest = streamIndex; [_lock unlock];
}

- (void)cleanupFFmpeg {
    if (_vctx) avcodec_free_context(&_vctx);
    if (_actx) avcodec_free_context(&_actx);
    if (_swr) swr_free(&_swr);
    if (_fmt) avformat_close_input(&_fmt);
}

- (void)teardown {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    if (_transfer) { CFRelease(_transfer); _transfer = NULL; }
    if (_scalePool) { CFRelease(_scalePool); _scalePool = NULL; }
    atomic_store(&_abort, true);
    atomic_store(&_playing, false);
    [_node stop];
    [_engine stop];
    [_lock lock];
    [_frames removeAllObjects];
    _currentFrame = nil;
    [_lock unlock];
}

@end
