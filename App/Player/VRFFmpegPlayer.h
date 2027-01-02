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
/// fallback tiers. Presentation fps (60 for >40fps
/// sources, 30 otherwise, 20 when hot) drives
/// post-decode thinning: a 59fps source is not
/// queued/shown in full for a 30fps tier. Until the
/// Metal view binds and reports a tier the default
/// is 60, so the incoming pipeline (created before
/// the panorama view swaps to it) does not thin a
/// 59.94fps source to 30 during startup. Decoder
/// skip_frame (AVDISCARD_NONREF) is the sync
/// catch-up: when decode throughput is below the
/// source rate (8K59.94 P010 decodes ~24/s on
/// A15-class hardware), decoding every frame plays
/// the picture in slow motion behind the audio
/// clock; skipping non-reference pictures before
/// VT submission is the only way the kept frames'
/// PTS can advance in realtime. See decodeLoop /
/// shouldSkipNonRefWithLag:.
///
/// Why the audio node is paused (master clock
/// frozen). Reasons are independent bits, not one
/// shared flag: the clock-freeze breaker must
/// never "repair" an intentional pre-output /
/// video-lag freeze (it restarted the node at
/// 2.5s and fell back to wall clock at 4s, so a
/// 3840 local file's clock ran away to
/// audioAhead=7.13s at t=0 while decode managed
/// 8 frames and dropped 92 — 1.8.247 log), and
/// each reason releases on its own condition.
typedef NS_OPTIONS(NSInteger, PBVRAudioHoldReason) {
    PBVRAudioHoldReasonNone = 0,
    /// PCM cushion below the prebuffer threshold.
    PBVRAudioHoldReasonPrebuffer = 1 << 0,
    /// Cushion ready but no frame vended yet:
    /// hold the clock at the start PTS until the
    /// first frame lands (4s timeout escape).
    PBVRAudioHoldReasonPreOutput = 1 << 1,
    /// Decode frontier trailing the clock faster
    /// than decode can close: freeze until the
    /// frontier catches up (4s escape + cooldown).
    PBVRAudioHoldReasonVideoLag = 1 << 2,
};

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
@property (nonatomic, readonly) long long packetsRead;
/// Open/probe/seek/decode stage + counters, for the
/// exportable app log. The [PBVR] NSLogs never reach
/// the exported log, so a pre-first-frame stall used
/// to report only "timeout no frame" with no stage
/// (2026-12-30 log: load https startAt=5s/24s, then
/// 25s of silence). KSPlayer/rPlayer track the same
/// split as openTime/findTime/readyTime.
@property (nonatomic, readonly) NSString *diagnosticText;
@property (nonatomic, readonly) long long framesDecoded;
/// Frames thinned away before enqueue (presentation-tier
/// thinning + queue overflow), for diagnostics.
@property (nonatomic, readonly) long long framesDropped;
@property (nonatomic, readonly) BOOL hardwareDecoded;
/// Current presentation tier fps (default 60 until
/// the Metal view reports source/thermal tier).
@property (nonatomic, readonly) int presentFPS;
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
/// Seconds of audio already scheduled ahead of the
/// audio clock (the cushion against decode/network
/// jitter; ~0.25s here was the VR音频卡顿 while the
/// picture repeated its last frame and looked fine).
/// Accounting is scheduled-end-PTS minus clock,
/// where the end PTS covers node-scheduled PCM,
/// deferred PCM and the coalescing pending buffer
/// (silence included) — never cumulative scheduled
/// frames minus a re-anchored clock base, which
/// drifted虚高/negative whenever the base moved.
@property (nonatomic, readonly) double audioAheadSeconds;
/// Compressed video packets queued between demux
/// and the video decode thread, in bytes.
@property (nonatomic, readonly) long long videoPacketQueueBytes;
/// Times scheduled audio ran dry mid-playback and
/// the node was held to rebuild a cushion (the
/// audible 卡顿 count, for the device log).
@property (nonatomic, readonly) long long audioUnderruns;
/// PTS of the frame currently vended for display,
/// -1 = none. currentTime - this is the real A/V
/// sync error (audioAheadSeconds is only the PCM
/// cushion, not a sync measure).
@property (nonatomic, readonly) double currentFramePTS;
/// Decoder non-reference skipping is active
/// (sync catch-up / tier below source rate).
@property (nonatomic, readonly) BOOL catchupSkipActive;
/// Decoded frames queued for presentation.
@property (nonatomic, readonly) long long queuedFrameCount;
/// Bounded-lag resync events (enter + keyframe
/// accept). VRBackend drains these into AppLog so
/// they reach the exported log; [PBVR] NSLog does
/// not.
@property (nonatomic, readonly) long long resyncCount;
@property (nonatomic, readonly, nullable)
    NSString *lastResyncEvent;
/// Clock-freeze circuit-breaker events (node
/// restart / wall-clock fallback). VRBackend
/// drains these into AppLog like resync events;
/// [PBVR] NSLog alone never reaches the export.
@property (nonatomic, readonly) long long clockFreezeCount;
@property (nonatomic, readonly, nullable)
    NSString *lastClockFreezeEvent;
/// Seek lifecycle events (request consumed,
/// av_seek_frame ret/duration, landing packet,
/// first post-seek frame, discard abandon).
/// Drained into AppLog: [PBVR] NSLog alone never
/// reached the export, so a seek freeze log
/// showed first frame then relaunch with no
/// seek line at all (1.8.264).
@property (nonatomic, readonly) long long seekEventCount;
@property (nonatomic, readonly, nullable)
    NSString *lastSeekEvent;
/// Seek watchdog fired from the presenter: no
/// new frame vended for seconds after a drag.
/// Fails the pipeline so PlayerEngine falls
/// back to the original kernel instead of
/// leaving a frozen picture until jetsam/kill.
- (void)failSeekStall;
/// Audio-clock rate correction (1.0 = none, floor
/// 0.94): when stable frame-dropping decode still
/// trails the audio clock by >~0.3s, the audio
/// tempo eases down a few percent (pitch kept by
/// the time-pitch unit) so the picture catches up
/// instead of the lag growing into a resync jump.
/// mpv-style audio-sync correction; never >1.
@property (nonatomic, readonly) double clockCorrection;

- (void)loadURL:(NSURL *)url
        headers:(NSDictionary<NSString *, NSString *> *)headers
        startAt:(double)startAt;
- (void)play;
- (void)pause;
- (void)seekTo:(double)seconds;
- (void)setRate:(float)rate;
- (void)selectAudioTrack:(int)streamIndex;
/// Presentation tier from the Metal view (60 for
/// >40fps sources, 30 otherwise/serious thermal,
/// 20 only at critical thermal).
/// Post-decode thinning follows it, so queue/GPU
/// work matches what is shown.
- (void)setPresentationFPS:(int)fps;
/// User quality tier source cap: 0 = full source
/// width (bypasses budget estimate; memory-warning
/// and thermal safety caps still apply), >0 = cap.
/// -1 = no user choice (budget estimate decides).
- (void)setUserScaleCapWidth:(int)width;
/// Auto-downgrade one width tier (0 -> 4096 ->
/// 3072) after sustained decode below the tier
/// with sync lag (two consecutive windows, decided
/// by VRBackend). Returns the new effective cap.
- (int)applyAutoDowngrade;

/// Pure policy helpers (unit-tested off device).
/// NV12 resident estimate: width*height*1.5*frames.
+ (long long)residentBytesWithWidth:(int)width
                             height:(int)height
                             frames:(int)frames;
/// Depth-aware resident estimate. bytesPerPixelX2
/// is 3 for NV12 (1.5B/px), 6 for P010 (3B/px):
/// estimating a P010 frame with the NV12 formula
/// halved the resident figure (8K: 144MiB logged
/// for what is really 288MiB at 3 frames).
+ (long long)residentBytesWithWidth:(int)width
                             height:(int)height
                             frames:(int)frames
                   bytesPerPixelX2:(int)bytesPerPixelX2;
/// Width cap tier for a memory budget: 0 when the full
/// frame fits, else the widest of 4096/3072/2048 that does.
+ (int)scaleCapWithWidth:(int)width
                  height:(int)height
             budgetBytes:(long long)budgetBytes;
/// Depth/resident-aware width cap: residentFrames
/// is the real queue+current count (2 for large
/// frames, whose queue cap is 1; 3 otherwise).
+ (int)scaleCapWithWidth:(int)width
                  height:(int)height
             budgetBytes:(long long)budgetBytes
        bytesPerPixelX2:(int)bytesPerPixelX2
          residentFrames:(int)residentFrames;
/// Memory-warning cap escalation (one tier per warning
/// burst; caller enforces the cooldown): 0->4096->3072
/// ->2048 floor. Sources already <=2048 wide: unchanged.
+ (int)memoryCapAfterWarningCurrent:(int)current
                        videoWidth:(int)videoWidth;
/// Quiet-period recovery step: 2048->3072->4096->0.
+ (int)memoryCapAfterRecovery:(int)current;
/// Hard demux bound: content position may not run more
/// than 2.5s past the presentation clock, regardless of
/// video-queue state (bounds scheduled-audio growth).
+ (BOOL)shouldBackpressureDemuxPTS:(double)demuxPTS
                             clock:(double)clock;
/// Same bound, but never before the first frame is
/// out: pre-output backpressure deadlocks when the
/// clock is frozen (no audio scheduled yet) or the
/// seek landed behind the clock — demux sleeps
/// waiting for a clock that only demux can advance,
/// and the switch times out with no frame. KSPlayer
/// demuxes into expanding packet queues on its own
/// thread; presentation never gates first frame.
/// The exemption is ONLY for this PTS-vs-clock
/// bound: scheduled-audio and packet-queue bounds
/// apply pre-output too (see below), or a local
/// file demuxes ~20s / 64MiB before the first 8K
/// frame lands (2026-12-31 log: audioAhead=19.52s,
/// pktQueue=63MB, t stuck at 0, decoded=0).
+ (BOOL)shouldBackpressureDemuxPTS:(double)demuxPTS
                             clock:(double)clock
                    hasVideoOutput:(BOOL)hasVideoOutput;
/// Pre-output content-span bound, single
/// condition: before the first frame, demux may
/// not run more than 2.5 content seconds past
/// the first packet of this load/seek. The old
/// form also required >8MiB of queued video
/// packets, which a local 3840 file only reached
/// after demux had already raced seconds ahead
/// of a frozen t=0 clock (1.8.247 log). The one
/// escape is the pre-output hold timeout: a
/// sparse head (audio only for >2.5s, no video
/// packet yet) must keep demuxing to reach the
/// first video packet once the hold has timed
/// out and the clock is running again.
+ (BOOL)shouldBackpressurePreOutputWithDemuxPTS:(double)demuxPTS
                                     anchorPTS:(double)anchorPTS
                                hasVideoOutput:(BOOL)hasVideoOutput
                                   holdEscaped:(BOOL)holdEscaped;
/// Container start_time offset: stream PTS are
/// absolute (TS/HLS often start at 3600s+), while
/// startAt/clock/UI positions are relative. Every
/// PTS the pipeline compares against the clock must
/// be normalised by this offset first.
+ (double)normalizedPTS:(double)pts offset:(double)offset;
/// Compressed-packet-queue bound between the demux
/// thread and the video decode thread: pace demux
/// only when the queue is byte-heavy AND audio
/// already has a >0.5s cushion. Pacing demux on the
/// presentation frame queue (the old single-thread
/// design) capped scheduled audio at ~0.25s, so any
/// 8K decode burst or network jitter underran the
/// audio node while video repeated its last frame.
+ (BOOL)shouldBackpressurePacketQueueBytes:(long long)bytes
                               audioAhead:(double)audioAhead;
/// Seek-landing verdict for the first packet after
/// a startAt seek: 0 = landed near target, 1 =
/// landed far behind, retry the seek once (range
/// request may succeed warm / on a persistent
/// connection), 2 = still far behind, rebase the
/// clock to the landing PTS instead of lag-dropping
/// every frame until content catches the clock in
/// realtime (startAt=24s then needs ~24s to vend a
/// frame — the 25s timeout in the 2026-12-30 log).
+ (int)seekLandingActionForPTS:(double)pts
                        target:(double)target
                       retries:(int)retries;
/// Late-frame verdict: drop a frame >0.35s behind
/// the clock only when something fresher is already
/// queued or on screen. The old 1.2s threshold
/// baked in up to 1.2s of lip-sync error: at
/// 8K59.94 decoding ~24/s every frame arrived
/// 0.6-1.2s late, nothing was ever dropped
/// (dropped少 in the 1.8.236 log) and the user saw
/// audio ahead of a slow-motion picture. 0.35s is
/// still ~10 frames at the 30 tier, far above
/// jitter. Dropping unconditionally death-spirals
/// when decode is below realtime and nothing
/// fresher exists (present = 0.5s heartbeat = 2fps,
/// 1.8.214 log), so the newest late frame is kept
/// when the queue is empty and the current frame
/// is staler — catch-up then comes from decoder
/// non-reference skipping, not from dropping
/// frames already paid for.
+ (BOOL)shouldDropLateFrameWithLag:(double)lag
                       queuedCount:(long long)queuedCount
                        currentPTS:(double)currentPTS
                             clock:(double)clock
                        hasCurrent:(BOOL)hasCurrent;
/// Decoder non-reference skip policy (hysteresis).
/// Skip while the presentation tier is well below
/// the source rate (30 tier on 59.94: decoding the
/// thinned-away half in full is what capped kept
/// throughput at ~24/s) or while frames arrive
/// >0.12s behind the audio clock (decode below
/// realtime at the 60 tier). Release only once
/// frames arrive 0.3s ahead of the clock
/// (lag < -0.3, 1.8.240 hysteresis) and the tier
/// can show the full source rate, so
/// the toggle cannot flap per frame. Non-reference
/// pictures are by definition unreferenced, so
/// skipping them cannot corrupt the prediction
/// chain; reference frames always decode.
+ (BOOL)shouldSkipNonRefWithLag:(double)lag
                     presentFPS:(double)presentFPS
                      sourceFPS:(double)sourceFPS
               currentlySkipping:(BOOL)skipping;
/// Presentation thinning: drop a decoded frame that lands
/// well inside the previous kept frame's display interval.
+ (BOOL)shouldDropFrameWithPTS:(double)pts
                 lastKeptPTS:(double)lastKeptPTS
                  presentFPS:(double)presentFPS
                        rate:(double)rate;
/// Audio-ahead accounting: end PTS of everything
/// scheduled/pending (silence included) minus the
/// clock. No scheduled audio yet reads 0, not a
/// cumulative-frame count against a clock base
/// that re-anchoring (engine restart, seek
/// landing, first-frame anchor) can move under
/// the count and make the cushion虚高 or negative.
+ (double)audioAheadWithScheduledEndPTS:(double)endPTS
                                  clock:(double)clock
                        hasScheduledEnd:(BOOL)hasEnd;
/// Hard cap on PCM handed to the player node,
/// enforced in the scheduling path itself
/// (deferred queue drain), not only at the demux
/// loop head: one packet can emit many audio
/// frames and gap-silence insertion schedules
/// without passing the loop head, which is how
/// ahead reached 7.13s under a nominal 2s bound.
/// A single chunk larger than the cap may still
/// schedule into a dry queue, or it would defer
/// forever.
+ (double)maxScheduledAudioAheadSeconds;
+ (BOOL)shouldScheduleAudioWithNodeAhead:(double)nodeAhead
                           chunkDuration:(double)chunkDuration;
/// Prebuffer/rebuffer gate (hysteresis): hold the
/// player node paused until ~0.75 content-seconds
/// of PCM are scheduled, and re-hold when the
/// cushion drains to ~0.05s. AVAudioPlayerNode's
/// timeline keeps advancing through silence when
/// its queue underruns, so playing into an empty
/// queue both gaps the audio and permanently
/// offsets the master clock from the audio
/// content. Holding freezes playerTime while
/// demux rebuilds the cushion. Never hold at
/// demux EOF (play the tail out). Demux running
/// >2s past the clock no longer releases the
/// gate by itself — a local file demuxes that
/// far in milliseconds, so the escape was虚设
/// exactly where the clock needed holding; it
/// only escapes a sustained hold (>=1.5s) whose
/// demuxed window extends >1.5s past the
/// scheduled audio end (silent stretch / audio
/// track ended: no cushion can form, freezing
/// would deadlock).
+ (BOOL)shouldHoldPrebufferWithAhead:(double)audioAhead
                             holding:(BOOL)holding
                                 eof:(BOOL)eof
                          demuxAhead:(double)demuxAhead
                         heldSeconds:(double)heldSeconds
                                rate:(double)rate;
/// Adaptive cushion: releaseSeconds is the
/// content-seconds cushion required to release
/// (0.35 base; escalates after underrun
/// re-holds — see prebufferReleaseSeconds...).
/// A fixed 0.35 release under https starvation
/// flapped hold/release every ~0.3s (1.8.293
/// log: underruns 29->143, present 5-8fps,
/// clock frozen while frames vend-ahead):
/// each release drained the thin cushion and
/// re-froze the master clock — 一抽一抽.
+ (BOOL)shouldHoldPrebufferWithAhead:(double)audioAhead
                             holding:(BOOL)holding
                                 eof:(BOOL)eof
                          demuxAhead:(double)demuxAhead
                         heldSeconds:(double)heldSeconds
                                rate:(double)rate
                      releaseSeconds:(double)releaseSeconds;
/// Cushion required after N consecutive underrun
/// re-holds: 0.35 base (fast seek landing),
/// +0.35 per underrun, capped 1.4s. Caller
/// resets the streak on seek and after 20s
/// without a re-hold.
+ (double)prebufferReleaseSecondsAfterUnderruns:
    (long long)underruns;
/// Pre-output gate: once the cushion is ready
/// but no frame has vended yet, keep the clock
/// frozen at the start PTS so decode gets a
/// head start instead of chasing a running
/// clock (the old video-lag hold was gated on
/// hasVideoOutput, so before the first frame
/// nothing froze the clock at all). Releases on
/// the first frame, at EOF, or after a 4s
/// timeout escape (latched by the caller) so a
/// dead/slow first frame cannot freeze playback
/// forever. Below the cushion threshold the
/// prebuffer reason owns the hold and this
/// reason's timer has not started.
+ (BOOL)shouldHoldPreOutputWithHasVideoOutput:(BOOL)hasVideoOutput
                                   audioAhead:(double)audioAhead
                                  heldSeconds:(double)heldSeconds
                                      escaped:(BOOL)escaped
                                          eof:(BOOL)eof
                                         rate:(double)rate;
/// Video-lag gate: freeze the clock while the
/// decode frontier trails it and decode PTS
/// progress (content seconds per wall second)
/// cannot close the gap at the playback rate.
/// Triggering on displayed-frame lag alone
/// never fired under vend-ahead (the jumped-to
/// frame pins syncLag near 0 while the frontier
/// still trails), so the frontier is primary
/// and display lag is only a fallback / release
/// check. Enter at frontier lag >0.35s with
/// decode rate <0.85x playback, or >1.0s
/// regardless of rate; release at lag <=0.15s,
/// or <=0.5s once decode runs at/above playback
/// rate, or after a 4s escape (caller adds a
/// cooldown so escape does not flap).
+ (BOOL)shouldHoldForVideoLagWithFrontierLag:(double)frontierLag
                                 hasFrontier:(BOOL)hasFrontier
                                  displayLag:(double)displayLag
                                  hasDisplay:(BOOL)hasDisplay
                                  decodeRate:(double)decodeRate
                               hasDecodeRate:(BOOL)hasDecodeRate
                                playbackRate:(double)playbackRate
                                     holding:(BOOL)holding
                                         eof:(BOOL)eof
                                 heldSeconds:(double)heldSeconds;
/// Master-clock base anchored on the first audio
/// frame after load/seek: that frame's PTS minus the
/// PCM already scheduled ahead of it. Anchoring on
/// the seek target instead assumed the first audio
/// sample sat exactly on target; a backward seek
/// lands on an earlier keyframe/audio packet, so
/// clock and content were offset by the landing gap.
+ (double)audioClockBaseForFramePTS:(double)pts
                    scheduledFrames:(long long)frames;
/// Same anchor with an explicit PCM frame rate
/// (scheduledFrames are resampler-output frames).
+ (double)audioClockBaseForFramePTS:(double)pts
                    scheduledFrames:(long long)frames
                         sampleRate:(double)sampleRate;
/// Node-timeline seconds: sampleTime divided by
/// the AVAudioTime's own sampleRate, never a
/// hardcoded 48000 — on a 44.1k route (Bluetooth)
/// the hardcoded divisor skewed the master clock
/// by 48/44.1 (8.8%). Non-positive rate falls
/// back to the 48k PCM rate.
+ (double)secondsForSampleTime:(long long)sampleTime
                    sampleRate:(double)sampleRate;
/// Clock base after an engine config-change
/// restart: re-anchor so base + node seconds
/// still equals the clock captured before the
/// restart, whatever the node timeline did
/// across the stop/start (reset or jump).
+ (double)reanchoredClockBaseForClock:(double)clock
                           sampleTime:(long long)sampleTime
                           sampleRate:(double)sampleRate;
/// Bounded-lag resync verdict. The old trigger
/// (decode-frontier DTS >0.8s behind the clock)
/// sat inside this pipeline's normal operating
/// envelope: 8192x4096 P010 59.94 at tier30 with
/// skip_nonref presents a stable 27-30fps while
/// displayed-frame lag idles at 0.5-0.8s (DTS lag
/// ~0.83s incl. B-frame reorder), so jitter alone
/// crossed 0.8, packets discarded to a keyframe
/// 1.2-2.0s AHEAD of the clock, and presentation
/// froze waiting for that future PTS (present
/// 28 -> 2fps, dropped +131 in one window,
/// 2026-12-31 log) — a self-exciting periodic
/// freeze, GOP-phase-locked because each resync
/// lands on a keyframe and the small decode
/// deficit re-accumulates deterministically.
/// Resync is now a last resort for unbounded
/// desync only: frontier PTS lag >1.6s sustained
/// >=1s, >=12s since the last resync (cooldown);
/// lag >4s bypasses the cooldown after 0.25s
/// sustained. Stable降帧 lag is absorbed by
/// clockCorrection instead of a jump.
+ (BOOL)shouldResyncWithFrontierLag:(double)lag
                   sustainedSeconds:(double)sustained
            secondsSinceLastResync:(double)since;
/// One 1Hz step of the audio-clock correction
/// controller toward its lag target: target
/// 1 - min(0.06, max(0, lag-0.25)*0.10) (lag
/// 0.55s -> 0.97, lag >=0.85s -> 0.94 floor,
/// lag <=0.25s -> 1.0), moving at most 0.004
/// per step so the tempo change is inaudible.
/// Never speeds audio up past the user rate.
+ (double)clockCorrectionForLag:(double)lag
              currentCorrection:(double)current;
/// Vend-ahead verdict: after a resync jump the
/// accepted keyframe (and the frames after it)
/// can sit 1-2s ahead of the audio clock.
/// Waiting for their PTS froze the picture for
/// seconds (the周期卡); vending them on arrival
/// keeps 24-30 new frames/s with the picture
/// temporarily ahead, shrinking as the clock
/// catches up. Enter ahead mode on a resync
/// jump, or whenever the on-screen frame is
/// >0.5s stale and only a future frame is
/// queued. A stale picture overrides the old 3s
/// sanity cap: seek/race landings queued a frame
/// ~10s ahead (2026-12-31 log syncLag=-10.69s,
/// queued=1, decoded=0 for whole windows) and
/// the cap + decode pacing then deadlocked
/// presentation until the clock crawled to that
/// PTS. Demux bounds (2.5s / audioAhead) stop
/// the frontier running further, so vending the
/// queued frame lets the clock catch up while
/// the picture moves. A fresh picture still
/// waits for a future frame's PTS.
+ (BOOL)shouldVendAheadWithQueuedPTS:(double)queuedPTS
                               clock:(double)clock
                          currentPTS:(double)currentPTS
                          hasCurrent:(BOOL)hasCurrent
                           aheadMode:(BOOL)aheadMode;
/// Leave ahead mode once the clock has caught
/// up to the picture (vended lag >= -0.10s);
/// normal due-frame vending resumes.
+ (BOOL)shouldExitAheadModeWithLag:(double)lag;
/// How far past the clock decode may run:
/// 0.25s normally, 3.0s in ahead mode (the
/// 0.25s bound paused decode behind a future
/// keyframe and re-froze the picture). The
/// 2-frame queue cap still bounds memory.
+ (double)decodeAheadToleranceWithAheadMode:(BOOL)aheadMode;
/// Clock-freeze circuit breaker verdict:
/// 0 = none, 1 = restart node/engine,
/// 2 = wall-clock fallback (rebased at the
/// frozen PTS). An intentional freeze
/// (pre-output / video-lag hold) NEVER breaks:
/// restarting the node at 2.5s and falling back
/// to wall clock at 4s is what打掉 the deliberate
/// clock hold and let audio run away from a
/// collapsing decode. Prebuffer-only freeze:
/// break only when content is demuxed past the
/// clock yet no cushion formed (dead audio
/// path, not network starvation — demux not
/// ahead never breaks). No hold at all: the
/// node should be playing, so a frozen clock
/// is a dead node — restart at 1.5s, fall back
/// at 3s (the old >5s fallback left a t=0-frozen
/// clock pacing decode to a halt at ~1GB
/// footprint until jetsam).
+ (int)clockFreezeActionWithFrozenSeconds:(double)frozen
                              holdReasons:(PBVRAudioHoldReason)reasons
                               demuxAhead:(double)demuxAhead
                            hasAudioClock:(BOOL)hasAudioClock
                                  playing:(BOOL)playing;
/// Forward-seek frame discard: after a forward
/// seek the demux lands on an earlier keyframe;
/// decoded frames before the target are decode-
/// and-discard (reference chain intact) instead
/// of being shown as fast-forward old content
/// while audio already sits at the target.
/// 80ms tolerance keeps the frame straddling
/// the target. target <= 0 = no discard armed.
+ (BOOL)shouldDiscardPreSeekFrameWithPTS:(double)pts
                                  target:(double)target;
/// Discard wall-clock cap (0.8s): past it the
/// exact seek landing is abandoned and the
/// latest decoded frame shows, so a long-GOP
/// forward drag cannot freeze the pipeline.
+ (BOOL)shouldAbandonSeekDiscardArmedAt:(double)armedAt
                                    now:(double)now;
/// Latest frame due at the audio clock (NV12, IOSurface when
/// hardware decoded). Main thread, non-blocking.
- (nullable CVPixelBufferRef)nextPanoramaFrame CF_RETURNS_RETAINED;
- (void)teardown;

@end

NS_ASSUME_NONNULL_END
