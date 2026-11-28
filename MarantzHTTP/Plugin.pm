package Plugins::MarantzHTTP::Plugin;

use strict;
use warnings;
use base qw(Slim::Plugin::Base);

use Slim::Control::Request;
use Slim::Utils::Log;
use Slim::Utils::Prefs;

our $VERSION = '2.1.1';

my @RECEIVERS = (1, 2);
my @ZONES     = ('MV', 'Z2');

my %ZONE_STATUS_ENDPOINTS = (
    MV => 'formMainZone_MainZoneXmlStatusLite.xml',
    Z2 => 'formZone2_Zone2XmlStatusLite.xml',
);

my %RECEIVER_DEFAULTS = (
    ip            => '',
    port          => '8080',
    sync_volume   => 1,
    poll_interval => 2,
);

my %ZONE_DEFAULTS = (
    MV => {
        mac                      => '',
        power_on                 => 1,
        source                   => 'SISAT/CBL',
        set_sound_mode_on_power  => 0,
        sound_mode               => '',
        set_room_preset_on_power => 0,
        room_preset              => '',
        set_volume_on_power      => 1,
        power_volume             => 40,
        pause_on_off_or_source   => 1,
        resume_on_source         => 1,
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
        set_volume_on_power    => 0,
        power_volume           => 30,
        pause_on_off_or_source => 0,
        resume_on_source       => 0,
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

my $prefs = preferences('plugin.marantzhttp');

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
        push @keys, map { "$prefix$_" } qw(sync_volume poll_interval ip port);
        for my $zone (@ZONES) {
            my @props = qw(
                mac power_on source
                play_playlist_on_power playlist_type playlist dynamic_playlist shuffle play_only_if_empty
                power_off_on_idle idle_timeout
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
my %last_marantz_synced_vol;
my %last_marantz_vol_sync_time;

# Independent state tracking keyed by compound key "$rec:$zone" (e.g. "1:MV", "1:Z2", "2:MV", "2:Z2")
my %receiver_power_state;     # 'ON' or 'STANDBY'
my %receiver_source_state;    # last reported source (e.g. 'SAT/CBL')
my %receiver_surround_state;  # last reported surround mode (e.g. 'STEREO')
my %zone_is_playing;          # 1 if currently active/playing in this zone
my %zone_awaiting_resume;     # 1 if zone was auto-paused
my %internal_auto_pause;      # 1 while executing fail-safe auto-pause
my %zone_pending_timers;      # Active timer handles per zone to allow cancellation
my %last_poweron_time;        # epoch timestamp of last power-on trigger
my %last_playlist_start_time; # epoch timestamp of last playlist autoplay
my %mismatch_counter;         # consecutive mismatch poll count
my %match_counter;            # consecutive match poll count
my %zone_idle_timers;         # Active timer callbacks for idle/pause auto power-off
my %zone_idle_start_time;     # Timestamp when idle countdown was started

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

sub _getTargetIp {
    my $rec = shift || 1;
    my $ip = _getReceiverPref($rec, 'ip');
    return '' unless defined $ip;
    $ip =~ s/^\s+|\s+$//g;
    $ip =~ s{^https?://}{}i;
    $ip =~ s{/.*$}{};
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

sub _sendCommand {
    my ($ip, $port, $cmd, $label) = @_;
    return unless $ip && $cmd;
    my $cleaned = _cleanCmdParam($cmd);
    return unless $cleaned ne '';
    my $url = "http://$ip:$port/goform/formiPhoneAppDirect.xml?$cleaned";
    _infoLog("[ACTION OUT] Dispatching $label command: $cleaned -> $url") if $label;
    _sendHttpRequest($url);
}

sub _sendSoundModeCommand {
    my ($ip, $port, $sound_mode_cmd, $zone) = @_;
    _sendCommand($ip, $port, $sound_mode_cmd, 'Sound Mode');
}

sub _sendRoomPresetCommand {
    my ($ip, $port, $preset_cmd, $zone) = @_;
    _sendCommand($ip, $port, $preset_cmd, 'Dirac/Audyssey Preset');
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
            _sendSoundModeCommand($ip, $port, $sm_cmd, $zone);
        }
    }

    if (_getZonePref($rec, $zone, 'set_room_preset_on_power')) {
        my $rp_cmd = _formatRoomPresetCmd(_getZonePref($rec, $zone, 'room_preset'));
        if ($rp_cmd) {
            _infoLog("[$event_tag] Receiver $rec: Dirac/Audyssey preset $context_verb: $rp_cmd");
            _sendRoomPresetCommand($ip, $port, $rp_cmd, $zone);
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

    # Volume sync: Lyrion -> Marantz
    Slim::Control::Request::subscribe(\&volumeCallback, [['mixer'], ['volume']]);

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

    # Re-evaluate polling immediately on preference changes
    eval { $prefs->setChange(\&checkAndManagePolling, _allChangePrefKeys()); };

    # Register AJAX playlists and receiver detection endpoints
    eval {
        require Slim::Web::Pages;
        for my $prefix ('plugins/MarantzHTTP', 'settings/plugins/MarantzHTTP') {
            Slim::Web::Pages->addPageFunction("$prefix/playlists.json", \&Plugins::MarantzHTTP::Settings::getPlaylistsAjax);
            Slim::Web::Pages->addPageFunction("$prefix/detect.json",    \&Plugins::MarantzHTTP::Settings::detectReceiverAjax);
        }
    };

    _infoLog(sprintf("MarantzHTTP v$VERSION initialized. Receiver 1: %s:%s",
        _getTargetIp(1) || '[Not Configured]', _getTargetPort(1)));

    if ($prefs->get('r2_enabled')) {
        _infoLog(sprintf("MarantzHTTP: Receiver 2 is ENABLED. Target AVR 2: %s:%s",
            _getTargetIp(2) || '[Not Configured]', _getTargetPort(2)));
    }

    checkAndManagePolling();
}

sub shutdownPlugin {
    _infoLog("MarantzHTTP plugin shutting down. Stopping all timers.");
    stopPollingTimer();
    _cancelAllZoneTimers();
    _cancelAllIdleTimers();
}

sub clientLifecycleCallback {
    my $request = shift;
    my $client  = $request ? $request->client() : undef;
    _debugLog("[CLIENT EVENT] Client lifecycle change detected. Updating polling state.");

    if ($client && $request && $request->isCommand([['power']])) {
        my ($rec, $zone) = getClientBinding($client);
        if ($rec && $zone) {
            my $state_key   = "$rec:$zone";
            my $client_name = _clientName($client);
            my $pwr         = eval { $client->power() };
            if (defined $pwr && !$pwr) {
                _debugLog("[POWER EVENT] Player '$client_name' ($state_key) powered OFF. Scheduling idle power-off check.");
                $zone_is_playing{$state_key} = 0;
                _scheduleIdlePowerOff($rec, $zone, $client, "Player Power OFF");
            } elsif (defined $pwr && $pwr) {
                _debugLog("[POWER EVENT] Player '$client_name' ($state_key) powered ON. Cancelling idle timer.");
                _cancelIdlePowerOff($state_key);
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

    if ($internal_auto_pause{$state_key}) {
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
    my ($rec, $zone, $client, $timeout_min) = @_;
    return unless $rec && $zone;

    my $state_key   = "$rec:$zone";
    my $client_name = _clientName($client);

    _debugLog("[IDLE TIMER] Idle timer expired for Receiver $rec Zone $zone ('$client_name'). Evaluating safety conditions...");

    if ($client && eval { $client->isPlaying() }) {
        _infoLog("[IDLE TIMER ABORTED] Receiver $rec Zone $zone: Player '$client_name' is actively playing. Power-off aborted.");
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
    my $url_power_off = "http://$ip:$port/goform/formiPhoneAppDirect.xml?$power_off_cmd";

    _infoLog(sprintf("[AUTO-STANDBY TRIGGER] Inactivity timeout (%d min) reached for '%s'. Powering OFF Receiver %d Zone %s (Command: %s). Other Zone (%s) state: %s (playing=%d).",
        $timeout_min, $client_name, $rec, $zone, $power_off_cmd, $other_zone, $other_zone_power, $other_zone_playing));

    _sendHttpRequest($url_power_off);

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
        my $r2_z1 = _normalizeMac($prefs->get('r2_mac_z1'));
        my $r2_z2 = _normalizeMac($prefs->get('r2_mac_z2'));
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
    }

    if ($rec == 1 && $zone eq 'MV') {
        my $mac_z2 = _normalizeMac($prefs->get('mac_z2'));
        for my $c (@clients) {
            next unless $c;
            my $mac = _clientMac($c);
            return $c if !$mac_z2 || ($mac ne $mac_z2);
        }
        return $clients[0];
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

    if ($internal_auto_pause{$state_key}) {
        delete $internal_auto_pause{$state_key};
        _debugLog("[EVENT IN] playTriggerCallback ignored for '$client_name': internal fail-safe auto-pause in progress");
        return;
    }

    if ($request->isCommand([['stop']]) ||
        $request->isCommand([['playlist'], ['stop']]) ||
        $request->isCommand([['playlist'], ['jump']]) ||
        $request->isCommand([['playlist'], ['index']]) ||
        $request->isCommand([['time']])) {
        _debugLog("[EVENT IN] playTriggerCallback ignored for '$client_name': command is stop/jump/index/time ('$req_str')");
        return;
    }

    my @p_vals = map { $request->getParam($_) } qw(_p0 _p1 _p2);
    my $is_explicit_pause = (grep({ defined $_ && $_ eq '1' } @p_vals) || $req_str =~ /\bpause\s+1\b/i);
    if ($is_explicit_pause) {
        _debugLog("[EVENT IN] playTriggerCallback ignored for '$client_name': explicit pause command ('$req_str')");
        _scheduleIdlePowerOff($rec, $zone, $client, "Explicit Pause Command");
        return;
    }

    my $is_explicit_unpause = (grep({ defined $_ && $_ eq '0' } @p_vals) || $req_str =~ /\bpause\s+0\b/i);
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
                           $request->isCommand([['playlist'], ['load']]));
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
    my $sm_log           = ($zone eq 'MV' && _getZonePref($rec, $zone, 'set_sound_mode_on_power')) ? _formatSoundModeCmd(_getZonePref($rec, $zone, 'sound_mode')) : 'DISABLED';

    _infoLog(sprintf("[TRIGGER] Ensuring Power & Source for Receiver %d Zone %s ('%s') | Reason: %s | PowerCmd: %s | Source: %s | SoundMode: %s | InitialVol: %s | AVR: %s",
        $rec, $zone, $client_name, $reason || 'Play Trigger', $power_cmd // 'NONE', $source_cmd // 'NONE', $sm_log || 'DISABLED', defined $vol ? $vol : 'PRESERVED', $is_already_on ? 'ON' : 'STANDBY/UNKNOWN'));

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
    Slim::Utils::Timers::setTimer(undef, $run_at, $sub);
    push @{ $zone_pending_timers{$state_key} }, $sub if $zone_pending_timers{$state_key};
}

sub _sendPowerSourceAndVolume {
    my ($rec, $ip, $port, $power_cmd, $source_cmd, $zone, $initial_volume, $client, $is_already_on) = @_;
    return unless $ip;

    my $state_key = "$rec:$zone";
    my $now = _hiresTime();
    require Slim::Utils::Timers;

    _cancelZoneTimers($state_key);
    $zone_pending_timers{$state_key} = [];

    # 1. Power ON command
    if (my $cleaned_power = _cleanCmdParam($power_cmd)) {
        my $url_power = "http://$ip:$port/goform/formiPhoneAppDirect.xml?$cleaned_power";
        _debugLog("[ACTION OUT] Receiver $rec: Dispatching Power-ON command: $cleaned_power -> $url_power");
        _sendHttpRequest($url_power);
    }

    # 2. Source Switch command: ALWAYS send!
    if (my $cleaned_source = _cleanCmdParam($source_cmd)) {
        my $url_source = "http://$ip:$port/goform/formiPhoneAppDirect.xml?$cleaned_source";
        if ($is_already_on) {
            _debugLog("[ACTION OUT] Receiver $rec already ON. Dispatching Source Switch immediately: $cleaned_source -> $url_source");
            _sendHttpRequest($url_source);
            _scheduleZoneTimer($state_key, $now + 0.8, sub {
                _debugLog("[ACTION OUT] Receiver $rec: Re-confirming Source Switch: $cleaned_source -> $url_source");
                _sendHttpRequest($url_source);
            });
        } else {
            _debugLog("[ACTION OUT] Receiver $rec waking from standby. Scheduling Source Switch: $cleaned_source (+1.2s and +3.0s retry)");
            _scheduleZoneTimer($state_key, $now + 1.2, sub {
                _debugLog("[ACTION OUT] Receiver $rec: Dispatching Source Switch command: $cleaned_source -> $url_source");
                _sendHttpRequest($url_source);
            });
            _scheduleZoneTimer($state_key, $now + 3.0, sub {
                _debugLog("[ACTION OUT] Receiver $rec: Re-confirming Source Switch after power-up: $cleaned_source -> $url_source");
                _sendHttpRequest($url_source);
            });
        }
    }

    # 2b & 2c. Sound Mode & Room Calibration Preset (Main Zone, initial power-on only)
    if ($zone eq 'MV' && !$is_already_on) {
        my $sound_mode_cmd = _formatSoundModeCmd(_getZonePref($rec, $zone, 'sound_mode'));
        if (_getZonePref($rec, $zone, 'set_sound_mode_on_power') && $sound_mode_cmd) {
            _debugLog("[ACTION OUT] Receiver $rec: Scheduling initial power-on Sound Mode command: $sound_mode_cmd (+1600ms delay)");
            _scheduleZoneTimer($state_key, $now + 1.6, sub {
                _debugLog("[ACTION OUT] Receiver $rec: Executing delayed Sound Mode command on power-on: $sound_mode_cmd");
                _sendSoundModeCommand($ip, $port, $sound_mode_cmd, $zone);
            });
        }

        my $room_preset_cmd = _formatRoomPresetCmd(_getZonePref($rec, $zone, 'room_preset'));
        if (_getZonePref($rec, $zone, 'set_room_preset_on_power') && $room_preset_cmd) {
            _debugLog("[ACTION OUT] Receiver $rec: Scheduling initial power-on Dirac/Audyssey Preset command: $room_preset_cmd (+1800ms delay)");
            _scheduleZoneTimer($state_key, $now + 1.8, sub {
                _debugLog("[ACTION OUT] Receiver $rec: Executing delayed Dirac/Audyssey Preset command on power-on: $room_preset_cmd");
                _sendRoomPresetCommand($ip, $port, $room_preset_cmd, $zone);
            });
        }
    }

    # 3. Initial Volume (only on initial power-on from Standby/Off)
    if (!$is_already_on && defined $initial_volume && $initial_volume ne '') {
        my $vol = int($initial_volume);
        $vol = 0  if $vol < 0;
        $vol = 98 if $vol > 98;
        my $vol_cmd = ($zone eq 'Z2' ? 'Z2' : 'MV') . sprintf("%02d", $vol);
        my $url_vol = "http://$ip:$port/goform/formiPhoneAppDirect.xml?$vol_cmd";

        _debugLog("[ACTION OUT] Receiver $rec: Scheduling Power-On Volume: $vol_cmd (+2000ms delay)");
        _scheduleZoneTimer($state_key, $now + 2.0, sub {
            _debugLog("[ACTION OUT] Receiver $rec: Dispatching Power-On Volume command: $vol_cmd -> $url_vol");
            _sendHttpRequest($url_vol);
            _applyLmsVolumeSync($client, $vol, $now + 1.5, "[MIXER SYNC] Aligning LMS mixer volume to $vol for client");
        });
    }

    # 4. Startup Playlist Autoplay on Receiver Power-ON
    if (!$is_already_on && $power_cmd) {
        _playConfiguredPlaylist($client, $rec, $zone, "Receiver $rec Plugin Power-On Command");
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
    eval { $client->execute(['mixer', 'volume', $vol]); };
    eval { $client->volume($vol); };
    require Slim::Utils::Timers;
    Slim::Utils::Timers::setTimer(undef, $clear_at, sub { $syncing_clients{$mac} = 0; });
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
        eval {
            require Slim::Control::Request;
            Slim::Control::Request::executeRequest($client, ['playlistcontrol', 'cmd:load', "playlist_name:$playlist"]);
        };
        eval { $client->execute(['playlist', 'play', $playlist]); };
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

    CID_LOOP:
    for my $cid (@candidate_ids) {
        _infoLog("[AUTOPLAY DYNAMIC v4.7.1] Probeer Dynamic Playlist activatie met ID: '$cid' op '$client_name'...");
        for my $method (@dispatch_methods) {
            my ($label, $fn) = @$method;
            $fn->($cid);
            $total_tracks = eval { $client->playlistLength() } || 0;
            if ($total_tracks > 0) {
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
    my ($client, $rec, $zone, $reason) = @_;
    return unless $client && $rec && $zone;
    return unless _getZonePref($rec, $zone, 'play_playlist_on_power');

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

    _infoLog(sprintf("[AUTOPLAY] Receiver %d Inschakelen: Starten van %s '%s' op '%s' (Zone %s, Shuffle: %d, Reden: %s)",
        $rec, ($playlist_type eq 'dynamic' ? 'Dynamic Playlist' : 'Standaard Playlist'),
        $playlist, $client_name, $zone, $shuffle, $reason || 'Power On'));

    my $now_hires = _hiresTime();
    require Slim::Utils::Timers;

    my $play_task = sub {
        if ($playlist_type eq 'dynamic') {
            _loadAndPlayDynamicPlaylist($client, $playlist, $shuffle);
        } else {
            _loadAndPlayPlaylist($client, $playlist, $shuffle);
        }
    };

    _scheduleZoneTimer($state_key, $now_hires + 1.0, $play_task);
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

    my $mac         = _clientMac($client);
    my $client_name = _clientName($client);

    if ($syncing_clients{$mac}) {
        _debugLog("[MIXER LOOP GUARD] Volume change for $mac suppressed (originates from Marantz sync).");
        return;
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

    my $volume = int($client->volume());
    $volume = 0  if $volume < 0;
    $volume = 98 if $volume > 98;

    my $now = time();
    if (defined $last_marantz_synced_vol{$mac} && $last_marantz_synced_vol{$mac} == $volume && ($now - ($last_marantz_vol_sync_time{$mac} || 0) < 3)) {
        _debugLog("[MIXER ECHO GUARD] Volume $volume matches recent Marantz sync, suppressing echo back to AVR.");
        return;
    }

    my $ip   = _getTargetIp($rec);
    my $port = _getTargetPort($rec);
    unless ($ip) {
        _debugLog("[VOLUME] Receiver $rec IP not configured, skipping volume sync for '$client_name'");
        return;
    }

    my $vol_formatted = sprintf("%02d", $volume);
    my $url = "http://$ip:$port/goform/formiPhoneAppDirect.xml?$zone$vol_formatted";
    _infoLog("[VOLUME OUT] LMS '$client_name' ($volume) -> Receiver $rec (Zone $zone): $url");
    _sendHttpRequest($url);
}

# --------------------------------------------------------------------------
# Playback Monitoring & Polling Management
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

sub _effectivePollInterval {
    my $interval = int($prefs->get('poll_interval') || 2);
    if ($prefs->get('r2_enabled')) {
        my $int2 = int($prefs->get('r2_poll_interval') || 2);
        $interval = $int2 if $int2 < $interval;
    }
    $interval = 2  if $interval < 1;
    $interval = 10 if $interval > 10;
    return $interval;
}

sub checkAndManagePolling {
    if (shouldPollMarantz()) {
        _debugLog("[POLL MANAGER] Active receiver and player configuration. Ensuring background polling timer is running.");
        startPollingTimer();
    } else {
        _debugLog("[POLL MANAGER] No active player or sync enabled. Stopping background polling timer.");
        stopPollingTimer();
    }
}

sub startPollingTimer {
    stopPollingTimer();
    return unless shouldPollMarantz();

    require Slim::Utils::Timers;
    Slim::Utils::Timers::setTimer(undef, _hiresTime() + _effectivePollInterval(), \&pollTimerCallback);
}

sub stopPollingTimer {
    require Slim::Utils::Timers;
    eval { Slim::Utils::Timers::killTimers(undef, \&pollTimerCallback); };
}

sub pollTimerCallback {
    unless (shouldPollMarantz()) {
        _debugLog("[POLL TIMER] Condition not met during tick. Polling paused.");
        return;
    }

    pollActiveMarantzZones();

    require Slim::Utils::Timers;
    Slim::Utils::Timers::setTimer(undef, _hiresTime() + _effectivePollInterval(), \&pollTimerCallback);
}

# --------------------------------------------------------------------------
# Volume Sync & Status Polling: Marantz -> Lyrion
# --------------------------------------------------------------------------
sub pollActiveMarantzZones {
    for my $rec (@RECEIVERS) {
        next unless _isReceiverEnabled($rec) && shouldPollReceiver($rec);
        my $ip   = _getTargetIp($rec);
        my $port = _getTargetPort($rec);
        next unless $ip;

        for my $zone (@ZONES) {
            my $client = _getClientForReceiverZone($rec, $zone);
            next unless $client;
            if ($zone eq 'Z2') {
                next unless (_getZonePref($rec, 'Z2', 'mac') ||
                             _getZonePref($rec, 'Z2', 'power_on') ||
                             _getZonePref($rec, 'Z2', 'play_playlist_on_power'));
            }
            my $zone_label = ($zone eq 'MV') ? 'Main Zone' : 'Zone 2';
            _debugLog("[POLL OUT] Polling Receiver $rec $zone_label XML status from $ip:$port...");
            _queryMarantzStatus($rec, $ip, $port, $zone, $ZONE_STATUS_ENDPOINTS{$zone}, $client);
        }
    }
}

sub _queryMarantzStatus {
    my ($rec, $ip, $port, $zone, $endpoint, $client) = @_;
    my $url = "http://$ip:$port/goform/$endpoint";

    require Slim::Networking::SimpleAsyncHTTP;
    my $http = Slim::Networking::SimpleAsyncHTTP->new(
        sub {
            my $res = shift;
            my $content = eval { $res->content() } || eval { $res->result() } || '';
            _debugLog("[POLL RESP] Receiver $rec: Received XML status for Zone $zone (" . length($content) . " bytes)");
            _handleMarantzXmlResponse($rec, $content, $zone, $client);
        },
        sub {
            my ($http, $error) = @_;
            _debugLog("[POLL ERROR] Receiver $rec: Zone $zone XML query ($endpoint) failed: " . ($error || 'Network error'));
            if ($endpoint =~ /Lite\.xml$/) {
                (my $fallback_endpoint = $endpoint) =~ s/Lite\.xml$/\.xml/;
                my $fallback_url = "http://$ip:$port/goform/$fallback_endpoint";
                my $http_fallback = Slim::Networking::SimpleAsyncHTTP->new(
                    sub {
                        my $res2 = shift;
                        my $c2 = eval { $res2->content() } || eval { $res2->result() } || '';
                        _handleMarantzXmlResponse($rec, $c2, $zone, $client);
                    },
                    sub {},
                    { timeout => 3 }
                );
                $http_fallback->get($fallback_url);
            }
        },
        { timeout => 3 }
    );
    $http->get($url);
}

# --------------------------------------------------------------------------
# XML Tag Value Extractor Helper
# --------------------------------------------------------------------------
sub _extractXmlTagValue {
    my ($xml, $tag) = @_;
    return undef unless defined $xml && defined $tag;

    if ($xml =~ /<$tag\b[^>]*>(.*?)<\/$tag>/si) {
        my $inner = $1;
        if ($inner =~ /<value\b[^>]*>([^<]*)<\/value>/si) {
            my $v = $1;
            $v =~ s/^\s+|\s+$//g;
            return $v;
        }
        my $clean = $inner;
        $clean =~ s/<[^>]+>//g;
        $clean =~ s/^\s+|\s+$//g;
        return $clean if $clean ne '';
    }
    return undef;
}

sub _extractFirstXmlTag {
    my ($xml, @tags) = @_;
    for my $tag (@tags) {
        my $val = _extractXmlTagValue($xml, $tag);
        return $val if defined $val;
    }
    return undef;
}

sub _handleMarantzXmlResponse {
    my ($rec, $content, $zone, $client) = @_;
    return unless $content && $client;

    my $client_name = _clientName($client);
    my $state_key   = "$rec:$zone";

    my $raw_power = ($zone eq 'Z2')
        ? _extractFirstXmlTag($content, qw(Zone2Power zone2Power zonePower Power))
        : _extractFirstXmlTag($content, qw(ZonePower zonePower Power));
    $raw_power = uc($raw_power) if defined $raw_power;

    my $raw_input = ($zone eq 'Z2')
        ? _extractFirstXmlTag($content, qw(Zone2InputFuncSelect zone2InputFuncSelect InputFuncSelect))
        : _extractFirstXmlTag($content, qw(InputFuncSelect));
    $raw_input = uc($raw_input) if defined $raw_input;

    my $raw_surround = _extractFirstXmlTag($content, qw(selectSurround SurroundMode surroundMode));
    $receiver_surround_state{$state_key} = uc($raw_surround) if defined $raw_surround && $raw_surround ne '';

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
    }

    $receiver_source_state{$state_key} = $raw_input if defined $raw_input && $raw_input ne '';

    my $configured_source = _getZonePref($rec, $zone, 'source');
    my $source_matches    = 1;
    if (!$is_standby && defined $raw_input && $raw_input ne '') {
        $source_matches = _isSourceMatch($configured_source, $raw_input);
    }

    # Detect AVR Power-ON transition (STANDBY/OFF -> ON)
    my $power_turned_on = ($prev_power eq 'STANDBY' && !$is_standby);
    if ($power_turned_on) {
        _infoLog("[POWER EVENT] Receiver $rec Zone $zone is ingeschakeld (STANDBY -> ON)!");
        _applyStartupAudioSettings($rec, $zone, 'POWER EVENT', 'bekrachtigen voor Hoofdzone');

        if (_getZonePref($rec, $zone, 'play_playlist_on_power')) {
            if (my $src_cmd = _cleanCmdParam($configured_source)) {
                my ($ip, $port) = (_getTargetIp($rec), _getTargetPort($rec));
                if ($ip) {
                    _infoLog("[POWER EVENT] Receiver $rec: Ingangsbron bekrachtigen: $src_cmd");
                    _sendHttpRequest("http://$ip:$port/goform/formiPhoneAppDirect.xml?$src_cmd");
                }
            }
            _playConfiguredPlaylist($client, $rec, $zone, "Receiver $rec AVR Power-On Detected");
        }
    }

    # Detect input source switch to Lyrion while already powered on
    my $source_switched_to_lyrion = (!$is_standby && $prev_source ne 'UNKNOWN' && !_isSourceMatch($configured_source, $prev_source) && $source_matches);
    if ($source_switched_to_lyrion) {
        _infoLog("[SOURCE EVENT] Receiver $rec Zone $zone bron gewijzigd naar Lyrion '$configured_source'.");
        _applyStartupAudioSettings($rec, $zone, 'SOURCE EVENT', 'bekrachtigen voor Lyrion');

        if (_getZonePref($rec, $zone, 'play_playlist_on_power') && !$client->isPlaying()) {
            _playConfiguredPlaylist($client, $rec, $zone, "Receiver $rec Source Switched to Lyrion");
        }
    }

    _debugLog(sprintf("[XML PARSE] Receiver %d Zone %s: Power='%s' | Source reported='%s' (configured='%s', match=%d)",
        $rec, $zone, $raw_power // 'N/A', $raw_input // 'N/A', $configured_source // 'N/A', $source_matches));

    # 1. Volume Sync: Marantz -> Lyrion
    if (_getReceiverPref($rec, 'sync_volume')) {
        my $raw_vol_text = ($zone eq 'Z2')
            ? _extractFirstXmlTag($content, qw(Zone2Volume zone2Volume ZoneVolume zoneVolume MasterVolume Volume))
            : _extractFirstXmlTag($content, qw(MasterVolume MasterVolumeDisp zoneVolume ZoneVolume Volume));

        my $vol_display = _extractXmlTagValue($content, 'VolumeDisplay');
        my $is_relative = (defined $vol_display && uc($vol_display) eq 'RELATIVE') ? 1 : 0;

        if (defined $raw_vol_text) {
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

            if (defined $vol) {
                $vol = 0   if $vol < 0;
                $vol = 100 if $vol > 100;

                my $current_vol = int($client->volume() || 0);
                if (abs($vol - $current_vol) >= 1) {
                    _infoLog("[VOLUME SYNC] Receiver $rec ($vol) -> LMS '$client_name' (was $current_vol). Updating LMS slider.");
                    _applyLmsVolumeSync($client, $vol, _hiresTime() + 1.5);
                }
            }
        }
    }

    return unless (defined $raw_power || defined $raw_input);

    # 2. Fail-Safe Auto-Pause on Receiver Power-OFF / Source Change
    if (_getZonePref($rec, $zone, 'pause_on_off_or_source') && $client->isPlaying()) {
        my $now        = time();
        my $last_start = $last_poweron_time{$state_key} || 0;
        if ($now - $last_start < 15) {
            my $rem = 15 - ($now - $last_start);
            _debugLog(sprintf("[FAIL-SAFE GRACE PERIOD] Receiver %d Zone %s: Playback transition in progress (%ds grace remaining). Auto-pause suppressed.", $rec, $zone, $rem));
            $mismatch_counter{$state_key} = 0;
            return;
        }

        if ($is_standby || !$source_matches) {
            $mismatch_counter{$state_key} = ($mismatch_counter{$state_key} || 0) + 1;
            _debugLog(sprintf("[FAIL-SAFE AUTO-PAUSE] Receiver %d Zone %s mismatch detected (%d/3 checks) | Standby=%d, SourceMatch=%d, Reported='%s', Configured='%s'",
                $rec, $zone, $mismatch_counter{$state_key}, $is_standby, $source_matches, $raw_input // 'N/A', $configured_source // 'N/A'));

            if ($mismatch_counter{$state_key} >= 3) {
                $mismatch_counter{$state_key} = 0;
                if ($client->isPlaying()) {
                    _infoLog("[FAIL-SAFE TRIGGER] Auto-Pausing '$client_name' (Receiver $rec Zone $zone) because AVR is " . ($is_standby ? 'STANDBY' : 'ON') . " and source is '$raw_input' (configured '$configured_source')");
                    $internal_auto_pause{$state_key}  = 1;
                    $zone_awaiting_resume{$state_key} = 1;
                    $zone_is_playing{$state_key}      = 0;
                    $client->execute(['pause', 1]);
                }
            }
        } else {
            $mismatch_counter{$state_key} = 0;
        }
    }

    if (($is_standby || !$source_matches) && !$client->isPlaying()) {
        $zone_awaiting_resume{$state_key} = 1;
    }

    # 3. Fail-Safe Auto-Resume on Source Selection
    if (_getZonePref($rec, $zone, 'resume_on_source') && !$client->isPlaying()) {
        my $should_resume = (!$is_standby && $source_matches && ($zone_awaiting_resume{$state_key} || $power_turned_on || $source_switched_to_lyrion));

        if ($should_resume) {
            $match_counter{$state_key} = ($match_counter{$state_key} || 0) + 1;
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

sub _isSourceMatch {
    my ($configured, $reported) = @_;
    return 1 unless defined $configured && defined $reported;

    my ($c, $r) = (uc($configured), uc($reported));
    for ($c, $r) {
        s/^(?:SI|Z2)//;
        s/[^A-Z0-9]//g;
    }

    return 1 if $c eq '' || $r eq '';

    my %aliases = (
        'CBLSAT'        => 'SATCBL',
        'SATCBL'        => 'SATCBL',
        'MPLAY'         => 'MEDIAPLAYER',
        'MEDIAPLAYER'   => 'MEDIAPLAYER',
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

    $c = $aliases{$c} if exists $aliases{$c};
    $r = $aliases{$r} if exists $aliases{$r};

    return 1 if $c eq $r;
    return 1 if length($c) >= 4 && length($r) >= 4 && (index($r, $c) == 0 || index($c, $r) == 0);
    return 0;
}

1;
