#import "LibtorrentBridge.h"

#include <algorithm>
#include <cctype>
#include <atomic>
#include <chrono>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <map>
#include <set>
#include <ctime>
#include <vector>

#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/error_code.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/peer_info.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/session_params.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/torrent_flags.hpp>
#include <libtorrent/download_priority.hpp>
#include <libtorrent/file_storage.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/version.hpp>

namespace lt = libtorrent;

namespace {

NSError *BridgeError(NSString *message, NSInteger code = 1) {
    return [NSError errorWithDomain:@"PlayBoxPlus.LibtorrentBridge"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

NSError *BridgeErrorFromCode(lt::error_code const &ec) {
    NSString *message = [NSString stringWithUTF8String:ec.message().c_str()];
    return BridgeError(message ?: @"libtorrent error", ec.value());
}

NSString *HumanizeError(std::string const &raw) {
    std::string lower = raw;
    std::transform(lower.begin(), lower.end(), lower.begin(),
                   [](unsigned char c) { return std::tolower(c); });
    auto has = [&](const char *needle) {
        return lower.find(needle) != std::string::npos;
    };
    NSString *suffix = [NSString stringWithUTF8String:raw.c_str()] ?: @"";
    if (has("timed out") || has("timeout"))
        return [NSString stringWithFormat:@"连接超时（网络可能挡住了 UDP 或目标不可达）：%@", suffix];
    if (has("connection refused"))
        return [NSString stringWithFormat:@"对方拒绝连接：%@", suffix];
    if (has("host not found") || has("name resolution") || has("no such host")
        || has("nodename nor servname"))
        return [NSString stringWithFormat:@"域名解析失败（DNS 可能被挡）：%@", suffix];
    if (has("network is unreachable") || has("no route to host"))
        return [NSString stringWithFormat:@"网络不可达：%@", suffix];
    if (has("permission denied") || has("operation not permitted"))
        return [NSString stringWithFormat:@"被系统拒绝（检查无线数据/本地网络权限）：%@", suffix];
    if (has("ssl") || has("tls") || has("certificate"))
        return [NSString stringWithFormat:@"TLS 握手失败（可能被代理/VPN 拦截）：%@", suffix];
    if (has("connection reset") || has("broken pipe"))
        return [NSString stringWithFormat:@"连接被重置：%@", suffix];
    return suffix.length ? suffix : @"未知错误";
}

int64_t NowEpoch() { return (int64_t)std::time(nullptr); }

NSDictionary *MetadataDict(NSString *taskID,
                           std::shared_ptr<const lt::torrent_info> const &ti) {
    lt::file_storage const &files = ti->layout();
    NSMutableArray *fileList = [NSMutableArray array];
    for (lt::file_index_t i{0}; i < lt::file_index_t{files.num_files()}; ++i) {
        if (files.pad_file_at(i)) continue;
        [fileList addObject:@{
            @"index" : @((int)i),
            @"path" : [NSString stringWithUTF8String:files.file_path(i).c_str()] ?: @"",
            @"length" : @(files.file_size(i)),
        }];
    }
    return @{
        @"taskID" : taskID,
        @"name" : [NSString stringWithUTF8String:ti->name().c_str()] ?: @"",
        @"totalSize" : @(ti->total_size()),
        @"files" : fileList,
    };
}

// Piece range [first, last] covering a byte range inside one file.
bool PieceRangeForFileRange(std::shared_ptr<const lt::torrent_info> const &ti,
                            lt::file_index_t fileIndex,
                            std::int64_t offset, std::int64_t length,
                            lt::piece_index_t &first,
                            lt::piece_index_t &last) {
    std::int64_t const fileSize = ti->layout().file_size(fileIndex);
    if (fileSize <= 0 || offset >= fileSize) return false;
    std::int64_t const begin = std::max<std::int64_t>(0, offset);
    std::int64_t const end =
        std::min(fileSize - 1, begin + std::max<std::int64_t>(1, length) - 1);
    first = ti->map_file(fileIndex, begin, 1).piece;
    last = ti->map_file(fileIndex, end, 1).piece;
    return true;
}

// Session settings for the two network profiles (v1.3).
//
// Normal profile — tuned for one iPhone downloading a few tasks:
// the old profile allowed 500 connections / 100 active downloads
// with no upload cap, which mostly bought heat, memory pressure
// and a saturated uplink (ACKs queue behind uploads and download
// speed collapses). What actually limits speed on a phone is how
// fast we cycle through candidate peers and how deep the request
// pipeline is, so those go up while raw connection count comes
// down to a level iOS sustains in the foreground.
//
// VPN profile — under an iOS system VPN, UDP (UDP trackers, DHT,
// uTP) is commonly blocked or exits through strict NAT, so those
// paths time out and the task sits at 0 peers. This profile finds
// peers over TCP instead: HTTPS/HTTP trackers preferred, outgoing
// uTP off (its attempts would burn the connection budget on a
// blocked protocol), LSD/UPnP/NAT-PMP off (meaningless through a
// tunnel), longer connect/announce timeouts for tunnel latency,
// faster peer retry, and outgoing TCP bound to the tunnel address
// when one was detected. DHT stays enabled as a supplement in
// case the tunnel does pass UDP. Nothing here tries to route
// around the VPN; all traffic stays inside it.
lt::settings_pack BuildSettingsPack(bool vpnCompat,
                                    std::vector<std::string> const &vpnInterfaces,
                                    std::string const &tunnelIPv4,
                                    int uploadRateLimit = -1) {
    lt::settings_pack pack;
    pack.set_str(lt::settings_pack::user_agent,
                 "PlayBoxPlus/1.3.0 libtorrent/" LIBTORRENT_VERSION);
    pack.set_int(lt::settings_pack::alert_mask,
                 lt::alert_category::error
                     | lt::alert_category::status
                     | lt::alert_category::storage
                     | lt::alert_category::tracker
                     | lt::alert_category::port_mapping
                     | lt::alert_category::dht
                     | lt::alert_category::peer
                     | lt::alert_category::connect);
    pack.set_bool(lt::settings_pack::enable_dht, true);
    pack.set_bool(lt::settings_pack::enable_lsd, !vpnCompat);
    pack.set_bool(lt::settings_pack::enable_upnp, !vpnCompat);
    pack.set_bool(lt::settings_pack::enable_natpmp, !vpnCompat);
    pack.set_bool(lt::settings_pack::enable_incoming_tcp, true);
    pack.set_bool(lt::settings_pack::enable_outgoing_tcp, true);
    // uTP is UDP: through a VPN it usually just times out.
    pack.set_bool(lt::settings_pack::enable_incoming_utp, !vpnCompat);
    pack.set_bool(lt::settings_pack::enable_outgoing_utp, !vpnCompat);
    // prefer_tcp: do not throttle TCP to match uTP throughput.
    pack.set_int(lt::settings_pack::mixed_mode_algorithm,
                 lt::settings_pack::prefer_tcp);

    // Listen sockets. Always keep the wildcard fallback so a stale
    // or renamed tunnel interface can never leave us with no listen
    // socket at all; in VPN mode additionally listen on the tunnel
    // interface so UDP tracker/DHT sockets exist inside the tunnel.
    std::string listen = "0.0.0.0:0,[::]:0";
    if (vpnCompat) {
        for (auto const &name : vpnInterfaces) {
            listen += "," + name + ":0";
        }
    }
    pack.set_str(lt::settings_pack::listen_interfaces, listen);
    // Bind outgoing TCP peer connections to the tunnel address when
    // known, so they follow the tunnel route; empty = let the
    // system route (direct downloads are never pinned to a device
    // name that may not exist).
    pack.set_str(lt::settings_pack::outgoing_interfaces,
                 (vpnCompat && !tunnelIPv4.empty()) ? tunnelIPv4 : "");

    // Connection budget: fewer total sockets than the old 500, but
    // far faster peer cycling (connection_speed 30/s default ->
    // 60/s, connect boost on new torrents) and a per-torrent cap
    // (set in addParams) so one task can actually use the budget.
    pack.set_int(lt::settings_pack::connections_limit, vpnCompat ? 200 : 300);
    pack.set_int(lt::settings_pack::connection_speed, vpnCompat ? 40 : 60);
    pack.set_int(lt::settings_pack::torrent_connect_boost, 100);
    // Focus bandwidth: a handful of active downloads instead of
    // 100; slow torrents do not hold slots (dont_count_slow).
    pack.set_int(lt::settings_pack::active_downloads, 5);
    pack.set_int(lt::settings_pack::active_seeds, 3);
    pack.set_int(lt::settings_pack::active_limit, 30);
    pack.set_bool(lt::settings_pack::dont_count_slow_torrents, true);
    pack.set_int(lt::settings_pack::unchoke_slots_limit, 12);
    // Cap upload so it cannot saturate the uplink and strangle
    // download ACKs; still enough to earn reciprocity.
    // -1 = profile default; 0 = unlimited (user setting).
    pack.set_int(lt::settings_pack::upload_rate_limit,
                 uploadRateLimit >= 0
                     ? uploadRateLimit
                     : (vpnCompat ? 256 : 1024) * 1024);
    pack.set_int(lt::settings_pack::download_rate_limit, 0);
    pack.set_bool(lt::settings_pack::allow_multiple_connections_per_ip, true);
    pack.set_bool(lt::settings_pack::close_redundant_connections, true);
    pack.set_bool(lt::settings_pack::send_redundant_have, false);

    // Request pipeline: deeper queue + longer queue time keeps
    // fast peers busy across mobile/VPN latency.
    pack.set_int(lt::settings_pack::max_out_request_queue, 1000);
    pack.set_int(lt::settings_pack::max_allowed_in_request_queue, 2000);
    pack.set_int(lt::settings_pack::request_queue_time, 5);
    pack.set_int(lt::settings_pack::whole_pieces_threshold, 4);
    // Finish partial pieces first (less wasted work); the picker
    // is rarest-first otherwise.
    pack.set_bool(lt::settings_pack::prioritize_partial_pieces, true);
    pack.set_bool(lt::settings_pack::strict_end_game_mode, true);
    // Socket buffers sized for a phone, not a desktop.
    pack.set_int(lt::settings_pack::recv_socket_buffer_size, 1024 * 1024);
    pack.set_int(lt::settings_pack::send_socket_buffer_size, 512 * 1024);
    // Send-buffer watermarks (libtorrent 2.1): keep enough queued
    // to saturate fast peers without bufferbloat on mobile links.
    pack.set_int(lt::settings_pack::send_buffer_watermark,
                 (vpnCompat ? 256 : 512) * 1024);
    pack.set_int(lt::settings_pack::send_buffer_watermark_factor, 50);
    // Note: settings_pack::cache_size was removed in libtorrent
    // 2.x; the disk-cache bound is max_queued_disk_bytes below
    // (32 MB, well under the 64 MB iOS budget) + OS cache.

    // Disk: fewer IO threads (flash + thermals), bounded queued
    // bytes so a fast swarm cannot balloon memory and get the app
    // jetsammed (default queue is 100MB).
    pack.set_int(lt::settings_pack::aio_threads, 4);
    pack.set_int(lt::settings_pack::hashing_threads, 2);
    pack.set_int(lt::settings_pack::max_queued_disk_bytes, 32 * 1024 * 1024);
    pack.set_int(lt::settings_pack::disk_io_write_mode,
                 lt::settings_pack::enable_os_cache);
    pack.set_int(lt::settings_pack::disk_io_read_mode,
                 lt::settings_pack::enable_os_cache);

    // Peer timeouts/retry. Normal: fail fast and cycle to the next
    // candidate. VPN: tunnel latency is higher, so wait longer per
    // attempt but retry known peers sooner and tolerate more
    // failures before giving up on a peer.
    pack.set_int(lt::settings_pack::peer_connect_timeout, vpnCompat ? 20 : 8);
    pack.set_int(lt::settings_pack::handshake_timeout, vpnCompat ? 20 : 10);
    pack.set_int(lt::settings_pack::inactivity_timeout, vpnCompat ? 90 : 45);
    pack.set_int(lt::settings_pack::request_timeout, vpnCompat ? 90 : 45);
    pack.set_int(lt::settings_pack::peer_timeout, vpnCompat ? 180 : 120);
    pack.set_int(lt::settings_pack::piece_timeout, vpnCompat ? 45 : 30);
    pack.set_int(lt::settings_pack::min_reconnect_time, vpnCompat ? 15 : 20);
    pack.set_int(lt::settings_pack::max_failcount, vpnCompat ? 6 : 5);
    // Churn slow peers when at the connection limit.
    pack.set_int(lt::settings_pack::peer_turnover, 8);
    pack.set_int(lt::settings_pack::peer_turnover_cutoff, 80);
    pack.set_int(lt::settings_pack::peer_turnover_interval, 120);

    // Tracker/DHT discovery: announce to every tracker and tier,
    // ask for more peers, keep a large candidate list. In VPN mode
    // prefer HTTPS trackers (TCP 443 survives tunnels that block
    // UDP) and give announces longer to complete.
    pack.set_bool(lt::settings_pack::announce_to_all_trackers, true);
    pack.set_bool(lt::settings_pack::announce_to_all_tiers, true);
    pack.set_bool(lt::settings_pack::prefer_udp_trackers, !vpnCompat);
    pack.set_bool(lt::settings_pack::validate_https_trackers, true);
    pack.set_int(lt::settings_pack::tracker_completion_timeout,
                 vpnCompat ? 60 : 30);
    pack.set_int(lt::settings_pack::tracker_receive_timeout,
                 vpnCompat ? 25 : 15);
    pack.set_int(lt::settings_pack::dht_announce_interval, 120);
    pack.set_int(lt::settings_pack::max_peerlist_size, 4000);
    pack.set_int(lt::settings_pack::max_paused_peerlist_size, 1000);
    pack.set_int(lt::settings_pack::num_want, 300);
    // Peer exchange stays on (it rides existing TCP connections,
    // so it works through a VPN once one peer is reached).
    pack.set_int(lt::settings_pack::max_pex_peers, 100);

    // Web seeds (BEP 19) are plain HTTP(S): the most VPN-proof
    // source there is, so pipeline them deeper.
    pack.set_int(lt::settings_pack::urlseed_pipeline_size, 10);
    pack.set_int(lt::settings_pack::urlseed_timeout, vpnCompat ? 45 : 30);
    pack.set_int(lt::settings_pack::urlseed_wait_retry, 15);

    // Encryption enabled but not forced, and no RC4 preference:
    // forced encryption shrinks the reachable peer pool.
    pack.set_bool(lt::settings_pack::prefer_rc4, false);
    pack.set_int(lt::settings_pack::out_enc_policy,
                 lt::settings_pack::pe_enabled);
    pack.set_int(lt::settings_pack::in_enc_policy,
                 lt::settings_pack::pe_enabled);
    pack.set_str(lt::settings_pack::dht_bootstrap_nodes,
                 "dht.libtorrent.org:25401,"
                 "router.bittorrent.com:6881,"
                 "router.utorrent.com:6881,"
                 "dht.transmissionbt.com:6881,"
                 "dht.aelitis.com:6881,"
                 "router.bitcomet.com:6881");
    return pack;
}

} // namespace

@interface LibtorrentBridge () {
    std::unique_ptr<lt::session> _session;
    std::mutex _mutex;
    std::unordered_map<std::string, lt::torrent_handle> _handles;
    std::unordered_set<std::string> _metadataSent;
    std::unordered_map<std::string, std::unordered_set<int>> _fileSelections;
    std::string _downloadDirectory;
    std::thread _alertThread;
    std::atomic<bool> _alertThreadRunning;
    // Diagnostics state (v1.2). All guarded by _mutex.
    struct TrackerState {
        bool hasResult = false;
        bool ok = false;
        int peers = 0;
        std::string message;
        int64_t updatedAt = 0;
    };
    std::unordered_map<std::string, std::map<std::string, TrackerState>> _trackerStates;
    std::unordered_map<std::string, std::string> _lastPeerError;
    std::unordered_map<std::string, std::string> _lastEvent;
    std::unordered_map<std::string, int64_t> _lastDiagEmit;
    int _dhtNodes;
    bool _dhtBootstrapped;
    std::set<int> _listenPorts;
    std::string _externalIP;
    std::string _portMapping;
    // Network profile (v1.3): normal vs VPN-compatible. Set from
    // Swift (interface detection + user setting) before the session
    // starts and whenever the VPN state changes.
    bool _vpnCompat;
    int _uploadRateLimit;
    // Auto re-announce throttle for 0-peer tasks (v1.3).
    std::unordered_map<std::string, int64_t> _lastAutoReannounce;
    std::unordered_map<std::string, int> _autoReannounceCount;
    std::vector<std::string> _vpnInterfaces;
    std::string _tunnelIPv4;
}
- (void)alertLoop;
- (BOOL)addParams:(lt::add_torrent_params)params
           taskID:(NSString *)taskID
            error:(NSError **)error;
- (lt::torrent_handle)handleForTaskID:(NSString *)taskID;
- (void)emitMetadataIfNeededForTaskID:(NSString *)taskID
                               handle:(lt::torrent_handle)handle;
- (void)applyFileSelectionForTaskID:(NSString *)taskID
                             handle:(lt::torrent_handle)handle;
- (NSString *)taskIDForHandle:(lt::torrent_handle)handle;
- (void)emitDiagnosticsForTaskID:(NSString *)taskID;
- (void)emitDiagnosticsForAllTasks;
- (void)noteEvent:(NSString *)event forTaskID:(NSString *)taskID;
- (int)connectingPeerCountForHandle:(lt::torrent_handle)handle;
@end

@implementation LibtorrentBridge

+ (BOOL)isLinked {
    return YES;
}

+ (NSString *)unavailableReason {
    return nil;
}

+ (instancetype)sharedBridge {
    static LibtorrentBridge *shared;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[LibtorrentBridge alloc] init];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _alertThreadRunning.store(false);
        _dhtNodes = -1;
        _dhtBootstrapped = false;
        _vpnCompat = false;
        _uploadRateLimit = -1;
    }
    return self;
}

- (BOOL)startSessionWithDownloadDirectory:(NSString *)directory
                                    error:(NSError **)error {
    if (directory.length == 0) {
        if (error) *error = BridgeError(@"下载目录为空");
        return NO;
    }

    NSError *createError = nil;
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:&createError];
    if (createError) {
        if (error) *error = createError;
        return NO;
    }

    std::lock_guard<std::mutex> lock(_mutex);
    _downloadDirectory = directory.UTF8String;
    if (_session) {
        return YES;
    }

    try {
        lt::settings_pack pack =
            BuildSettingsPack(_vpnCompat, _vpnInterfaces, _tunnelIPv4,
                              _uploadRateLimit);
        lt::session_params params;
        params.settings = pack;
        // Restore the DHT routing table saved by a previous run so
        // peer discovery does not cold-start from bootstrap nodes
        // every launch (saved periodically in the alert loop).
        // A missing/corrupt file is fine: bootstrap nodes cover it.
        {
            NSString *statePath = [directory
                stringByAppendingPathComponent:@".playbox-dht-state.bin"];
            NSData *stateData = [NSData dataWithContentsOfFile:statePath];
            if (stateData.length > 0) {
                try {
                    lt::session_params restored = lt::read_session_params(
                        lt::span<char const>(
                            (char const *)stateData.bytes,
                            (std::ptrdiff_t)stateData.length),
                        lt::session_handle::save_dht_state);
                    params.dht_state = restored.dht_state;
                } catch (...) {
                    // Ignore: fall back to bootstrap nodes.
                }
            }
        }
        _session = std::make_unique<lt::session>(params);
    } catch (std::exception const &e) {
        if (error) {
            *error = BridgeError([NSString stringWithUTF8String:e.what()]
                                     ?: @"libtorrent session 创建失败");
        }
        return NO;
    }

    if (!_alertThreadRunning.exchange(true)) {
        // The bridge is a process-wide singleton and the session is never
        // torn down, so the alert thread can safely outlive this call.
        _alertThread = std::thread([self] { [self alertLoop]; });
        _alertThread.detach();
    }
    return YES;
}

- (void)applyNetworkProfileWithVPNCompat:(BOOL)vpnCompat
                         interfaceNames:(NSArray<NSString *> *)interfaceNames
                             tunnelIPv4:(NSString *)tunnelIPv4
                        uploadRateLimit:(NSInteger)uploadRateLimit {
    lt::settings_pack pack;
    bool changed = false;
    {
        std::lock_guard<std::mutex> lock(_mutex);
        std::vector<std::string> names;
        for (NSString *name in interfaceNames ?: @[]) {
            if (name.length) names.push_back(name.UTF8String);
        }
        std::string ipv4 = tunnelIPv4.UTF8String ?: "";
        changed = (_vpnCompat != (bool)vpnCompat)
            || (_vpnInterfaces != names) || (_tunnelIPv4 != ipv4)
            || (_uploadRateLimit != (int)uploadRateLimit);
        _vpnCompat = (bool)vpnCompat;
        _vpnInterfaces = names;
        _tunnelIPv4 = ipv4;
        _uploadRateLimit = (int)uploadRateLimit;
        pack = BuildSettingsPack(_vpnCompat, _vpnInterfaces, _tunnelIPv4,
                                 _uploadRateLimit);
        if (_session && changed) {
            // Live-apply: listen/outgoing interfaces reopen,
            // tracker preference and uTP toggle take effect for
            // new announces/connections without restarting tasks.
            _session->apply_settings(pack);
        }
    }
    if (changed) {
        [self emitDiagnosticsForAllTasks];
    }
}

- (BOOL)addParams:(lt::add_torrent_params)params
           taskID:(NSString *)taskID
            error:(NSError **)error {
    std::lock_guard<std::mutex> lock(_mutex);
    if (!_session) {
        if (error) *error = BridgeError(@"libtorrent session 尚未启动");
        return NO;
    }

    std::string const key = taskID.UTF8String ?: "";
    auto existing = _handles.find(key);
    if (existing != _handles.end() && existing->second.is_valid()) {
        // Re-starting an already-added task (e.g. resume after pause):
        // just make sure it is running again.
        existing->second.set_flags(lt::torrent_flags::auto_managed);
        existing->second.resume();
        return YES;
    }

    // Many magnets carry no tracker at all and DHT alone is often slow
    // or blocked on mobile networks, so add well-known public trackers
    // (skipped for private torrents, which must not announce publicly).
    bool const isPrivate = params.ti && params.ti->priv();
    if (!isPrivate) {
        static const char *kPublicTrackers[] = {
            "udp://tracker.opentrackr.org:1337/announce",
            "udp://open.tracker.cl:1337/announce",
            "udp://tracker.openbittorrent.com:6969/announce",
            "udp://open.demonii.com:1337/announce",
            "udp://exodus.desync.com:6969/announce",
            "udp://tracker.moeking.me:6969/announce",
            "udp://tracker.bitsearch.to:1337/announce",
            "udp://tracker.torrent.eu.org:451/announce",
            "https://tracker.tamersunion.org:443/announce",
            "https://tracker.lilithraws.org:443/announce",
            // HTTPS trackers matter on mobile networks that block UDP;
            // these are on current public tracker lists (2026-12).
            "https://tracker.bt4g.com:443/announce",
            "https://tracker.zhuqiy.com:443/announce",
            "https://tracker.loligirl.cn:443/announce",
            "https://tracker.renfei.net:443/announce",
            "https://tracker.gbitt.info:443/announce",
            "https://tracker.imgoingto.icu:443/announce",
            "https://tracker.nanoha.org:443/announce",
            "https://tracker.aburaya.live:443/announce",
            // More HTTPS trackers from current public lists
            // (ngosang/trackerslist, 2026-12): in VPN mode these
            // are the primary peer-discovery path, so depth here
            // matters more than more UDP trackers.
            "https://tracker.pmman.tech:443/announce",
            "https://ht.therarbg.to:443/announce",
            "https://tr.nyacat.pw:443/announce",
            "https://tracker.nekomi.cn:443/announce",
            "https://tracker.7471.top:443/announce",
            "https://tracker.foreverpirates.co:443/announce",
            "https://open.ftorrent.com:443/announce",
            "https://track3r.site:443/announce",
            "https://t1.hloli.org:443/announce",
            "https://tracker.gcrenwp.top:443/announce",
            // Plain HTTP trackers are also TCP and survive UDP
            // blocking; useful when a tunnel mangles TLS.
            "http://tracker.opentrackr.org:1337/announce",
            "http://open.tracker.cl:1337/announce",
            "udp://open.stealth.si:80/announce",
            "udp://tracker.therarbg.to:6969/announce",
            "udp://tracker.qu.ax:6969/announce",
            "udp://tracker.dler.org:6969/announce",
        };
        for (const char *tracker : kPublicTrackers) {
            std::string url(tracker);
            if (std::find(params.trackers.begin(), params.trackers.end(), url)
                    == params.trackers.end()) {
                params.trackers.push_back(url);
                params.tracker_tiers.push_back(0);
            }
        }
    }

    // Tier trackers by transport for the current profile. We
    // announce to all tiers, but tier order decides who is asked
    // first and retried soonest: VPN mode puts HTTPS/HTTP (TCP)
    // first because UDP usually dies in the tunnel; normal mode
    // puts UDP first (cheapest, most peers).
    if (!isPrivate) {
        params.tracker_tiers.assign(params.trackers.size(), 0);
        for (std::size_t i = 0; i < params.trackers.size(); ++i) {
            std::string const &url = params.trackers[i];
            bool const isTCP = url.rfind("https://", 0) == 0
                || url.rfind("http://", 0) == 0;
            params.tracker_tiers[i] = _vpnCompat ? (isTCP ? 0 : 1)
                                                 : (isTCP ? 1 : 0);
        }
    }

    // Per-torrent budget: one task may use a large share of the
    // session connection limit (previously unlimited per torrent
    // against a 500 cap shared by everything), with upload slots
    // bounded so seeding cannot crowd out downloading.
    params.max_connections = _vpnCompat ? 100 : 150;
    params.max_uploads = 12;

    params.save_path = _downloadDirectory;
    params.storage_mode = lt::storage_mode_sparse;
    params.flags &= ~lt::torrent_flags::paused;
    params.flags |= lt::torrent_flags::auto_managed
        | lt::torrent_flags::update_subscribe;

    lt::error_code ec;
    lt::torrent_handle handle = _session->add_torrent(params, ec);
    if (ec || !handle.is_valid()) {
        if (error) {
            *error = ec ? BridgeErrorFromCode(ec)
                        : BridgeError(@"添加 torrent 失败");
        }
        return NO;
    }
    _handles[key] = handle;
    // Pre-seed diagnostics so the UI can list every tracker we are
    // about to announce to, even before any reply arrives.
    auto &states = _trackerStates[key];
    for (auto const &url : params.trackers) {
        if (!states.count(url)) states[url] = TrackerState{};
    }
    _lastEvent[key] = "已添加任务，正在向 Tracker 和 DHT 找源";
    handle.resume();
    [self applyFileSelectionForTaskID:taskID handle:handle];
    // .torrent tasks already have metadata; magnet tasks emit later from
    // the alert loop once metadata exchange completes.
    [self emitMetadataIfNeededForTaskID:taskID handle:handle];
    // _mutex is still held here; emit after unlocking via async dispatch
    // to keep the handler free to call back into the bridge.
    NSString *addedID = taskID;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [self emitDiagnosticsForTaskID:addedID];
    });
    return YES;
}

- (BOOL)addMagnetURI:(NSString *)magnetURI
              taskID:(NSString *)taskID
               error:(NSError **)error {
    lt::error_code ec;
    lt::add_torrent_params params =
        lt::parse_magnet_uri(magnetURI.UTF8String ?: "", ec);
    if (ec) {
        if (error) *error = BridgeErrorFromCode(ec);
        return NO;
    }
    // parse_magnet_uri already maps ws= to url_seeds; re-extract
    // defensively (percent-decoded) so a web seed is never dropped.
    // A web seed (BEP 19) can serve data over plain HTTPS even when
    // no peer is reachable, e.g. the Big Buck Bunny test magnet.
    NSString *uri = magnetURI ?: @"";
    for (NSString *pair in [uri componentsSeparatedByString:@"&"]) {
        if ([pair hasPrefix:@"ws="] || [pair containsString:@"?ws="]) {
            NSString *raw = [pair substringFromIndex:[pair rangeOfString:@"ws="].location + 3];
            NSString *decoded = [raw stringByRemovingPercentEncoding] ?: raw;
            if ([decoded hasPrefix:@"http://"] || [decoded hasPrefix:@"https://"]) {
                std::string seed = decoded.UTF8String;
                if (std::find(params.url_seeds.begin(), params.url_seeds.end(), seed)
                        == params.url_seeds.end()) {
                    params.url_seeds.push_back(seed);
                }
            }
        }
    }
    return [self addParams:std::move(params) taskID:taskID error:error];
}

- (BOOL)addTorrentFileAtPath:(NSString *)path
                      taskID:(NSString *)taskID
                       error:(NSError **)error {
    lt::error_code ec;
    lt::add_torrent_params params = lt::load_torrent_file(
        path.UTF8String ?: "", ec, lt::load_torrent_limits{});
    if (ec) {
        if (error) *error = BridgeErrorFromCode(ec);
        return NO;
    }
    return [self addParams:std::move(params) taskID:taskID error:error];
}

// Caller may or may not hold _mutex; this helper only reads the
// selection map and calls into libtorrent (thread-safe handle API).
- (void)applyFileSelectionForTaskID:(NSString *)taskID
                             handle:(lt::torrent_handle)handle {
    if (!handle.is_valid()) return;
    auto ti = handle.torrent_file();
    if (!ti || !ti->is_loaded()) return;
    std::string const key = taskID.UTF8String ?: "";
    auto it = _fileSelections.find(key);
    // An empty selection must never mean "download nothing" (that
    // stalls the task at 0% forever); treat it as "all files".
    bool const selectAll = (it == _fileSelections.end()) || it->second.empty();
    int const count = ti->layout().num_files();
    std::vector<lt::download_priority_t> priorities;
    priorities.reserve(count);
    for (int i = 0; i < count; ++i) {
        bool const selected = selectAll || it->second.count(i) > 0;
        priorities.push_back(selected ? lt::default_priority
                                      : lt::dont_download);
    }
    handle.prioritize_files(priorities);
}

- (void)setFilePrioritiesForTaskID:(NSString *)taskID
                   selectedIndexes:(NSArray<NSNumber *> *)selectedIndexes {
    lt::torrent_handle handle;
    {
        std::lock_guard<std::mutex> lock(_mutex);
        std::string const key = taskID.UTF8String ?: "";
        if (selectedIndexes == nil) {
            _fileSelections.erase(key);
        } else {
            std::unordered_set<int> selection;
            for (NSNumber *index in selectedIndexes) {
                selection.insert(index.intValue);
            }
            _fileSelections[key] = selection;
        }
        auto it = _handles.find(key);
        if (it != _handles.end()) handle = it->second;
    }
    if (handle.is_valid()) {
        [self applyFileSelectionForTaskID:taskID handle:handle];
    }
}

- (void)pauseTaskWithID:(NSString *)taskID {
    std::lock_guard<std::mutex> lock(_mutex);
    auto it = _handles.find(taskID.UTF8String ?: "");
    if (it == _handles.end() || !it->second.is_valid()) return;
    // Auto-managed torrents get resumed by the queue, so clear that first.
    it->second.unset_flags(lt::torrent_flags::auto_managed);
    it->second.pause();
}

- (void)resumeTaskWithID:(NSString *)taskID {
    std::lock_guard<std::mutex> lock(_mutex);
    auto it = _handles.find(taskID.UTF8String ?: "");
    if (it == _handles.end() || !it->second.is_valid()) return;
    it->second.set_flags(lt::torrent_flags::auto_managed);
    it->second.resume();
}

- (void)removeTaskWithID:(NSString *)taskID deleteFiles:(BOOL)deleteFiles {
    std::lock_guard<std::mutex> lock(_mutex);
    auto it = _handles.find(taskID.UTF8String ?: "");
    if (it == _handles.end()) return;
    if (_session && it->second.is_valid()) {
        _session->remove_torrent(
            it->second,
            deleteFiles ? lt::session_handle::delete_files
                        : lt::remove_flags_t{});
    }
    _handles.erase(it);
    _metadataSent.erase(taskID.UTF8String ?: "");
    _fileSelections.erase(taskID.UTF8String ?: "");
    _trackerStates.erase(taskID.UTF8String ?: "");
    _lastPeerError.erase(taskID.UTF8String ?: "");
    _lastEvent.erase(taskID.UTF8String ?: "");
    _lastDiagEmit.erase(taskID.UTF8String ?: "");
}

// Caller must hold _mutex (guards _metadataSent).
- (void)emitMetadataIfNeededForTaskID:(NSString *)taskID
                               handle:(lt::torrent_handle)handle {
    std::string const key = taskID.UTF8String ?: "";
    if (_metadataSent.count(key) || !handle.is_valid()) return;
    auto ti = handle.torrent_file();
    if (!ti || !ti->is_loaded()) return;
    _metadataSent.insert(key);
    [self applyFileSelectionForTaskID:taskID handle:handle];
    auto handler = self.metadataHandler;
    if (handler) handler(MetadataDict(taskID, ti));
}

- (lt::torrent_handle)handleForTaskID:(NSString *)taskID {
    std::lock_guard<std::mutex> lock(_mutex);
    auto it = _handles.find(taskID.UTF8String ?: "");
    if (it == _handles.end()) return lt::torrent_handle{};
    return it->second;
}

- (NSDictionary *)prepareStreamingForTaskID:(NSString *)taskID
                                  fileIndex:(NSInteger)fileIndex
                                      error:(NSError **)error {
    lt::torrent_handle handle = [self handleForTaskID:taskID];
    if (!handle.is_valid()) {
        if (error) *error = BridgeError(@"任务尚未开始下载，请先开始下载");
        return nil;
    }
    auto ti = handle.torrent_file();
    if (!ti || !ti->is_loaded()) {
        if (error) *error = BridgeError(@"元数据尚未到达，连接 peer 后再试在线播放");
        return nil;
    }
    lt::file_storage const &files = ti->layout();
    if (fileIndex < 0 || fileIndex >= files.num_files()) {
        if (error) *error = BridgeError(@"文件序号无效");
        return nil;
    }
    lt::file_index_t const idx{(int)fileIndex};
    std::int64_t const fileSize = files.file_size(idx);

    std::string savePath;
    {
        std::lock_guard<std::mutex> lock(_mutex);
        savePath = _downloadDirectory;
    }
    std::string const fullPath = files.file_path(idx, savePath);

    // Sequential download from the start of this file, head+tail pieces
    // at top priority with deadlines (MP4 moov may live at the tail).
    lt::piece_index_t first, last;
    if (PieceRangeForFileRange(ti, idx, 0, fileSize, first, last)) {
        handle.set_sequential_range(first, last);
        std::vector<std::pair<lt::piece_index_t, lt::download_priority_t>> prio;
        int deadline = 0;
        int const firstInt = (int)first;
        int const lastInt = (int)last;
        for (int i = firstInt; i <= lastInt && i < firstInt + 16; ++i) {
            lt::piece_index_t const piece{i};
            prio.emplace_back(piece, lt::top_priority);
            if (!handle.have_piece(piece)) {
                handle.set_piece_deadline(piece, deadline);
                deadline += 100;
            }
        }
        for (int i = lastInt; i >= firstInt && i > lastInt - 8; --i) {
            lt::piece_index_t const piece{i};
            prio.emplace_back(piece, lt::top_priority);
            if (!handle.have_piece(piece)) {
                handle.set_piece_deadline(piece, deadline);
                deadline += 100;
            }
        }
        handle.prioritize_pieces(prio);
    }
    handle.resume();
    return @{
        @"filePath" : [NSString stringWithUTF8String:fullPath.c_str()] ?: @"",
        @"fileSize" : @(fileSize),
        @"index" : @(fileIndex),
    };
}

- (BOOL)isRangeAvailableForTaskID:(NSString *)taskID
                        fileIndex:(NSInteger)fileIndex
                           offset:(int64_t)offset
                           length:(int64_t)length {
    lt::torrent_handle handle = [self handleForTaskID:taskID];
    if (!handle.is_valid()) return NO;
    auto ti = handle.torrent_file();
    if (!ti || !ti->is_loaded()) return NO;
    if (fileIndex < 0 || fileIndex >= ti->layout().num_files()) return NO;
    lt::piece_index_t first, last;
    if (!PieceRangeForFileRange(ti, lt::file_index_t{(int)fileIndex},
                                offset, length, first, last)) {
        return NO;
    }
    for (int i = (int)first; i <= (int)last; ++i) {
        if (!handle.have_piece(lt::piece_index_t{i})) return NO;
    }
    return YES;
}

- (void)prioritizeRangeForTaskID:(NSString *)taskID
                       fileIndex:(NSInteger)fileIndex
                          offset:(int64_t)offset
                          length:(int64_t)length {
    lt::torrent_handle handle = [self handleForTaskID:taskID];
    if (!handle.is_valid()) return;
    auto ti = handle.torrent_file();
    if (!ti || !ti->is_loaded()) return;
    if (fileIndex < 0 || fileIndex >= ti->layout().num_files()) return;
    lt::file_index_t const idx{(int)fileIndex};
    lt::piece_index_t first, fileLast;
    if (!PieceRangeForFileRange(ti, idx, offset, length, first, fileLast)) return;
    lt::piece_index_t windowLast, dummy;
    PieceRangeForFileRange(ti, idx, offset,
                           std::max<std::int64_t>(length, 8 * 1024 * 1024),
                           dummy, windowLast);
    // Sequential window follows the playhead (handles seeks).
    lt::piece_index_t rangeFirst, rangeLast;
    if (PieceRangeForFileRange(ti, idx, offset,
                               ti->layout().file_size(idx) - offset,
                               rangeFirst, rangeLast)) {
        handle.set_sequential_range(rangeFirst, rangeLast);
    }
    int deadline = 0;
    for (int i = (int)first; i <= (int)windowLast; ++i) {
        lt::piece_index_t const piece{i};
        handle.piece_priority(piece, lt::top_priority);
        if (!handle.have_piece(piece)) {
            handle.set_piece_deadline(piece, deadline);
            deadline += 100;
        }
    }
}


- (NSString *)taskIDForHandle:(lt::torrent_handle)handle {
    std::lock_guard<std::mutex> lock(_mutex);
    for (auto const &entry : _handles) {
        if (entry.second == handle) {
            return [NSString stringWithUTF8String:entry.first.c_str()];
        }
    }
    return nil;
}

- (void)noteEvent:(NSString *)event forTaskID:(NSString *)taskID {
    if (!taskID) return;
    {
        std::lock_guard<std::mutex> lock(_mutex);
        _lastEvent[taskID.UTF8String ?: ""] = event.UTF8String ?: "";
    }
    [self emitDiagnosticsForTaskID:taskID];
}

- (void)emitDiagnosticsForAllTasks {
    std::vector<std::string> keys;
    {
        std::lock_guard<std::mutex> lock(_mutex);
        for (auto const &entry : _handles) keys.push_back(entry.first);
    }
    for (auto const &key : keys) {
        [self emitDiagnosticsForTaskID:
            [NSString stringWithUTF8String:key.c_str()]];
    }
}

- (void)emitDiagnosticsForTaskID:(NSString *)taskID {
    auto handler = self.diagnosticsHandler;
    if (!handler || !taskID) return;
    std::string const key = taskID.UTF8String ?: "";
    NSMutableDictionary *snapshot = [NSMutableDictionary dictionary];
    {
        std::lock_guard<std::mutex> lock(_mutex);
        _lastDiagEmit[key] = NowEpoch();
        snapshot[@"taskID"] = taskID;
        snapshot[@"updatedAt"] = @(NowEpoch());
        snapshot[@"dhtNodes"] = @(_dhtNodes);
        snapshot[@"dhtBootstrapped"] = @(_dhtBootstrapped);
        snapshot[@"vpnCompat"] = @(_vpnCompat);
        NSMutableArray *vpnNames = [NSMutableArray array];
        for (auto const &name : _vpnInterfaces) {
            [vpnNames addObject:
                [NSString stringWithUTF8String:name.c_str()] ?: @""];
        }
        snapshot[@"vpnInterfaces"] = vpnNames;
        snapshot[@"networkPath"] = _vpnCompat
            ? @"VPN 兼容：HTTPS/HTTP Tracker + TCP peer + 网页种子优先，UDP/DHT/uTP 补充"
            : @"直连：UDP Tracker + DHT + uTP/TCP 并行";
        int const effectiveUpload = _uploadRateLimit >= 0
            ? _uploadRateLimit : (_vpnCompat ? 256 : 1024) * 1024;
        snapshot[@"engineProfile"] = [NSString stringWithFormat:
            @"%@ · 连接上限 %d · 每任务 %d · 上传 %@",
            _vpnCompat ? @"VPN 兼容档" : @"直连档",
            _vpnCompat ? 200 : 300, _vpnCompat ? 100 : 150,
            effectiveUpload == 0 ? @"不限"
                : [NSString stringWithFormat:@"限 %d KB/s",
                   effectiveUpload / 1024]];
        NSMutableArray *ports = [NSMutableArray array];
        for (int port : _listenPorts) [ports addObject:@(port)];
        snapshot[@"listenPorts"] = ports;
        if (!_externalIP.empty())
            snapshot[@"externalIP"] =
                [NSString stringWithUTF8String:_externalIP.c_str()] ?: @"";
        if (!_portMapping.empty())
            snapshot[@"portMapping"] =
                [NSString stringWithUTF8String:_portMapping.c_str()] ?: @"";
        NSMutableArray *trackers = [NSMutableArray array];
        auto it = _trackerStates.find(key);
        if (it != _trackerStates.end()) {
            for (auto const &entry : it->second) {
                NSMutableDictionary *row = [NSMutableDictionary dictionary];
                row[@"url"] =
                    [NSString stringWithUTF8String:entry.first.c_str()] ?: @"";
                TrackerState const &state = entry.second;
                if (state.hasResult) {
                    row[@"ok"] = @(state.ok);
                    row[@"peers"] = @(state.peers);
                    row[@"message"] =
                        [NSString stringWithUTF8String:state.message.c_str()] ?: @"";
                    row[@"updatedAt"] = @(state.updatedAt);
                } else {
                    row[@"message"] = @"尚未收到回复";
                }
                [trackers addObject:row];
            }
        }
        snapshot[@"trackerResults"] = trackers;
        auto peerError = _lastPeerError.find(key);
        if (peerError != _lastPeerError.end() && !peerError->second.empty())
            snapshot[@"lastPeerError"] =
                [NSString stringWithUTF8String:peerError->second.c_str()] ?: @"";
        auto event = _lastEvent.find(key);
        if (event != _lastEvent.end() && !event->second.empty())
            snapshot[@"lastEvent"] =
                [NSString stringWithUTF8String:event->second.c_str()] ?: @"";
    }
    handler(snapshot);
}

- (int)connectingPeerCountForHandle:(lt::torrent_handle)handle {
    if (!handle.is_valid()) return 0;
    std::vector<lt::peer_info> peers;
    handle.get_peer_info(peers);
    int count = 0;
    for (auto const &peer : peers) {
        if (peer.flags & (lt::peer_info::connecting
                          | lt::peer_info::handshake)) {
            ++count;
        }
    }
    return count;
}

- (BOOL)forceReannounceTaskWithID:(NSString *)taskID {
    lt::torrent_handle handle = [self handleForTaskID:taskID];
    if (!handle.is_valid()) return NO;
    handle.set_flags(lt::torrent_flags::auto_managed);
    handle.resume();
    handle.force_reannounce();
    handle.force_dht_announce();
    [self noteEvent:@"已手动重新找源：重新向 Tracker 和 DHT 询问"
          forTaskID:taskID];
    return YES;
}

- (void)alertLoop {
    auto lastPost = std::chrono::steady_clock::now();
    auto lastDhtStats = std::chrono::steady_clock::now()
        - std::chrono::seconds(10);
    auto lastDhtSave = std::chrono::steady_clock::now();
    while (_alertThreadRunning.load()) {
        lt::session *session = nullptr;
        {
            std::lock_guard<std::mutex> lock(_mutex);
            session = _session.get();
        }
        if (!session) {
            std::this_thread::sleep_for(std::chrono::milliseconds(200));
            continue;
        }

        // Return type differs across ABI versions; we only need the wait.
        (void)session->wait_for_alert(std::chrono::milliseconds(500));

        auto const now = std::chrono::steady_clock::now();
        if (now - lastPost >= std::chrono::seconds(1)) {
            session->post_torrent_updates();
            lastPost = now;
        }
        if (now - lastDhtStats >= std::chrono::seconds(5)) {
            session->post_dht_stats();
            lastDhtStats = now;
        }
        // Persist the DHT routing table once a minute (only when it
        // actually has nodes, so a VPN-blocked empty table never
        // overwrites a good one from a direct connection).
        if (now - lastDhtSave >= std::chrono::seconds(60)) {
            lastDhtSave = now;
            std::string directory;
            int nodes = -1;
            {
                std::lock_guard<std::mutex> lock(_mutex);
                directory = _downloadDirectory;
                nodes = _dhtNodes;
            }
            if (!directory.empty() && nodes > 0) {
                try {
                    lt::session_params state = session->session_state(
                        lt::session_handle::save_dht_state);
                    std::vector<char> buf = lt::write_session_params_buf(
                        state, lt::session_handle::save_dht_state);
                    NSString *path = [[NSString
                        stringWithUTF8String:directory.c_str()]
                        stringByAppendingPathComponent:
                            @".playbox-dht-state.bin"];
                    NSData *data = [NSData dataWithBytes:buf.data()
                                                  length:buf.size()];
                    [data writeToFile:path atomically:YES];
                } catch (...) {
                    // Best effort only; bootstrap nodes are the fallback.
                }
            }
        }

        std::vector<lt::alert *> alerts;
        session->pop_alerts(&alerts);
        for (lt::alert const *alert : alerts) {
            // --- Diagnostics alerts (v1.2) ---
            if (auto const *a = lt::alert_cast<lt::tracker_reply_alert>(alert)) {
                NSString *taskID = [self taskIDForHandle:a->handle];
                if (taskID) {
                    std::string const url = a->tracker_url();
                    {
                        std::lock_guard<std::mutex> lock(_mutex);
                        auto &state = _trackerStates[taskID.UTF8String][url];
                        state.hasResult = true;
                        state.ok = true;
                        state.peers = a->num_peers;
                        state.message = a->num_peers > 0
                            ? "成功，拿到 peer 列表"
                            : "成功回复，但这个资源在该 Tracker 上没有 peer";
                        state.updatedAt = NowEpoch();
                    }
                    [self emitDiagnosticsForTaskID:taskID];
                }
                continue;
            }
            if (auto const *a = lt::alert_cast<lt::tracker_error_alert>(alert)) {
                NSString *taskID = [self taskIDForHandle:a->handle];
                if (taskID) {
                    std::string const url = a->tracker_url();
                    std::string raw = a->failure_reason() ?: "";
                    if (raw.empty()) raw = a->error.message();
                    NSString *message = HumanizeError(raw);
                    {
                        std::lock_guard<std::mutex> lock(_mutex);
                        auto &state = _trackerStates[taskID.UTF8String][url];
                        state.hasResult = true;
                        state.ok = false;
                        state.peers = 0;
                        state.message = message.UTF8String ?: "";
                        state.updatedAt = NowEpoch();
                    }
                    [self emitDiagnosticsForTaskID:taskID];
                }
                continue;
            }
            if (auto const *a = lt::alert_cast<lt::tracker_warning_alert>(alert)) {
                NSString *taskID = [self taskIDForHandle:a->handle];
                if (taskID) {
                    std::string const url = a->tracker_url();
                    {
                        std::lock_guard<std::mutex> lock(_mutex);
                        auto &state = _trackerStates[taskID.UTF8String][url];
                        state.hasResult = true;
                        state.ok = false;
                        state.message = std::string("Tracker 警告：")
                            + (a->warning_message() ?: "");
                        state.updatedAt = NowEpoch();
                    }
                    [self emitDiagnosticsForTaskID:taskID];
                }
                continue;
            }
            if (auto const *a = lt::alert_cast<lt::dht_reply_alert>(alert)) {
                NSString *taskID = [self taskIDForHandle:a->handle];
                if (taskID) {
                    [self noteEvent:[NSString stringWithFormat:
                        @"DHT 找到 %d 个 peer", a->num_peers]
                          forTaskID:taskID];
                }
                continue;
            }
            if (lt::alert_cast<lt::dht_bootstrap_alert>(alert)) {
                {
                    std::lock_guard<std::mutex> lock(_mutex);
                    _dhtBootstrapped = true;
                }
                [self emitDiagnosticsForAllTasks];
                continue;
            }
            if (auto const *a = lt::alert_cast<lt::dht_stats_alert>(alert)) {
                int nodes = 0;
                for (auto const &bucket : a->routing_table) {
                    nodes += bucket.num_nodes;
                }
                bool changed = false;
                {
                    std::lock_guard<std::mutex> lock(_mutex);
                    changed = (_dhtNodes != nodes);
                    _dhtNodes = nodes;
                    if (nodes > 0) _dhtBootstrapped = true;
                }
                if (changed) [self emitDiagnosticsForAllTasks];
                continue;
            }
            if (auto const *a = lt::alert_cast<lt::listen_succeeded_alert>(alert)) {
                {
                    std::lock_guard<std::mutex> lock(_mutex);
                    _listenPorts.insert(a->port);
                }
                [self emitDiagnosticsForAllTasks];
                continue;
            }
            if (auto const *a = lt::alert_cast<lt::listen_failed_alert>(alert)) {
                NSString *message = HumanizeError(a->error.message());
                std::vector<std::string> keys;
                {
                    std::lock_guard<std::mutex> lock(_mutex);
                    for (auto const &entry : _handles) keys.push_back(entry.first);
                    for (auto const &key : keys) {
                        _lastPeerError[key] = std::string("监听端口失败：")
                            + (message.UTF8String ?: "");
                    }
                }
                [self emitDiagnosticsForAllTasks];
                continue;
            }
            if (auto const *a = lt::alert_cast<lt::external_ip_alert>(alert)) {
                {
                    std::lock_guard<std::mutex> lock(_mutex);
                    std::string msg = a->message();
                    auto colon = msg.rfind(':');
                    _externalIP = colon == std::string::npos
                        ? msg : msg.substr(colon + 2);
                }
                [self emitDiagnosticsForAllTasks];
                continue;
            }
            if (auto const *a = lt::alert_cast<lt::portmap_alert>(alert)) {
                {
                    std::lock_guard<std::mutex> lock(_mutex);
                    _portMapping = "路由器已映射端口 "
                        + std::to_string(a->external_port) + "（别人能连进来）";
                }
                [self emitDiagnosticsForAllTasks];
                continue;
            }
            if (auto const *a = lt::alert_cast<lt::portmap_error_alert>(alert)) {
                {
                    std::lock_guard<std::mutex> lock(_mutex);
                    _portMapping = std::string("路由器端口映射失败（")
                        + a->error.message()
                        + "），只能主动连出去，找源会慢一些";
                }
                [self emitDiagnosticsForAllTasks];
                continue;
            }
            if (auto const *a = lt::alert_cast<lt::peer_connect_alert>(alert)) {
                NSString *taskID = [self taskIDForHandle:a->handle];
                if (taskID) {
                    [self noteEvent:@"已连上一个 peer，正在交换数据"
                          forTaskID:taskID];
                }
                continue;
            }
            if (auto const *a = lt::alert_cast<lt::peer_disconnected_alert>(alert)) {
                if (a->error) {
                    NSString *taskID = [self taskIDForHandle:a->handle];
                    if (taskID) {
                        NSString *message = HumanizeError(a->error.message());
                        bool shouldEmit = false;
                        {
                            std::lock_guard<std::mutex> lock(_mutex);
                            std::string const key = taskID.UTF8String ?: "";
                            _lastPeerError[key] = message.UTF8String ?: "";
                            // Peer errors can flood; emit at most 1/sec.
                            shouldEmit = NowEpoch() - _lastDiagEmit[key] >= 1;
                        }
                        if (shouldEmit) [self emitDiagnosticsForTaskID:taskID];
                    }
                }
                continue;
            }
            if (auto const *a = lt::alert_cast<lt::url_seed_alert>(alert)) {
                NSString *taskID = [self taskIDForHandle:a->handle];
                if (taskID) {
                    std::string raw = a->error_message() ?: "";
                    if (raw.empty() && a->error) raw = a->error.message();
                    NSString *message = HumanizeError(raw);
                    std::string const key = taskID.UTF8String ?: "";
                    {
                        std::lock_guard<std::mutex> lock(_mutex);
                        _lastPeerError[key] = std::string("网页种子失败（")
                            + (a->server_url() ?: "") + "）："
                            + (message.UTF8String ?: "");
                    }
                    [self emitDiagnosticsForTaskID:taskID];
                }
                continue;
            }
            if (auto const *a = lt::alert_cast<lt::metadata_received_alert>(alert)) {
                NSString *taskID = [self taskIDForHandle:a->handle];
                if (taskID) {
                    [self noteEvent:@"元数据已到达，文件列表已更新"
                          forTaskID:taskID];
                }
                continue;
            }
            if (auto const *a = lt::alert_cast<lt::torrent_error_alert>(alert)) {
                NSString *taskID = [self taskIDForHandle:a->handle];
                if (taskID) {
                    [self noteEvent:[NSString stringWithFormat:@"任务出错：%@",
                        HumanizeError(a->error.message())]
                          forTaskID:taskID];
                }
                continue;
            }

            auto const *update = lt::alert_cast<lt::state_update_alert>(alert);
            if (!update) continue;

            // Copy the handler once; it is an atomic copy property.
            auto handler = self.progressHandler;

            for (lt::torrent_status const &status : update->status) {
                NSString *taskID = nil;
                {
                    std::lock_guard<std::mutex> lock(_mutex);
                    for (auto const &entry : _handles) {
                        if (entry.second == status.handle) {
                            taskID = [NSString
                                stringWithUTF8String:entry.first.c_str()];
                            break;
                        }
                    }
                }
                if (!taskID) continue;

                // Auto re-announce a 0-peer task at most every
                // 60 s, at most 10 times, then back off to every
                // 5 min: enough to recover when the network/VPN
                // state changes, without hammering trackers.
                if (status.num_peers == 0 && !status.is_finished
                    && !(status.flags & lt::torrent_flags::paused)) {
                    std::string const key = taskID.UTF8String ?: "";
                    int64_t const nowSec = NowEpoch();
                    bool shouldReannounce = false;
                    {
                        std::lock_guard<std::mutex> lock(_mutex);
                        int const count = _autoReannounceCount[key];
                        int64_t const interval = count < 10 ? 60 : 300;
                        if (nowSec - _lastAutoReannounce[key] >= interval) {
                            _lastAutoReannounce[key] = nowSec;
                            _autoReannounceCount[key] = count + 1;
                            shouldReannounce = true;
                        }
                    }
                    if (shouldReannounce) {
                        status.handle.force_reannounce();
                        status.handle.force_dht_announce();
                    }
                } else if (status.num_peers > 0) {
                    std::lock_guard<std::mutex> lock(_mutex);
                    _autoReannounceCount.erase(taskID.UTF8String ?: "");
                }

                {
                    std::lock_guard<std::mutex> lock(_mutex);
                    [self emitMetadataIfNeededForTaskID:taskID
                                                 handle:status.handle];
                }
                if (!handler) continue;

                double const fraction =
                    status.is_finished ? 1.0 : status.progress;
                NSMutableDictionary *progress = [@{
                    @"taskID" : taskID,
                    @"fractionComplete" : @(fraction),
                    @"downloadedBytes" : @(status.total_done),
                    @"downloadRate" : @(status.download_rate),
                    @"uploadRate" : @(status.upload_rate),
                    @"peers" : @(status.num_peers),
                    @"seeds" : @(status.num_seeds),
                    @"connectingPeers" : @([self connectingPeerCountForHandle:status.handle]),
                } mutableCopy];
                if (auto ti = status.handle.torrent_file();
                    ti && ti->is_loaded()) {
                    std::vector<std::int64_t> fileProgress;
                    status.handle.file_progress(
                        fileProgress,
                        lt::torrent_handle::piece_granularity);
                    lt::file_storage const &files = ti->layout();
                    NSMutableArray *fileList = [NSMutableArray array];
                    for (lt::file_index_t i{0};
                         i < lt::file_index_t{files.num_files()}; ++i) {
                        if (files.pad_file_at(i)) continue;
                        std::int64_t done = 0;
                        if ((int)i < (int)fileProgress.size()) {
                            done = fileProgress[(int)i];
                        }
                        [fileList addObject:@{
                            @"index" : @((int)i),
                            @"path" : [NSString stringWithUTF8String:
                                           files.file_path(i).c_str()] ?: @"",
                            @"length" : @(files.file_size(i)),
                            @"downloadedBytes" : @(done),
                        }];
                    }
                    progress[@"files"] = fileList;
                    progress[@"totalSize"] = @(ti->total_size());
                }
                handler(progress);
            }
        }
    }
}

@end
