package Plugins::MarantzHTTP::Plugin;

use strict;
use warnings;
use base qw(Slim::Plugin::Base);

use Slim::Control::Request;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Scalar::Util ();

our $VERSION = '2.6.3';

my @RECEIVERS = (1, 2);
my @ZONES     = ('MV', 'Z2');

my %ZONE_STATUS_ENDPOINTS = (
    MV => 'formMainZone_MainZoneXmlStatusLite.xml',
    Z2 => 'formZone2_Zone2XmlStatusLite.xml',
);

my %RECEIVER_DEFAULTS = (
    ip                    => '',
    port                  => '8080',
    sync_volume           => 1,
    force_volume_control  => 1,
    poll_interval         => 2,
    standby_poll_interval => 15,
    telnet_enabled        => 0,
    telnet_port           => 23,
    custom_names          => '',
    hidden_sources        => '',
    receiver_brand        => 'auto',
    room_eq_type          => 'auto',
);

my %ZONE_DEFAULTS = (
    MV => {
        mac                      => '',
        power_on                 => 1,
        source                   => 'SISAT/CBL',
        quick_select             => '',
        startup_delay            => '1.2',
        set_sound_mode_on_power  => 0,
        sound_mode               => '',
        set_room_preset_on_power => 0,
        room_preset              => '',
        set_volume_on_power      => 1,
        power_volume             => 40,
        max_volume               => 98,
        pause_on_off_or_source   => 1,
        resume_on_source         => 1,
        power_off_on_standby     => 0,
        power_off_on_idle        => 0,
        idle_timeout             => 10,
        play_playlist_on_power   => 0,
        playlist_type            => 'standard',
        playlist                 => '',
        dynamic_playlist         => '',
        shuffle                  => 0,
        play_only_if_empty       => 0,
    },
    Z2 => {
        mac                    => '',
        power_on               => 0,
        source                 => 'Z2NET',
        quick_select           => '',
        startup_delay          => '1.2',
        set_volume_on_power    => 0,
        power_volume           => 30,
        max_volume             => 98,
        pause_on_off_or_source => 0,
        resume_on_source       => 0,
        power_off_on_standby   => 0,
        power_off_on_idle      => 0,
        idle_timeout           => 10,
        play_playlist_on_power => 0,
        playlist_type          => 'standard',
        playlist               => '',
        dynamic_playlist       => '',
        shuffle                => 0,
        play_only_if_empty     => 0,
    },
);

# Initialize Lyrion / LMS Logger Category
my $log = Slim::Utils::Log->addLogCategory({
    'category'     => 'plugin.marantzhttp',
    'defaultLevel' => 'WARN',
    'description'  => 'PLUGIN_MARANTZHTTP',
});

my $prefs        = preferences('plugin.marantzhttp');
my $server_prefs = preferences('server');

sub _recPrefix  { return (($_[0] || 1) == 2) ? 'r2_' : ''; }
sub _zoneSuffix { return (($_[0] || 'MV') eq 'Z2') ? '_z2' : '_z1'; }

sub _zonePrefKey {
    my ($rec, $zone, $prop) = @_;
    return _recPrefix($rec) . $prop . _zoneSuffix($zone);
}

sub _buildInitDefaults {
    my %init;
    for my $rec (@RECEIVERS) {
        my $prefix = _recPrefix($rec);
        $init{r2_enabled} = 0 if $rec == 2;
        for my $k (keys %RECEIVER_DEFAULTS) {
            $init{"$prefix$k"} = $RECEIVER_DEFAULTS{$k};
        }
        for my $zone (@ZONES) {
            my $zdefs = $ZONE_DEFAULTS{$zone};
            for my $prop (keys %$zdefs) {
                $init{_zonePrefKey($rec, $zone, $prop)} = $zdefs->{$prop};
            }
        }
    }
    return \%init;
}

sub _allChangePrefKeys {
    my @keys;
    for my $rec (@RECEIVERS) {
        my $prefix = _recPrefix($rec);
        push @keys, 'r2_enabled' if $rec == 2;
        push @keys, map { "$prefix$_" } qw(sync_volume force_volume_control poll_interval standby_poll_interval telnet_enabled telnet_port custom_names hidden_sources receiver_brand room_eq_type ip port);
        for my $zone (@ZONES) {
            my @props = qw(
                mac power_on source quick_select startup_delay
                set_volume_on_power power_volume max_volume
                pause_on_off_or_source resume_on_source
                play_playlist_on_power playlist_type playlist dynamic_playlist shuffle play_only_if_empty
                power_off_on_standby power_off_on_idle idle_timeout
            );
            unshift @props, qw(set_sound_mode_on_power sound_mode set_room_preset_on_power room_preset) if $zone eq 'MV';
            push @keys, map { _zonePrefKey($rec, $zone, $_) } @props;
        }
    }
    return @keys;
}

$prefs->init(_buildInitDefaults());

# Per-client state tracking for volume feedback loop prevention
my %syncing_clients;
my %sync_unlock_timers;
my %last_marantz_synced_vol;
my %last_marantz_vol_sync_time;
my %last_lms_vol_tx;
my %client_fixed_vol_guard_until;
my $orig_status_dispatch;

# Per-client state tracking for mute feedback loop prevention
my %mute_syncing_clients;
my %mute_sync_unlock_timers;
my %last_marantz_synced_mute;
my %last_marantz_mute_sync_time;
my %last_lms_mute_tx;

# Independent state tracking keyed by compound key "$rec:$zone" (e.g. "1:MV", "1:Z2", "2:MV", "2:Z2")
my %receiver_power_state;     # 'ON' or 'STANDBY'
my %receiver_source_state;    # last reported source (e.g. 'SAT/CBL')
my %receiver_surround_state;  # last reported surround mode (e.g. 'STEREO')
my %receiver_volume_state;    # last reported volume (0..98)
my %receiver_mute_state;      # last reported mute (0 or 1)
my %receiver_quick_select_state; # per "$rec:$zone": last activated Smart/Quick Select command
my %receiver_room_preset_state;  # per $rec: active Dirac / Audyssey preset command
my %receiver_dynvol_state;       # per $rec: 'OFF' | 'LIT' | 'MED' | 'HEV'
my %receiver_sleep_state;        # per "$rec:$zone": 'off' or minutes string ('15', '30', etc.)
my %receiver_dimmer_state;       # per $rec: 'BRI' | 'DIM' | 'DAR' | 'OFF'
my %receiver_eco_state;          # per $rec: 'AUTO' | 'ON' | 'OFF' 
my %http_poll_in_flight;      # per "$rec:$zone" in-flight HTTP poll guard
my %receiver_model_state;     # per rec: detected ModelName / FriendlyName
my %receiver_brand_detected;  # per rec: 'marantz' or 'denon'
my %receiver_roomeq_detected; # per rec: { dirac => 0|1, audyssey => 0|1 }
my %deviceinfo_probed;        # per rec: epoch of last /goform/Deviceinfo.xml probe
my %zone_is_playing;          # 1 if currently active/playing in this zone
my %zone_awaiting_resume;     # 1 if zone was auto-paused
my %internal_auto_pause;      # 1 while executing fail-safe auto-pause
my %zone_pending_timers;      # Active timer handles per zone to allow cancellation
my %last_poweron_time;        # epoch timestamp of last power-on trigger
my %last_playlist_start_time; # epoch timestamp of last playlist autoplay
my %last_startup_dispatch_time; # hires timestamp of last startup command sequence
my %mismatch_counter;         # consecutive mismatch poll count
my %match_counter;            # consecutive match poll count
my %zone_idle_timers;         # Active timer callbacks for idle/pause auto power-off
my %zone_idle_start_time;     # Timestamp when idle countdown was started

# Per-receiver adaptive polling & optional Telnet push state
my %receiver_poll_timers;         # Active timer callback ref per receiver
my %receiver_poll_interval_used;  # Last scheduled interval (seconds) per receiver
my %receiver_http_errors;         # Consecutive HTTP poll failure count per receiver
my %telnet_state;                 # Per-receiver Telnet socket, buffer, and reconnect state
my %telnet_init_timers;           # Active initial-query timer callbacks per receiver
my %telnet_fail_safe_timers;      # Short settle timers for Telnet fail-safe evaluation
my %internal_auto_pause_timers;   # Auto-pause clear timers per "$rec:$zone"
my %control_refresh_timers;       # Debounced control follow-up refresh timers per "$rec:$zone"

# --------------------------------------------------------------------------
# Logging & Time Helpers
# --------------------------------------------------------------------------
sub _isDebug { return ($log && $log->is_debug); }

sub _debugLog {
    my $msg = shift;
    return unless _isDebug();
    if ($log) { $log->debug($msg); } else { warn "[MarantzHTTP DEBUG] $msg\n"; }
}

sub _infoLog {
    my $msg = shift;
    $log->info($msg) if $log && ($log->is_info || _isDebug());
}

sub _warnLog {
    my $msg = shift;
    if ($log) { $log->warn($msg); } else { warn "[MarantzHTTP WARN] $msg\n"; }
}

sub _errorLog {
    my $msg = shift;
    if ($log) { $log->error($msg); } else { warn "[MarantzHTTP ERROR] $msg\n"; }
}

sub _hiresTime {
    return eval { require Time::HiRes; Time::HiRes::time() } || time();
}

sub _normalizeMac {
    my $mac = lc(defined $_[0] ? $_[0] : '');
    $mac =~ s/[^a-f0-9]//g;
    return $mac;
}

sub _clientMac {
    my $client = shift;
    return '' unless $client;
    return _normalizeMac(eval { $client->macAddress() } || $client->id() || '');
}

sub _clientName {
    my $client = shift;
    return 'player' unless $client;
    return eval { $client->name() } || $client->id() || 'player';
}

# --------------------------------------------------------------------------
# Multi-Receiver Configuration Accessors
# --------------------------------------------------------------------------
sub _getReceiverPref {
    my ($rec, $prop) = @_;
    return $prefs->get(_recPrefix($rec) . $prop);
}

sub _getZonePref {
    my ($rec, $zone, $prop) = @_;
    return $prefs->get(_zonePrefKey($rec, $zone, $prop));
}

sub _getZoneMaxVolume {
    my ($rec, $zone) = @_;
    my $raw = _getZonePref($rec, $zone, 'max_volume');
    return 98 unless defined $raw && $raw ne '';
    my $max = int($raw);
    $max = 0  if $max < 0;
    $max = 98 if $max > 98;
    return $max;
}

sub _getZoneStartupDelay {
    my ($rec, $zone) = @_;
    my $raw = _getZonePref($rec, $zone, 'startup_delay');
    return 1.2 unless defined $raw && $raw ne '';
    my $s = "$raw";
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/,/./g;
    return 1.2 unless $s =~ /^\d+(?:\.\d+)?$/;
    my $val = 0 + $s;
    $val = 0  if $val < 0;
    $val = 15 if $val > 15;
    $val = int($val * 10 + 0.5) / 10;
    return $val;
}

sub _getZoneStartupGraceSec {
    my ($rec, $zone) = @_;
    my $delay = _getZoneStartupDelay($rec, $zone);
    my $grace = int($delay + 6 + 0.999);
    return $grace > 8 ? $grace : 8;
}

sub _getZoneFailSafeGraceSec {
    my ($rec, $zone) = @_;
    my $delay = _getZoneStartupDelay($rec, $zone);
    my $grace = int($delay + 12 + 0.999);
    return $grace > 15 ? $grace : 15;
}

sub _formatQuickSelectCmd {
    my ($raw, $zone) = @_;
    my $cmd = _cleanCmdParam($raw);
    return '' if $cmd eq '' || $cmd eq '0';
    $cmd = uc($cmd);
    if ($cmd =~ /^(?:SMART|QUICK)\d+$/) {
        $cmd = (($zone && $zone eq 'Z2') ? 'Z2' : 'MS') . $cmd;
    }
    return $cmd;
}

sub _getTargetIp {
    my $rec = shift || 1;
    my $ip = _getReceiverPref($rec, 'ip');
    return '' unless defined $ip;
    $ip =~ s/^\s+|\s+$//g;
    $ip =~ s{^https?://}{}i;
    $ip =~ s{/.*$}{};
    $ip =~ s{:[0-9]+$}{};
    return $ip;
}

sub _getTargetPort {
    my $rec = shift || 1;
    my $port = _getReceiverPref($rec, 'port');
    return '8080' unless defined $port;
    $port =~ s/^\s+|\s+$//g;
    $port =~ s/[^0-9]//g;
    return $port ne '' ? $port : '8080';
}

sub _getTelnetPort {
    my $rec = shift || 1;
    my $port = _getReceiverPref($rec, 'telnet_port');
    return 23 unless defined $port;
    $port =~ s/^\s+|\s+$//g;
    $port =~ s/[^0-9]//g;
    return 23 unless $port ne '';
    my $num = int($port);
    $num = 23 if $num < 1 || $num > 65535;
    return $num;
}

sub _isReceiverEnabled {
    my $rec = shift || 1;
    return 0 if $rec == 2 && !$prefs->get('r2_enabled');
    return (_getTargetIp($rec) ne '') ? 1 : 0;
}

sub _cleanCmdParam {
    my $cmd = shift;
    return '' unless defined $cmd;
    $cmd =~ s/^\s+|\s+$//g;
    $cmd =~ s/^\?//;
    return '' if $cmd eq '' || $cmd eq 'NONE';
    return $cmd;
}

sub _formatSoundModeCmd {
    my $mode = _cleanCmdParam(shift);
    return '' if $mode eq '';
    $mode = 'MS' . $mode unless ($mode =~ /^MS/i);
    return $mode;
}

sub _formatRoomPresetCmd {
    return _cleanCmdParam(shift);
}

sub _encodeDirectCmdParam {
    my $cmd = _cleanCmdParam(shift);
    return '' if $cmd eq '';
    $cmd =~ s/([^A-Za-z0-9\-_.~\/:])/sprintf("%%%02X", ord($1))/ge;
    return $cmd;
}

sub _buildDirectCommandUrl {
    my ($ip, $port, $cmd) = @_;
    return '' unless $ip && $cmd;
    my $encoded = _encodeDirectCmdParam($cmd);
    return '' unless $encoded ne '';
    return "http://$ip:$port/goform/formiPhoneAppDirect.xml?$encoded";
}

sub _sendReceiverCommand {
    my ($rec, $ip, $port, $cmd, $label, $opts) = @_;
    $opts ||= {};
    my $cleaned = _cleanCmdParam($cmd);
    return '' unless $cleaned ne '';

    if (defined($rec) && _isReceiverEnabled($rec) && _getReceiverPref($rec, 'telnet_enabled') && _isTelnetConnected($rec)) {
        if (_sendTelnetRaw($rec, $cleaned)) {
            _infoLog("[ACTION OUT] Dispatching $label command via Telnet (Receiver $rec): $cleaned") if $label && !$opts->{quiet_log};
            return 'telnet';
        }
        _debugLog("[ACTION OUT] Telnet dispatch failed for Receiver $rec ($cleaned); falling back to HTTP.");
    }

    return '' unless $ip;
    my $url = _buildDirectCommandUrl($ip, $port, $cleaned);
    return '' unless $url;
    _infoLog("[ACTION OUT] Dispatching $label command via HTTP: $cleaned -> $url") if $label && !$opts->{quiet_log};
    _sendHttpRequest($url);
    return 'http';
}

sub _sendCommand {
    my ($ip, $port, $cmd, $label, $rec, $opts) = @_;
    return _sendReceiverCommand($rec, $ip, $port, $cmd, $label, $opts);
}

sub _sendSoundModeCommand {
    my ($ip, $port, $sound_mode_cmd, $zone, $rec) = @_;
    return _sendCommand($ip, $port, $sound_mode_cmd, 'Sound Mode', $rec);
}

sub _sendRoomPresetCommand {
    my ($ip, $port, $preset_cmd, $zone, $rec) = @_;
    return _sendCommand($ip, $port, $preset_cmd, 'Dirac/Audyssey Preset', $rec);
}

sub _applyStartupAudioSettings {
    my ($rec, $zone, $event_tag, $context_verb) = @_;
    return unless $zone eq 'MV';

    my $ip   = _getTargetIp($rec);
    my $port = _getTargetPort($rec);
    return unless $ip;

    if (_getZonePref($rec, $zone, 'set_sound_mode_on_power')) {
        my $sm_cmd = _formatSoundModeCmd(_getZonePref($rec, $zone, 'sound_mode'));
        if ($sm_cmd) {
            _infoLog("[$event_tag] Receiver $rec: Geluidsmodus $context_verb: $sm_cmd");
            _sendSoundModeCommand($ip, $port, $sm_cmd, $zone, $rec);
        }
    }

    if (_getZonePref($rec, $zone, 'set_room_preset_on_power')) {
        my $rp_cmd = _formatRoomPresetCmd(_getZonePref($rec, $zone, 'room_preset'));
        if ($rp_cmd) {
            _infoLog("[$event_tag] Receiver $rec: Dirac/Audyssey preset $context_verb: $rp_cmd");
            _sendRoomPresetCommand($ip, $port, $rp_cmd, $zone, $rec);
        }
    }
}

# --------------------------------------------------------------------------
# Plugin Lifecycle
# --------------------------------------------------------------------------
sub initPlugin {
    my $class = shift;
    $class->SUPER::initPlugin(@_);

    require Plugins::MarantzHTTP::Settings;
    Plugins::MarantzHTTP::Settings->new();

    # Volume & Mute sync: Lyrion -> Marantz
    Slim::Control::Request::subscribe(\&volumeCallback, [['mixer'], ['volume']]);
    Slim::Control::Request::subscribe(\&mutingCallback, [['mixer'], ['muting']]);

    # Playback polling management: start/stop polling timer
    Slim::Control::Request::subscribe(\&playbackCallback, [['play'], ['pause'], ['stop']]);
    Slim::Control::Request::subscribe(\&playbackCallback, [['playlist'], ['newsong', 'pause', 'stop', 'play', 'resume', 'open']]);

    # Power On / Source trigger: On Play, Playlist start, Unpause (pause 0 / resume / load)
    Slim::Control::Request::subscribe(\&playTriggerCallback, [['play']]);
    Slim::Control::Request::subscribe(\&playTriggerCallback, [['pause']]);
    Slim::Control::Request::subscribe(\&playTriggerCallback, [['playlist'], ['play', 'open', 'load', 'loadtracks', 'loadalbum', 'resume', 'pause']]);

    # Client connections & power state subscriptions
    Slim::Control::Request::subscribe(\&clientLifecycleCallback, [['client'], ['new', 'reconnect', 'forget', 'iport']]);
    Slim::Control::Request::subscribe(\&clientLifecycleCallback, [['power']]);

    # Hook LMS status query to force use_volume_control=1 for bound Fixed-100% players
    _registerStatusHook();

    # Re-evaluate Telnet & polling immediately on preference changes
    eval { $prefs->setChange(\&_onPreferencesChanged, _allChangePrefKeys()); };

    # Register AJAX playlists and receiver detection endpoints
    eval {
        require Slim::Web::Pages;
        for my $prefix ('plugins/MarantzHTTP', 'settings/plugins/MarantzHTTP') {
            Slim::Web::Pages->addPageFunction("$prefix/playlists.json",   \&Plugins::MarantzHTTP::Settings::getPlaylistsAjax);
            Slim::Web::Pages->addPageFunction("$prefix/detect.json",      \&Plugins::MarantzHTTP::Settings::detectReceiverAjax);
            Slim::Web::Pages->addPageFunction("$prefix/customnames.json", \&Plugins::MarantzHTTP::Settings::fetchCustomNamesAjax);
            Slim::Web::Pages->addPageFunction("$prefix/discover.json",    \&Plugins::MarantzHTTP::Settings::discoverReceiversAjax);
            Slim::Web::Pages->addPageFunction("$prefix/backup.json",      \&Plugins::MarantzHTTP::Settings::exportBackupAjax);
            Slim::Web::Pages->addPageFunction("$prefix/restore.json",     \&Plugins::MarantzHTTP::Settings::restoreBackupAjax);
        }
    };

    # Register Lyrion Web & Player Control Menu (CLI, JSON-RPC, Web UI & Jive Extras)
    eval {
        require Plugins::MarantzHTTP::Control;
        Plugins::MarantzHTTP::Control::register();
    };

    _infoLog(sprintf("MarantzHTTP v$VERSION initialized. Receiver 1: %s:%s (Telnet push: %s)",
        _getTargetIp(1) || '[Not Configured]', _getTargetPort(1),
        _getReceiverPref(1, 'telnet_enabled') ? 'ENABLED port ' . _getTelnetPort(1) : 'DISABLED'));

    if ($prefs->get('r2_enabled')) {
        _infoLog(sprintf("MarantzHTTP: Receiver 2 is ENABLED. Target AVR 2: %s:%s (Telnet push: %s)",
            _getTargetIp(2) || '[Not Configured]', _getTargetPort(2),
            _getReceiverPref(2, 'telnet_enabled') ? 'ENABLED port ' . _getTelnetPort(2) : 'DISABLED'));
    }

    syncTelnetConnections();
    checkAndManagePolling();
}

sub _clearReceiverDetectionCache {
    my $rec = shift;
    delete $receiver_model_state{$rec};
    delete $receiver_brand_detected{$rec};
    delete $receiver_roomeq_detected{$rec};
    delete $deviceinfo_probed{$rec};
    delete $receiver_http_errors{$rec};
    for my $zone (@ZONES) {
        delete $http_poll_in_flight{"$rec:$zone"};
    }
}

sub _onPreferencesChanged {
    my ($pref_name) = @_;
    if (!defined $pref_name || $pref_name =~ /^(?:ip|port)$/) {
        _clearReceiverDetectionCache(1);
    }
    if (!defined $pref_name || $pref_name =~ /^r2_(?:ip|port|enabled)$/) {
        _clearReceiverDetectionCache(2);
    }
    syncTelnetConnections();
    checkAndManagePolling();
}

sub _cancelAllAutoPauseTimers {
    require Slim::Utils::Timers;
    for my $key (keys %internal_auto_pause_timers) {
        if (my $cb = delete $internal_auto_pause_timers{$key}) {
            eval { Slim::Utils::Timers::killTimers(undef, $cb); };
        }
    }
}

sub _cancelAllControlRefreshTimers {
    require Slim::Utils::Timers;
    for my $key (keys %control_refresh_timers) {
        if (my $cb = delete $control_refresh_timers{$key}) {
            eval { Slim::Utils::Timers::killTimers(undef, $cb); };
        }
    }
}

sub _cancelTelnetInitTimers {
    my $rec = shift || 1;
    my $list = delete $telnet_init_timers{$rec};
    return unless $list && ref($list) eq 'ARRAY';
    require Slim::Utils::Timers;
    for my $cb (@$list) {
        eval { Slim::Utils::Timers::killTimers(undef, $cb); } if $cb;
    }
}

sub _cancelAllTelnetInitTimers {
    for my $rec (@RECEIVERS) {
        _cancelTelnetInitTimers($rec);
    }
}

sub _forgetClientState {
    my $client = shift;
    return unless $client;
    my $mac = _clientMac($client);
    require Slim::Utils::Timers;

    if ($mac) {
        if (my $cb = delete $sync_unlock_timers{$mac}) {
            eval { Slim::Utils::Timers::killTimers(undef, $cb); };
        }
        if (my $cb = delete $mute_sync_unlock_timers{$mac}) {
            eval { Slim::Utils::Timers::killTimers(undef, $cb); };
        }
        delete $syncing_clients{$mac};
        delete $last_marantz_synced_vol{$mac};
        delete $last_marantz_vol_sync_time{$mac};
        delete $client_fixed_vol_guard_until{$mac};
        delete $mute_syncing_clients{$mac};
        delete $last_marantz_synced_mute{$mac};
        delete $last_marantz_mute_sync_time{$mac};
    }

    my ($rec, $zone) = getClientBinding($client);
    if ($rec && $zone) {
        my $state_key = "$rec:$zone";
        _cancelIdlePowerOff($state_key);
        _cancelZoneTimers($state_key);
        if (my $ap_cb = delete $internal_auto_pause_timers{$state_key}) {
            eval { Slim::Utils::Timers::killTimers(undef, $ap_cb); };
        }
        delete $zone_is_playing{$state_key};
        delete $zone_awaiting_resume{$state_key};
        delete $internal_auto_pause{$state_key};
        delete $mismatch_counter{$state_key};
        delete $match_counter{$state_key};
    }
}

sub shutdownPlugin {
    _infoLog("MarantzHTTP plugin shutting down. Stopping all timers and Telnet listeners.");
    eval {
        if (Slim::Control::Request->can('unsubscribe')) {
            Slim::Control::Request::unsubscribe($_)
                for (\&volumeCallback, \&mutingCallback, \&playbackCallback, \&playTriggerCallback, \&clientLifecycleCallback);
        }
    };
    _unregisterStatusHook();
    _disconnectAllTelnet();
    _cancelAllTelnetInitTimers();
    _cancelAllTelnetFailSafeTimers();
    stopPollingTimer();
    _cancelAllZoneTimers();
    _cancelAllIdleTimers();
    _cancelAllAutoPauseTimers();
    _cancelAllControlRefreshTimers();
    require Slim::Utils::Timers;
    for my $mac (keys %sync_unlock_timers) {
        if (my $cb = delete $sync_unlock_timers{$mac}) {
            eval { Slim::Utils::Timers::killTimers(undef, $cb); };
        }
    }
    for my $mac (keys %mute_sync_unlock_timers) {
        if (my $cb = delete $mute_sync_unlock_timers{$mac}) {
            eval { Slim::Utils::Timers::killTimers(undef, $cb); };
        }
    }
    %syncing_clients              = ();
    %last_marantz_synced_vol      = ();
    %last_marantz_vol_sync_time   = ();
    %last_lms_vol_tx              = ();
    %client_fixed_vol_guard_until = ();
    %mute_syncing_clients        = ();
    %last_marantz_synced_mute    = ();
    %last_marantz_mute_sync_time = ();
    %last_lms_mute_tx            = ();
    %receiver_power_state        = ();
    %receiver_source_state       = ();
    %receiver_surround_state     = ();
    %receiver_volume_state       = ();
    %receiver_mute_state         = ();
    %receiver_quick_select_state = ();
    %receiver_room_preset_state  = ();
    %receiver_dynvol_state       = ();
    %receiver_sleep_state        = ();
    %receiver_dimmer_state       = ();
    %receiver_eco_state          = ();
    %http_poll_in_flight         = ();
    %receiver_model_state        = ();
    %receiver_brand_detected     = ();
    %receiver_roomeq_detected    = ();
    %deviceinfo_probed           = ();
    %zone_is_playing             = ();
    %zone_awaiting_resume        = ();
    %internal_auto_pause         = ();
    %last_poweron_time           = ();
    %last_playlist_start_time    = ();
    %last_startup_dispatch_time  = ();
    %mismatch_counter            = ();
    %match_counter               = ();
    %receiver_poll_interval_used = ();
    %receiver_http_errors        = ();
    %telnet_state                = ();
}

sub _isFixedOutputClient {
    my $client = shift;
    return 0 unless $client && $server_prefs;
    my $cprefs = eval { $server_prefs->client($client) };
    return 0 unless $cprefs;
    my $dvc = eval { $cprefs->get('digitalVolumeControl') };
    return (defined($dvc) && !$dvc) ? 1 : 0;
}

sub _shouldForceVolumeControl {
    my $client = shift;
    return 0 unless $client;
    my ($rec, $zone) = getClientBinding($client);
    return 0 unless $rec && $zone;
    return 0 unless _getReceiverPref($rec, 'sync_volume');
    return 0 unless _getReceiverPref($rec, 'force_volume_control');
    return _isFixedOutputClient($client) ? 1 : 0;
}

sub _isFixedVolGuardActive {
    my $mac = shift;
    return 0 unless $mac && $client_fixed_vol_guard_until{$mac};
    return (_hiresTime() <= $client_fixed_vol_guard_until{$mac}) ? 1 : 0;
}

sub _statusQueryWrapper {
    my $request = shift;
    return unless $request;

    if ($orig_status_dispatch && ref($orig_status_dispatch) eq 'CODE') {
        $orig_status_dispatch->($request);
    } elsif (eval { require Slim::Control::Queries; Slim::Control::Queries->can('statusQuery'); }) {
        Slim::Control::Queries::statusQuery($request);
    }

    my $client = eval { $request->client() };
    if ($client && _shouldForceVolumeControl($client)) {
        eval { $request->addResult('use_volume_control', 1); };
        if (_isDebug()) {
            my ($rec, $zone) = getClientBinding($client);
            _debugLog(sprintf("[USE_VOLUME_CONTROL] Forcing use_volume_control=1 for fixed-output player '%s' (Receiver %s Zone %s).",
                _clientName($client), $rec || '?', $zone || '?'));
        }
    }
}

sub _registerStatusHook {
    return unless eval { Slim::Control::Request->can('addDispatch') };
    my $prev = Slim::Control::Request::addDispatch(
        ['status', '_index', '_quantity'],
        [1, 1, 1, \&_statusQueryWrapper]
    );
    if ($prev && ref($prev) eq 'CODE' && $prev != \&_statusQueryWrapper) {
        $orig_status_dispatch = $prev;
    }
}

sub _unregisterStatusHook {
    return unless $orig_status_dispatch && ref($orig_status_dispatch) eq 'CODE';
    if (eval { Slim::Control::Request->can('addDispatch') }) {
        Slim::Control::Request::addDispatch(
            ['status', '_index', '_quantity'],
            [1, 1, 1, $orig_status_dispatch]
        );
    }
    $orig_status_dispatch = undef;
}

sub _resyncFixedClientFromAvr {
    my ($client, $rec, $zone, $reason) = @_;
    return unless $client && $rec && $zone;
    my $state_key = "$rec:$zone";
    return unless _getReceiverPref($rec, 'sync_volume');
    return if $receiver_mute_state{$state_key};

    my $restore_vol;
    if (defined $receiver_volume_state{$state_key}) {
        $restore_vol = int($receiver_volume_state{$state_key});
    } elsif (_getZonePref($rec, $zone, 'set_volume_on_power')) {
        my $pv = _getZonePref($rec, $zone, 'power_volume');
        $restore_vol = int($pv) if defined $pv && $pv ne '';
    }
    return unless defined $restore_vol;

    my $max_vol = _getZoneMaxVolume($rec, $zone);
    $restore_vol = 0        if $restore_vol < 0;
    $restore_vol = $max_vol if $restore_vol > $max_vol;

    my $cur_vol = eval { $client->volume() };
    if (!defined($cur_vol) || int($cur_vol) != $restore_vol) {
        _applyLmsVolumeSync($client, $restore_vol, _hiresTime() + 1.5,
            "[FIXED VOL GUARD] $reason (restoring LMS slider to $restore_vol) for");
    }
}

sub clientLifecycleCallback {
    my $request = shift;
    my $client  = $request ? $request->client() : undef;
    _debugLog("[CLIENT EVENT] Client lifecycle change detected. Updating polling state.");

    if ($client && $request && $request->isCommand([['client'], ['forget']])) {
        _forgetClientState($client);
    } elsif ($client && $request && $request->isCommand([['client'], ['new', 'reconnect']])) {
        my ($rec, $zone) = getClientBinding($client);
        if ($rec && $zone && _isFixedOutputClient($client)) {
            my $mac         = _clientMac($client);
            my $client_name = _clientName($client);
            $client_fixed_vol_guard_until{$mac} = _hiresTime() + 5 if $mac;
            _debugLog("[FIXED VOL GUARD] Armed 5s spike guard on connect/reconnect for fixed-output player '$client_name' ($mac).");
            my $cur_vol = eval { $client->volume() };
            if (!defined($cur_vol) || $cur_vol >= 100) {
                _resyncFixedClientFromAvr($client, $rec, $zone, "Client connect/reconnect 100% guard");
            }
        }
    } elsif ($client && $request && $request->isCommand([['power']])) {
        my ($rec, $zone) = getClientBinding($client);
        if ($rec && $zone) {
            my $state_key   = "$rec:$zone";
            my $client_name = _clientName($client);
            my $pwr         = eval { $client->power() };
            if (defined $pwr && !$pwr) {
                $zone_is_playing{$state_key} = 0;
                if (_getZonePref($rec, $zone, 'power_off_on_standby')) {
                    _debugLog("[POWER EVENT] Player '$client_name' ($state_key) powered OFF. Triggering immediate zone power-off (standby).");
                    _cancelIdlePowerOff($state_key);
                    _cancelZoneTimers($state_key);
                    _executeIdlePowerOff($rec, $zone, $client, 0, 'Player Standby');
                } else {
                    _debugLog("[POWER EVENT] Player '$client_name' ($state_key) powered OFF. Scheduling idle power-off check.");
                    _scheduleIdlePowerOff($rec, $zone, $client, "Player Power OFF");
                }
            } elsif (defined $pwr && $pwr) {
                _debugLog("[POWER EVENT] Player '$client_name' ($state_key) powered ON. Cancelling idle timer.");
                _cancelIdlePowerOff($state_key);
                if (_isFixedOutputClient($client)) {
                    my $mac = _clientMac($client);
                    $client_fixed_vol_guard_until{$mac} = _hiresTime() + 5 if $mac;
                    my $cur_vol = eval { $client->volume() };
                    if (defined($cur_vol) && $cur_vol >= 100) {
                        _resyncFixedClientFromAvr($client, $rec, $zone, "Player power ON 100% guard");
                    }
                }
            }
        }
    }

    checkAndManagePolling();
}

# --------------------------------------------------------------------------
# Inactivity / Pause Auto Power-Off Management
# --------------------------------------------------------------------------
sub _forAllReceiverZones {
    my $cb = shift;
    for my $rec (@RECEIVERS) {
        for my $zone (@ZONES) {
            $cb->($rec, $zone, "$rec:$zone");
        }
    }
}

sub _expandZoneKeys {
    my $key = shift;
    return () unless $key;
    return ($key =~ /:/) ? ($key) : map { "$_:$key" } @RECEIVERS;
}

sub _cancelIdlePowerOff {
    my $key = shift;
    require Slim::Utils::Timers;

    for my $tk (_expandZoneKeys($key)) {
        if ($zone_idle_timers{$tk}) {
            _debugLog("[IDLE TIMER] Cancelling active idle power-off timer for $tk");
            eval { Slim::Utils::Timers::killTimers(undef, $zone_idle_timers{$tk}); };
            delete $zone_idle_timers{$tk};
            delete $zone_idle_start_time{$tk};
        }
    }
}

sub _cancelAllIdleTimers {
    _forAllReceiverZones(sub { _cancelIdlePowerOff($_[2]); });
}

sub _scheduleIdlePowerOff {
    my ($rec, $zone, $client, $trigger_reason) = @_;
    return unless $rec && $zone && $client;

    my $state_key = "$rec:$zone";
    unless (_getZonePref($rec, $zone, 'power_off_on_idle')) {
        _debugLog("[IDLE TIMER] Auto power-off on idle disabled for Receiver $rec Zone $zone.");
        return;
    }

    if ($receiver_power_state{$state_key} && $receiver_power_state{$state_key} eq 'STANDBY') {
        _debugLog("[IDLE TIMER] Receiver $rec Zone $zone is already in STANDBY. Skipping idle timer.");
        return;
    }

    if ($internal_auto_pause{$state_key} || $zone_awaiting_resume{$state_key}) {
        _debugLog("[IDLE TIMER] Receiver $rec Zone $zone: Internal fail-safe auto-pause in progress. Skipping idle timer.");
        return;
    }

    my $timeout_min = _getZonePref($rec, $zone, 'idle_timeout');
    $timeout_min = 10 unless defined $timeout_min && $timeout_min ne '';
    $timeout_min = int($timeout_min);

    if ($timeout_min <= 0) {
        _debugLog("[IDLE TIMER] Inactivity timeout is 0 (disabled) for Receiver $rec Zone $zone. Skipping auto power-off.");
        return;
    }

    $timeout_min = 1 if $timeout_min < 1;
    my $timeout_sec = $timeout_min * 60;

    if ($zone_idle_timers{$state_key}) {
        _debugLog("[IDLE TIMER] Idle timer already active for $state_key. Resetting with latest trigger ($trigger_reason).");
        _cancelIdlePowerOff($state_key);
    }

    my $client_name = _clientName($client);
    _infoLog(sprintf("[IDLE TIMER] Scheduling auto power-off for Receiver %d Zone %s ('%s') in %d min (%d s) [Trigger: %s]",
        $rec, $zone, $client_name, $timeout_min, $timeout_sec, $trigger_reason || 'Inactivity'));

    require Slim::Utils::Timers;
    my $now = _hiresTime();
    $zone_idle_start_time{$state_key} = $now;

    my $idle_callback = sub {
        delete $zone_idle_timers{$state_key};
        delete $zone_idle_start_time{$state_key};
        _executeIdlePowerOff($rec, $zone, $client, $timeout_min);
    };

    $zone_idle_timers{$state_key} = $idle_callback;
    Slim::Utils::Timers::setTimer(undef, $now + $timeout_sec, $idle_callback);

    checkAndManagePolling();
}

sub _executeIdlePowerOff {
    my ($rec, $zone, $client, $timeout_min, $trigger_reason) = @_;
    return unless $rec && $zone;

    my $state_key   = "$rec:$zone";
    my $client_name = _clientName($client);
    my $is_standby_trigger = ($trigger_reason && $trigger_reason eq 'Player Standby') ? 1 : 0;

    _debugLog(sprintf("[IDLE TIMER] %s for Receiver %d Zone %s ('%s'). Evaluating safety conditions...",
        $is_standby_trigger ? 'Immediate standby power-off triggered' : 'Idle timer expired',
        $rec, $zone, $client_name));

    if ($client && eval { $client->isPlaying() }) {
        _infoLog("[IDLE TIMER ABORTED] Receiver $rec Zone $zone: Player '$client_name' is actively playing. Power-off aborted.");
        return;
    }

    if ($is_standby_trigger && $client && eval { my $p = $client->power(); defined($p) && $p }) {
        _infoLog("[IDLE TIMER ABORTED] Receiver $rec Zone $zone: Player '$client_name' powered back ON. Standby power-off aborted.");
        return;
    }

    if ($receiver_power_state{$state_key} && $receiver_power_state{$state_key} eq 'STANDBY') {
        _debugLog("[IDLE TIMER ABORTED] Receiver $rec Zone $zone is already in STANDBY. Nothing to do.");
        return;
    }

    my $configured_source = _getZonePref($rec, $zone, 'source');
    my $reported_source   = $receiver_source_state{$state_key};
    if (defined $reported_source && $reported_source ne '' && !_isSourceMatch($configured_source, $reported_source)) {
        _infoLog(sprintf("[IDLE TIMER ABORTED] Receiver %d Zone %s: Source is currently '%s' (configured: '%s'). Receiver in active use on another input. Power-off aborted.",
            $rec, $zone, $reported_source, $configured_source));
        return;
    }

    my $other_zone         = ($zone eq 'MV') ? 'Z2' : 'MV';
    my $other_key          = "$rec:$other_zone";
    my $other_zone_power   = $receiver_power_state{$other_key} || 'UNKNOWN';
    my $other_zone_playing = $zone_is_playing{$other_key} || 0;

    my $ip   = _getTargetIp($rec);
    my $port = _getTargetPort($rec);
    unless ($ip) {
        _warnLog("[IDLE TIMER] Receiver $rec IP not configured. Cannot power off Zone $zone.");
        return;
    }

    my $power_off_cmd = ($zone eq 'Z2') ? 'Z2OFF' : 'ZMOFF';
    my $cmd_reason    = $is_standby_trigger ? 'Player Standby Auto-Off' : 'Idle Auto-Standby';
    my $transport     = _sendReceiverCommand($rec, $ip, $port, $power_off_cmd, $cmd_reason, { quiet_log => 1 }) || 'http';

    if ($is_standby_trigger) {
        _infoLog(sprintf("[STANDBY AUTO-OFF] Player '%s' powered OFF (standby). Immediately powering OFF Receiver %d Zone %s (Command: %s via %s). Other Zone (%s) state: %s (playing=%d).",
            $client_name, $rec, $zone, $power_off_cmd, uc($transport), $other_zone, $other_zone_power, $other_zone_playing));
    } else {
        _infoLog(sprintf("[AUTO-STANDBY TRIGGER] Inactivity timeout (%d min) reached for '%s'. Powering OFF Receiver %d Zone %s (Command: %s via %s). Other Zone (%s) state: %s (playing=%d).",
            $timeout_min || 0, $client_name, $rec, $zone, $power_off_cmd, uc($transport), $other_zone, $other_zone_power, $other_zone_playing));
    }

    $receiver_power_state{$state_key} = 'STANDBY';
    $zone_is_playing{$state_key}      = 0;
    $zone_awaiting_resume{$state_key} = 0;
    $mismatch_counter{$state_key}     = 0;
    $match_counter{$state_key}        = 0;

    checkAndManagePolling();
}

# --------------------------------------------------------------------------
# Timer Management Helpers: Cancel queued retries/volume commands per zone
# --------------------------------------------------------------------------
sub _cancelZoneTimers {
    my $key = shift;
    require Slim::Utils::Timers;

    for my $tk (_expandZoneKeys($key)) {
        if ($zone_pending_timers{$tk}) {
            for my $timer_id (@{ $zone_pending_timers{$tk} }) {
                eval { Slim::Utils::Timers::killTimers(undef, $timer_id); } if $timer_id;
            }
            delete $zone_pending_timers{$tk};
        }
    }
}

sub _cancelAllZoneTimers {
    _forAllReceiverZones(sub { _cancelZoneTimers($_[2]); });
}

# --------------------------------------------------------------------------
# Helper: Determine Receiver (1 or 2) and Zone ('MV' or 'Z2') for Client
# --------------------------------------------------------------------------
sub getClientBinding {
    my $client = shift;
    my $mac = _clientMac($client);
    return () unless $mac;

    for my $rec (@RECEIVERS) {
        next if $rec == 2 && !$prefs->get('r2_enabled');
        for my $zone (@ZONES) {
            my $bound = _normalizeMac(_getZonePref($rec, $zone, 'mac'));
            return ($rec, $zone) if $bound && $mac eq $bound;
        }
    }

    # Backward Compatibility Fallback for Receiver 1 Zone 1
    my $mac_r1_z1 = _normalizeMac($prefs->get('mac_z1'));
    my $mac_r1_z2 = _normalizeMac($prefs->get('mac_z2'));
    if (!$mac_r1_z1 && (!$mac_r1_z2 || $mac ne $mac_r1_z2)) {
        my $r2_on = $prefs->get('r2_enabled') ? 1 : 0;
        my $r2_z1 = $r2_on ? _normalizeMac($prefs->get('r2_mac_z1')) : '';
        my $r2_z2 = $r2_on ? _normalizeMac($prefs->get('r2_mac_z2')) : '';
        if ((!$r2_z1 || $mac ne $r2_z1) && (!$r2_z2 || $mac ne $r2_z2)) {
            my @all_clients = eval { Slim::Player::Client::clients() };
            return (1, 'MV') if scalar(@all_clients) <= 1;
        }
    }

    return ();
}

sub getClientZone {
    my $client = shift;
    my ($rec, $zone) = getClientBinding($client);
    return $zone || '';
}

sub _getClientForReceiverZone {
    my ($rec, $zone) = @_;
    my @clients = eval { Slim::Player::Client::clients() };
    return undef unless scalar(@clients);

    my $target_mac = _normalizeMac(_getZonePref($rec, $zone, 'mac'));
    if ($target_mac) {
        for my $c (@clients) {
            return $c if $c && _clientMac($c) eq $target_mac;
        }
        return undef;
    }

    if ($rec == 1 && $zone eq 'MV' && scalar(@clients) <= 1) {
        my $mac_z2 = _normalizeMac($prefs->get('mac_z2'));
        my $r2_on  = $prefs->get('r2_enabled') ? 1 : 0;
        my $r2_z1  = $r2_on ? _normalizeMac($prefs->get('r2_mac_z1')) : '';
        my $r2_z2  = $r2_on ? _normalizeMac($prefs->get('r2_mac_z2')) : '';
        for my $c (@clients) {
            next unless $c;
            my $mac = _clientMac($c);
            next if $mac_z2 && $mac eq $mac_z2;
            next if $r2_z1  && $mac eq $r2_z1;
            next if $r2_z2  && $mac eq $r2_z2;
            return $c;
        }
    }
    return undef;
}

sub _getClientForZone {
    return _getClientForReceiverZone(1, shift);
}

# --------------------------------------------------------------------------
# Dedicated Play Trigger Callback: Auto Power-On & Input Source Selector
# --------------------------------------------------------------------------
sub playTriggerCallback {
    my $request = shift;
    my $client  = $request->client();
    return unless $client;

    my $client_id   = $client->id() || 'unknown';
    my $client_name = _clientName($client);
    my $req_str     = $request->getRequestString() || 'play/playlist trigger';
    _debugLog("[EVENT IN] playTriggerCallback from player '$client_name' ($client_id) | Request: '$req_str'");

    my ($rec, $zone) = getClientBinding($client);
    unless ($rec && $zone) {
        _debugLog("[EVENT IN] playTriggerCallback ignored for '$client_name': player MAC does not match configured Receiver 1 or Receiver 2 zones");
        return;
    }

    my $state_key = "$rec:$zone";

    my @p_vals = map { $request->getParam($_) } qw(_p0 _p1 _p2);
    my $is_explicit_pause   = (grep({ defined $_ && $_ eq '1' } @p_vals) || $req_str =~ /\bpause\s+1\b/i);
    my $is_explicit_unpause = (grep({ defined $_ && $_ eq '0' } @p_vals) || $req_str =~ /\bpause\s+0\b/i);

    if ($internal_auto_pause{$state_key}) {
        if ($is_explicit_pause || ($request->isCommand([['pause']]) && !$is_explicit_unpause)) {
            delete $internal_auto_pause{$state_key};
            _debugLog("[EVENT IN] playTriggerCallback handled internal fail-safe auto-pause for '$client_name'");
            return;
        }
        delete $internal_auto_pause{$state_key} if $is_explicit_unpause;
    }

    if ($request->isCommand([['stop']]) ||
        $request->isCommand([['playlist'], ['stop']]) ||
        $request->isCommand([['playlist'], ['jump']]) ||
        $request->isCommand([['playlist'], ['index']]) ||
        $request->isCommand([['time']])) {
        _debugLog("[EVENT IN] playTriggerCallback ignored for '$client_name': command is stop/jump/index/time ('$req_str')");
        return;
    }

    if ($is_explicit_pause) {
        _debugLog("[EVENT IN] playTriggerCallback ignored for '$client_name': explicit pause command ('$req_str')");
        _scheduleIdlePowerOff($rec, $zone, $client, "Explicit Pause Command");
        return;
    }

    if ($client->isPaused() && !$is_explicit_unpause) {
        _debugLog("[EVENT IN] playTriggerCallback ignored for '$client_name': player is paused ('$req_str')");
        return;
    }

    _cancelIdlePowerOff($state_key) if $is_explicit_unpause;

    if ($client->isStopped()) {
        my $is_play_cmd = ($request->isCommand([['play']]) ||
                           $request->isCommand([['playlist'], ['play']]) ||
                           $request->isCommand([['playlist'], ['resume']]) ||
                           $request->isCommand([['playlist'], ['open']]) ||
                           $request->isCommand([['playlist'], ['load']]) ||
                           $request->isCommand([['playlist'], ['loadtracks']]) ||
                           $request->isCommand([['playlist'], ['loadalbum']]));
        unless ($is_play_cmd) {
            _debugLog("[EVENT IN] playTriggerCallback ignored for '$client_name': player is stopped ('$req_str')");
            return;
        }
    }

    _cancelIdlePowerOff($state_key);

    my $configured_source = _getZonePref($rec, $zone, 'source');
    my $is_already_on     = ($receiver_power_state{$state_key} && $receiver_power_state{$state_key} eq 'ON');
    my $is_source_match   = ($receiver_source_state{$state_key} && _isSourceMatch($configured_source, $receiver_source_state{$state_key}));

    if ($client->isPlaying() && $zone_is_playing{$state_key} && $is_already_on && $is_source_match) {
        _debugLog("[EVENT IN] playTriggerCallback ignored for '$client_name': playback already active on Receiver $rec Zone $zone and confirmed ON on correct source ('$req_str')");
        return;
    }

    ensurePowerAndSource($client, $rec, $zone, "Trigger: $req_str");
}

# --------------------------------------------------------------------------
# Central Power & Source Manager: Guarantees Marantz Power-ON and Correct Source
# --------------------------------------------------------------------------
sub ensurePowerAndSource {
    my ($client, $rec, $zone, $reason) = @_;
    return unless $client && $rec && $zone;

    my $client_name = _clientName($client);
    my $ip          = _getTargetIp($rec);
    my $port        = _getTargetPort($rec);

    unless ($ip) {
        _warnLog("[CONFIG] ensurePowerAndSource: Receiver $rec IP address is not configured in settings. Skipping command.");
        return;
    }

    my $state_key = "$rec:$zone";
    my $now       = time();

    if ($last_poweron_time{$state_key} && ($now - $last_poweron_time{$state_key} < 2)) {
        my $elapsed = $now - $last_poweron_time{$state_key};
        _debugLog("[ACTION OUT] Debounce active for Receiver $rec Zone $zone ($elapsed s < 2s). Skipping duplicate dispatch.");
        return;
    }

    $last_poweron_time{$state_key}    = $now;
    $zone_is_playing{$state_key}      = 1;
    $zone_awaiting_resume{$state_key} = 0;
    $mismatch_counter{$state_key}     = 0;
    $match_counter{$state_key}        = 0;

    my $is_already_on    = ($receiver_power_state{$state_key} && $receiver_power_state{$state_key} eq 'ON') ? 1 : 0;
    my $power_on_enabled = _getZonePref($rec, $zone, 'power_on');
    my $power_cmd        = $power_on_enabled ? ($zone eq 'Z2' ? 'Z2ON' : 'ZMON') : undef;
    my $source_cmd       = _getZonePref($rec, $zone, 'source') || ($zone eq 'Z2' ? 'Z2NET' : 'SISAT/CBL');
    my $vol              = (!$is_already_on && _getZonePref($rec, $zone, 'set_volume_on_power')) ? _getZonePref($rec, $zone, 'power_volume') : undef;
    if (defined $vol && $vol ne '') {
        my $max_vol = _getZoneMaxVolume($rec, $zone);
        $vol = int($vol);
        $vol = 0        if $vol < 0;
        $vol = $max_vol if $vol > $max_vol;
    }
    my $sm_log           = ($zone eq 'MV' && _getZonePref($rec, $zone, 'set_sound_mode_on_power')) ? _formatSoundModeCmd(_getZonePref($rec, $zone, 'sound_mode')) : 'DISABLED';
    my $qs_log           = _formatQuickSelectCmd(_getZonePref($rec, $zone, 'quick_select'), $zone) || 'NONE';
    my $delay_log        = _getZoneStartupDelay($rec, $zone);

    _infoLog(sprintf("[TRIGGER] Ensuring Power & Source for Receiver %d Zone %s ('%s') | Reason: %s | PowerCmd: %s | Source: %s | QuickSelect: %s | Delay: %.1fs | SoundMode: %s | InitialVol: %s | AVR: %s",
        $rec, $zone, $client_name, $reason || 'Play Trigger', $power_cmd // 'NONE', $source_cmd // 'NONE', $qs_log, $delay_log, $sm_log || 'DISABLED', defined $vol ? $vol : 'PRESERVED', $is_already_on ? 'ON' : 'STANDBY/UNKNOWN'));

    _sendPowerSourceAndVolume($rec, $ip, $port, $power_cmd, $source_cmd, $zone, $vol, $client, $is_already_on);
}

# --------------------------------------------------------------------------
# Playback Polling Manager: Start or stop background volume polling
# --------------------------------------------------------------------------
sub playbackCallback {
    my $request = shift;
    my $client  = $request ? $request->client() : undef;
    return unless $client;

    my ($rec, $zone) = getClientBinding($client);
    my $client_name  = _clientName($client);
    my $req_str      = $request->getRequestString() || 'playback event';

    _debugLog("[EVENT IN] playbackCallback for '$client_name' (Receiver: " . ($rec || 'None') . ", Zone: " . ($zone || 'None') . ") | Request: '$req_str'");

    if ($rec && $zone) {
        my $state_key = "$rec:$zone";
        if ($client->isStopped()) {
            $zone_is_playing{$state_key} = 0;
            _cancelZoneTimers($state_key);
            _debugLog("[STATUS] Receiver $rec Zone $zone player is STOPPED.");
            _scheduleIdlePowerOff($rec, $zone, $client, "Playback Stopped");
        } elsif ($client->isPaused()) {
            $zone_is_playing{$state_key} = 0;
            my $configured_source = _getZonePref($rec, $zone, 'source');
            my $is_on_lyrion = ($receiver_power_state{$state_key} && $receiver_power_state{$state_key} eq 'ON' &&
                                $receiver_source_state{$state_key} && _isSourceMatch($configured_source, $receiver_source_state{$state_key}));
            if ($is_on_lyrion && !$zone_awaiting_resume{$state_key}) {
                $zone_awaiting_resume{$state_key} = 0;
                $match_counter{$state_key} = 0;
                _debugLog("[STATUS] Receiver $rec Zone $zone player is PAUSED manually by user while on Lyrion source. Auto-Resume disarmed.");
            } else {
                _debugLog("[STATUS] Receiver $rec Zone $zone player is PAUSED (awaiting Marantz return to Lyrion source).");
            }
            _scheduleIdlePowerOff($rec, $zone, $client, "Playback Paused");
        } elsif ($client->isPlaying()) {
            _cancelIdlePowerOff($state_key);
            $zone_awaiting_resume{$state_key} = 0;
            $match_counter{$state_key} = 0;
            _debugLog("[STATUS] Receiver $rec Zone $zone player is PLAYING.");

            my $now = time();
            my $last_start = $last_poweron_time{$state_key} || 0;
            my $configured_source = _getZonePref($rec, $zone, 'source');
            my $receiver_is_on_other_source = ($receiver_source_state{$state_key} && !_isSourceMatch($configured_source, $receiver_source_state{$state_key}));

            my $is_newsong = ($request->isCommand([['playlist'], ['newsong']]) ||
                              $request->isCommand([['playlist'], ['open']]) ||
                              $request->isCommand([['time']]) ||
                              $req_str =~ /\b(?:newsong|open|time)\b/i);
            my $is_already_active = ($zone_is_playing{$state_key} &&
                                     $receiver_power_state{$state_key} && $receiver_power_state{$state_key} eq 'ON' &&
                                     $receiver_source_state{$state_key} && _isSourceMatch($configured_source, $receiver_source_state{$state_key}));

            if ($is_newsong || $is_already_active) {
                $zone_is_playing{$state_key} = 1;
                _debugLog("[PLAYBACK] Track transition, seek or steady playback on '$client_name' (Receiver $rec Zone $zone). Receiver confirmed ON and on correct source. Suppressed redundant commands.");
            } elsif ($now - $last_start > 4 && !$receiver_is_on_other_source && (!$receiver_power_state{$state_key} || $receiver_power_state{$state_key} ne 'ON')) {
                _infoLog("[PLAYBACK SAFETY] Active playback detected on '$client_name' (Receiver $rec Zone $zone). Ensuring Marantz power & source.");
                ensurePowerAndSource($client, $rec, $zone, "Playback active safety: $req_str");
            } else {
                $zone_is_playing{$state_key} = 1;
            }
        }
    }

    checkAndManagePolling();
}

# --------------------------------------------------------------------------
# Send Power-On, Input Source, and Power-On Volume Commands
# --------------------------------------------------------------------------
sub _scheduleZoneTimer {
    my ($state_key, $run_at, $sub) = @_;
    $zone_pending_timers{$state_key} ||= [];
    my $weak_wrapper;
    my $wrapper = sub {
        if (my $list = $zone_pending_timers{$state_key}) {
            @$list = grep { defined $_ && (!defined($weak_wrapper) || $_ != $weak_wrapper) } @$list;
        }
        $sub->() if ref($sub) eq 'CODE';
    };
    $weak_wrapper = $wrapper;
    Scalar::Util::weaken($weak_wrapper);
    push @{ $zone_pending_timers{$state_key} }, $wrapper;
    Slim::Utils::Timers::setTimer(undef, $run_at, $wrapper);
}

sub _sendPowerSourceAndVolume {
    my ($rec, $ip, $port, $power_cmd, $source_cmd, $zone, $initial_volume, $client, $is_already_on) = @_;
    return unless $ip;

    my $state_key = "$rec:$zone";
    my $now = _hiresTime();
    require Slim::Utils::Timers;

    _cancelZoneTimers($state_key);
    $zone_pending_timers{$state_key} = [];
    $last_startup_dispatch_time{$state_key} = $now;

    my $startup_delay         = _getZoneStartupDelay($rec, $zone);
    my $base_delay            = $is_already_on ? 0.0 : $startup_delay;
    my $max_audio_setup_delay = $base_delay;
    my $quick_cmd             = _formatQuickSelectCmd(_getZonePref($rec, $zone, 'quick_select'), $zone);

    # Guard: if Auto Power On is disabled and AVR is known to be in STANDBY, do not send wake-prone commands
    if (! _cleanCmdParam($power_cmd) && !$is_already_on && ($receiver_power_state{$state_key} || '') eq 'STANDBY') {
        _debugLog("[ACTION OUT] Receiver $rec Zone $zone is in STANDBY and Auto Power-On is disabled; skipping source/audio/volume commands.");
        return;
    }

    # 1. Power ON command
    if (my $cleaned_power = _cleanCmdParam($power_cmd)) {
        _debugLog("[ACTION OUT] Receiver $rec: Dispatching Power-ON command: $cleaned_power");
        _sendReceiverCommand($rec, $ip, $port, $cleaned_power, 'Power On');
    }

    # 2. Smart Select / Quick Select OR Input Source Switch
    my $cleaned_source = _cleanCmdParam($source_cmd);
    my $select_cmd     = $quick_cmd || $cleaned_source;
    my $select_label   = $quick_cmd ? 'Smart/Quick Select' : 'Source Switch';

    if ($select_cmd) {
        if ($is_already_on) {
            _debugLog("[ACTION OUT] Receiver $rec already ON. Dispatching $select_label immediately: $select_cmd");
            _sendReceiverCommand($rec, $ip, $port, $select_cmd, $select_label);
            if (!$quick_cmd) {
                _scheduleZoneTimer($state_key, $now + 0.8, sub {
                    _debugLog("[ACTION OUT] Receiver $rec: Re-confirming Source Switch: $select_cmd");
                    _sendReceiverCommand($rec, $ip, $port, $select_cmd, 'Source Switch');
                });
            }
        } else {
            if ($quick_cmd) {
                _debugLog(sprintf("[ACTION OUT] Receiver %d waking from standby. Scheduling %s: %s (+%.1fs)",
                    $rec, $select_label, $select_cmd, $base_delay));
            } else {
                _debugLog(sprintf("[ACTION OUT] Receiver %d waking from standby. Scheduling %s: %s (+%.1fs and +%.1fs retry)",
                    $rec, $select_label, $select_cmd, $base_delay, $base_delay + 2.0));
            }
            _scheduleZoneTimer($state_key, $now + $base_delay, sub {
                _debugLog("[ACTION OUT] Receiver $rec: Dispatching $select_label command: $select_cmd");
                _sendReceiverCommand($rec, $ip, $port, $select_cmd, $select_label);
            });
            if (!$quick_cmd) {
                _scheduleZoneTimer($state_key, $now + $base_delay + 2.0, sub {
                    _debugLog("[ACTION OUT] Receiver $rec: Re-confirming Source Switch after power-up: $select_cmd");
                    _sendReceiverCommand($rec, $ip, $port, $select_cmd, 'Source Switch');
                });
            }
            $max_audio_setup_delay = $base_delay if $max_audio_setup_delay < $base_delay;
        }
    }

    # 2b & 2c. Sound Mode & Room Calibration Preset (Main Zone, initial power-on only)
    if ($zone eq 'MV' && !$is_already_on) {
        my $sound_mode_cmd = _formatSoundModeCmd(_getZonePref($rec, $zone, 'sound_mode'));
        if (_getZonePref($rec, $zone, 'set_sound_mode_on_power') && $sound_mode_cmd) {
            my $sm_delay = $base_delay + 0.3;
            _debugLog(sprintf("[ACTION OUT] Receiver %d: Scheduling initial power-on Sound Mode command: %s (+%.1fs delay)", $rec, $sound_mode_cmd, $sm_delay));
            _scheduleZoneTimer($state_key, $now + $sm_delay, sub {
                _debugLog("[ACTION OUT] Receiver $rec: Executing delayed Sound Mode command on power-on: $sound_mode_cmd");
                _sendSoundModeCommand($ip, $port, $sound_mode_cmd, $zone, $rec);
            });
            $max_audio_setup_delay = $sm_delay if $max_audio_setup_delay < $sm_delay;
        }

        my $room_preset_cmd = _formatRoomPresetCmd(_getZonePref($rec, $zone, 'room_preset'));
        if (_getZonePref($rec, $zone, 'set_room_preset_on_power') && $room_preset_cmd) {
            my $rp_delay = $base_delay + 0.6;
            _debugLog(sprintf("[ACTION OUT] Receiver %d: Scheduling initial power-on Dirac/Audyssey Preset command: %s (+%.1fs delay)", $rec, $room_preset_cmd, $rp_delay));
            _scheduleZoneTimer($state_key, $now + $rp_delay, sub {
                _debugLog("[ACTION OUT] Receiver $rec: Executing delayed Dirac/Audyssey Preset command on power-on: $room_preset_cmd");
                _sendRoomPresetCommand($ip, $port, $room_preset_cmd, $zone, $rec);
            });
            $max_audio_setup_delay = $rp_delay if $max_audio_setup_delay < $rp_delay;
        }
    }

    # 3. Initial Volume (only on initial power-on from Standby/Off)
    if (!$is_already_on && defined $initial_volume && $initial_volume ne '') {
        my $vol = int($initial_volume);
        $vol = 0 if $vol < 0;
        my $max_vol = _getZoneMaxVolume($rec, $zone);
        $vol = $max_vol if $vol > $max_vol;
        my $vol_cmd = ($zone eq 'Z2' ? 'Z2' : 'MV') . sprintf("%02d", $vol);
        my $vol_delay = $base_delay + 0.9;

        _debugLog(sprintf("[ACTION OUT] Receiver %d: Scheduling Power-On Volume: %s (+%.1fs delay)", $rec, $vol_cmd, $vol_delay));
        _scheduleZoneTimer($state_key, $now + $vol_delay, sub {
            _debugLog("[ACTION OUT] Receiver $rec: Dispatching Power-On Volume command: $vol_cmd");
            _sendReceiverCommand($rec, $ip, $port, $vol_cmd, 'Power-On Volume');
            _applyLmsVolumeSync($client, $vol, $now + $vol_delay + 1.5, "[MIXER SYNC] Aligning LMS mixer volume to $vol for client");
        });
        $max_audio_setup_delay = $vol_delay if $max_audio_setup_delay < $vol_delay;
    }

    # 4. Startup Playlist Autoplay on Receiver Power-ON (scheduled strictly after source/mode/preset/volume)
    if (!$is_already_on && $power_cmd) {
        my $autoplay_delay = $max_audio_setup_delay + 0.4;
        $autoplay_delay = 0.4 if $autoplay_delay < 0.4;
        _playConfiguredPlaylist($client, $rec, $zone, "Receiver $rec Plugin Power-On Command", $autoplay_delay);
    }
}

sub _applyLmsVolumeSync {
    my ($client, $vol, $clear_at, $log_msg) = @_;
    return unless $client;
    my $mac = _clientMac($client);
    $syncing_clients{$mac}            = 1;
    $last_marantz_synced_vol{$mac}    = $vol;
    $last_marantz_vol_sync_time{$mac} = time();
    _debugLog("$log_msg $mac") if $log_msg;
    my $exec_ok = eval { $client->execute(['mixer', 'volume', $vol]); 1 };
    eval { $client->volume($vol); } unless $exec_ok;
    require Slim::Utils::Timers;
    if (my $old_timer = delete $sync_unlock_timers{$mac}) {
        eval { Slim::Utils::Timers::killTimers(undef, $old_timer); };
    }
    my $unlock_cb = sub {
        delete $sync_unlock_timers{$mac};
        $syncing_clients{$mac} = 0;
    };
    $sync_unlock_timers{$mac} = $unlock_cb;
    Slim::Utils::Timers::setTimer(undef, $clear_at, $unlock_cb);
}

sub _getClientMute {
    my $client = shift;
    return 0 unless $client;
    # In LMS, Slim::Player::Player::mute() toggles/negates volume! Always read server prefs.
    my $cprefs = ($server_prefs && $server_prefs->can('client'))
        ? eval { $server_prefs->client($client) }
        : undef;
    if ($cprefs && $cprefs->can('get')) {
        my $m = eval { $cprefs->get('mute') };
        return ($m ? 1 : 0) if defined $m;
    }
    my $vol = eval { $client->volume() };
    return (defined $vol && $vol < 0) ? 1 : 0;
}

sub _applyLmsMuteSync {
    my ($client, $mute, $clear_at, $log_msg) = @_;
    return unless $client;
    $mute = $mute ? 1 : 0;
    my $mac = _clientMac($client);
    $mute_syncing_clients{$mac}        = 1;
    $last_marantz_synced_mute{$mac}    = $mute;
    $last_marantz_mute_sync_time{$mac} = time();
    _debugLog("$log_msg $mac") if $log_msg;
    eval { $client->execute(['mixer', 'muting', $mute]); };
    require Slim::Utils::Timers;
    if (my $old_timer = delete $mute_sync_unlock_timers{$mac}) {
        eval { Slim::Utils::Timers::killTimers(undef, $old_timer); };
    }
    my $unlock_cb = sub {
        delete $mute_sync_unlock_timers{$mac};
        $mute_syncing_clients{$mac} = 0;
    };
    $mute_sync_unlock_timers{$mac} = $unlock_cb;
    Slim::Utils::Timers::setTimer(undef, $clear_at, $unlock_cb);
}

# --------------------------------------------------------------------------
# Startup Playlist Autoplay Manager
# --------------------------------------------------------------------------
sub _loadAndPlayPlaylist {
    my ($client, $playlist, $shuffle) = @_;
    return unless $client && defined $playlist && $playlist ne '';

    my $client_name = _clientName($client);
    _infoLog("[AUTOPLAY TASK] Start playlist inladen: '$playlist' voor '$client_name' (Shuffle: $shuffle)");

    eval { $client->execute(['playlist', 'clear']); };
    eval { $client->execute(['playlist', 'shuffle', $shuffle ? 1 : 0]); };

    my $url_to_play = '';
    if ($playlist =~ m{^(?:file|https?|db):}i) {
        $url_to_play = $playlist;
    } elsif (-f $playlist) {
        $url_to_play = "file://$playlist";
    }

    unless ($url_to_play) {
        eval {
            require Slim::Schema;
            my $pl_obj = Slim::Schema->single('Playlist', { 'title' => $playlist })
                      || Slim::Schema->find('Playlist', $playlist)
                      || Slim::Schema->objectForUrl({ 'url' => $playlist, playlist => 1 })
                      || Slim::Schema->objectForUrl({ 'url' => "file://$playlist", playlist => 1 });
            $url_to_play = $pl_obj->url if $pl_obj && eval { $pl_obj->can('url') };
        };
    }

    if ($url_to_play) {
        _infoLog("[AUTOPLAY TASK] Playlist afspelen via URL: $url_to_play");
        eval { $client->execute(['playlist', 'play', $url_to_play]); };
    } else {
        _infoLog("[AUTOPLAY TASK] Playlist afspelen via playlistcontrol / title: $playlist");
        my $before_cnt = eval { Slim::Player::Playlist::count($client) } || 0;
        eval {
            require Slim::Control::Request;
            Slim::Control::Request::executeRequest($client, ['playlistcontrol', 'cmd:load', "playlist_name:$playlist"]);
        };
        my $after_cnt = eval { Slim::Player::Playlist::count($client) } || 0;
        if ($after_cnt == 0 || $after_cnt == $before_cnt) {
            eval { $client->execute(['playlist', 'play', $playlist]); };
        }
    }

    eval { $client->execute(['playlist', 'shuffle', $shuffle ? 1 : 0]); };
    eval { $client->execute(['play']); };
    _infoLog("[AUTOPLAY TASK] Playlist succesvol gestart op '$client_name'!");
}

# --------------------------------------------------------------------------
# Dynamic Playlists (v4.7.1) Manager: Continuous Smart Playlist Execution
# --------------------------------------------------------------------------
sub _loadAndPlayDynamicPlaylist {
    my ($client, $dpl_id, $shuffle) = @_;
    return unless $client && defined $dpl_id && $dpl_id ne '';

    my $client_name = _clientName($client);
    _infoLog("[AUTOPLAY DYNAMIC v4.7.1] Starten van Dynamic Playlist: '$dpl_id' voor '$client_name' (Shuffle: $shuffle)");

    my $clean_id = $dpl_id;
    $clean_id =~ s/^\s+|\s+$//g;

    my @candidate_ids;
    eval {
        require Plugins::MarantzHTTP::Settings;
        my $known = Plugins::MarantzHTTP::Settings::getAvailableDynamicPlaylists(0);
        if ($known && ref($known) eq 'ARRAY') {
            for my $item (@$known) {
                my $iid    = $item->{id} || '';
                my $ititle = $item->{title} || '';
                my $iraw   = $item->{raw_name} || '';
                if (lc($iid) eq lc($clean_id) || lc($ititle) =~ /\b\Q$clean_id\E\b/i || lc($iraw) eq lc($clean_id)) {
                    push @candidate_ids, $iid;
                    last;
                }
            }
        }
    };

    my $stripped = $clean_id;
    $stripped =~ s/\.(sql|dpl|xml)$//i;
    $stripped =~ s/^(dplccustom_|dplcustom_|dplusercustom_|sqlplaylist_|dynamicplaylist_|custom_|dplc_|dpl_|sql_)//i;
    my $lc_stripped = lc($stripped);

    push @candidate_ids,
        $clean_id, lc($clean_id), $stripped, $lc_stripped,
        "dplccustom_$lc_stripped", "sqlplaylist_$lc_stripped", "sqlplaylist_$lc_stripped.sql",
        "$lc_stripped.sql", "custom_$lc_stripped", "dplcustom_$lc_stripped", "dplusercustom_$lc_stripped";

    my %seen_cands;
    @candidate_ids = grep { defined $_ && $_ ne '' && !$seen_cands{$_}++ } @candidate_ids;

    eval { $client->execute(['playlist', 'shuffle', $shuffle ? 1 : 0]); };

    my $activated_id = '';
    my $total_tracks = 0;

    my @dispatch_methods = (
        [ 'client->execute', sub { my $cid = shift; eval { $client->execute(['dynamicplaylist', 'playlist', 'play', $cid]); }; } ],
        [ 'Slim::Control::Request', sub {
            my $cid = shift;
            eval {
                require Slim::Control::Request;
                Slim::Control::Request::executeRequest($client, ['dynamicplaylist', 'playlist', 'play', $cid]);
            };
        } ],
        [ "['dynamicplaylist', 'play', cid]", sub { my $cid = shift; eval { $client->execute(['dynamicplaylist', 'play', $cid]); }; } ],
        [ 'Plugins::DynamicPlayLists::Plugin::playPlaylist', sub {
            my $cid = shift;
            eval {
                require Slim::Utils::PluginManager;
                if (Slim::Utils::PluginManager->isEnabled('Plugins::DynamicPlayLists::Plugin') || eval { require Plugins::DynamicPlayLists::Plugin; 1 }) {
                    Plugins::DynamicPlayLists::Plugin::playPlaylist($client, $cid) if Plugins::DynamicPlayLists::Plugin->can('playPlaylist');
                }
            };
        } ],
    );

    my $before_len    = eval { $client->playlistLength() } || 0;
    my $before_change = eval { $client->playlistChangeTime() };
    my $before_first  = eval {
        my $s = Slim::Player::Playlist::song($client, 0);
        $s ? $s->url : '';
    } || '';

    CID_LOOP:
    for my $cid (@candidate_ids) {
        _infoLog("[AUTOPLAY DYNAMIC v4.7.1] Probeer Dynamic Playlist activatie met ID: '$cid' op '$client_name'...");
        for my $method (@dispatch_methods) {
            my ($label, $fn) = @$method;
            $fn->($cid);
            $total_tracks = eval { $client->playlistLength() } || 0;
            my $after_change = eval { $client->playlistChangeTime() };
            my $after_first  = eval {
                my $s = Slim::Player::Playlist::song($client, 0);
                $s ? $s->url : '';
            } || '';
            my $queue_updated = ($total_tracks > 0) && (
                $before_len == 0 ||
                $total_tracks != $before_len ||
                $after_first ne $before_first ||
                (defined $after_change && defined $before_change && $after_change != $before_change)
            );
            if ($queue_updated) {
                $activated_id = $cid;
                _infoLog("[AUTOPLAY DYNAMIC v4.7.1] Gelukt via $label! Wachtrij bevat $total_tracks tracks (ID: '$cid').");
                last CID_LOOP;
            }
        }
    }

    eval { $client->execute(['play']); };

    if ($activated_id) {
        _infoLog("[AUTOPLAY DYNAMIC v4.7.1] Dynamic Playlist '$activated_id' (invoer: '$dpl_id') succesvol geactiveerd op '$client_name'!");
    } else {
        _warnLog("[AUTOPLAY DYNAMIC v4.7.1] Dynamic Playlist '$dpl_id' kon niet direct worden gevonden onder kandidaat-ID's.");
    }
}

sub _playConfiguredPlaylist {
    my ($client, $rec, $zone, $reason, $delay_sec) = @_;
    return unless $client && $rec && $zone;
    return unless _getZonePref($rec, $zone, 'play_playlist_on_power');

    $delay_sec = 1.0 unless defined $delay_sec && $delay_sec >= 0;

    my $playlist_type = _getZonePref($rec, $zone, 'playlist_type') || 'standard';
    my $playlist = _getZonePref($rec, $zone, $playlist_type eq 'dynamic' ? 'dynamic_playlist' : 'playlist');
    return unless defined $playlist && $playlist ne '';

    my $raw_shuffle = _getZonePref($rec, $zone, 'shuffle') // 0;
    my $shuffle     = ($raw_shuffle == 1) ? 1 : 0;
    my $client_name = _clientName($client);

    if (_getZonePref($rec, $zone, 'play_only_if_empty')) {
        my $is_playing  = eval { $client->isPlaying() } || 0;
        my $queue_count = eval { Slim::Player::Playlist::count($client) };
        $queue_count = eval { scalar(@{Slim::Player::Playlist::playList($client) || []}) } || 0 unless defined $queue_count;
        if ($queue_count > 0 || $is_playing) {
            _infoLog(sprintf("[AUTOPLAY OVERSLAAN] %s '%s' NIET gestart op '%s' (Receiver %d Zone %s): wachtrij bevat %d tracks en 'Alleen als wachtrij leeg is' is actief.",
                ($playlist_type eq 'dynamic' ? 'Dynamic Playlist' : 'Playlist'), $playlist, $client_name, $rec, $zone, $queue_count));
            return;
        }
    }

    my $state_key = "$rec:$zone";
    my $now = time();
    if ($last_playlist_start_time{$state_key} && ($now - $last_playlist_start_time{$state_key} < 10)) {
        _debugLog("[AUTOPLAY] Receiver $rec Zone $zone playlist start onderdrukt (recent trigger actief).");
        return;
    }

    $last_playlist_start_time{$state_key} = $now;
    $last_poweron_time{$state_key}        = $now;
    $zone_is_playing{$state_key}          = 1;
    $zone_awaiting_resume{$state_key}     = 0;

    _infoLog(sprintf("[AUTOPLAY] Receiver %d Inschakelen: Starten van %s '%s' op '%s' (Zone %s, Shuffle: %d, Delay: %.1fs, Reden: %s)",
        $rec, ($playlist_type eq 'dynamic' ? 'Dynamic Playlist' : 'Standaard Playlist'),
        $playlist, $client_name, $zone, $shuffle, $delay_sec, $reason || 'Power On'));

    my $now_hires = _hiresTime();
    require Slim::Utils::Timers;

    my $play_task = sub {
        if ($playlist_type eq 'dynamic') {
            _loadAndPlayDynamicPlaylist($client, $playlist, $shuffle);
        } else {
            _loadAndPlayPlaylist($client, $playlist, $shuffle);
        }
    };

    _scheduleZoneTimer($state_key, $now_hires + $delay_sec, $play_task);
}

# --------------------------------------------------------------------------
# HTTP Request Dispatcher: Fully asynchronous native LMS networking
# --------------------------------------------------------------------------
sub _sendHttpRequest {
    my $url = shift;
    return unless $url;

    _debugLog("[HTTP OUT] GET $url");
    eval {
        require Slim::Networking::SimpleAsyncHTTP;
        my $http = Slim::Networking::SimpleAsyncHTTP->new(
            sub {
                my $res = shift;
                my $code = eval { $res->responseCode() } || 200;
                _debugLog("[HTTP RESP] $url -> Success (HTTP $code)");
            },
            sub {
                my ($http, $error) = @_;
                _warnLog("[HTTP ERROR] $url -> Failed/Timeout: " . ($error || 'Network timeout or unreachable'));
            },
            { timeout => 3 }
        );
        $http->get($url);
    };
    _warnLog("[HTTP WARN] SimpleAsyncHTTP error: $@") if $@;
}

# --------------------------------------------------------------------------
# Volume Sync: Lyrion -> Marantz (User moves LMS slider -> sent to AVR)
# --------------------------------------------------------------------------
sub volumeCallback {
    my $request = shift;
    my $client  = $request ? $request->client() : undef;
    return unless $client && $request->isCommand([['mixer'], ['volume']]);
    return if eval { $request->can('isQuery') && $request->isQuery() };
    my $param_val = eval { $request->getParam('_newvalue') };
    return if defined($param_val) && $param_val eq '?';

    my $mac         = _clientMac($client);
    my $client_name = _clientName($client);

    if ($syncing_clients{$mac}) {
        my $cur_raw = $client->volume();
        my ($s_rec, $s_zone) = getClientBinding($client);
        if ($s_rec && $s_zone && _getReceiverPref($s_rec, 'sync_volume') && defined($cur_raw) && int($cur_raw) > _getZoneMaxVolume($s_rec, $s_zone)) {
            _debugLog("[MIXER LOOP GUARD] Volume $cur_raw exceeds zone max during sync window; enforcing clamp.");
        } else {
            _debugLog("[MIXER LOOP GUARD] Volume change for $mac suppressed (originates from Marantz sync).");
            return;
        }
    }

    my ($rec, $zone) = getClientBinding($client);
    unless ($rec && $zone) {
        _debugLog("[VOLUME] Player '$client_name' ($mac) does not match Receiver 1 or Receiver 2 MAC.");
        return;
    }

    unless (_getReceiverPref($rec, 'sync_volume')) {
        _debugLog("[VOLUME] Volume sync disabled for Receiver $rec.");
        return;
    }

    my $raw_vol = $client->volume();
    return if !defined($raw_vol) || $raw_vol < 0;

    my $max_vol = _getZoneMaxVolume($rec, $zone);
    if (_isFixedOutputClient($client) && $raw_vol >= 100) {
        my $is_abs_100 = (!defined($param_val) || $param_val =~ /^\s*100(?:\.0+)?\s*$/) ? 1 : 0;
        if ($is_abs_100 || _isFixedVolGuardActive($mac)) {
            _infoLog("[FIXED VOL GUARD] Suppressing 100% volume spike from fixed-output player '$client_name' ($mac) -> Receiver $rec Zone $zone.");
            _resyncFixedClientFromAvr($client, $rec, $zone, "Suppressed 100% spike in volumeCallback");
            return;
        }
    }

    my $volume = int($raw_vol);
    $volume = 98 if $volume > 98;

    my $clamped = 0;
    if ($volume > $max_vol) {
        _infoLog("[MAX VOLUME] Receiver $rec Zone $zone clamping LMS volume $volume -> $max_vol for '$client_name'.");
        $volume  = $max_vol;
        $clamped = 1;
    }

    my $now = time();
    if (defined $last_marantz_synced_vol{$mac} && $last_marantz_synced_vol{$mac} == $volume && ($now - ($last_marantz_vol_sync_time{$mac} || 0) < 3)) {
        _debugLog("[MIXER ECHO GUARD] Volume $volume matches recent Marantz sync, suppressing echo back to AVR.");
        if ($clamped) {
            _applyLmsVolumeSync($client, $max_vol, _hiresTime() + 1.5, "[MAX VOLUME] Clamping LMS mixer volume to $max_vol for");
        }
        return;
    }

    my $ip   = _getTargetIp($rec);
    my $port = _getTargetPort($rec);
    unless ($ip) {
        _debugLog("[VOLUME] Receiver $rec IP not configured, skipping volume sync for '$client_name'");
        if ($clamped) {
            _applyLmsVolumeSync($client, $max_vol, _hiresTime() + 1.5, "[MAX VOLUME] Clamping LMS mixer volume to $max_vol for");
        }
        return;
    }

    my $vol_formatted = sprintf("%02d", $volume);
    my $vol_cmd       = "$zone$vol_formatted";
    $last_lms_vol_tx{"$rec:$zone"} = { vol => $volume, time => _hiresTime() };

    my $transport = _sendReceiverCommand($rec, $ip, $port, $vol_cmd, 'Volume Sync', { quiet_log => 1 });
    if ($clamped) {
        _applyLmsVolumeSync($client, $max_vol, _hiresTime() + 1.5, "[MAX VOLUME] Clamping LMS mixer volume to $max_vol for");
    }
    return unless $transport;
    _infoLog("[VOLUME OUT] LMS '$client_name' ($volume) -> Receiver $rec (Zone $zone) via " . uc($transport) . ": $vol_cmd");

}

# --------------------------------------------------------------------------
# Mute Sync: Lyrion -> Marantz (User toggles LMS mute -> sent to AVR)
# --------------------------------------------------------------------------
sub mutingCallback {
    my $request = shift;
    my $client  = $request ? $request->client() : undef;
    return unless $client && $request->isCommand([['mixer'], ['muting']]);
    return if eval { $request->can('isQuery') && $request->isQuery() };

    my $mac         = _clientMac($client);
    my $client_name = _clientName($client);
    if ($mute_syncing_clients{$mac}) {
        _debugLog("[MIXER LOOP GUARD] Mute change for $mac suppressed (originates from Marantz sync).");
        return;
    }

    my ($rec, $zone) = getClientBinding($client);
    unless ($rec && $zone) {
        _debugLog("[MUTE] Player '$client_name' ($mac) does not match Receiver 1 or Receiver 2 MAC.");
        return;
    }
    unless (_getReceiverPref($rec, 'sync_volume')) {
        _debugLog("[MUTE] Volume/mute sync disabled for Receiver $rec.");
        return;
    }

    my $param_val = eval { $request->getParam('_newvalue') };
    return if defined($param_val) && $param_val eq '?';
    my $mute;
    if (defined $param_val && $param_val =~ /^[01]$/) {
        $mute = int($param_val);
    } else {
        $mute = _getClientMute($client);
    }

    my $now = time();
    if (defined $last_marantz_synced_mute{$mac} && $last_marantz_synced_mute{$mac} == $mute && ($now - ($last_marantz_mute_sync_time{$mac} || 0) < 3)) {
        _debugLog("[MIXER ECHO GUARD] Mute $mute matches recent Marantz sync, suppressing echo back to AVR.");
        return;
    }

    my $ip   = _getTargetIp($rec);
    my $port = _getTargetPort($rec);
    unless ($ip) {
        _debugLog("[MUTE] Receiver $rec IP not configured, skipping mute sync for '$client_name'");
        return;
    }

    my $mute_cmd = ($zone eq 'Z2')
        ? ($mute ? 'Z2MUON' : 'Z2MUOFF')
        : ($mute ? 'MUON'   : 'MUOFF');

    $last_lms_mute_tx{"$rec:$zone"} = { mute => $mute, time => _hiresTime() };
    my $transport = _sendReceiverCommand($rec, $ip, $port, $mute_cmd, 'Mute Sync', { quiet_log => 1 });
    return unless $transport;
    _infoLog("[MUTE OUT] LMS '$client_name' (mute=$mute) -> Receiver $rec (Zone $zone) via " . uc($transport) . ": $mute_cmd");
}

# --------------------------------------------------------------------------
# Playback Monitoring & Per-Receiver Adaptive Polling Management
# --------------------------------------------------------------------------
sub shouldPollReceiver {
    my $rec = shift || 1;
    return 0 unless _isReceiverEnabled($rec);
    return 1 if _getReceiverPref($rec, 'sync_volume');

    for my $zone (@ZONES) {
        return 1 if _getZonePref($rec, $zone, 'play_playlist_on_power');
        return 1 if _getZonePref($rec, $zone, 'pause_on_off_or_source');
        return 1 if _getZonePref($rec, $zone, 'resume_on_source');
        return 1 if $zone_idle_timers{"$rec:$zone"};
    }

    my @clients = eval { Slim::Player::Client::clients() };
    for my $client (@clients) {
        if ($client && $client->isPlaying()) {
            my ($c_rec) = getClientBinding($client);
            return 1 if $c_rec && $c_rec == $rec;
        }
    }

    return 0;
}

sub shouldPollMarantz {
    for my $rec (@RECEIVERS) {
        return 1 if shouldPollReceiver($rec);
    }
    return 0;
}

sub _getActivePollInterval {
    my $rec = shift || 1;
    my $raw = _getReceiverPref($rec, 'poll_interval');
    my $interval = (defined $raw && $raw ne '') ? int($raw) : 2;
    $interval = 2  if $interval < 1;
    $interval = 10 if $interval > 10;
    return $interval;
}

sub _getStandbyPollInterval {
    my $rec = shift || 1;
    my $raw = _getReceiverPref($rec, 'standby_poll_interval');
    my $interval = (defined $raw && $raw ne '') ? int($raw) : 15;
    return 0 if $interval <= 0;
    $interval = 5  if $interval < 5;
    $interval = 60 if $interval > 60;
    my $active = _getActivePollInterval($rec);
    $interval = $active if $interval < $active;
    return $interval;
}

sub _isReceiverIdleStandby {
    my $rec = shift || 1;
    my $now = time();
    my $has_known_standby = 0;

    for my $zone (@ZONES) {
        my $state_key = "$rec:$zone";
        return 0 if $zone_is_playing{$state_key};
        return 0 if $zone_idle_timers{$state_key};
        return 0 if ($now - ($last_poweron_time{$state_key} || 0)) < 15;

        my $client = _getClientForReceiverZone($rec, $zone);
        return 0 if $client && eval { $client->isPlaying() };

        my $pwr = $receiver_power_state{$state_key};
        if (defined $pwr && $pwr eq 'ON' && ($receiver_http_errors{$rec} || 0) < 2) {
            return 0;
        }
        if (defined $pwr && $pwr eq 'STANDBY') {
            $has_known_standby = 1;
        }
    }

    return 1 if $has_known_standby;
    return 1 if ($receiver_http_errors{$rec} || 0) >= 2;
    return 0;
}

sub _effectiveReceiverPollInterval {
    my $rec = shift || 1;
    my $active_int  = _getActivePollInterval($rec);
    my $standby_int = _getStandbyPollInterval($rec);

    if (_isTelnetConnected($rec)) {
        # Telnet push provides instant state/volume updates; keep a slow HTTP safety resync
        my $resync_int = ($standby_int > 30) ? $standby_int : 30;
        return $resync_int;
    }

    if ($standby_int > 0 && _isReceiverIdleStandby($rec)) {
        return $standby_int;
    }

    return $active_int;
}

sub _effectivePollInterval {
    my $interval = _effectiveReceiverPollInterval(1);
    if ($prefs->get('r2_enabled')) {
        my $int2 = _effectiveReceiverPollInterval(2);
        $interval = $int2 if $int2 < $interval;
    }
    return $interval;
}

sub checkAndManagePolling {
    syncTelnetConnections();

    for my $rec (@RECEIVERS) {
        if (shouldPollReceiver($rec)) {
            my $desired = _effectiveReceiverPollInterval($rec);
            my $current = $receiver_poll_interval_used{$rec};
            if (!$receiver_poll_timers{$rec} || !defined($current) || $current != $desired) {
                _debugLog("[POLL MANAGER] Receiver $rec: Ensuring adaptive polling timer (interval=${desired}s, telnet=" . getTelnetStatus($rec) . ").");
                _scheduleReceiverPoll($rec, $desired);
            }
        } else {
            if ($receiver_poll_timers{$rec}) {
                _debugLog("[POLL MANAGER] Receiver $rec: No active player or sync enabled. Stopping polling timer.");
                _stopReceiverPollTimer($rec);
            }
        }
    }
}

sub startPollingTimer {
    for my $rec (@RECEIVERS) {
        _stopReceiverPollTimer($rec);
        next unless shouldPollReceiver($rec);
        _scheduleReceiverPoll($rec, _effectiveReceiverPollInterval($rec));
    }
}

sub stopPollingTimer {
    for my $rec (@RECEIVERS) {
        _stopReceiverPollTimer($rec);
    }
    require Slim::Utils::Timers;
    eval { Slim::Utils::Timers::killTimers(undef, \&pollTimerCallback); };
}

sub _stopReceiverPollTimer {
    my $rec = shift || 1;
    require Slim::Utils::Timers;
    if (my $cb = delete $receiver_poll_timers{$rec}) {
        eval { Slim::Utils::Timers::killTimers(undef, $cb); };
    }
    delete $receiver_poll_interval_used{$rec};
}

sub _scheduleReceiverPoll {
    my ($rec, $interval) = @_;
    return unless $rec;

    _stopReceiverPollTimer($rec);
    return unless shouldPollReceiver($rec);

    $interval = _effectiveReceiverPollInterval($rec) unless defined $interval;
    $receiver_poll_interval_used{$rec} = $interval;

    require Slim::Utils::Timers;
    my $cb;
    $cb = sub {
        delete $receiver_poll_timers{$rec};
        _pollReceiverTick($rec);
    };
    $receiver_poll_timers{$rec} = $cb;
    Slim::Utils::Timers::setTimer(undef, _hiresTime() + $interval, $cb);
}

sub _rescheduleReceiverPoll {
    my $rec = shift || 1;
    return unless shouldPollReceiver($rec);
    my $desired = _effectiveReceiverPollInterval($rec);
    my $prev    = $receiver_poll_interval_used{$rec};
    if (!$receiver_poll_timers{$rec} || !defined($prev) || $prev != $desired) {
        _debugLog(sprintf("[ADAPTIVE POLL] Receiver %d interval updated: %ss -> %ss (telnet=%s)",
            $rec, defined($prev) ? $prev : 'none', $desired, getTelnetStatus($rec)));
        _scheduleReceiverPoll($rec, $desired);
    }
}

sub _pollReceiverTick {
    my $rec = shift || 1;
    unless (shouldPollReceiver($rec)) {
        _debugLog("[POLL TIMER] Receiver $rec condition not met during tick. Polling paused.");
        _stopReceiverPollTimer($rec);
        return;
    }

    if (_isTelnetConnected($rec)) {
        _checkTelnetKeepalive($rec);
    }

    pollReceiverZones($rec);

    my $next_interval = _effectiveReceiverPollInterval($rec);
    _scheduleReceiverPoll($rec, $next_interval);
}

sub pollTimerCallback {
    for my $rec (@RECEIVERS) {
        _pollReceiverTick($rec) if shouldPollReceiver($rec);
    }
}

# --------------------------------------------------------------------------
# Volume Sync & Status Polling: Marantz -> Lyrion (HTTP + Adaptive Poll)
# --------------------------------------------------------------------------
sub pollReceiverZones {
    my $rec = shift || 1;
    return unless _isReceiverEnabled($rec) && shouldPollReceiver($rec);

    my $ip   = _getTargetIp($rec);
    my $port = _getTargetPort($rec);
    return unless $ip;

    for my $zone (@ZONES) {
        my $client = _getClientForReceiverZone($rec, $zone);
        my $force_control = $Plugins::MarantzHTTP::Control::POLL_WITHOUT_CLIENT ? 1 : 0;
        next unless $client || $force_control;
        if ($zone eq 'Z2') {
            next unless (_getZonePref($rec, 'Z2', 'mac') ||
                         _getZonePref($rec, 'Z2', 'power_on') ||
                         _getZonePref($rec, 'Z2', 'play_playlist_on_power') ||
                         $force_control);
        }
        my $zone_label = ($zone eq 'MV') ? 'Main Zone' : 'Zone 2';
        _debugLog("[POLL OUT] Polling Receiver $rec $zone_label XML status from $ip:$port...");
        _queryMarantzStatus($rec, $ip, $port, $zone, $ZONE_STATUS_ENDPOINTS{$zone}, $client);
    }
}

sub pollActiveMarantzZones {
    for my $rec (@RECEIVERS) {
        pollReceiverZones($rec);
    }
}

sub detectBrandFromText {
    my $text = shift;
    return '' unless defined $text && $text ne '';
    return 'denon'   if $text =~ /(?:\bdenon\b|\bavr-|\bavc-|\bdra-|\bdnr-)/i;
    return 'marantz' if $text =~ /(?:\bmarantz\b|\bcinema\s*\d+|\bsr\d{3,4}\b|\bnr\d{3,4}\b|\bav\d{2,4}\b|\bmodel\s*\d+|\bpm\d+|\bm-cr)/i;
    return '';
}

sub _recordReceiverDeviceInfo {
    my ($rec, $content) = @_;
    return unless defined $content && $content ne '';
    $rec = ($rec && $rec == 2) ? 2 : 1;

    my $model = _extractFirstXmlTag($content, qw(ModelName ManualModelName DeviceModel FriendlyName));
    if (defined $model && $model ne '') {
        $model =~ s/^\s+|\s+$//g;
        $receiver_model_state{$rec} = $model if $model ne '';
    }

    my $brand_code = _extractXmlTagValue($content, 'BrandCode');
    my $detected = '';
    if (defined $brand_code && $brand_code =~ /^\s*(\d+)\s*$/) {
        $detected = 'denon'   if int($1) == 0;
        $detected = 'marantz' if int($1) == 1;
    }
    if (!$detected) {
        for my $candidate (
            _extractXmlTagValue($content, 'ModelName'),
            _extractXmlTagValue($content, 'ManualModelName'),
            _extractXmlTagValue($content, 'DeviceModel'),
            _extractXmlTagValue($content, 'FriendlyName'),
        ) {
            my $b = detectBrandFromText($candidate);
            if ($b) { $detected = $b; last; }
        }
    }
    $receiver_brand_detected{$rec} = $detected if $detected;

    if ($content =~ /<Dirac(?:Live|Slot)?\b[^>]*>(?:<value>)?\s*(1|2|3|SLOT\s*[123]|ON)\b/i) {
        $receiver_roomeq_detected{$rec}{dirac} = 1;
    }
    if ($content =~ /<(?:MultEQ|Audyssey)\b[^>]*>(?:<value>)?\s*(AUDYSSEY|FLAT|BYP\.?LR|REFERENCE|ON)\b/i) {
        $receiver_roomeq_detected{$rec}{audyssey} = 1;
    }
}

sub _probeDeviceInfoOnce {
    my ($rec, $ip, $port) = @_;
    return if $receiver_brand_detected{$rec};
    my $now = time();
    return if $deviceinfo_probed{$rec} && ($now - $deviceinfo_probed{$rec}) < 300;
    $deviceinfo_probed{$rec} = $now;

    my $url = "http://$ip:$port/goform/Deviceinfo.xml";
    eval {
        require Slim::Networking::SimpleAsyncHTTP;
        my $http = Slim::Networking::SimpleAsyncHTTP->new(
            sub {
                my $res = shift;
                my $c = eval { $res->content() } || eval { $res->result() } || '';
                _recordReceiverDeviceInfo($rec, $c) if $c;
            },
            sub {},
            { timeout => 3 }
        );
        $http->get($url);
    };
}

sub getEffectiveReceiverBrand {
    my $rec = shift || 1;
    $rec = ($rec && $rec == 2) ? 2 : 1;
    my $pref = lc(_getReceiverPref($rec, 'receiver_brand') || 'auto');
    return $pref if $pref eq 'marantz' || $pref eq 'denon';
    return $receiver_brand_detected{$rec} if $receiver_brand_detected{$rec};

    for my $z ('MV', 'Z2') {
        my $qs = uc(_getZonePref($rec, $z, 'quick_select') || '');
        return 'marantz' if $qs =~ /^(?:MS|Z2)SMART/;
        return 'denon'   if $qs =~ /^(?:MS|Z2)QUICK/;
    }
    return 'unknown';
}

sub getEffectiveRoomEq {
    my $rec = shift || 1;
    $rec = ($rec && $rec == 2) ? 2 : 1;
    my $pref = lc(_getReceiverPref($rec, 'room_eq_type') || 'auto');
    return $pref if $pref =~ /^(?:dirac|audyssey|both|none)$/;

    my $det = $receiver_roomeq_detected{$rec};
    if ($det) {
        return 'both'     if $det->{dirac} && $det->{audyssey};
        return 'dirac'    if $det->{dirac};
        return 'audyssey' if $det->{audyssey};
    }

    my $rp = uc(_getZonePref($rec, 'MV', 'room_preset') || '');
    return 'dirac'    if $rp =~ /^PSDIRAC/;
    return 'audyssey' if $rp =~ /^PS(?:MULTEQ|DYNEQ|DYNVOL)/;
    return 'both';
}

sub getDetectedReceiverModel {
    my $rec = shift || 1;
    $rec = ($rec && $rec == 2) ? 2 : 1;
    return $receiver_model_state{$rec} || '';
}

# --------------------------------------------------------------------------
# SSDP / UPnP Network Auto-Discovery for Denon & Marantz AVRs (with Subnet Fallback)
# --------------------------------------------------------------------------
our $SSDP_TEST_DISCOVERY_FN;

sub _buildSsdpSearchRequest {
    my ($st, $mx) = @_;
    $st ||= 'upnp:rootdevice';
    $mx = int($mx || 2);
    $mx = 1 if $mx < 1;
    $mx = 3 if $mx > 3;
    return join("\r\n",
        'M-SEARCH * HTTP/1.1',
        'HOST: 239.255.255.250:1900',
        'MAN: "ssdp:discover"',
        "MX: $mx",
        "ST: $st",
        '', ''
    );
}

sub _decodeBasicXmlEntities {
    my $s = shift;
    return '' unless defined $s;
    $s =~ s/&amp;/&/gi;
    $s =~ s/&lt;/</gi;
    $s =~ s/&gt;/>/gi;
    $s =~ s/&quot;/"/gi;
    $s =~ s/&apos;/'/gi;
    return $s;
}

sub parseSsdpResponse {
    my ($raw, $peer_ip) = @_;
    return undef unless defined $raw && $raw ne '';

    my %headers;
    for my $line (split /\r?\n/, $raw) {
        if ($line =~ /^([A-Za-z0-9_-]+)\s*:\s*(.*)$/) {
            my ($k, $v) = (lc($1), $2);
            $v =~ s/^\s+|\s+$//g;
            $headers{$k} = $v unless exists $headers{$k};
        }
    }

    my $location = $headers{location} || '';
    my $ip       = $peer_ip || '';
    my $ssdp_port = '';

    if ($location =~ m{^https?://\[?([^\]/:]+)\]?(?::(\d+))?(?:/|$)}i) {
        my ($host, $lport) = ($1, $2);
        $ip = $host if $host && (!$ip || $host =~ /^\d{1,3}(?:\.\d{1,3}){3}$/);
        $ssdp_port = $lport if defined $lport && $lport ne '';
    }

    $ip =~ s/^\s+|\s+$//g;
    return undef unless $ip && $ip =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
    return undef unless $location || $headers{usn} || $headers{server} || $headers{st} || $headers{nt};

    return {
        ip        => $ip,
        ssdp_port => $ssdp_port,
        location  => $location,
        server    => $headers{server} || '',
        st        => $headers{st} || $headers{nt} || '',
        usn       => $headers{usn} || '',
    };
}

sub parseUpnpDeviceDescriptionXml {
    my $xml = shift;
    return {} unless defined $xml && $xml ne '';

    my $friendly     = _decodeBasicXmlEntities(_extractXmlTagValue($xml, 'friendlyName') || '');
    my $manufacturer = _decodeBasicXmlEntities(_extractXmlTagValue($xml, 'manufacturer') || '');
    my $model_name   = _decodeBasicXmlEntities(_extractXmlTagValue($xml, 'modelName')    || '');
    my $model_num    = _decodeBasicXmlEntities(_extractXmlTagValue($xml, 'modelNumber')  || '');
    my $serial       = _decodeBasicXmlEntities(_extractXmlTagValue($xml, 'serialNumber') || '');
    my $udn          = _decodeBasicXmlEntities(_extractXmlTagValue($xml, 'UDN')          || '');

    my $brand = detectBrandFromText(join(' ', grep { $_ ne '' } ($manufacturer, $model_name, $model_num, $friendly)));
    return {
        friendly_name => $friendly,
        manufacturer  => $manufacturer,
        model_name    => $model_name,
        model_number  => $model_num,
        serial        => $serial,
        udn           => $udn,
        brand         => $brand,
    };
}

sub isDenonMarantzCandidate {
    my $meta = shift;
    return 0 unless $meta && ref($meta) eq 'HASH';
    return 1 if $meta->{goform_verified};

    my $brand = lc($meta->{brand} || '');
    return 1 if $brand eq 'marantz' || $brand eq 'denon';

    my $combined = _decodeBasicXmlEntities(join(' ', grep { defined $_ && $_ ne '' } (
        $meta->{manufacturer}, $meta->{model_name}, $meta->{model_number},
        $meta->{friendly_name}, $meta->{model}, $meta->{server}, $meta->{location},
        $meta->{st}, $meta->{usn},
    )));
    return 1 if detectBrandFromText($combined);
    return 1 if $combined =~ /(?:sound\s*united|d\s*&\s*m|dm\s*holdings|heos|aios_device|act-denon)/i;
    return 0;
}

sub _isClearlyOtherManufacturer {
    my $meta = shift;
    return 0 unless $meta && ref($meta) eq 'HASH';
    return 0 if isDenonMarantzCandidate($meta);
    my $text = lc(_decodeBasicXmlEntities(join(' ', grep { defined $_ && $_ ne '' } (
        $meta->{manufacturer}, $meta->{model_name}, $meta->{friendly_name}, $meta->{server}
    ))));
    return 0 unless $text ne '';
    return 1 if $text =~ /(?:sonos|samsung|lg\s*electronics|sony|apple|google|chromecast|amazon|synology|qnap|tp-?link|netgear|asus|avm|fritz|ubiquiti|unifi|mikrotik|linksys|d-?link|belkin|philips|hue|ikea|shelly|espressif|roku|bose|yamaha|onkyo|pioneer|logitech|hewlett-?packard|\bhp\b|epson|brother|canon|plex|emby|jellyfin|kodi|home\s*assistant|lyrion|squeezebox)/i;
    return 0;
}

sub _inferControlRoomEqFromMeta {
    my ($xml, $model, $brand) = @_;
    $xml ||= '';
    my $has_dirac    = ($xml =~ /<Dirac(?:Live|Slot)?\b[^>]*>(?:<value>)?\s*(1|2|3|SLOT\s*[123]|ON)\b/i) ? 1 : 0;
    my $has_audyssey = ($xml =~ /<(?:MultEQ|Audyssey)\b[^>]*>(?:<value>)?\s*(AUDYSSEY|FLAT|BYP\.?LR|REFERENCE|ON)\b/i) ? 1 : 0;
    return 'both'     if $has_dirac && $has_audyssey;
    return 'dirac'    if $has_dirac;
    return 'audyssey' if $has_audyssey;
    return 'both';
}

sub _isUsableLanIpv4 {
    my $ip = shift;
    return 0 unless defined $ip && $ip =~ /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/;
    my ($a, $b, $c, $d) = ($1, $2, $3, $4);
    return 0 if $a > 255 || $b > 255 || $c > 255 || $d > 255;
    return 0 if $a == 0 || $a == 127 || $a >= 224;
    return 0 if $a == 169 && $b == 254;
    return 1;
}

sub _extractSubnet24 {
    my $ip = shift;
    return '' unless _isUsableLanIpv4($ip);
    if ($ip =~ /^(\d{1,3}\.\d{1,3}\.\d{1,3})\.\d{1,3}$/) {
        return $1;
    }
    return '';
}

sub _isDockerBridgeSubnet {
    my $sub24 = shift || '';
    return ($sub24 =~ /^172\.(?:1[7-9]|2\d|3[01])\./) ? 1 : 0;
}

sub _collectDiscoveryTargets {
    my $opts = shift || {};
    my $max_subnets = defined($opts->{max_subnets}) ? int($opts->{max_subnets}) : 2;
    $max_subnets = 1 if $max_subnets < 1;
    $max_subnets = 4 if $max_subnets > 4;

    my (%seen_direct, @direct_ips);
    my $add_direct = sub {
        my $ip = shift;
        return unless defined $ip;
        $ip =~ s/^\s+|\s+$//g;
        return unless _isUsableLanIpv4($ip);
        return if $seen_direct{$ip}++;
        push @direct_ips, $ip;
    };

    for my $list ($opts->{ip_hints}, $opts->{saved_ips}) {
        next unless $list && ref($list) eq 'ARRAY';
        $add_direct->($_) for @$list;
    }

    my (%seen_sub, @subnets);
    my $add_sub_ip = sub {
        my $ip = shift;
        my $sub24 = _extractSubnet24($ip);
        return unless $sub24 ne '';
        return if $seen_sub{$sub24}++;
        push @subnets, $sub24;
    };

    for my $ip (@direct_ips) {
        $add_sub_ip->($ip);
    }
    if ($opts->{player_ips} && ref($opts->{player_ips}) eq 'ARRAY') {
        $add_sub_ip->($_) for @{ $opts->{player_ips} };
    }
    $add_sub_ip->($opts->{client_ip}) if $opts->{client_ip};

    if ($opts->{server_ips} && ref($opts->{server_ips}) eq 'ARRAY') {
        my @non_docker = grep { !_isDockerBridgeSubnet(_extractSubnet24($_)) } @{ $opts->{server_ips} };
        my @docker     = grep {  _isDockerBridgeSubnet(_extractSubnet24($_)) } @{ $opts->{server_ips} };
        $add_sub_ip->($_) for (@non_docker, @docker);
    }

    splice(@subnets, $max_subnets) if scalar(@subnets) > $max_subnets;

    return {
        direct_ips => \@direct_ips,
        subnets    => \@subnets,
    };
}

sub _getLocalLanIpv4Addresses {
    my (%seen, @ips);
    my $add = sub {
        my $ip = shift;
        return unless _isUsableLanIpv4($ip);
        return if $seen{$ip}++;
        push @ips, $ip;
    };

    eval {
        require Slim::Utils::Network;
        if (Slim::Utils::Network->can('serverAddr')) {
            $add->(Slim::Utils::Network::serverAddr());
        }
    };

    # Instant routing-table local IP lookup (no packet sent)
    eval {
        require IO::Socket::INET;
        my $udp = IO::Socket::INET->new(Proto => 'udp', PeerAddr => '1.1.1.1', PeerPort => 80);
        if ($udp) {
            $add->($udp->sockhost());
            close($udp);
        }
    };

    # Pure-file Linux /proc/net/fib_trie local interface scan (zero fork overhead)
    if (-r '/proc/net/fib_trie') {
        eval {
            open(my $fh, '<', '/proc/net/fib_trie') or die;
            my $prev_ip = '';
            while (my $line = <$fh>) {
                if ($line =~ /\|\-\-\s+(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})\s*$/) {
                    $prev_ip = $1;
                } elsif ($line =~ /\/32\s+host\s+LOCAL/ && $prev_ip) {
                    $add->($prev_ip);
                    $prev_ip = '';
                }
            }
            close($fh);
        };
    }

    return \@ips;
}

sub buildSsdpDiscoveryList {
    my $items = shift || [];
    my %by_ip;

    for my $item (@$items) {
        next unless $item && ref($item) eq 'HASH';
        my $ip = $item->{ip} || '';
        next unless $ip =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
        next unless isDenonMarantzCandidate($item);

        my $port = $item->{control_port} || '';
        if (!$port) {
            $port = ($item->{ssdp_port} && $item->{ssdp_port} eq '80') ? '80' : '8080';
        }

        my $brand = lc($item->{brand} || '');
        if (!$brand || $brand eq 'unknown') {
            $brand = detectBrandFromText(join(' ', grep { defined $_ } (
                $item->{manufacturer}, $item->{model}, $item->{model_name}, $item->{friendly_name}
            ))) || '';
        }

        my $model = $item->{model} || $item->{model_name} || $item->{friendly_name} || '';
        $model =~ s/^\s+|\s+$//g;
        if (!$model) {
            $model = ($brand eq 'marantz') ? 'Marantz AVR' : ($brand eq 'denon' ? 'Denon AVR' : 'Marantz / Denon AVR');
        }

        my $friendly = $item->{friendly_name} || '';
        $friendly =~ s/^\s+|\s+$//g;
        my $title = $model;
        if ($friendly && lc($friendly) ne lc($model) && index(lc($friendly), lc($model)) == -1) {
            $title = "$friendly ($model)";
        }

        my $entry = {
            ip              => $ip,
            port            => "$port",
            brand           => $brand,
            model           => $model,
            friendly_name   => $friendly,
            manufacturer    => $item->{manufacturer} || '',
            power           => $item->{power} || 'UNKNOWN',
            room_eq         => $item->{room_eq} || 'both',
            goform_verified => $item->{goform_verified} ? 1 : 0,
            location        => $item->{location} || '',
            label           => "$title - $ip:$port",
        };

        my $prev = $by_ip{$ip};
        if (!$prev) {
            $by_ip{$ip} = $entry;
        } else {
            my $prev_score = ($prev->{goform_verified} ? 10 : 0) + ($prev->{brand} ? 2 : 0) + ($prev->{friendly_name} ? 1 : 0);
            my $new_score  = ($entry->{goform_verified} ? 10 : 0) + ($entry->{brand} ? 2 : 0) + ($entry->{friendly_name} ? 1 : 0);
            $by_ip{$ip} = $entry if $new_score > $prev_score;
        }
    }

    my @out = sort {
        ($b->{goform_verified} <=> $a->{goform_verified})
        || (lc($a->{brand} || 'z') cmp lc($b->{brand} || 'z'))
        || (lc($a->{model} || '') cmp lc($b->{model} || ''))
        || ($a->{ip} cmp $b->{ip})
    } values %by_ip;

    return \@out;
}

sub _probeSsdpCandidateAsync {
    my ($cand, $cb) = @_;
    my $ip = $cand->{ip};
    my %meta = (%$cand);
    my $done = 0;

    my $finish_probe = sub {
        return if $done;
        $done = 1;
        $cb->(\%meta) if ref($cb) eq 'CODE';
    };

    my $handle_goform_xml = sub {
        my ($p, $xml, $on_fail) = @_;
        if ($xml && ($xml =~ /<(?:ZonePower|Power|MasterVolume|InputFuncSelect|ModelName|BrandCode|FriendlyName)\b/i)) {
            $meta{goform_verified} = 1;
            $meta{control_port}    = "$p";

            my $pwr = _extractFirstXmlTag($xml, qw(ZonePower zonePower Power));
            $meta{power} = uc($pwr) if defined $pwr && $pwr ne '';

            my $mname = _extractFirstXmlTag($xml, qw(ModelName ManualModelName DeviceModel FriendlyName));
            if (defined $mname && $mname ne '') {
                $mname =~ s/^\s+|\s+$//g;
                $meta{model} = $mname;
            }
            my $fname = _extractXmlTagValue($xml, 'FriendlyName');
            $meta{friendly_name} = $fname if defined $fname && $fname ne '';

            my $bc = _extractXmlTagValue($xml, 'BrandCode');
            if (defined $bc && $bc =~ /^\s*(\d+)\s*$/) {
                $meta{brand} = (int($1) == 0) ? 'denon' : (int($1) == 1 ? 'marantz' : ($meta{brand} || ''));
            }
            $meta{brand} ||= detectBrandFromText(join(' ', grep { defined $_ } ($meta{manufacturer}, $meta{model}, $meta{friendly_name})));
            $meta{room_eq} = _inferControlRoomEqFromMeta($xml, $meta{model}, $meta{brand});

            if (!$meta{brand} || !$meta{model}) {
                eval {
                    require Slim::Networking::SimpleAsyncHTTP;
                    my $di_url = "http://$ip:$p/goform/Deviceinfo.xml";
                    my $di_http = Slim::Networking::SimpleAsyncHTTP->new(
                        sub {
                            my $dres = shift;
                            my $dc = eval { $dres->content() } || eval { $dres->result() } || '';
                            if ($dc) {
                                my $dm = _extractFirstXmlTag($dc, qw(ModelName ManualModelName DeviceModel FriendlyName));
                                $meta{model} ||= $dm if defined $dm && $dm ne '';
                                my $dbc = _extractXmlTagValue($dc, 'BrandCode');
                                if (!$meta{brand} && defined $dbc && $dbc =~ /^\s*(\d+)\s*$/) {
                                    $meta{brand} = (int($1) == 0) ? 'denon' : (int($1) == 1 ? 'marantz' : '');
                                }
                                $meta{brand} ||= detectBrandFromText(join(' ', grep { defined $_ } ($meta{manufacturer}, $meta{model}, $meta{friendly_name}, $dc)));
                            }
                            $finish_probe->();
                        },
                        sub { $finish_probe->(); },
                        { timeout => 1.2 }
                    );
                    $di_http->get($di_url);
                };
                $finish_probe->() if $@;
            } else {
                $finish_probe->();
            }
            return 1;
        }
        $on_fail->() if ref($on_fail) eq 'CODE';
        return 0;
    };

    my $probe_goform = sub {
        return $finish_probe->() if _isClearlyOtherManufacturer(\%meta);

        my @ports = $meta{direct_port}
            ? ("$meta{direct_port}")
            : (($meta{ssdp_port} && $meta{ssdp_port} eq '80') ? ('80', '8080') : ('8080', '80'));

        my $remaining_ports = scalar(@ports);
        my $port_done = sub {
            $remaining_ports--;
            $finish_probe->() if $remaining_ports <= 0 && !$done;
        };

        for my $p (@ports) {
            my $status_url = "http://$ip:$p/goform/formMainZone_MainZoneXmlStatusLite.xml";
            my $try_full_xml = sub {
                return if $done;
                if ($meta{direct_port} || isDenonMarantzCandidate(\%meta)) {
                    my $full_url = "http://$ip:$p/goform/formMainZone_MainZoneXmlStatus.xml";
                    eval {
                        require Slim::Networking::SimpleAsyncHTTP;
                        my $http2 = Slim::Networking::SimpleAsyncHTTP->new(
                            sub {
                                return if $done;
                                my $res2 = shift;
                                my $xml2 = eval { $res2->content() } || eval { $res2->result() } || '';
                                $handle_goform_xml->($p, $xml2, $port_done);
                            },
                            sub { $port_done->(); },
                            { timeout => 1.2 }
                        );
                        $http2->get($full_url);
                    };
                    $port_done->() if $@;
                } else {
                    $port_done->();
                }
            };

            eval {
                require Slim::Networking::SimpleAsyncHTTP;
                my $http = Slim::Networking::SimpleAsyncHTTP->new(
                    sub {
                        return if $done;
                        my $res = shift;
                        my $xml = eval { $res->content() } || eval { $res->result() } || '';
                        $handle_goform_xml->($p, $xml, $try_full_xml);
                    },
                    sub { $try_full_xml->(); },
                    { timeout => 1.5 }
                );
                $http->get($status_url);
            };
            $port_done->() if $@;
        }
    };

    my @locs = grep { defined $_ && $_ =~ m{^https?://}i } @{ $cand->{locations} || ($cand->{location} ? [$cand->{location}] : []) };
    splice(@locs, 2) if scalar(@locs) > 2;
    if (!@locs) {
        return $probe_goform->();
    }

    my $try_loc = sub {
        my ($self_fn, $idx) = @_;
        if ($idx > $#locs) {
            return $probe_goform->();
        }
        my $loc_url = $locs[$idx];
        eval {
            require Slim::Networking::SimpleAsyncHTTP;
            my $http = Slim::Networking::SimpleAsyncHTTP->new(
                sub {
                    my $res = shift;
                    my $xml = eval { $res->content() } || eval { $res->result() } || '';
                    my $desc = parseUpnpDeviceDescriptionXml($xml);
                    $meta{manufacturer}  ||= $desc->{manufacturer}  if $desc->{manufacturer};
                    $meta{model_name}    ||= $desc->{model_name}    if $desc->{model_name};
                    $meta{model_number}  ||= $desc->{model_number}  if $desc->{model_number};
                    $meta{friendly_name} ||= $desc->{friendly_name} if $desc->{friendly_name};
                    $meta{brand}         ||= $desc->{brand}         if $desc->{brand};
                    $meta{model}         ||= ($desc->{model_name} || $desc->{friendly_name}) if ($desc->{model_name} || $desc->{friendly_name});
                    if ($meta{manufacturer} || $meta{model_name}) {
                        $probe_goform->();
                    } else {
                        $self_fn->($self_fn, $idx + 1);
                    }
                },
                sub { $self_fn->($self_fn, $idx + 1); },
                { timeout => 1.2 }
            );
            $http->get($loc_url);
        };
        if ($@) {
            $self_fn->($self_fn, $idx + 1);
        }
    };
    $try_loc->($try_loc, 0);
}

sub _probeCandidateMapAsync {
    my ($candidates_by_ip, $cb, $guard_secs) = @_;
    $guard_secs ||= 3.5;

    my @ips = sort keys %$candidates_by_ip;
    splice(@ips, 20) if scalar(@ips) > 20;
    if (!@ips) {
        return $cb->([], 0);
    }

    my @enriched;
    my %seen_done;
    my $remaining = scalar(@ips);
    my $done_all = 0;
    my $weak_guard;

    my $finalize = sub {
        return if $done_all;
        $done_all = 1;
        if ($weak_guard) {
            require Slim::Utils::Timers;
            eval { Slim::Utils::Timers::killTimers(undef, $weak_guard); };
        }
        # Preserve any SSDP-identified Denon/Marantz candidate if HTTP probe didn't beat guard timer
        for my $ip (@ips) {
            next if $seen_done{$ip};
            my $c = $candidates_by_ip->{$ip};
            push @enriched, $c if $c && isDenonMarantzCandidate($c);
        }
        my $list = buildSsdpDiscoveryList(\@enriched);
        $cb->($list, scalar(@ips));
    };

    my $guard_timer = sub { $finalize->(); };
    $weak_guard = $guard_timer;
    Scalar::Util::weaken($weak_guard);
    eval {
        require Slim::Utils::Timers;
        Slim::Utils::Timers::setTimer(undef, _hiresTime() + $guard_secs, $guard_timer);
    };

    for my $ip (@ips) {
        _probeSsdpCandidateAsync($candidates_by_ip->{$ip}, sub {
            my $res = shift;
            $seen_done{$ip} = 1;
            push @enriched, $res if $res;
            $remaining--;
            $finalize->() if $remaining <= 0;
        });
    }
}

sub _scanSubnetsForAvrAsync {
    my ($subnets, $cb, $opts) = @_;
    $opts ||= {};
    $subnets ||= [];

    if ($opts->{mock_subnet_hosts} && ref($opts->{mock_subnet_hosts}) eq 'ARRAY') {
        my %cands;
        for my $h (@{ $opts->{mock_subnet_hosts} }) {
            next unless $h && ref($h) eq 'HASH' && $h->{ip};
            $cands{$h->{ip}} = {
                ip          => $h->{ip},
                ssdp_port   => ($h->{port} || '8080'),
                direct_port => ($h->{port} || '8080'),
                locations   => [],
            };
        }
        return _probeCandidateMapAsync(\%cands, sub {
            my ($list, $scanned) = @_;
            $cb->($list, $scanned);
        }, 3.0);
    }

    unless (@$subnets) {
        return $cb->([], 0);
    }

    my %skip_local = map { $_ => 1 } @{ _getLocalLanIpv4Addresses() };
    my @targets;
    for my $sub24 (@$subnets) {
        next unless $sub24 && $sub24 =~ /^\d{1,3}\.\d{1,3}\.\d{1,3}$/;
        for my $host (1 .. 254) {
            my $ip = "$sub24.$host";
            next if $skip_local{$ip};
            push @targets, [$ip, '8080'];
            push @targets, [$ip, '80'];
        }
    }

    my $total_scanned = scalar(@targets);
    unless (@targets) {
        return $cb->([], 0);
    }

    my %open_ports_by_ip;
    my $wave_size    = 84;
    my $wave_timeout = 0.28;
    my $cursor       = 0;

    my $finish_tcp_scan = sub {
        my %cands;
        for my $ip (sort keys %open_ports_by_ip) {
            my $ports = $open_ports_by_ip{$ip};
            my $best_port = $ports->{8080} ? '8080' : '80';
            $cands{$ip} = {
                ip          => $ip,
                ssdp_port   => $best_port,
                locations   => [],
                ($ports->{8080} && !$ports->{80} ? (direct_port => '8080') : ()),
                ($ports->{80} && !$ports->{8080} ? (direct_port => '80')   : ()),
            };
        }
        if (!%cands) {
            return $cb->([], $total_scanned);
        }
        _probeCandidateMapAsync(\%cands, sub {
            my ($list) = @_;
            $cb->($list, $total_scanned);
        }, 3.5);
    };

    my $run_wave = sub {
        my ($self_wave) = @_;
        if ($cursor > $#targets) {
            return $finish_tcp_scan->();
        }

        my $end = $cursor + $wave_size - 1;
        $end = $#targets if $end > $#targets;
        my @batch = @targets[$cursor .. $end];
        $cursor = $end + 1;

        my @sockets;
        my %done_sock;
        my $pending    = 0;
        my $wave_done  = 0;
        my $weak_wave_timer;

        my $complete_wave = sub {
            return if $wave_done;
            $wave_done = 1;
            if ($weak_wave_timer) {
                require Slim::Utils::Timers;
                eval { Slim::Utils::Timers::killTimers(undef, $weak_wave_timer); };
            }
            for my $rec (@sockets) {
                my $s = $rec->{sock};
                next unless $s;
                eval {
                    require Slim::Networking::Select;
                    Slim::Networking::Select::removeWrite($s);
                    Slim::Networking::Select::removeError($s);
                };
                eval { close($s); };
            }
            @sockets = ();
            $self_wave->($self_wave);
        };

        eval {
            require IO::Socket::INET;
            require Fcntl;
            require Socket;
            require Slim::Networking::Select;
            require Slim::Utils::Timers;

            for my $pair (@batch) {
                my ($ip, $port) = @$pair;
                my $sock = IO::Socket::INET->new(
                    PeerAddr => $ip,
                    PeerPort => $port,
                    Proto    => 'tcp',
                    Blocking => 0,
                );
                next unless $sock;
                my $flags = fcntl($sock, Fcntl::F_GETFL(), 0);
                fcntl($sock, Fcntl::F_SETFL(), $flags | Fcntl::O_NONBLOCK()) if defined $flags;

                my $sid = "$sock";
                $pending++;
                push @sockets, { sock => $sock, id => $sid };

                my $on_sock = sub {
                    return if $wave_done || $done_sock{$sid}++;
                    eval {
                        Slim::Networking::Select::removeWrite($sock);
                        Slim::Networking::Select::removeError($sock);
                    };
                    my $err = 1;
                    eval {
                        my $packed = getsockopt($sock, Socket::SOL_SOCKET(), Socket::SO_ERROR());
                        $err = unpack('i', $packed) if defined $packed && length($packed) >= 4;
                    };
                    eval { close($sock); };
                    $open_ports_by_ip{$ip}{$port} = 1 if $err == 0;
                    $pending--;
                    $complete_wave->() if $pending <= 0;
                };

                Slim::Networking::Select::addWrite($sock, $on_sock);
                Slim::Networking::Select::addError($sock, $on_sock);
            }

            if ($pending <= 0) {
                $complete_wave->();
            } else {
                my $wave_timer = sub { $complete_wave->(); };
                $weak_wave_timer = $wave_timer;
                Scalar::Util::weaken($weak_wave_timer);
                Slim::Utils::Timers::setTimer(undef, _hiresTime() + $wave_timeout, $wave_timer);
            }
        };
        if ($@) {
            $complete_wave->();
        }
    };

    $run_wave->($run_wave);
}

sub discoverReceiversAsync {
    my ($cb, $opts) = @_;
    return unless ref($cb) eq 'CODE';
    $opts ||= {};

    if (ref($SSDP_TEST_DISCOVERY_FN) eq 'CODE') {
        return $SSDP_TEST_DISCOVERY_FN->($cb, $opts);
    }

    my $timeout = defined($opts->{timeout}) ? (0 + $opts->{timeout}) : 1.6;
    $timeout = 0.4 if $timeout < 0.4;
    $timeout = 4.0 if $timeout > 4.0;

    my @saved_ips = grep { defined $_ && $_ ne '' } (
        eval { $prefs->get('ip') },
        eval { $prefs->get('r2_ip') },
    );
    my @player_ips;
    eval {
        require Slim::Player::Client;
        for my $cl (Slim::Player::Client::clients()) {
            my $cip = eval { $cl->ip() };
            push @player_ips, $cip if $cip;
        }
    };
    my $server_ips = ($opts->{mock_packets}) ? [] : _getLocalLanIpv4Addresses();

    my $targets = _collectDiscoveryTargets({
        ip_hints   => ($opts->{ip_hint} ? [$opts->{ip_hint}] : []),
        saved_ips  => \@saved_ips,
        player_ips => \@player_ips,
        client_ip  => $opts->{client_ip},
        server_ips => $server_ips,
    });

    my %candidates_by_ip;
    my $raw_packets = 0;

    my $collect_packet = sub {
        my ($raw, $peer_ip) = @_;
        $raw_packets++;
        my $parsed = parseSsdpResponse($raw, $peer_ip);
        return unless $parsed;
        my $ip = $parsed->{ip};
        my $entry = $candidates_by_ip{$ip};
        if (!$entry) {
            $candidates_by_ip{$ip} = {
                %$parsed,
                locations => ($parsed->{location} ? [$parsed->{location}] : []),
            };
        } else {
            if ($parsed->{location} && !grep { $_ eq $parsed->{location} } @{ $entry->{locations} }) {
                if ($parsed->{ssdp_port} && ($parsed->{ssdp_port} eq '8080' || $parsed->{ssdp_port} eq '80')) {
                    unshift @{ $entry->{locations} }, $parsed->{location};
                    $entry->{location}  = $parsed->{location};
                    $entry->{ssdp_port} = $parsed->{ssdp_port};
                } else {
                    push @{ $entry->{locations} }, $parsed->{location};
                }
            }
            $entry->{server} ||= $parsed->{server};
            $entry->{usn}    ||= $parsed->{usn};
        }
    };

    my $probe_collected = sub {
        # Always include explicit ip_hint / saved IPs if SSDP missed them (cross-VLAN / Docker bridge)
        if (!$opts->{mock_packets} || $opts->{include_direct_hints}) {
            for my $dip (@{ $targets->{direct_ips} }) {
                next if exists $candidates_by_ip{$dip};
                $candidates_by_ip{$dip} = {
                    ip        => $dip,
                    ssdp_port => '8080',
                    locations => [],
                };
            }
        }

        _probeCandidateMapAsync(\%candidates_by_ip, sub {
            my ($list, $scanned_ssdp_ips) = @_;
            $list ||= [];
            if (@$list) {
                my $method = ($raw_packets > 0) ? 'ssdp' : 'direct';
                return $cb->($list, {
                    method          => $method,
                    scanned_ips     => $scanned_ssdp_ips,
                    raw_packets     => $raw_packets,
                    scanned_subnets => [],
                });
            }

            if ($opts->{mock_packets} && !$opts->{mock_subnet_hosts}) {
                return $cb->([], {
                    method          => 'ssdp',
                    scanned_ips     => $scanned_ssdp_ips,
                    raw_packets     => $raw_packets,
                    scanned_subnets => [],
                });
            }

            # Fallback: non-blocking TCP 8080/80 + HTTP /goform sweep across LAN/hinted/player /24 subnets
            _scanSubnetsForAvrAsync($targets->{subnets}, sub {
                my ($sub_list, $sub_scanned) = @_;
                $sub_list ||= [];
                return $cb->($sub_list, {
                    method          => (@$sub_list ? 'subnet' : 'ssdp+subnet'),
                    scanned_ips     => ($scanned_ssdp_ips + ($sub_scanned || 0)),
                    raw_packets     => $raw_packets,
                    scanned_subnets => $targets->{subnets},
                });
            }, $opts);
        }, 3.8);
    };

    if ($opts->{mock_packets} && ref($opts->{mock_packets}) eq 'ARRAY') {
        for my $pkt (@{ $opts->{mock_packets} }) {
            next unless $pkt && ref($pkt) eq 'HASH';
            $collect_packet->($pkt->{raw}, $pkt->{peer_ip});
        }
        return $probe_collected->();
    }

    my $sock;
    eval {
        require IO::Socket::INET;
        require Fcntl;
        require Socket;
        $sock = IO::Socket::INET->new(
            Proto     => 'udp',
            LocalAddr => '0.0.0.0',
            LocalPort => 0,
            Blocking  => 0,
            Broadcast => 1,
        );
        if ($sock) {
            my $flags = fcntl($sock, Fcntl::F_GETFL(), 0);
            fcntl($sock, Fcntl::F_SETFL(), $flags | Fcntl::O_NONBLOCK()) if defined $flags;
            eval { setsockopt($sock, Socket::SOL_SOCKET(), Socket::SO_REUSEADDR(), 1); };
            eval { bind($sock, Socket::sockaddr_in(0, Socket::INADDR_ANY())); };
            eval {
                my $ipproto_ip = eval { Socket::IPPROTO_IP() } || 0;
                my $mcast_ttl  = eval { Socket::IP_MULTICAST_TTL() } || 33;
                setsockopt($sock, $ipproto_ip, $mcast_ttl, pack('C', 2));
            };
        }
    };

    unless ($sock) {
        _warnLog("[SSDP] Could not open UDP discovery socket: $@. Falling back to direct/subnet probe.");
        return $probe_collected->();
    }

    my $finished_udp = 0;
    my ($weak_udp_timer, $weak_retry_timer);
    my $finish_udp = sub {
        return if $finished_udp;
        $finished_udp = 1;
        require Slim::Utils::Timers;
        eval { Slim::Utils::Timers::killTimers(undef, $weak_udp_timer); }   if $weak_udp_timer;
        eval { Slim::Utils::Timers::killTimers(undef, $weak_retry_timer); } if $weak_retry_timer;
        eval {
            require Slim::Networking::Select;
            Slim::Networking::Select::removeRead($sock);
        };
        eval { close($sock); };
        $probe_collected->();
    };

    eval {
        require Slim::Networking::Select;
        require Socket;

        Slim::Networking::Select::addRead($sock, sub {
            return if $finished_udp;
            for (1 .. 64) {
                my $buf = '';
                my $peer = recv($sock, $buf, 4096, 0);
                last unless defined $peer;
                my $peer_ip = '';
                eval {
                    my ($p_port, $p_addr) = Socket::sockaddr_in($peer);
                    $peer_ip = Socket::inet_ntoa($p_addr) if $p_addr;
                };
                $collect_packet->($buf, $peer_ip) if $buf ne '';
            }
        });

        my $mcast_addr = Socket::sockaddr_in(1900, Socket::inet_aton('239.255.255.250'));
        my @st_list = (
            'urn:schemas-denon-com:device:ACT-Denon:1',
            'urn:schemas-upnp-org:device:MediaRenderer:1',
            'upnp:rootdevice',
            'ssdp:all',
        );

        my $send_msearch_burst = sub {
            return if $finished_udp;
            local $SIG{PIPE} = 'IGNORE';
            my $ipproto_ip = eval { Socket::IPPROTO_IP() } || 0;
            my $mcast_if   = eval { Socket::IP_MULTICAST_IF() };

            # First send via OS default multicast interface
            for my $st (@st_list) {
                my $req = _buildSsdpSearchRequest($st, 1);
                eval { send($sock, $req, 0, $mcast_addr); };
            }

            # Also send out each local LAN IPv4 interface for multi-NIC / NAS / Docker hosts
            if (defined $mcast_if) {
                for my $if_ip (@$server_ips) {
                    next if _isDockerBridgeSubnet(_extractSubnet24($if_ip));
                    my $packed_if = eval { Socket::inet_aton($if_ip) };
                    next unless $packed_if;
                    eval { setsockopt($sock, $ipproto_ip, $mcast_if, $packed_if); };
                    for my $st (@st_list) {
                        my $req = _buildSsdpSearchRequest($st, 1);
                        eval { send($sock, $req, 0, $mcast_addr); };
                    }
                }
                eval { setsockopt($sock, $ipproto_ip, $mcast_if, pack('N', 0)); };
            }
        };

        $send_msearch_burst->();

        require Slim::Utils::Timers;
        my $retry_timer = sub { $send_msearch_burst->(); };
        $weak_retry_timer = $retry_timer;
        Scalar::Util::weaken($weak_retry_timer);
        Slim::Utils::Timers::setTimer(undef, _hiresTime() + 0.25, $retry_timer);

        my $udp_timer = sub { $finish_udp->(); };
        $weak_udp_timer = $udp_timer;
        Scalar::Util::weaken($weak_udp_timer);
        Slim::Utils::Timers::setTimer(undef, _hiresTime() + $timeout, $udp_timer);
    };
    if ($@) {
        _warnLog("[SSDP] Discovery send/select error: $@");
        $finish_udp->();
    }
}
sub _queryMarantzStatus {
    my ($rec, $ip, $port, $zone, $endpoint, $client) = @_;
    my $state_key = "$rec:$zone";
    my $now_hires = _hiresTime();
    if ($http_poll_in_flight{$state_key} && ($now_hires - $http_poll_in_flight{$state_key}) < 8) {
        _debugLog("[POLL SKIP] Receiver $rec Zone $zone HTTP poll already in flight.");
        return;
    }
    $http_poll_in_flight{$state_key} = $now_hires;
    _probeDeviceInfoOnce($rec, $ip, $port) unless $receiver_brand_detected{$rec};

    my $url = "http://$ip:$port/goform/$endpoint";

    require Slim::Networking::SimpleAsyncHTTP;
    eval {
        my $http = Slim::Networking::SimpleAsyncHTTP->new(
            sub {
                delete $http_poll_in_flight{$state_key};
                my $res = shift;
                my $content = eval { $res->content() } || eval { $res->result() } || '';
                $receiver_http_errors{$rec} = 0;
                _debugLog("[POLL RESP] Receiver $rec: Received XML status for Zone $zone (" . length($content) . " bytes)");
                _handleMarantzXmlResponse($rec, $content, $zone, $client);
            },
            sub {
                my ($http, $error) = @_;
                _debugLog("[POLL ERROR] Receiver $rec: Zone $zone XML query ($endpoint) failed: " . ($error || 'Network error'));
                my $is_transport_err = (defined($error) && $error =~ /\b(?:timed?\s*out|timeout|connection\s+refused|unreachable|no\s+route|reset\s+by\s+peer|connect(?:ion)?\s+failed|dns|name\s+resolution)\b/i) ? 1 : 0;
                if ($endpoint =~ /Lite\.xml$/ && !$is_transport_err) {
                    (my $fallback_endpoint = $endpoint) =~ s/Lite\.xml$/\.xml/;
                    my $fallback_url = "http://$ip:$port/goform/$fallback_endpoint";
                    eval {
                        my $http_fallback = Slim::Networking::SimpleAsyncHTTP->new(
                            sub {
                                delete $http_poll_in_flight{$state_key};
                                my $res2 = shift;
                                my $c2 = eval { $res2->content() } || eval { $res2->result() } || '';
                                $receiver_http_errors{$rec} = 0;
                                _handleMarantzXmlResponse($rec, $c2, $zone, $client);
                            },
                            sub {
                                delete $http_poll_in_flight{$state_key};
                                $receiver_http_errors{$rec} = ($receiver_http_errors{$rec} || 0) + 1;
                                _rescheduleReceiverPoll($rec) if $receiver_http_errors{$rec} == 2;
                            },
                            { timeout => 3 }
                        );
                        $http_fallback->get($fallback_url);
                    };
                    if ($@) {
                        delete $http_poll_in_flight{$state_key};
                        $receiver_http_errors{$rec} = ($receiver_http_errors{$rec} || 0) + 1;
                        _rescheduleReceiverPoll($rec) if $receiver_http_errors{$rec} == 2;
                    }
                } else {
                    delete $http_poll_in_flight{$state_key};
                    $receiver_http_errors{$rec} = ($receiver_http_errors{$rec} || 0) + 1;
                    _rescheduleReceiverPoll($rec) if $receiver_http_errors{$rec} == 2;
                }
            },
            { timeout => 3 }
        );
        $http->get($url);
    };
    if ($@) {
        delete $http_poll_in_flight{$state_key};
        $receiver_http_errors{$rec} = ($receiver_http_errors{$rec} || 0) + 1;
        _rescheduleReceiverPoll($rec) if $receiver_http_errors{$rec} == 2;
    }
}

# --------------------------------------------------------------------------
# Optional Telnet Push Mode (TCP Port 23) with Automatic HTTP Fallback
# --------------------------------------------------------------------------
sub _isTelnetConnected {
    my $rec = shift || 1;
    my $st = $telnet_state{$rec};
    return ($st && $st->{connected} && $st->{sock}) ? 1 : 0;
}

sub getTelnetStatus {
    my $rec = shift || 1;
    return 'disabled' unless _isReceiverEnabled($rec) && _getReceiverPref($rec, 'telnet_enabled');
    my $st = $telnet_state{$rec};
    return 'connected'    if $st && $st->{connected} && $st->{sock};
    return 'connecting'   if $st && $st->{connecting};
    return 'reconnecting';
}

sub syncTelnetConnections {
    for my $rec (@RECEIVERS) {
        if (_isReceiverEnabled($rec) && _getReceiverPref($rec, 'telnet_enabled') && shouldPollReceiver($rec)) {
            _ensureTelnetConnection($rec);
        } else {
            _disconnectTelnet($rec, 1);
        }
    }
}

sub _ensureTelnetConnection {
    my $rec = shift || 1;
    my $ip   = _getTargetIp($rec);
    my $port = _getTelnetPort($rec);
    return unless $ip;

    my $st = $telnet_state{$rec};
    if ($st && ($st->{connected} || $st->{connecting})) {
        if (($st->{ip} || '') eq $ip && ($st->{port} || 23) == $port) {
            return;
        }
        _disconnectTelnet($rec, 1);
    }

    return if $st && $st->{reconnect_timer};
    _connectTelnet($rec);
}

sub _disconnectTelnet {
    my ($rec, $reset_backoff) = @_;
    my $st = $telnet_state{$rec};
    return unless $st;

    _cancelTelnetInitTimers($rec);

    require Slim::Utils::Timers;
    if (my $rt = delete $st->{reconnect_timer}) {
        eval { Slim::Utils::Timers::killTimers(undef, $rt); };
    }
    if (my $ct = delete $st->{connect_timer}) {
        eval { Slim::Utils::Timers::killTimers(undef, $ct); };
    }

    if (my $probe = delete $st->{ssfun_probe}) {
        if (my $pt = delete $probe->{timer}) {
            eval { Slim::Utils::Timers::killTimers(undef, $pt); };
        }
        eval { $probe->{cb}->($probe->{lines} || []) if ref($probe->{cb}) eq 'CODE'; };
    }
    if (my $sock = delete $st->{sock}) {
        eval {
            require Slim::Networking::Select;
            Slim::Networking::Select::removeRead($sock);
            Slim::Networking::Select::removeWrite($sock);
            Slim::Networking::Select::removeError($sock);
        };
        eval { close($sock); };
    }

    $st->{connected}      = 0;
    $st->{connecting}     = 0;
    $st->{buffer}         = '';
    $st->{keepalive_sent} = 0;
    $st->{backoff}        = 5 if $reset_backoff;
}

sub _disconnectAllTelnet {
    for my $rec (@RECEIVERS) {
        _disconnectTelnet($rec, 1);
    }
}

sub _cancelAllTelnetFailSafeTimers {
    require Slim::Utils::Timers;
    for my $key (keys %telnet_fail_safe_timers) {
        if (my $cb = delete $telnet_fail_safe_timers{$key}) {
            eval { Slim::Utils::Timers::killTimers(undef, $cb); };
        }
    }
}

sub _connectTelnet {
    my $rec = shift || 1;
    return unless _isReceiverEnabled($rec) && _getReceiverPref($rec, 'telnet_enabled');

    my $ip   = _getTargetIp($rec);
    my $port = _getTelnetPort($rec);
    return unless $ip;

    _disconnectTelnet($rec, 0);

    my $st = $telnet_state{$rec} ||= { backoff => 5 };
    $st->{ip}             = $ip;
    $st->{port}           = $port;
    $st->{connected}      = 0;
    $st->{connecting}     = 1;
    $st->{buffer}         = '';
    $st->{keepalive_sent} = 0;

    _infoLog("[TELNET] Receiver $rec: Connecting non-blocking push socket to $ip:$port...");

    my $sock;
    eval {
        require IO::Socket::INET;
        require Fcntl;
        $sock = IO::Socket::INET->new(
            PeerAddr => $ip,
            PeerPort => $port,
            Proto    => 'tcp',
            Blocking => 0,
        );
        if ($sock) {
            my $flags = fcntl($sock, Fcntl::F_GETFL(), 0);
            fcntl($sock, Fcntl::F_SETFL(), $flags | Fcntl::O_NONBLOCK()) if defined $flags;
        }
    };

    unless ($sock) {
        _warnLog("[TELNET] Receiver $rec: Failed to initiate TCP socket to $ip:$port ($!). Falling back to HTTP polling.");
        $st->{connecting} = 0;
        _scheduleTelnetReconnect($rec);
        _rescheduleReceiverPoll($rec);
        return;
    }

    $st->{sock} = $sock;

    eval {
        require Slim::Networking::Select;
        Slim::Networking::Select::addWrite($sock, sub { _onTelnetWritable($rec, $sock); });
        Slim::Networking::Select::addError($sock, sub { _onTelnetError($rec, $sock, 'Socket error during connect'); });
    };
    if ($@) {
        _warnLog("[TELNET] Receiver $rec: Slim::Networking::Select error: $@. Using HTTP fallback.");
        _disconnectTelnet($rec, 0);
        _scheduleTelnetReconnect($rec);
        _rescheduleReceiverPoll($rec);
        return;
    }

    require Slim::Utils::Timers;
    my $connect_timeout_cb = sub {
        return unless $telnet_state{$rec} && $telnet_state{$rec}->{connecting};
        _warnLog("[TELNET] Receiver $rec: Connection timeout to $ip:$port. Falling back to HTTP polling.");
        _handleTelnetDisconnect($rec, 'Connect timeout');
    };
    $st->{connect_timer} = $connect_timeout_cb;
    Slim::Utils::Timers::setTimer(undef, _hiresTime() + 5, $connect_timeout_cb);
}

sub _onTelnetWritable {
    my ($rec, $sock) = @_;
    my $st = $telnet_state{$rec};
    return unless $st && $st->{sock} && $st->{sock} == $sock;

    eval {
        require Slim::Networking::Select;
        Slim::Networking::Select::removeWrite($sock);
    };
    if (my $ct = delete $st->{connect_timer}) {
        require Slim::Utils::Timers;
        eval { Slim::Utils::Timers::killTimers(undef, $ct); };
    }

    my $sock_err = 0;
    eval {
        require Socket;
        my $packed = getsockopt($sock, Socket::SOL_SOCKET(), Socket::SO_ERROR());
        $sock_err = unpack('i', $packed) if defined $packed;
    };

    if ($sock_err) {
        $! = $sock_err;
        _warnLog("[TELNET] Receiver $rec: Connect failed to $st->{ip}:$st->{port} ($!). Using HTTP fallback.");
        _handleTelnetDisconnect($rec, "Connect failed: $!");
        return;
    }

    $st->{connecting}     = 0;
    $st->{connected}      = 1;
    $st->{backoff}        = 5;
    $st->{last_rx_time}   = time();
    $st->{keepalive_sent} = 0;

    _infoLog("[TELNET] Receiver $rec: Connected to $st->{ip}:$st->{port}. Instant push mode active.");

    eval {
        require Slim::Networking::Select;
        Slim::Networking::Select::addRead($sock, sub { _onTelnetReadable($rec, $sock); });
        Slim::Networking::Select::addError($sock, sub { _onTelnetError($rec, $sock, 'Socket error'); });
    };

    _rescheduleReceiverPoll($rec);
    _sendTelnetInitialQueries($rec);
}

sub _onTelnetReadable {
    my ($rec, $sock) = @_;
    my $st = $telnet_state{$rec};
    return unless $st && $st->{sock} && $st->{sock} == $sock;

    require Errno;
    my $chunk = '';
    my $bytes = sysread($sock, $chunk, 4096);

    if (!defined $bytes) {
        return if $!{EAGAIN} || $!{EWOULDBLOCK} || $!{EINTR};
        _handleTelnetDisconnect($rec, "Read error: $!");
        return;
    }

    if ($bytes == 0) {
        _handleTelnetDisconnect($rec, 'Remote closed connection (EOF)');
        return;
    }

    $st->{last_rx_time}   = time();
    $st->{keepalive_sent} = 0;
    $st->{buffer} .= $chunk;

    # Strip Telnet IAC negotiation bytes (255/0xFF), preserving incomplete trailing IAC sequences
    _stripTelnetIac(\$st->{buffer});

    while ($st->{buffer} =~ s/^([^\r\n]*)[\r\n]+//) {
        my $line = $1;
        $line =~ s/^\s+|\s+$//g;
        next if $line eq '';
        _handleTelnetLine($rec, $line);
    }

    # Prevent unbounded buffer growth if an unexpected binary stream arrives
    if (length($st->{buffer}) > 8192) {
        $st->{buffer} = substr($st->{buffer}, -1024);
    }
}

sub _onTelnetError {
    my ($rec, $sock, $reason) = @_;
    my $st = $telnet_state{$rec};
    return unless $st && $st->{sock} && $st->{sock} == $sock;
    _handleTelnetDisconnect($rec, $reason || 'Socket error');
}

sub _handleTelnetDisconnect {
    my ($rec, $reason) = @_;
    my $st = $telnet_state{$rec};
    my $was_connected = ($st && $st->{connected}) ? 1 : 0;

    _disconnectTelnet($rec, 0);

    if ($was_connected) {
        _warnLog("[TELNET] Receiver $rec: Disconnected ($reason). Falling back to adaptive HTTP polling.");
    } else {
        _debugLog("[TELNET] Receiver $rec: Connection closed/failed ($reason). HTTP fallback active.");
    }

    _rescheduleReceiverPoll($rec);
    if (_isReceiverEnabled($rec) && _getReceiverPref($rec, 'telnet_enabled') && shouldPollReceiver($rec)) {
        _scheduleTelnetReconnect($rec);
    }
}

sub _scheduleTelnetReconnect {
    my $rec = shift || 1;
    my $st = $telnet_state{$rec} ||= { backoff => 5 };
    return if $st->{reconnect_timer};
    return unless _isReceiverEnabled($rec) && _getReceiverPref($rec, 'telnet_enabled') && shouldPollReceiver($rec);

    my $delay = $st->{backoff} || 5;
    my $next_backoff = $delay * 2;
    $next_backoff = 60 if $next_backoff > 60;
    $st->{backoff} = $next_backoff;

    _debugLog("[TELNET] Receiver $rec: Scheduling reconnect in ${delay}s (next backoff ${next_backoff}s).");

    require Slim::Utils::Timers;
    my $cb = sub {
        delete $st->{reconnect_timer} if $telnet_state{$rec};
        _connectTelnet($rec);
    };
    $st->{reconnect_timer} = $cb;
    Slim::Utils::Timers::setTimer(undef, _hiresTime() + $delay, $cb);
}

sub _setTelnetTestConnection {
    my ($rec, $sock, $ip, $port, $extra) = @_;
    $rec ||= 1;
    if ($sock) {
        $telnet_state{$rec} = {
            sock           => $sock,
            ip             => $ip || '192.168.1.100',
            port           => $port || 23,
            connected      => 1,
            connecting     => 0,
            buffer         => '',
            backoff        => 5,
            last_rx_time   => time(),
            last_tx_time   => 0,
            keepalive_sent => 0,
            %{ $extra || {} },
        };
    } else {
        delete $telnet_state{$rec};
    }
}

sub _resetTestPowerDebounce {
    my $state_key = shift;
    if ($state_key) {
        delete $last_poweron_time{$state_key};
    } else {
        %last_poweron_time = ();
    }
}

sub _getTelnetTestState {
    my $rec = shift || 1;
    return $telnet_state{$rec};
}

sub _sendTelnetRaw {
    my ($rec, $cmd) = @_;
    return 0 unless defined $cmd && $cmd ne '';
    my $st = $telnet_state{$rec};
    return 0 unless $st && $st->{connected} && $st->{sock};

    my $payload = "$cmd\r";
    require Errno;
    local $SIG{PIPE} = 'IGNORE';
    my $written = eval { syswrite($st->{sock}, $payload) };
    if (!defined $written) {
        if ($!{EAGAIN} || $!{EWOULDBLOCK}) {
            _warnLog("[TELNET] Receiver $rec: Socket write buffer full for '$cmd'. Falling back to HTTP.");
            return 0;
        }
        _handleTelnetDisconnect($rec, "Write error: $!");
        return 0;
    }
    if ($written < length($payload)) {
        _warnLog("[TELNET] Receiver $rec: Partial Telnet write ($written/" . length($payload) . " bytes) for '$cmd'. Closing Telnet and falling back to HTTP.");
        _handleTelnetDisconnect($rec, 'Partial write');
        return 0;
    }
    $st->{last_tx_time} = time();
    return 1;
}

sub _stripTelnetIac {
    my ($buf_ref) = @_;
    return unless $buf_ref && defined $$buf_ref && index($$buf_ref, "\xFF") >= 0;
    my $tail = '';
    if ($$buf_ref =~ s/(\xFF(?:\xFA(?:(?!\xFF\xF0).)*|[\xFB-\xFE])?)\z//s) {
        $tail = $1;
        $tail = '' if length($tail) > 256;
    }
    $$buf_ref =~ s/\xFF\xFA.*?\xFF\xF0//gs;
    $$buf_ref =~ s/\xFF[\xFB-\xFE].//gs;
    $$buf_ref =~ s/\xFF\xFF/\xFF/gs;
    $$buf_ref =~ s/\xFF.//gs;
    $$buf_ref .= $tail if $tail ne '';
}

sub _sendTelnetInitialQueries {
    my $rec = shift || 1;
    my @queries = ('ZM?', 'MV?', 'MU?', 'SI?', 'MS?', 'PSDIRAC ?', 'PSMULTEQ ?');
    if (_getZonePref($rec, 'Z2', 'mac') ||
        _getZonePref($rec, 'Z2', 'power_on') ||
        _getZonePref($rec, 'Z2', 'play_playlist_on_power')) {
        push @queries, 'Z2?', 'Z2MU?';
    }

    _cancelTelnetInitTimers($rec);
    $telnet_init_timers{$rec} = [];

    require Slim::Utils::Timers;
    my $now = _hiresTime();
    for my $i (0 .. $#queries) {
        my $q = $queries[$i];
        my $weak_cb;
        my $cb = sub {
            if (my $list = $telnet_init_timers{$rec}) {
                @$list = grep { defined $_ && (!defined($weak_cb) || $_ != $weak_cb) } @$list;
            }
            _sendTelnetRaw($rec, $q) if _isTelnetConnected($rec);
        };
        $weak_cb = $cb;
        Scalar::Util::weaken($weak_cb);
        push @{ $telnet_init_timers{$rec} }, $cb;
        Slim::Utils::Timers::setTimer(undef, $now + ($i * 0.15), $cb);
    }
}

sub _checkTelnetKeepalive {
    my $rec = shift || 1;
    my $st = $telnet_state{$rec};
    return unless $st && $st->{connected} && $st->{sock};

    my $idle = time() - ($st->{last_rx_time} || 0);
    if ($idle >= 105 && $st->{keepalive_sent}) {
        _warnLog("[TELNET] Receiver $rec: Keepalive probe timed out after ${idle}s. Reconnecting and using HTTP fallback.");
        _handleTelnetDisconnect($rec, 'Keepalive timeout');
    } elsif ($idle >= 90 && !$st->{keepalive_sent}) {
        _debugLog("[TELNET] Receiver $rec: Socket silent for ${idle}s. Sending keepalive probe (PW?).");
        $st->{keepalive_sent} = 1;
        _sendTelnetRaw($rec, 'PW?');
    }
}

sub parseTelnetLine {
    my $line = shift;
    return undef unless defined $line;
    $line =~ s/^\s+|\s+$//g;
    return undef if $line eq '';

    my $u = uc($line);

    # Main system standby powers off all zones
    return { zone => 'ALL', power => 'STANDBY' } if $u eq 'PWSTANDBY';
    return undef if $u eq 'PWON';

    # Main Zone Power
    return { zone => 'MV', power => 'ON' }      if $u eq 'ZMON';
    return { zone => 'MV', power => 'STANDBY' } if $u eq 'ZMOFF';

    # Main Zone Volume (ignore MVMAX limit line!)
    return undef if $u =~ /^MVMAX\b/;
    if ($u =~ /^MV(\d{2,3})$/) {
        my $digits = $1;
        my $vol;
        if (length($digits) == 3) {
            my $whole = substr($digits, 0, 2);
            my $half  = substr($digits, 2, 1);
            $vol = int("$whole.$half" + 0.5);
        } else {
            $vol = int($digits);
        }
        $vol = 0 if $vol >= 99; # 99 / 995 represent -- (minimum/mute) on Denon/Marantz AVRs
        return { zone => 'MV', volume => $vol };
    }

    # Main Zone Mute
    return { zone => 'MV', mute => 1 } if $u eq 'MUON';
    return { zone => 'MV', mute => 0 } if $u eq 'MUOFF';

    # Main Zone Input Source
    if ($u =~ /^SI([A-Z0-9\/ _-]+)$/) {
        my $src = $1;
        $src =~ s/^\s+|\s+$//g;
        return { zone => 'MV', input => $src } if $src ne '';
    }

    # Main Zone Surround / Sound Mode (ignore Smart/Quick Select preset echoes)
    if ($u =~ /^MS([A-Z0-9\/ _:+.-]+)$/) {
        my $mode = $1;
        $mode =~ s/^\s+|\s+$//g;
        return undef if $mode =~ /^(?:SMART|QUICK)\d*$/;
        return { zone => 'MV', surround => $mode } if $mode ne '';
    }

    # Zone 2 Power, Mute, Volume, and Input Source
    return { zone => 'Z2', power => 'ON' }      if $u eq 'Z2ON';
    return { zone => 'Z2', power => 'STANDBY' } if $u eq 'Z2OFF';
    return { zone => 'Z2', mute => 1 }          if $u eq 'Z2MUON';
    return { zone => 'Z2', mute => 0 }          if $u eq 'Z2MUOFF';

    if ($u =~ /^Z2(\d{2,3})$/) {
        my $digits = $1;
        my $vol;
        if (length($digits) == 3) {
            my $whole = substr($digits, 0, 2);
            my $half  = substr($digits, 2, 1);
            $vol = int("$whole.$half" + 0.5);
        } else {
            $vol = int($digits);
        }
        $vol = 0 if $vol >= 99;
        return { zone => 'Z2', volume => $vol };
    }

    if ($u =~ /^Z2([A-Z0-9\/ _-]+)$/) {
        my $sub = $1;
        $sub =~ s/^\s+|\s+$//g;
        if ($sub ne '' && $sub !~ /^(?:CS|CV|HPF|PS|QUICK|SMART|FAVORITE|SLP|HDMIAUDIO|TONE|BASS|TREBLE|BAS|TRE|DYNVOL|DYNEQ|DIRAC|MULTEQ|UP$|DOWN$|MAX$|SOURCE$|LOCK(?:ON|OFF)?$|CH\d*$)/) {
            return { zone => 'Z2', input => $sub };
        }
    }

    return undef;
}

sub _finishTelnetSsfunProbe {
    my $rec = shift || 1;
    my $st = $telnet_state{$rec};
    return unless $st;
    my $probe = delete $st->{ssfun_probe};
    return unless $probe;
    if (my $pt = delete $probe->{timer}) {
        require Slim::Utils::Timers;
        eval { Slim::Utils::Timers::killTimers(undef, $pt); };
    }
    eval { $probe->{cb}->($probe->{lines} || []) if ref($probe->{cb}) eq 'CODE'; };
}

sub queryTelnetSourceNamesAsync {
    my ($rec, $ip, $port, $cb) = @_;
    $rec  = ($rec && $rec == 2) ? 2 : 1;
    $port = int($port || 23) || 23;
    return $cb->([]) unless $ip && ref($cb) eq 'CODE';

    my $st = $telnet_state{$rec};
    if ($st && $st->{connected} && $st->{sock} && ($st->{ip} || '') eq $ip && int($st->{port} || 23) == $port) {
        if ($st->{ssfun_probe}) {
            _finishTelnetSsfunProbe($rec);
        }
        my $timer_cb = sub { _finishTelnetSsfunProbe($rec); };
        $st->{ssfun_probe} = {
            lines => [],
            cb    => $cb,
            timer => $timer_cb,
        };
        require Slim::Utils::Timers;
        Slim::Utils::Timers::setTimer(undef, _hiresTime() + 1.2, $timer_cb);
        unless (_sendTelnetRaw($rec, 'SSFUN ?')) {
            _finishTelnetSsfunProbe($rec);
        }
        return;
    }

    my $sock;
    eval {
        require IO::Socket::INET;
        require Fcntl;
        $sock = IO::Socket::INET->new(
            PeerAddr => $ip,
            PeerPort => $port,
            Proto    => 'tcp',
            Blocking => 0,
        );
        if ($sock) {
            my $flags = fcntl($sock, Fcntl::F_GETFL(), 0);
            fcntl($sock, Fcntl::F_SETFL(), $flags | Fcntl::O_NONBLOCK()) if defined $flags;
        }
    };
    unless ($sock) {
        return $cb->([]);
    }

    my $done  = 0;
    my $buf   = '';
    my @lines = ();
    my $weak_timer;
    my $finish = sub {
        return if $done;
        $done = 1;
        if ($weak_timer) {
            require Slim::Utils::Timers;
            eval { Slim::Utils::Timers::killTimers(undef, $weak_timer); };
        }
        eval {
            require Slim::Networking::Select;
            Slim::Networking::Select::removeRead($sock);
            Slim::Networking::Select::removeWrite($sock);
            Slim::Networking::Select::removeError($sock);
        };
        eval { close($sock); };
        eval { $cb->(\@lines); };
    };

    my $timer_cb = sub { $finish->(); };
    $weak_timer = $timer_cb;
    Scalar::Util::weaken($weak_timer);
    require Slim::Utils::Timers;
    Slim::Utils::Timers::setTimer(undef, _hiresTime() + 1.5, $timer_cb);

    eval {
        require Slim::Networking::Select;
        Slim::Networking::Select::addWrite($sock, sub {
            return if $done;
            eval { Slim::Networking::Select::removeWrite($sock); };
            my $sock_err = 0;
            eval {
                require Socket;
                my $packed = getsockopt($sock, Socket::SOL_SOCKET(), Socket::SO_ERROR());
                $sock_err = unpack('i', $packed) if defined $packed;
            };
            if ($sock_err) {
                $finish->();
                return;
            }
            local $SIG{PIPE} = 'IGNORE';
            my $w = eval { syswrite($sock, "SSFUN ?\r") };
            unless (defined $w && $w > 0) {
                $finish->();
                return;
            }
            Slim::Networking::Select::addRead($sock, sub {
                return if $done;
                require Errno;
                my $chunk = '';
                my $n = sysread($sock, $chunk, 4096);
                if (!defined $n) {
                    return if $!{EAGAIN} || $!{EWOULDBLOCK} || $!{EINTR};
                    $finish->();
                    return;
                }
                if ($n == 0) {
                    $finish->();
                    return;
                }
                $buf .= $chunk;
                _stripTelnetIac(\$buf);
                while ($buf =~ s/^([^\r\n]*)[\r\n]+//) {
                    my $ln = $1;
                    $ln =~ s/^\s+|\s+$//g;
                    next if $ln eq '';
                    if ($ln =~ /^SSFUNEND\b/i) {
                        $finish->();
                        return;
                    }
                    push @lines, $ln if $ln =~ /^SSFUN/i;
                }
                $finish->() if length($buf) > 16384;
            });
        });
        Slim::Networking::Select::addError($sock, sub { $finish->(); });
    };
    if ($@) {
        $finish->();
    }
}

sub _handleTelnetLine {
    my ($rec, $line) = @_;
    _debugLog("[TELNET RX] Receiver $rec: '$line'");
    if ($telnet_state{$rec} && $telnet_state{$rec}->{ssfun_probe} && $line =~ /^SSFUN/i) {
        if ($line =~ /^SSFUNEND\b/i) {
            _finishTelnetSsfunProbe($rec);
        } else {
            push @{ $telnet_state{$rec}->{ssfun_probe}->{lines} }, $line;
        }
        return;
    }

    my $u_ctrl = uc($line);
    $u_ctrl =~ s/^\s+|\s+$//g;
    if ($u_ctrl =~ /^PSDIRAC\s+([123]|OFF)\b/) {
        $receiver_roomeq_detected{$rec}{dirac} = 1 if $1 ne 'OFF';
        $receiver_room_preset_state{$rec} = "PSDIRAC $1";
    } elsif ($u_ctrl =~ /^SPPR\s+([12])\b/) {
        $receiver_room_preset_state{$rec} = "SPPR $1";
    } elsif ($u_ctrl =~ /^PSMULTEQ:([A-Z0-9._-]+)$/) {
        my $mq = $1;
        $receiver_roomeq_detected{$rec}{audyssey} = 1 if $mq ne 'OFF';
        $receiver_room_preset_state{$rec} = "PSMULTEQ:$mq";
    } elsif ($u_ctrl =~ /^PSDYNVOL\s+(OFF|LIT|MED|HEV)\b/) {
        $receiver_roomeq_detected{$rec}{audyssey} = 1 if $1 ne 'OFF';
        $receiver_dynvol_state{$rec} = $1;
    } elsif ($u_ctrl =~ /^PSDYNEQ\s+ON\b/) {
        $receiver_roomeq_detected{$rec}{audyssey} = 1;
    } elsif ($u_ctrl =~ /^DIM\s+(BRI|DIM|DAR|OFF)\b/) {
        $receiver_dimmer_state{$rec} = $1;
    } elsif ($u_ctrl =~ /^ECO(AUTO|ON|OFF)\b/) {
        $receiver_eco_state{$rec} = $1;
    } elsif ($u_ctrl =~ /^SLPOFF$/) {
        $receiver_sleep_state{"$rec:MV"} = 'off';
    } elsif ($u_ctrl =~ /^SLP(\d{3})$/) {
        $receiver_sleep_state{"$rec:MV"} = '' . int($1);
    } elsif ($u_ctrl =~ /^Z2SLPOFF$/) {
        $receiver_sleep_state{"$rec:Z2"} = 'off';
    } elsif ($u_ctrl =~ /^Z2SLP(\d{3})$/) {
        $receiver_sleep_state{"$rec:Z2"} = '' . int($1);
    } elsif ($u_ctrl =~ /^(MS|Z2)(SMART|QUICK)([1-5])$/) {
        my $z_key = ($1 eq 'Z2') ? 'Z2' : 'MV';
        $receiver_quick_select_state{"$rec:$z_key"} = "$1$2$3";
    }

    my $parsed = parseTelnetLine($line);
    return unless $parsed;

    my @target_zones = ($parsed->{zone} eq 'ALL') ? @ZONES : ($parsed->{zone});
    for my $zone (@target_zones) {
        my $client = _getClientForReceiverZone($rec, $zone);
        if ($zone eq 'Z2' && !$client) {
            next unless (_getZonePref($rec, 'Z2', 'mac') ||
                         _getZonePref($rec, 'Z2', 'power_on') ||
                         _getZonePref($rec, 'Z2', 'play_playlist_on_power'));
        }
        my %zone_state = %$parsed;
        $zone_state{zone} = $zone;
        _applyMarantzZoneState($rec, $zone, $client, \%zone_state, 'telnet');
    }
}

# --------------------------------------------------------------------------
# XML Tag Value Extractor Helper
# --------------------------------------------------------------------------
sub _decodeXmlEntities {
    my $str = shift;
    return $str unless defined $str && index($str, '&') >= 0;
    $str =~ s/&amp;/&/g;
    $str =~ s/&lt;/</g;
    $str =~ s/&gt;/>/g;
    $str =~ s/&quot;/"/g;
    $str =~ s/&apos;/'/g;
    $str =~ s/&#(\d+);/chr($1)/ge;
    $str =~ s/&#x([0-9A-Fa-f]+);/chr(hex($1))/ge;
    return $str;
}

sub _extractXmlTagValue {
    my ($xml, $tag) = @_;
    return undef unless defined $xml && defined $tag;

    if ($xml =~ /<$tag\b(?:[^>"']|"[^"]*"|'[^']*')*(?<!\/)>(.*?)<\/$tag>/si) {
        my $inner = $1;
        if ($inner =~ /<value\b(?:[^>"']|"[^"]*"|'[^']*')*(?<!\/)>([^<]*)<\/value>/si) {
            my $v = _decodeXmlEntities($1);
            $v =~ s/^\s+|\s+$//g;
            return $v;
        }
        my $clean = $inner;
        $clean =~ s/<[^>]+>//g;
        $clean = _decodeXmlEntities($clean);
        $clean =~ s/^\s+|\s+$//g;
        return $clean if $clean ne '';
    }
    return undef;
}

sub _extractFirstXmlTag {
    my ($xml, @tags) = @_;
    for my $tag (@tags) {
        my $val = _extractXmlTagValue($xml, $tag);
        return $val if defined $val && $val ne '';
    }
    return undef;
}

sub _extractVolumeFromXml {
    my ($content, $zone) = @_;
    my $raw_vol_text = ($zone eq 'Z2')
        ? _extractFirstXmlTag($content, qw(Zone2Volume zone2Volume ZoneVolume zoneVolume MasterVolume Volume))
        : _extractFirstXmlTag($content, qw(MasterVolume MasterVolumeDisp zoneVolume ZoneVolume Volume));

    my $vol_display = _extractXmlTagValue($content, 'VolumeDisplay');
    my $is_relative = (defined $vol_display && uc($vol_display) eq 'RELATIVE') ? 1 : 0;

    return undef unless defined $raw_vol_text;

    (my $raw = $raw_vol_text) =~ s/^\s+|\s+$//g;
    my $vol;

    if ($raw eq '--' || $raw eq '--dB' || $raw eq '-- dB') {
        $vol = 0;
    } else {
        (my $clean_raw = $raw) =~ s/[^\d\.\+\-]//g;
        if ($clean_raw =~ /^-([\d\.]+)$/) {
            $vol = int(80 - $1 + 0.5);
        } elsif ($clean_raw =~ /^\+([\d\.]+)$/) {
            $vol = int(80 + $1 + 0.5);
        } elsif ($is_relative) {
            $vol = ($clean_raw =~ /^0(?:\.0+)?$/) ? 80 : ($clean_raw =~ /^([\d\.]+)$/ ? int(80 + $1 + 0.5) : undef);
        } elsif ($clean_raw =~ /^([\d\.]+)$/) {
            $vol = int($1 + 0.5);
        }
    }

    return $vol;
}

sub _extractMuteFromXml {
    my ($content, $zone) = @_;
    my $raw_mute = ($zone eq 'Z2')
        ? _extractFirstXmlTag($content, qw(Zone2Mute zone2Mute Mute mute))
        : _extractFirstXmlTag($content, qw(Mute mute));
    return undef unless defined $raw_mute;
    (my $m = uc($raw_mute)) =~ s/^\s+|\s+$//g;
    return 1 if $m eq 'ON'  || $m eq '1' || $m eq 'TRUE';
    return 0 if $m eq 'OFF' || $m eq '0' || $m eq 'FALSE';
    return undef;
}

sub _handleMarantzXmlResponse {
    my ($rec, $content, $zone, $client) = @_;
    return unless $content;

    my $raw_power = ($zone eq 'Z2')
        ? _extractFirstXmlTag($content, qw(Zone2Power zone2Power zonePower Power))
        : _extractFirstXmlTag($content, qw(ZonePower zonePower Power));
    $raw_power = uc($raw_power) if defined $raw_power;

    my $raw_input = ($zone eq 'Z2')
        ? _extractFirstXmlTag($content, qw(Zone2InputFuncSelect zone2InputFuncSelect InputFuncSelect))
        : _extractFirstXmlTag($content, qw(InputFuncSelect));
    $raw_input = uc($raw_input) if defined $raw_input;

    my $raw_surround = _extractFirstXmlTag($content, qw(selectSurround SurroundMode surroundMode));
    $raw_surround = uc($raw_surround) if defined $raw_surround && $raw_surround ne '';

    my $norm_power;
    if (defined $raw_power) {
        if ($raw_power eq 'STANDBY' || $raw_power eq 'OFF') {
            $norm_power = 'STANDBY';
        } elsif ($raw_power eq 'ON') {
            $norm_power = 'ON';
        }
    }

    _recordReceiverDeviceInfo($rec, $content);
    if ($zone eq 'MV' && $content =~ /<InputFuncList\b/i && $content =~ /<SourceDelete\b/i) {
        my $xml_entries = parseMainZoneRenameXml($content);
        if (@$xml_entries) {
            my $rp = _recPrefix($rec);
            my $cur_hidden = _getReceiverPref($rec, 'hidden_sources') // '';
            my $new_hidden = mergeHiddenSourceKeys($cur_hidden, $xml_entries);
            if ($new_hidden ne $cur_hidden) {
                $prefs->set("${rp}hidden_sources", $new_hidden);
            }
        }
    }
    if ($zone eq 'MV') {
        my $eco_xml = _extractFirstXmlTag($content, qw(EcoMode ecoMode));
        if (defined $eco_xml && uc($eco_xml) =~ /^(AUTO|ON|OFF)$/) {
            $receiver_eco_state{$rec} = $1;
        }
        my $dim_xml = _extractFirstXmlTag($content, qw(Dimmer dimmer));
        if (defined $dim_xml && uc($dim_xml) =~ /^(BRI|DIM|DAR|OFF)$/) {
            $receiver_dimmer_state{$rec} = $1;
        }
        my $dv_xml = _extractFirstXmlTag($content, qw(DynamicVolume dynamicVolume));
        if (defined $dv_xml) {
            my $udv = uc($dv_xml);
            $receiver_dynvol_state{$rec} = ($udv eq 'LIGHT' ? 'LIT' : ($udv eq 'MEDIUM' ? 'MED' : ($udv eq 'HEAVY' ? 'HEV' : ($udv =~ /^(OFF|LIT|MED|HEV)$/ ? $udv : ($receiver_dynvol_state{$rec} || '')))));
        }
    }
    my $slp_xml = ($zone eq 'Z2')
        ? _extractFirstXmlTag($content, qw(Zone2Sleep zone2Sleep Sleep sleep))
        : _extractFirstXmlTag($content, qw(Sleep sleep));
    if (defined $slp_xml && $slp_xml ne '') {
        my $uslp = uc($slp_xml);
        if ($uslp eq 'OFF' || $uslp eq '0') {
            $receiver_sleep_state{"$rec:$zone"} = 'off';
        } elsif ($uslp =~ /(\d+)/) {
            $receiver_sleep_state{"$rec:$zone"} = '' . int($1);
        }
    }
    my $vol  = _extractVolumeFromXml($content, $zone);
    my $mute = _extractMuteFromXml($content, $zone);

    _applyMarantzZoneState($rec, $zone, $client, {
        power    => $norm_power,
        input    => $raw_input,
        surround => $raw_surround,
        volume   => $vol,
        mute     => $mute,
    }, 'http');
}

sub _scheduleTelnetFailSafeCheck {
    my ($rec, $zone, $client) = @_;
    my $state_key = "$rec:$zone";

    require Slim::Utils::Timers;
    if (my $old = delete $telnet_fail_safe_timers{$state_key}) {
        eval { Slim::Utils::Timers::killTimers(undef, $old); };
    }

    my $cb = sub {
        delete $telnet_fail_safe_timers{$state_key};
        _evaluateFailSafeState($rec, $zone, $client, 'telnet', 1);
    };
    $telnet_fail_safe_timers{$state_key} = $cb;
    Slim::Utils::Timers::setTimer(undef, _hiresTime() + 1.5, $cb);
}

sub _evaluateFailSafeState {
    my ($rec, $zone, $client, $origin, $immediate, $power_turned_on, $source_switched_to_lyrion) = @_;
    return unless $client;

    my $state_key         = "$rec:$zone";
    my $client_name       = _clientName($client);
    my $configured_source = _getZonePref($rec, $zone, 'source');
    my $pwr               = $receiver_power_state{$state_key};
    my $raw_input         = $receiver_source_state{$state_key};
    my $is_standby        = (defined $pwr && $pwr eq 'STANDBY') ? 1 : 0;

    my $source_matches = 1;
    if (!$is_standby && defined $raw_input && $raw_input ne '') {
        $source_matches = _isSourceMatch($configured_source, $raw_input);
    }

    # Fail-Safe Auto-Pause on Receiver Power-OFF / Source Change
    if (_getZonePref($rec, $zone, 'pause_on_off_or_source') && $client->isPlaying()) {
        my $now        = time();
        my $last_start = $last_poweron_time{$state_key} || 0;
        my $fail_safe_grace = _getZoneFailSafeGraceSec($rec, $zone);
        if ($now - $last_start < $fail_safe_grace) {
            my $rem = $fail_safe_grace - ($now - $last_start);
            _debugLog(sprintf("[FAIL-SAFE GRACE PERIOD] Receiver %d Zone %s: Playback transition in progress (%ds grace remaining). Auto-pause suppressed.", $rec, $zone, $rem));
            $mismatch_counter{$state_key} = 0;
            return;
        }

        if ($is_standby || !$source_matches) {
            if ($origin eq 'telnet' && !$immediate) {
                _debugLog(sprintf("[TELNET FAIL-SAFE] Receiver %d Zone %s mismatch detected. Scheduling 1.5s settle check.", $rec, $zone));
                _scheduleTelnetFailSafeCheck($rec, $zone, $client);
                return;
            }

            $mismatch_counter{$state_key} = $immediate ? 3 : (($mismatch_counter{$state_key} || 0) + 1);
            _debugLog(sprintf("[FAIL-SAFE AUTO-PAUSE] Receiver %d Zone %s mismatch detected (%d/3 checks) | Standby=%d, SourceMatch=%d, Reported='%s', Configured='%s'",
                $rec, $zone, $mismatch_counter{$state_key}, $is_standby, $source_matches, $raw_input // 'N/A', $configured_source // 'N/A'));

            if ($mismatch_counter{$state_key} >= 3) {
                $mismatch_counter{$state_key} = 0;
                if ($client->isPlaying()) {
                    _infoLog("[FAIL-SAFE TRIGGER] Auto-Pausing '$client_name' (Receiver $rec Zone $zone) because AVR is " . ($is_standby ? 'STANDBY' : 'ON') . " and source is '" . ($raw_input // 'N/A') . "' (configured '$configured_source')");
                    $internal_auto_pause{$state_key}  = 1;
                    $zone_awaiting_resume{$state_key} = 1;
                    $zone_is_playing{$state_key}      = 0;
                    eval {
                        require Slim::Utils::Timers;
                        if (my $old_ap = delete $internal_auto_pause_timers{$state_key}) {
                            Slim::Utils::Timers::killTimers(undef, $old_ap);
                        }
                        my $ap_cb = sub {
                            delete $internal_auto_pause_timers{$state_key};
                            delete $internal_auto_pause{$state_key};
                        };
                        $internal_auto_pause_timers{$state_key} = $ap_cb;
                        Slim::Utils::Timers::setTimer(undef, _hiresTime() + 3.0, $ap_cb);
                    };
                    $client->execute(['pause', 1]);
                }
            }
        } else {
            $mismatch_counter{$state_key} = 0;
        }
    }

    # Only arm awaiting_resume if zone was actively playing before standby/source switch
    if (($is_standby || !$source_matches) && $zone_is_playing{$state_key}) {
        $zone_awaiting_resume{$state_key} = 1;
    }

    # Fail-Safe Auto-Resume on Source Selection
    if (_getZonePref($rec, $zone, 'resume_on_source') && !$client->isPlaying()) {
        my $should_resume = (!$is_standby && $source_matches && ($zone_awaiting_resume{$state_key} || $power_turned_on || $source_switched_to_lyrion));

        if ($should_resume) {
            if ($origin eq 'telnet' && !$immediate) {
                _debugLog(sprintf("[TELNET FAIL-SAFE] Receiver %d Zone %s resume match detected. Scheduling 1.5s settle check.", $rec, $zone));
                _scheduleTelnetFailSafeCheck($rec, $zone, $client);
                return;
            }

            $match_counter{$state_key} = $immediate ? 2 : (($match_counter{$state_key} || 0) + 1);
            _debugLog(sprintf("[FAIL-SAFE AUTO-RESUME] Receiver %d Zone %s match confirmed (%d/2 checks) | Source=%s | AwaitingResume=%d | PwrTurnedOn=%d | SrcSwitched=%d",
                $rec, $zone, $match_counter{$state_key}, $raw_input // '', $zone_awaiting_resume{$state_key} || 0, $power_turned_on ? 1 : 0, $source_switched_to_lyrion ? 1 : 0));

            if ($match_counter{$state_key} >= 2) {
                $match_counter{$state_key}        = 0;
                $zone_awaiting_resume{$state_key} = 0;
                $mismatch_counter{$state_key}     = 0;
                $last_poweron_time{$state_key}    = time();
                $zone_is_playing{$state_key}      = 1;

                _infoLog("[FAIL-SAFE TRIGGER] Auto-Resuming '$client_name' (Receiver $rec Zone $zone) because AVR is ON and source matches '$configured_source'");
                if ($client->isPaused()) {
                    $client->execute(['pause', 0]);
                } elsif ($client->isStopped()) {
                    $client->execute(['play']);
                }
            }
        } else {
            $match_counter{$state_key} = 0;
        }
    }
}

sub _applyMarantzZoneState {
    my ($rec, $zone, $client, $state, $origin) = @_;
    return unless $state;

    $origin ||= 'http';
    my $client_name = $client ? _clientName($client) : 'unbound';
    my $state_key   = "$rec:$zone";

    my $raw_power    = $state->{power};
    my $raw_input    = $state->{input};
    my $raw_surround = $state->{surround};
    $raw_surround = uc($raw_surround) if defined $raw_surround && $raw_surround ne '';
    $receiver_surround_state{$state_key} = $raw_surround if defined $raw_surround && $raw_surround ne '';
    if (defined $state->{volume}) {
        my $rv = int($state->{volume});
        $rv = 0  if $rv < 0;
        $rv = 98 if $rv > 98;
        $receiver_volume_state{$state_key} = $rv;
    }
    if (defined $state->{mute}) {
        $receiver_mute_state{$state_key} = $state->{mute} ? 1 : 0;
    }

    my $prev_power  = $receiver_power_state{$state_key}  || 'UNKNOWN';
    my $prev_source = $receiver_source_state{$state_key} || 'UNKNOWN';

    my $is_standby = 0;
    if (defined $raw_power) {
        if ($raw_power eq 'STANDBY' || $raw_power eq 'OFF') {
            $is_standby = 1;
            $receiver_power_state{$state_key} = 'STANDBY';
            $zone_is_playing{$state_key}      = 0;
        } elsif ($raw_power eq 'ON') {
            $receiver_power_state{$state_key} = 'ON';
        }
    } elsif ($prev_power eq 'STANDBY') {
        $is_standby = 1;
    }

    $receiver_source_state{$state_key} = uc($raw_input) if defined $raw_input && $raw_input ne '';

    my $effective_input   = $receiver_source_state{$state_key};
    my $configured_source = _getZonePref($rec, $zone, 'source');
    my $source_matches    = 1;
    if (!$is_standby && defined $effective_input && $effective_input ne '') {
        $source_matches = _isSourceMatch($configured_source, $effective_input);
    }

    # Detect AVR Power-ON transition (STANDBY/OFF -> ON)
    my $power_turned_on  = (defined $raw_power && $prev_power eq 'STANDBY' && !$is_standby) ? 1 : 0;
    my $power_turned_off = (defined $raw_power && $prev_power eq 'ON' && $is_standby) ? 1 : 0;

    my $now_hires        = _hiresTime();
    my $startup_grace    = _getZoneStartupGraceSec($rec, $zone);
    my $in_startup_grace = ($last_startup_dispatch_time{$state_key} && ($now_hires - $last_startup_dispatch_time{$state_key} < $startup_grace)) ? 1 : 0;

    if ($power_turned_on) {
        if ($in_startup_grace) {
            _infoLog("[POWER EVENT] ($origin) Receiver $rec Zone $zone is ingeschakeld (STANDBY -> ON). Startup-grace actief; dubbele startup-commando's overgeslagen.");
        } elsif (defined $effective_input && $effective_input ne '' && !$source_matches) {
            _infoLog("[POWER EVENT] ($origin) Receiver $rec Zone $zone ingeschakeld op andere bron ('$effective_input' != '$configured_source'). Auto-play & Lyrion audio-instellingen overgeslagen.");
        } else {
            _infoLog("[POWER EVENT] ($origin) Receiver $rec Zone $zone is ingeschakeld (STANDBY -> ON)!");
            $last_startup_dispatch_time{$state_key} = $now_hires;

            if (_getZonePref($rec, $zone, 'play_playlist_on_power') && $source_matches) {
                my $qs_cmd  = _formatQuickSelectCmd(_getZonePref($rec, $zone, 'quick_select'), $zone);
                my $sel_cmd = $qs_cmd || _cleanCmdParam($configured_source);
                my $sel_lbl = $qs_cmd ? 'Smart/Quick Select' : 'Source Switch';
                if ($sel_cmd && !defined $effective_input) {
                    my ($ip, $port) = (_getTargetIp($rec), _getTargetPort($rec));
                    if ($ip) {
                        _infoLog("[POWER EVENT] Receiver $rec: $sel_lbl bekrachtigen: $sel_cmd");
                        _sendCommand($ip, $port, $sel_cmd, $sel_lbl, $rec);
                    }
                }
            }

            _applyStartupAudioSettings($rec, $zone, 'POWER EVENT', 'bekrachtigen voor Hoofdzone');

            if ($client && _getZonePref($rec, $zone, 'play_playlist_on_power')) {
                _playConfiguredPlaylist($client, $rec, $zone, "Receiver $rec AVR Power-On Detected", 1.2);
            }
        }
    }

    # Re-evaluate adaptive polling cadence immediately when power transitions
    if ($power_turned_on || $power_turned_off || ($prev_power eq 'UNKNOWN' && defined $raw_power)) {
        _rescheduleReceiverPoll($rec);
    }

    # Detect input source switch to Lyrion while already powered on
    my $source_switched_to_lyrion = (defined $raw_input && $raw_input ne '' && !$is_standby && $prev_source ne 'UNKNOWN' && !_isSourceMatch($configured_source, $prev_source) && $source_matches) ? 1 : 0;
    if ($source_switched_to_lyrion) {
        if ($power_turned_on || $in_startup_grace) {
            _debugLog("[SOURCE EVENT] ($origin) Receiver $rec Zone $zone bronwissel naar Lyrion binnen startup-grace genegeerd (dubbele startup-commando's voorkomen).");
        } else {
            _infoLog("[SOURCE EVENT] ($origin) Receiver $rec Zone $zone bron gewijzigd naar Lyrion '$configured_source'.");
            $last_startup_dispatch_time{$state_key} = $now_hires;
            _applyStartupAudioSettings($rec, $zone, 'SOURCE EVENT', 'bekrachtigen voor Lyrion');

            if ($client && _getZonePref($rec, $zone, 'play_playlist_on_power') && !$client->isPlaying()) {
                _playConfiguredPlaylist($client, $rec, $zone, "Receiver $rec Source Switched to Lyrion", 1.0);
            }
        }
    }

    _debugLog(sprintf("[%s STATE] Receiver %d Zone %s: Power='%s' | Source='%s' (configured='%s', match=%d)",
        uc($origin), $rec, $zone, $raw_power // ($receiver_power_state{$state_key} || 'N/A'),
        $effective_input // 'N/A', $configured_source // 'N/A', $source_matches));

    return unless $client;

    # 1. Mute Sync: Marantz -> Lyrion (run before Volume Sync so muted state does not fight mixer volume)
    my $effective_mute = _getClientMute($client);
    if (_getReceiverPref($rec, 'sync_volume') && defined $state->{mute}) {
        my $mute = $state->{mute} ? 1 : 0;
        my $tx   = $last_lms_mute_tx{$state_key};
        if ($origin eq 'telnet' && $tx && ($now_hires - ($tx->{time} || 0)) < 0.8 && $mute != $tx->{mute}) {
            _debugLog("[MUTE SYNC] ($origin) Receiver $rec Zone $zone ignoring transient in-flight echo ($mute) within 0.8s of LMS mute toggle ($tx->{mute}).");
        } else {
            if ($mute != $effective_mute) {
                _infoLog("[MUTE SYNC] ($origin) Receiver $rec (mute=$mute) -> LMS '$client_name' (was $effective_mute). Updating LMS mute.");
                _applyLmsMuteSync($client, $mute, $now_hires + 1.5);
            }
            $effective_mute = $mute;
        }
    }

    # 2. Volume Sync: Marantz -> Lyrion (skip when standby to avoid -- / 0 overwrite)
    if (_getReceiverPref($rec, 'sync_volume') && defined $state->{volume} && !$effective_mute && !$is_standby) {
        my $vol = int($state->{volume});
        my $max_vol = _getZoneMaxVolume($rec, $zone);
        $vol = 0        if $vol < 0;
        $vol = $max_vol if $vol > $max_vol;

        my $tx = $last_lms_vol_tx{$state_key};
        if ($origin eq 'telnet' && $tx && ($now_hires - ($tx->{time} || 0)) < 0.8 && $vol != $tx->{vol}) {
            _debugLog("[VOLUME SYNC] ($origin) Receiver $rec Zone $zone ignoring transient in-flight echo ($vol) within 0.8s of LMS slider move ($tx->{vol}).");
        } else {
            my $raw_cur_vol = $client->volume();
            my $current_vol = defined($raw_cur_vol) ? abs(int($raw_cur_vol)) : 0;
            if (abs($vol - $current_vol) >= 1) {
                _infoLog("[VOLUME SYNC] ($origin) Receiver $rec ($vol) -> LMS '$client_name' (was $current_vol). Updating LMS slider.");
                _applyLmsVolumeSync($client, $vol, $now_hires + 1.5);
            }
        }
    }

    return unless (defined $raw_power || defined $raw_input);

    _evaluateFailSafeState($rec, $zone, $client, $origin, 0, $power_turned_on, $source_switched_to_lyrion);
}

my %SOURCE_ALIASES = (
    'CBLSAT'        => 'SATCBL',
    'SATCBL'        => 'SATCBL',
    'MPLAY'         => 'MPLAY',
    'MEDIAPLAYER'   => 'MPLAY',
    'NET'           => 'HEOS',
    'HEOS'          => 'HEOS',
    'NETWORK'       => 'HEOS',
    'NETUSB'        => 'HEOS',
    'MEDIASERVER'   => 'HEOS',
    'SERVER'        => 'HEOS',
    'ONLINEMUSIC'   => 'HEOS',
    'IRADIO'        => 'HEOS',
    'INTERNETRADIO' => 'HEOS',
    'SPOTIFY'       => 'HEOS',
    'BLUETOOTH'     => 'BT',
    'BT'            => 'BT',
    'BLURAY'        => 'BD',
    'BD'            => 'BD',
    'TVAUDIO'       => 'TV',
    'TV'            => 'TV',
    'AUX1'          => 'AUX1',
    'AUX2'          => 'AUX2',
    'GAME1'         => 'GAME',
    'GAME'          => 'GAME',
    'PHONO'         => 'PHONO',
    'TUNER'         => 'TUNER',
    'USBIPOD'       => 'USB',
    'USB'           => 'USB',
);

sub _normalizeSourceKey {
    my $src = uc(defined $_[0] ? $_[0] : '');
    $src =~ s/^\s+|\s+$//g;
    $src =~ s/^(?:SI|Z2)//;
    $src =~ s/[^A-Z0-9]//g;
    return $SOURCE_ALIASES{$src} || $src;
}

sub _isSourceMatch {
    my ($configured, $reported) = @_;
    return 1 unless defined $configured && defined $reported;

    my $c = _normalizeSourceKey($configured);
    my $r = _normalizeSourceKey($reported);

    return 1 if $c eq '' || $r eq '';
    return 1 if $c eq $r;

    if (length($c) >= 4 && length($r) >= 4) {
        if (index($r, $c) == 0) {
            my $tail = substr($r, length($c));
            return 1 unless $tail =~ /^\d/;
        } elsif (index($c, $r) == 0) {
            my $tail = substr($c, length($r));
            return 1 unless $tail =~ /^\d/;
        }
    }
    return 0;
}

# --------------------------------------------------------------------------
# Custom Input Names & Lyrion Receiver Control Menu API (v2.5.1)
# --------------------------------------------------------------------------

sub parseCustomInputNames {
    my $raw = shift;
    my %map;
    return \%map unless defined $raw && $raw ne '';

    for my $pair (split /[;\r\n,]+/, $raw) {
        $pair =~ s/^\s+|\s+$//g;
        next unless $pair =~ /^([^=]+?)\s*=\s*(.+)$/;
        my ($k, $v) = ($1, $2);
        $v =~ s/^\s+|\s+$//g;
        next unless $v ne '';
        my $norm = _normalizeSourceKey($k);
        $map{$norm} = $v if $norm ne '';
    }
    return \%map;
}

sub getCustomInputLabel {
    my ($rec, $cmd, $fallback) = @_;
    my $raw = _getReceiverPref($rec || 1, 'custom_names');
    my $map = parseCustomInputNames($raw);
    my $norm = _normalizeSourceKey($cmd);
    return $map->{$norm} if $norm ne '' && exists $map->{$norm};
    return $fallback;
}

my %CANONICAL_CUSTOM_KEYS = (
    'SATCBL'        => 'CBL/SAT',
    'CBLSAT'        => 'CBL/SAT',
    'MPLAY'         => 'MPLAY',
    'MEDIAPLAYER'   => 'MPLAY',
    'BD'            => 'BD',
    'BLURAY'        => 'BD',
    'DVD'           => 'DVD',
    'TV'            => 'TV',
    'TVAUDIO'       => 'TV',
    'AUX1'          => 'AUX1',
    'AUX2'          => 'AUX2',
    'AUX3'          => 'AUX3',
    'AUX4'          => 'AUX4',
    'CD'            => 'CD',
    'PHONO'         => 'PHONO',
    'TUNER'         => 'TUNER',
    'HDRADIO'       => 'HDRADIO',
    'GAME'          => 'GAME',
    'GAME1'         => 'GAME',
    'GAME2'         => 'GAME2',
    'BT'            => 'BT',
    'BLUETOOTH'     => 'BT',
    'USBIPOD'       => 'USB',
    'USB'           => 'USB',
    'IPODUSB'       => 'USB',
    'HEOS'          => 'HEOS',
    'NET'           => 'NET',
    'NETWORK'       => 'NET',
    'SERVER'        => 'SERVER',
    'MEDIASERVER'   => 'SERVER',
    'IRADIO'        => 'IRADIO',
    'INTERNETRADIO' => 'IRADIO',
    '8K'            => '8K',
    '8KHDMI'        => '8K',
);

my %DEFAULT_SOURCE_LABELS = (
    'SATCBL'  => [ 'CBLSAT', 'SATCBL', 'CBL' ],
    'MPLAY'   => [ 'MPLAY', 'MEDIAPLAYER' ],
    'BD'      => [ 'BD', 'BLURAY', 'BLURAYDISC' ],
    'DVD'     => [ 'DVD' ],
    'TV'      => [ 'TV', 'TVAUDIO' ],
    'AUX1'    => [ 'AUX1', 'FRONT1' ],
    'AUX2'    => [ 'AUX2', 'FRONT2' ],
    'AUX3'    => [ 'AUX3' ],
    'AUX4'    => [ 'AUX4' ],
    'CD'      => [ 'CD' ],
    'PHONO'   => [ 'PHONO' ],
    'TUNER'   => [ 'TUNER' ],
    'HDRADIO' => [ 'HDRADIO' ],
    'GAME'    => [ 'GAME', 'GAME1' ],
    'GAME2'   => [ 'GAME2' ],
    'BT'      => [ 'BT', 'BLUETOOTH' ],
    'USB'     => [ 'USB', 'USBIPOD', 'IPODUSB' ],
    'HEOS'    => [ 'HEOS', 'HEOSMUSIC', 'NET', 'NETWORK', 'NETUSB', 'INTERNETRADIO', 'IRADIO', 'MEDIASERVER', 'SERVER', 'ONLINEMUSIC' ],
    '8K'      => [ '8K', '8KHDMI' ],
);

sub canonicalCustomSourceKey {
    my $raw = uc(defined $_[0] ? $_[0] : '');
    $raw =~ s/^\s+|\s+$//g;
    $raw =~ s/^(?:SI|Z2)// if $raw =~ /^(?:SI|Z2)(?:SAT|CBL|MPLAY|BD|DVD|TV|AUX|CD|PHONO|TUNER|GAME|BT|USB|HEOS|NET|SERVER|8K|IRADIO)/;
    (my $compact = $raw) =~ s/[^A-Z0-9]//g;
    return $CANONICAL_CUSTOM_KEYS{$compact} if $compact ne '' && exists $CANONICAL_CUSTOM_KEYS{$compact};
    $raw =~ s/\s+/ /g;
    return $raw;
}

sub _sanitizeFetchedLabel {
    my $label = shift;
    return '' unless defined $label;
    $label = _decodeXmlEntities($label);
    $label =~ s/[\r\n\t]+/ /g;
    $label =~ s/[;]+/,/g;
    $label =~ s/[=]+/:/g;
    $label =~ s/\s+/ /g;
    $label =~ s/^\s+|\s+$//g;
    return $label;
}

sub _isDefaultSourceLabel {
    my ($raw_code, $label) = @_;
    my $clean = defined($label) ? $label : '';
    $clean =~ s/^\s+|\s+$//g;
    return 1 if $clean eq '' || $clean =~ /^-+$/;
    (my $lbl_cmp = uc($clean)) =~ s/[^A-Z0-9]//g;
    return 1 if $lbl_cmp eq '';
    (my $raw_cmp = uc(defined $raw_code ? $raw_code : '')) =~ s/[^A-Z0-9]//g;
    return 1 if $raw_cmp ne '' && $lbl_cmp eq $raw_cmp;
    my $norm = _normalizeSourceKey($raw_code);
    my $defaults = $DEFAULT_SOURCE_LABELS{$norm};
    if ($defaults) {
        for my $d (@$defaults) {
            return 1 if $lbl_cmp eq $d;
        }
    }
    return 0;
}

sub parseAppCommandRenameXml {
    my $xml = shift;
    return [] unless defined $xml && $xml ne '';

    my %deleted;
    my @entries;
    my %seen;

    # Detect deleted/disabled sources from GetDeletedSource blocks
    while ($xml =~ /<(function|listvalue|item)\b[^>]*>(.*?)<\/\1>/gsi) {
        my $blk = $2;
        next if $blk =~ /<listvalue\b/i; # handled by inner iteration if nested
        my $name = _extractXmlTagValue($blk, 'name');
        next unless defined $name && $name ne '';
        my $use = _extractXmlTagValue($blk, 'use');
        my $del = _extractXmlTagValue($blk, 'delete');
        if ((defined $use && $use eq '0') || (defined $del && $del eq '1')) {
            $deleted{ _normalizeSourceKey($name) } = 1;
        }
    }
    # Also scan nested <listvalue> specifically in case <function> wrapped multiple <listvalue> nodes
    while ($xml =~ /<listvalue\b[^>]*>(.*?)<\/listvalue>/gsi) {
        my $blk = $1;
        my $name = _extractXmlTagValue($blk, 'name');
        next unless defined $name && $name ne '';
        my $use = _extractXmlTagValue($blk, 'use');
        my $del = _extractXmlTagValue($blk, 'delete');
        if ((defined $use && $use eq '0') || (defined $del && $del eq '1')) {
            $deleted{ _normalizeSourceKey($name) } = 1;
        }
    }

    # Extract rename mappings (<name>...</name> + <rename>...</rename>)
    for my $tag (qw(listvalue function item)) {
        while ($xml =~ /<$tag\b[^>]*>(.*?)<\/$tag>/gsi) {
            my $blk = $1;
            next if $tag eq 'function' && $blk =~ /<listvalue\b/i;
            my $raw_name = _extractXmlTagValue($blk, 'name');
            my $rename   = _extractXmlTagValue($blk, 'rename');
            next unless defined $raw_name && $raw_name ne '' && defined $rename;
            my $key   = canonicalCustomSourceKey($raw_name);
            my $norm  = _normalizeSourceKey($key);
            next if $norm eq '' || $seen{$norm}++;
            my $clean = _sanitizeFetchedLabel($rename);
            my $is_del = $deleted{$norm} ? 1 : 0;
            push @entries, {
                raw     => $raw_name,
                key     => $key,
                norm    => $norm,
                name    => $clean,
                deleted => $is_del,
                renamed => (!$is_del && !_isDefaultSourceLabel($raw_name, $clean)) ? 1 : 0,
            };
        }
    }
    return \@entries;
}

sub parseMainZoneRenameXml {
    my $xml = shift;
    return [] unless defined $xml && $xml ne '';
    return [] unless $xml =~ /<InputFuncList\b[^>]*>(.*?)<\/InputFuncList>/si;
    my $func_blk = $1;
    return [] unless $xml =~ /<RenameSource\b[^>]*>(.*?)<\/RenameSource>/si;
    my $ren_blk = $1;
    my $del_blk = ($xml =~ /<SourceDelete\b[^>]*>(.*?)<\/SourceDelete>/si) ? $1 : '';

    my @funcs = ($func_blk =~ /<value\b[^>]*>(.*?)<\/value>/gsi);
    my @rens  = ($ren_blk  =~ /<value\b[^>]*>(.*?)<\/value>/gsi);
    my @dels  = $del_blk ? ($del_blk =~ /<value\b[^>]*>(.*?)<\/value>/gsi) : ();
    return [] unless @funcs && @rens;

    my @entries;
    my %seen;
    my $max_idx = ($#funcs < $#rens) ? $#funcs : $#rens;
    for my $i (0 .. $max_idx) {
        my $raw_name = _decodeXmlEntities($funcs[$i]);
        $raw_name =~ s/^\s+|\s+$//g;
        next if $raw_name eq '';
        my $key  = canonicalCustomSourceKey($raw_name);
        my $norm = _normalizeSourceKey($key);
        next if $norm eq '' || $seen{$norm}++;
        my $clean  = _sanitizeFetchedLabel($rens[$i]);
        my $del_v  = defined($dels[$i]) ? uc($dels[$i]) : '';
        my $is_del = ($del_v =~ /DEL/) ? 1 : 0;
        push @entries, {
            raw     => $raw_name,
            key     => $key,
            norm    => $norm,
            name    => $clean,
            deleted => $is_del,
            renamed => (!$is_del && !_isDefaultSourceLabel($raw_name, $clean)) ? 1 : 0,
        };
    }
    return \@entries;
}

sub parseTelnetSsfunLines {
    my $lines = shift;
    return [] unless ref($lines) eq 'ARRAY';
    my @entries;
    my %seen;
    my $known_codes = qr/(?:SAT\/CBL|CBL\/SAT|USB\/IPOD|MEDIA\s+PLAYER|HDRADIO|MPLAY|SERVER|PHONO|TUNER|AUX1|AUX2|AUX3|AUX4|GAME2|GAME1|GAME|HEOS|IRADIO|NET|DVD|CD|BD|TV|BT|8K)/i;
    for my $line (@$lines) {
        next unless defined $line;
        $line =~ s/^\s+|\s+$//g;
        next if $line eq '' || $line =~ /^SSFUNEND\b/i;
        next unless $line =~ /^SSFUN(.+)$/i;
        my $rest = $1;
        my ($raw_code, $label);
        if ($rest =~ /^($known_codes)\s*(.*)$/i) {
            $raw_code = $1;
            $label    = $2;
        } elsif ($rest =~ /^([A-Z0-9\/_-]+)\s+(.+)$/i) {
            $raw_code = $1;
            $label    = $2;
        } else {
            next;
        }
        my $key   = canonicalCustomSourceKey($raw_code);
        my $norm  = _normalizeSourceKey($key);
        next if $norm eq '' || $seen{$norm}++;
        my $clean = _sanitizeFetchedLabel($label);
        push @entries, {
            raw     => $raw_code,
            key     => $key,
            norm    => $norm,
            name    => $clean,
            deleted => 0,
            renamed => (!_isDefaultSourceLabel($raw_code, $clean)) ? 1 : 0,
        };
    }
    return \@entries;
}

sub mergeCustomInputNames {
    my ($existing_raw, $avr_entries) = @_;
    $avr_entries = [] unless ref($avr_entries) eq 'ARRAY';
    my %avr_by_norm;
    my @avr_order;
    for my $e (@$avr_entries) {
        next unless ref($e) eq 'HASH' && $e->{renamed} && !$e->{deleted};
        my $norm = $e->{norm} || _normalizeSourceKey($e->{key});
        next unless $norm && defined $e->{name} && $e->{name} ne '';
        if (!exists $avr_by_norm{$norm}) {
            push @avr_order, $norm;
        }
        $avr_by_norm{$norm} = { key => $e->{key}, name => $e->{name} };
    }

    my @out;
    my %written_norm;
    if (defined $existing_raw && $existing_raw ne '') {
        for my $pair (split /[;\r\n,]+/, $existing_raw) {
            $pair =~ s/^\s+|\s+$//g;
            next unless $pair =~ /^([^=]+?)\s*=\s*(.+)$/;
            my ($k, $v) = ($1, $2);
            $k =~ s/^\s+|\s+$//g;
            $v =~ s/^\s+|\s+$//g;
            next unless $v ne '';
            my $norm = _normalizeSourceKey($k);
            next unless $norm ne '';
            next if $written_norm{$norm}++;
            if (exists $avr_by_norm{$norm}) {
                push @out, "$avr_by_norm{$norm}{key}=$avr_by_norm{$norm}{name}";
            } else {
                push @out, "$k=$v";
            }
        }
    }
    for my $norm (@avr_order) {
        next if $written_norm{$norm}++;
        push @out, "$avr_by_norm{$norm}{key}=$avr_by_norm{$norm}{name}";
    }
    return join('; ', @out);
}

sub parseHiddenSourceKeys {
    my $raw = shift;
    my %hidden;
    return \%hidden unless defined $raw && $raw ne '';
    for my $item (split /[;\r\n,]+/, $raw) {
        $item =~ s/^\s+|\s+$//g;
        next if $item eq '';
        my $norm = _normalizeSourceKey($item);
        $hidden{$norm} = canonicalCustomSourceKey($item) if $norm ne '';
    }
    return \%hidden;
}

sub isSourceHiddenForReceiver {
    my ($rec, $source_code) = @_;
    return 0 unless defined $source_code && $source_code ne '';
    my $raw = _getReceiverPref($rec || 1, 'hidden_sources');
    return 0 unless defined $raw && $raw ne '';
    my $hidden = parseHiddenSourceKeys($raw);
    my $norm   = _normalizeSourceKey($source_code);
    return ($norm ne '' && exists $hidden->{$norm}) ? 1 : 0;
}

sub filterVisibleSources {
    my ($rec, $sources, $keep_selected) = @_;
    return [] unless ref($sources) eq 'ARRAY';
    my $raw = _getReceiverPref($rec || 1, 'hidden_sources');
    return [ @$sources ] unless defined $raw && $raw ne '';
    my $hidden    = parseHiddenSourceKeys($raw);
    my $keep_norm = defined($keep_selected) ? _normalizeSourceKey($keep_selected) : '';
    my @out;
    for my $s (@$sources) {
        next unless ref($s) eq 'HASH';
        my $norm = _normalizeSourceKey($s->{value});
        next if $norm ne '' && exists $hidden->{$norm} && $norm ne $keep_norm;
        push @out, $s;
    }
    return \@out;
}

sub mergeHiddenSourceKeys {
    my ($existing_raw, $avr_entries) = @_;
    $avr_entries = [] unless ref($avr_entries) eq 'ARRAY';
    my @out;
    my %seen;
    my %avr_known;
    for my $e (@$avr_entries) {
        next unless ref($e) eq 'HASH';
        my $norm = $e->{norm} || _normalizeSourceKey($e->{key});
        next unless $norm ne '';
        $avr_known{$norm} = $e;
    }
    if (defined $existing_raw && $existing_raw ne '') {
        for my $item (split /[;\r\n,]+/, $existing_raw) {
            $item =~ s/^\s+|\s+$//g;
            next if $item eq '';
            my $norm = _normalizeSourceKey($item);
            next if $norm eq '' || $seen{$norm}++;
            # If AVR explicitly reports this source as active (deleted=0), drop it; otherwise preserve manual entries
            next if exists $avr_known{$norm} && !$avr_known{$norm}{deleted};
            push @out, canonicalCustomSourceKey($item);
        }
    }
    for my $e (@$avr_entries) {
        next unless ref($e) eq 'HASH' && $e->{deleted};
        my $norm = $e->{norm} || _normalizeSourceKey($e->{key});
        next if $norm eq '' || $seen{$norm}++;
        push @out, $e->{key} || canonicalCustomSourceKey($e->{raw});
    }
    return join('; ', @out);
}

sub _formatZoneVolumeDb {
    my $vol = shift;
    return '--' unless defined $vol && $vol =~ /^\d+$/;
    my $v = int($vol);
    $v = 0  if $v < 0;
    $v = 98 if $v > 98;
    my $db = $v - 80;
    return ($db > 0 ? "+$db dB" : "$db dB");
}

sub getControlSnapshot {
    my ($rec, $zone) = @_;
    $rec  = ($rec && $rec == 2) ? 2 : 1;
    $zone = ($zone && uc($zone) eq 'Z2') ? 'Z2' : 'MV';

    my $state_key = "$rec:$zone";
    my $ip        = _getTargetIp($rec);
    my $port      = _getTargetPort($rec);
    my $enabled   = _isReceiverEnabled($rec);
    my $client    = _getClientForReceiverZone($rec, $zone);
    my $max_vol   = _getZoneMaxVolume($rec, $zone);

    my $vol = $receiver_volume_state{$state_key};
    if (!defined($vol) && $client) {
        my $cv = eval { $client->volume() };
        $vol = abs(int($cv)) if defined $cv;
    }

    my $mute = $receiver_mute_state{$state_key};
    if (!defined($mute) && $client) {
        $mute = _getClientMute($client);
    }

    my $idle_remaining;
    if ($zone_idle_timers{$state_key} && $zone_idle_start_time{$state_key}) {
        my $timeout_min = _getZonePref($rec, $zone, 'idle_timeout');
        $timeout_min = 10 unless defined $timeout_min && $timeout_min ne '';
        my $elapsed = time() - $zone_idle_start_time{$state_key};
        my $rem = int($timeout_min * 60 - $elapsed);
        $idle_remaining = $rem > 0 ? $rem : 0;
    }

    return {
        receiver          => $rec,
        zone              => $zone,
        zone_label        => ($zone eq 'Z2' ? 'Zone 2' : 'Main Zone'),
        enabled           => $enabled ? 1 : 0,
        ip                => $ip || '',
        port              => $port || '8080',
        telnet_status     => getTelnetStatus($rec),
        model             => getDetectedReceiverModel($rec),
        brand             => getEffectiveReceiverBrand($rec),
        room_eq           => getEffectiveRoomEq($rec),
        power             => $receiver_power_state{$state_key} || 'UNKNOWN',
        source            => $receiver_source_state{$state_key} || '',
        source_label      => ($receiver_source_state{$state_key} ? getCustomInputLabel($rec, $receiver_source_state{$state_key}, $receiver_source_state{$state_key}) : ''),
        configured_source => _getZonePref($rec, $zone, 'source') || '',
        surround          => ($zone eq 'MV') ? ($receiver_surround_state{$state_key} || '') : '',
        quick_select      => $receiver_quick_select_state{$state_key} || '',
        room_preset       => ($zone eq 'MV') ? ($receiver_room_preset_state{$rec} || '') : '',
        dynvol            => ($zone eq 'MV') ? ($receiver_dynvol_state{$rec} || '') : '',
        sleep             => $receiver_sleep_state{$state_key} || '',
        dimmer            => ($zone eq 'MV') ? ($receiver_dimmer_state{$rec} || '') : '',
        eco               => ($zone eq 'MV') ? ($receiver_eco_state{$rec} || '') : '',
        volume            => defined($vol) ? int($vol) : undef,
        volume_db         => _formatZoneVolumeDb($vol),
        max_volume        => $max_vol,
        mute              => defined($mute) ? ($mute ? 1 : 0) : 0,
        client_id         => $client ? _clientMac($client) : '',
        client_name       => $client ? _clientName($client) : '',
        idle_remaining    => $idle_remaining,
    };
}

sub getAllControlSnapshots {
    my @list;
    for my $rec (@RECEIVERS) {
        next if $rec == 2 && !$prefs->get('r2_enabled');
        next unless _getTargetIp($rec);
        for my $zone (@ZONES) {
            push @list, getControlSnapshot($rec, $zone);
        }
    }
    if (!@list) {
        push @list, getControlSnapshot(1, 'MV');
    }
    return \@list;
}

sub refreshZoneStatus {
    my ($rec, $zone) = @_;
    $rec = ($rec && $rec == 2) ? 2 : 1;
    return 0 unless _isReceiverEnabled($rec);

    my $ip   = _getTargetIp($rec);
    my $port = _getTargetPort($rec);
    return 0 unless $ip;

    if (_isTelnetConnected($rec)) {
        _sendTelnetInitialQueries($rec);
    }

    my @zones = $zone ? (($zone eq 'Z2') ? ('Z2') : ('MV')) : @ZONES;
    for my $z (@zones) {
        my $client = _getClientForReceiverZone($rec, $z);
        _queryMarantzStatus($rec, $ip, $port, $z, $ZONE_STATUS_ENDPOINTS{$z}, $client);
    }
    return 1;
}

sub dispatchControlCommand {
    my ($rec, $zone, $action, $value) = @_;
    $rec    = ($rec && $rec == 2) ? 2 : 1;
    $zone   = ($zone && uc($zone) eq 'Z2') ? 'Z2' : 'MV';
    $action = lc(defined $action ? $action : '');
    $action =~ s/^\s+|\s+$//g;

    return { ok => 0, error => "Receiver $rec is not enabled or IP is missing" }
        unless _isReceiverEnabled($rec);

    my $ip   = _getTargetIp($rec);
    my $port = _getTargetPort($rec);
    return { ok => 0, error => "Receiver $rec IP is not configured" } unless $ip;

    my $state_key = "$rec:$zone";
    my $client    = _getClientForReceiverZone($rec, $zone);
    my $raw_cmd   = '';
    my $label     = 'Control Menu';

    if ($action eq 'power') {
        my $v = lc(defined $value ? $value : 'toggle');
        if ($v eq 'toggle') {
            my $cur = $receiver_power_state{$state_key} || 'STANDBY';
            $v = ($cur eq 'ON') ? 'off' : 'on';
        }
        if ($v eq 'on' || $v eq '1') {
            $raw_cmd = ($zone eq 'Z2') ? 'Z2ON' : 'ZMON';
            $label   = 'Control Power On';
            $receiver_power_state{$state_key}       = 'ON';
            $last_poweron_time{$state_key}          = time();
            $last_startup_dispatch_time{$state_key} = _hiresTime();
            _cancelIdlePowerOff($state_key);
        } elsif ($v eq 'standby_all' || $v eq 'all_off') {
            $raw_cmd = 'PWSTANDBY';
            $label   = 'Control System Standby';
            $receiver_power_state{"$rec:MV"} = 'STANDBY';
            $receiver_power_state{"$rec:Z2"} = 'STANDBY';
            $zone_is_playing{"$rec:MV"}      = 0;
            $zone_is_playing{"$rec:Z2"}      = 0;
        } elsif ($v eq 'off' || $v eq 'standby' || $v eq '0') {
            $raw_cmd = ($zone eq 'Z2') ? 'Z2OFF' : 'ZMOFF';
            $label   = 'Control Standby';
            $receiver_power_state{$state_key} = 'STANDBY';
            $zone_is_playing{$state_key}      = 0;
        } else {
            return { ok => 0, error => "Invalid power action '$v'" };
        }
    } elsif ($action eq 'volume') {
        my $v_str = defined $value ? "$value" : '';
        $v_str =~ s/^\s+|\s+$//g;
        my $max_vol = _getZoneMaxVolume($rec, $zone);
        my $target_vol;
        if ($v_str =~ /^([+-]\d+)$/) {
            my $cur = defined($receiver_volume_state{$state_key})
                ? $receiver_volume_state{$state_key}
                : ($client ? abs(int($client->volume() || 0)) : 40);
            $target_vol = $cur + int($1);
        } elsif ($v_str =~ /^\d+$/) {
            $target_vol = int($v_str);
        } else {
            return { ok => 0, error => "Invalid volume value '$v_str'" };
        }
        $target_vol = 0        if $target_vol < 0;
        $target_vol = $max_vol if $target_vol > $max_vol;

        $raw_cmd = ($zone eq 'Z2' ? 'Z2' : 'MV') . sprintf('%02d', $target_vol);
        $label   = 'Control Volume';
        $receiver_volume_state{$state_key} = $target_vol;
        $last_lms_vol_tx{$state_key}       = { vol => $target_vol, time => _hiresTime() };
        my $is_muted = defined($receiver_mute_state{$state_key})
            ? $receiver_mute_state{$state_key}
            : ($client ? _getClientMute($client) : 0);
        if ($client && _getReceiverPref($rec, 'sync_volume') && !$is_muted) {
            _applyLmsVolumeSync($client, $target_vol, _hiresTime() + 1.5, "[CONTROL MENU] Syncing LMS volume to $target_vol for");
        }
    } elsif ($action eq 'mute') {
        my $v = lc(defined $value ? $value : 'toggle');
        my $target_mute;
        if ($v eq 'toggle') {
            my $cur = defined($receiver_mute_state{$state_key})
                ? $receiver_mute_state{$state_key}
                : ($client ? _getClientMute($client) : 0);
            $target_mute = $cur ? 0 : 1;
        } elsif ($v eq '1' || $v eq 'on' || $v eq 'true') {
            $target_mute = 1;
        } elsif ($v eq '0' || $v eq 'off' || $v eq 'false') {
            $target_mute = 0;
        } else {
            return { ok => 0, error => "Invalid mute value '$v'" };
        }
        $raw_cmd = ($zone eq 'Z2')
            ? ($target_mute ? 'Z2MUON' : 'Z2MUOFF')
            : ($target_mute ? 'MUON'   : 'MUOFF');
        $label = 'Control Mute';
        $receiver_mute_state{$state_key} = $target_mute;
        $last_lms_mute_tx{$state_key}    = { mute => $target_mute, time => _hiresTime() };
        if ($client && _getReceiverPref($rec, 'sync_volume')) {
            _applyLmsMuteSync($client, $target_mute, _hiresTime() + 1.5, "[CONTROL MENU] Syncing LMS mute ($target_mute) for");
        }
    } elsif ($action eq 'source') {
        my $src = _cleanCmdParam($value);
        $src = uc($src);
        $src =~ s/[\r\n\x00-\x1f]//g;
        return { ok => 0, error => 'Empty source command' } unless $src ne '';
        $src =~ s/^(?:SI|Z2)//;
        return { ok => 0, error => 'Empty source command' } unless $src ne '';
        if ($zone eq 'Z2') {
            $src = "Z2$src";
        } else {
            $src = "SI$src";
        }
        $raw_cmd = $src;
        $label   = 'Control Source';
        (my $disp = $src) =~ s/^(?:SI|Z2)//;
        $receiver_source_state{$state_key} = $disp;
    } elsif ($action eq 'soundmode') {
        return { ok => 0, error => 'Sound modes are only supported on Main Zone' } unless $zone eq 'MV';
        my $sm = _formatSoundModeCmd($value);
        $sm =~ s/[\r\n\x00-\x1f]//g;
        return { ok => 0, error => 'Empty sound mode' } unless $sm ne '';
        $raw_cmd = $sm;
        $label   = 'Control Sound Mode';
        (my $disp = uc($sm)) =~ s/^MS//;
        $receiver_surround_state{$state_key} = $disp;
    } elsif ($action eq 'roompreset') {
        return { ok => 0, error => 'Room presets are only supported on Main Zone' } unless $zone eq 'MV';
        my $rp = _formatRoomPresetCmd($value);
        $rp =~ s/[\r\n\x00-\x1f]//g;
        return { ok => 0, error => 'Invalid room preset command' } unless $rp =~ /^(?:SPPR\s+\d+|PS[A-Z0-9 .:+_-]+)$/i;
        $raw_cmd = $rp;
        $label   = 'Control Room Preset';
        if (uc($rp) =~ /^PSDYNVOL\s+(OFF|LIT|MED|HEV)$/) {
            $receiver_dynvol_state{$rec} = $1;
        } else {
            $receiver_room_preset_state{$rec} = uc($rp);
        }
    } elsif ($action eq 'quickselect') {
        my $qs = _formatQuickSelectCmd($value, $zone);
        return { ok => 0, error => 'Invalid Quick/Smart Select command' } unless $qs =~ /^(?:MS|Z2)(?:SMART|QUICK)[1-5]$/;
        $raw_cmd = $qs;
        $label   = 'Control Smart/Quick Select';
        $receiver_quick_select_state{$state_key} = uc($qs);
    } elsif ($action eq 'sleep') {
        my $v = lc(defined $value ? $value : 'off');
        $v =~ s/^\s+|\s+$//g;
        if ($v eq 'off' || $v eq '0') {
            $raw_cmd = ($zone eq 'Z2') ? 'Z2SLPOFF' : 'SLPOFF';
            $receiver_sleep_state{$state_key} = 'off';
        } elsif ($v =~ /^\d+$/) {
            my $mins = int($v);
            $mins = 1   if $mins < 1;
            $mins = 120 if $mins > 120;
            $raw_cmd = ($zone eq 'Z2' ? 'Z2SLP' : 'SLP') . sprintf('%03d', $mins);
            $receiver_sleep_state{$state_key} = "$mins";
        } else {
            return { ok => 0, error => "Invalid sleep timer value '$v'" };
        }
        $label = 'Control Sleep Timer';
    } elsif ($action eq 'dimmer') {
        return { ok => 0, error => 'Dimmer is only supported on Main Zone' } unless $zone eq 'MV';
        my $v = uc(defined $value ? $value : '');
        $v =~ s/^\s+|\s+$//g;
        return { ok => 0, error => "Invalid dimmer mode '$v'" } unless $v =~ /^(?:BRI|DIM|DAR|OFF)$/;
        $raw_cmd = "DIM $v";
        $label   = 'Control Dimmer';
        $receiver_dimmer_state{$rec} = $v;
    } elsif ($action eq 'eco') {
        my $v = uc(defined $value ? $value : '');
        $v =~ s/^\s+|\s+$//g;
        return { ok => 0, error => "Invalid eco mode '$v'" } unless $v =~ /^(?:ON|AUTO|OFF)$/;
        $raw_cmd = "ECO$v";
        $label   = 'Control Eco Mode';
        $receiver_eco_state{$rec} = $v;
    } elsif ($action eq 'raw') {
        return { ok => 0, error => 'Invalid raw command' } if defined($value) && $value =~ /[\r\n\x00-\x1f]/;
        my $cmd = _cleanCmdParam($value);
        return { ok => 0, error => 'Invalid raw command' } unless $cmd =~ /^[A-Za-z0-9\/ _:+.-]{2,40}$/;
        $raw_cmd = $cmd;
        $label   = 'Control Raw Command';
    } else {
        return { ok => 0, error => "Unknown control action '$action'" };
    }

    my $transport = _sendReceiverCommand($rec, $ip, $port, $raw_cmd, $label);
    return { ok => 0, error => 'Failed to dispatch command' } unless $transport;

    if (!_isTelnetConnected($rec)) {
        eval {
            require Slim::Utils::Timers;
            if (my $old_cr = delete $control_refresh_timers{$state_key}) {
                Slim::Utils::Timers::killTimers(undef, $old_cr);
            }
            my $cr_cb = sub {
                delete $control_refresh_timers{$state_key};
                refreshZoneStatus($rec, $zone);
            };
            $control_refresh_timers{$state_key} = $cr_cb;
            Slim::Utils::Timers::setTimer(undef, _hiresTime() + 0.6, $cr_cb);
        };
    }

    return {
        ok        => 1,
        receiver  => $rec,
        zone      => $zone,
        action    => $action,
        command   => $raw_cmd,
        transport => $transport,
        snapshot  => getControlSnapshot($rec, $zone),
    };
}

1;
