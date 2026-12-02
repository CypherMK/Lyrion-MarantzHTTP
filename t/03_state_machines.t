use strict;
use warnings;
use Cwd qw(abs_path);

# Minimal TAP assertion helpers (runs on both perl-base and full Perl prove)
my $test_num = 0;
my $failures = 0;

sub ok {
    my ($cond, $desc) = @_;
    $test_num++;
    if ($cond) {
        print "ok $test_num - $desc\n";
        return 1;
    } else {
        $failures++;
        print "not ok $test_num - $desc\n";
        return 0;
    }
}

sub is {
    my ($got, $expected, $desc) = @_;
    $test_num++;
    my $equal = (!defined($got) && !defined($expected))
             || (defined($got) && defined($expected) && "$got" eq "$expected");
    if ($equal) {
        print "ok $test_num - $desc\n";
        return 1;
    } else {
        $failures++;
        my $g = defined($got) ? "'$got'" : 'undef';
        my $e = defined($expected) ? "'$expected'" : 'undef';
        print "not ok $test_num - $desc\n#   got: $g\n#   expected: $e\n";
        return 0;
    }
}

my $script_dir  = abs_path($0);
$script_dir     =~ s{/[^/]+$}{};
my $plugin_root = abs_path("$script_dir/..");
unshift @INC, $plugin_root;

our %MOCK_PREFS;
our @MOCK_CLIENTS;
our @TIMERS_SCHEDULED;
our @TIMERS_KILLED;
our @HTTP_REQUESTS;
our @SELECT_REMOVED;
our @SELECT_WRITE_CALLBACKS;
our @HTTP_CLIENTS;
our $HTTP_RESPONSE_CODE_READ = 0;

BEGIN {
    $INC{'Slim/Plugin/Base.pm'} = __FILE__;
    package Slim::Plugin::Base;
    sub initPlugin {}

    $INC{'Slim/Control/Request.pm'} = __FILE__;
    package Slim::Control::Request;
    sub subscribe {}
    sub executeRequest { return undef; }

    $INC{'Slim/Utils/Log.pm'} = __FILE__;
    package Slim::Utils::Log;
    sub addLogCategory { return bless {}, 'Mock::Logger'; }
    package Mock::Logger;
    sub is_debug { 0 }
    sub is_info  { 0 }
    sub debug {}
    sub info  {}
    sub warn  {}
    sub error {}

    $INC{'Slim/Utils/Prefs.pm'} = __FILE__;
    package Slim::Utils::Prefs;
    use Exporter 'import';
    our @EXPORT = qw(preferences);
    sub preferences { return bless {}, 'Mock::Prefs'; }
    package Mock::Prefs;
    sub init {
        my ($self, $defs) = @_;
        for my $k (keys %$defs) {
            $main::MOCK_PREFS{$k} = $defs->{$k} unless exists $main::MOCK_PREFS{$k};
        }
    }
    sub get {
        my ($self, $k) = @_;
        return $main::MOCK_PREFS{$k};
    }
    sub set {
        my ($self, $k, $v) = @_;
        $main::MOCK_PREFS{$k} = $v;
    }
    sub setChange {}

    $INC{'Slim/Utils/Timers.pm'} = __FILE__;
    package Slim::Utils::Timers;
    sub setTimer {
        my ($obj, $when, $sub) = @_;
        push @main::TIMERS_SCHEDULED, { when => $when, sub => $sub, active => 1 };
    }
    sub killTimers {
        my ($obj, $sub) = @_;
        for my $t (@main::TIMERS_SCHEDULED) {
            if ($t->{active} && $t->{sub} == $sub) {
                $t->{active} = 0;
                push @main::TIMERS_KILLED, $sub;
            }
        }
    }

    $INC{'Slim/Player/Client.pm'} = __FILE__;
    package Slim::Player::Client;
    sub clients { return @main::MOCK_CLIENTS; }

    $INC{'Slim/Player/Playlist.pm'} = __FILE__;
    package Slim::Player::Playlist;
    sub song {
        my ($client, $idx) = @_;
        return $client->song_at($idx);
    }
    sub count {
        my ($client) = @_;
        return $client->playlistLength();
    }
    sub playList {
        my ($client) = @_;
        return $client->{queue} || [];
    }

    $INC{'Slim/Networking/SimpleAsyncHTTP.pm'} = __FILE__;
    package Slim::Networking::SimpleAsyncHTTP;
    sub new {
        my ($cls, $cb, $err_cb, $opts) = @_;
        my $self = bless { cb => $cb, err_cb => $err_cb, opts => $opts }, $cls;
        push @main::HTTP_CLIENTS, $self;
        return $self;
    }
    sub get {
        my ($self, $url) = @_;
        push @main::HTTP_REQUESTS, $url;
        return 1;
    }

    $INC{'Slim/Networking/Select.pm'} = __FILE__;
    package Slim::Networking::Select;
    sub addRead     {}
    sub addWrite    { push @main::SELECT_WRITE_CALLBACKS, $_[1]; }
    sub addError    {}
    sub removeRead  { push @main::SELECT_REMOVED, 'read'; }
    sub removeWrite { push @main::SELECT_REMOVED, 'write'; }
    sub removeError { push @main::SELECT_REMOVED, 'error'; }

    package Mock::HTTPResponse;
    sub responseCode { $main::HTTP_RESPONSE_CODE_READ++; return $_[0]->{code}; }

    $INC{'Plugins/MarantzHTTP/Settings.pm'} = __FILE__;
    package Plugins::MarantzHTTP::Settings;
    sub getAvailableDynamicPlaylists { return []; }
}

package Mock::Request;
sub new {
    my ($cls, %args) = @_;
    return bless {
        client => $args{client},
        cmd    => $args{cmd} || ['pause'],
        str    => $args{str} || 'pause',
        params => $args{params} || {},
    }, $cls;
}
sub client           { $_[0]->{client} }
sub getRequestString { $_[0]->{str} }
sub getParam         { my ($self, $k) = @_; return $self->{params}{$k}; }
sub isCommand {
    my ($self, $pattern) = @_;
    return 0 unless $pattern && ref($pattern) eq 'ARRAY';
    my $c = $self->{cmd} || [];
    for my $i (0 .. $#$pattern) {
        my $want = $pattern->[$i];
        my $got  = $c->[$i];
        return 0 unless defined $got;
        if (ref($want) eq 'ARRAY') {
            return 0 unless grep { $_ eq $got } @$want;
        } else {
            return 0 unless $got eq $want;
        }
    }
    return 1;
}

package Mock::Client;
sub new {
    my ($cls, %args) = @_;
    return bless {
        id       => $args{id} || 'aa:bb:cc:dd:ee:01',
        name     => $args{name} || 'Player',
        vol      => $args{vol} // 30,
        queue    => $args{queue} || [],
        playing  => $args{playing} || 0,
        paused   => $args{paused}  || 0,
        stopped  => $args{stopped} // (!$args{playing} && !$args{paused} ? 1 : 0),
        commands => [],
    }, $cls;
}
sub id         { $_[0]->{id} }
sub macAddress { $_[0]->{id} }
sub name       { $_[0]->{name} }
sub isPlaying  { $_[0]->{playing} ? 1 : 0 }
sub isPaused   { $_[0]->{paused}  ? 1 : 0 }
sub isStopped  { $_[0]->{stopped} ? 1 : 0 }
sub volume     { my ($self, $v) = @_; $self->{vol} = $v if defined $v; return $self->{vol}; }
sub commands   { $_[0]->{commands} }
sub clear_cmds { $_[0]->{commands} = []; }
sub set_state {
    my ($self, $state) = @_;
    $self->{playing} = ($state eq 'playing') ? 1 : 0;
    $self->{paused}  = ($state eq 'paused')  ? 1 : 0;
    $self->{stopped} = ($state eq 'stopped') ? 1 : 0;
}
sub execute {
    my ($self, $cmd) = @_;
    push @{ $self->{commands} }, $cmd;
    if ($cmd && ref($cmd) eq 'ARRAY') {
        if ($cmd->[0] eq 'pause' && defined $cmd->[1]) {
            $self->set_state($cmd->[1] ? 'paused' : 'playing');
        } elsif ($cmd->[0] eq 'play') {
            $self->set_state('playing');
        } elsif ($cmd->[0] eq 'mixer' && ($cmd->[1] || '') eq 'volume' && defined $cmd->[2]) {
            $self->{vol} = $cmd->[2];
        }
    }
    return 1;
}

package main;
require "$plugin_root/MarantzHTTP/Plugin.pm";

sub reset_env {
    @TIMERS_SCHEDULED = ();
    @TIMERS_KILLED    = ();
    @HTTP_REQUESTS    = ();
    @SELECT_REMOVED   = ();
    Plugins::MarantzHTTP::Plugin::_setTelnetTestConnection(1, undef);
    Plugins::MarantzHTTP::Plugin::_setTelnetTestConnection(2, undef);
}

# ==========================================================================
# 1. Fail-Safe Auto-Pause & Auto-Resume State Machine (HTTP & Telnet)
# ==========================================================================
{
    reset_env();
    my $z1 = Mock::Client->new(id => 'aa:bb:cc:dd:ee:31', name => 'LivingRoom', playing => 1, paused => 0, stopped => 0);
    @MOCK_CLIENTS = ($z1);

    $MOCK_PREFS{ip}                        = '192.168.1.100';
    $MOCK_PREFS{port}                      = '8080';
    $MOCK_PREFS{r2_enabled}                = 0;
    $MOCK_PREFS{mac_z1}                    = 'aa:bb:cc:dd:ee:31';
    $MOCK_PREFS{mac_z2}                    = '';
    $MOCK_PREFS{source_z1}                 = 'SISAT/CBL';
    $MOCK_PREFS{power_on_z1}               = 1;
    $MOCK_PREFS{pause_on_off_or_source_z1} = 1;
    $MOCK_PREFS{resume_on_source_z1}       = 1;
    $MOCK_PREFS{sync_volume}               = 0;
    $MOCK_PREFS{telnet_enabled}            = 0;
    $MOCK_PREFS{power_off_on_idle_z1}      = 0;

    # 1a. HTTP 3-check debounce for mismatch before auto-pausing
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z1, { power => 'ON', input => 'SAT/CBL' }, 'http');
    is($z1->isPlaying, 1, 'Matching source keeps player playing');

    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z1, { power => 'ON', input => 'TV' }, 'http');
    is($z1->isPlaying, 1, 'HTTP mismatch check 1/3 does not auto-pause yet');

    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z1, { power => 'ON', input => 'TV' }, 'http');
    is($z1->isPlaying, 1, 'HTTP mismatch check 2/3 does not auto-pause yet');

    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z1, { power => 'ON', input => 'TV' }, 'http');
    is($z1->isPaused, 1, 'HTTP mismatch check 3/3 auto-pauses player');
    is($z1->commands->[0][0], 'pause', 'Auto-pause executed pause command');
    is($z1->commands->[0][1], 1,       'Auto-pause passed 1 (pause)');

    # Internal pause echo through playTriggerCallback is swallowed cleanly (adds 0 new timers)
    my $timers_before_echo = scalar(grep { $_->{active} } @TIMERS_SCHEDULED);
    my $internal_pause_req = Mock::Request->new(
        client => $z1,
        cmd    => ['pause', '1'],
        str    => 'pause 1',
        params => { _p0 => '1' },
    );
    Plugins::MarantzHTTP::Plugin::playTriggerCallback($internal_pause_req);
    my $timers_after_echo = scalar(grep { $_->{active} } @TIMERS_SCHEDULED);
    is($timers_after_echo, $timers_before_echo, 'Internal auto-pause echo swallowed without scheduling idle power-off timer');

    # 1b. HTTP 2-check debounce for auto-resume when AVR switches back to SAT/CBL
    $z1->clear_cmds();
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z1, { power => 'ON', input => 'SAT/CBL' }, 'http');
    is($z1->isPaused, 1, 'HTTP match check 1/2 does not auto-resume yet');

    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z1, { power => 'ON', input => 'SAT/CBL' }, 'http');
    is($z1->isPlaying, 1, 'HTTP match check 2/2 auto-resumes player');
    is($z1->commands->[0][0], 'pause', 'Auto-resume executed pause command');
    is($z1->commands->[0][1], 0,       'Auto-resume passed 0 (unpause)');

    # 1c. 15s startup grace period suppresses auto-pause right after ensurePowerAndSource
    $z1->clear_cmds();
    $z1->set_state('playing');
    Plugins::MarantzHTTP::Plugin::ensurePowerAndSource($z1, 1, 'MV', 'Test Grace Period');
    for my $i (1 .. 4) {
        Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z1, { power => 'STANDBY', input => 'TV' }, 'http');
    }
    is($z1->isPlaying, 1, '15s startup grace period suppresses auto-pause despite STANDBY/wrong-source polls');

    # 1d. Manual user pause while on Lyrion source disarms auto-resume
    my $z_manual = Mock::Client->new(id => 'aa:bb:cc:dd:ee:32', name => 'ManualZone', playing => 1, paused => 0, stopped => 0);
    @MOCK_CLIENTS = ($z_manual);
    $MOCK_PREFS{mac_z1} = 'aa:bb:cc:dd:ee:32';
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z_manual, { power => 'ON', input => 'SAT/CBL' }, 'http');
    $z_manual->set_state('paused');
    my $manual_pause_req = Mock::Request->new(client => $z_manual, cmd => ['pause'], str => 'pause');
    Plugins::MarantzHTTP::Plugin::playbackCallback($manual_pause_req);
    # AVR stays ON on SAT/CBL, or goes STANDBY and returns ON while user paused manually
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z_manual, { power => 'STANDBY' }, 'http');
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z_manual, { power => 'ON', input => 'SAT/CBL' }, 'http');
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z_manual, { power => 'ON', input => 'SAT/CBL' }, 'http');
    # Wait: power_turned_on triggers resume_on_source unless we test source remaining SAT/CBL without standby cycle:
    # Let's specifically check non-standby poll while paused manually:
    $z_manual->set_state('paused');
    Plugins::MarantzHTTP::Plugin::playbackCallback($manual_pause_req);
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z_manual, { power => 'ON', input => 'SAT/CBL' }, 'http');
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z_manual, { power => 'ON', input => 'SAT/CBL' }, 'http');
    is($z_manual->isPaused, 1, 'Manual pause on Lyrion source disarms auto-resume');

    # 1e. Telnet fail-safe uses 1.5s settle timer before auto-pausing and auto-resuming (use Receiver 2 for clean grace state)
    reset_env();
    my $zt = Mock::Client->new(id => 'aa:bb:cc:dd:ee:33', name => 'TelnetZone', playing => 1, paused => 0, stopped => 0);
    @MOCK_CLIENTS = ($zt);
    $MOCK_PREFS{r2_enabled}                   = 1;
    $MOCK_PREFS{r2_ip}                        = '192.168.1.101';
    $MOCK_PREFS{r2_port}                      = '8080';
    $MOCK_PREFS{r2_mac_z1}                    = 'aa:bb:cc:dd:ee:33';
    $MOCK_PREFS{r2_source_z1}                 = 'SISAT/CBL';
    $MOCK_PREFS{r2_power_on_z1}               = 1;
    $MOCK_PREFS{r2_pause_on_off_or_source_z1} = 1;
    $MOCK_PREFS{r2_resume_on_source_z1}       = 1;
    $MOCK_PREFS{r2_sync_volume}               = 0;
    $MOCK_PREFS{r2_telnet_enabled}            = 0;

    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(2, 'MV', $zt, { power => 'ON', input => 'SAT/CBL' }, 'telnet');
    @TIMERS_SCHEDULED = ();
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(2, 'MV', $zt, { power => 'ON', input => 'BD' }, 'telnet');
    is($zt->isPlaying, 1, 'Telnet mismatch schedules settle check instead of pausing immediately');
    my @settle_pause = grep { $_->{active} } @TIMERS_SCHEDULED;
    is(scalar(@settle_pause), 1, 'Telnet fail-safe scheduled 1.5s settle timer for auto-pause');
    $settle_pause[0]->{sub}->();
    is($zt->isPaused, 1, 'Firing Telnet settle timer auto-pauses player when mismatch persists');

    # Telnet auto-resume settle timer
    @TIMERS_SCHEDULED = ();
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(2, 'MV', $zt, { power => 'ON', input => 'SAT/CBL' }, 'telnet');
    is($zt->isPaused, 1, 'Telnet source-back schedules settle check before auto-resuming');
    my @settle_resume = grep { $_->{active} } @TIMERS_SCHEDULED;
    ok(scalar(@settle_resume) >= 1, 'Telnet fail-safe scheduled 1.5s settle timer for auto-resume');
    $settle_resume[-1]->{sub}->();
    is($zt->isPlaying, 1, 'Firing Telnet settle timer auto-resumes player');
    $MOCK_PREFS{r2_enabled} = 0;
}

# ==========================================================================
# 2. Idle Auto-Standby Safety Guards & Zone Isolation
# ==========================================================================
{
    reset_env();
    my $z1 = Mock::Client->new(id => 'aa:bb:cc:dd:ee:41', name => 'MainIdle', playing => 0, paused => 1, stopped => 0);
    my $z2 = Mock::Client->new(id => 'aa:bb:cc:dd:ee:42', name => 'Z2Idle',   playing => 0, paused => 1, stopped => 0);
    @MOCK_CLIENTS = ($z1, $z2);

    $MOCK_PREFS{ip}                    = '192.168.1.100';
    $MOCK_PREFS{port}                  = '8080';
    $MOCK_PREFS{r2_enabled}            = 0;
    $MOCK_PREFS{mac_z1}                = 'aa:bb:cc:dd:ee:41';
    $MOCK_PREFS{mac_z2}                = 'aa:bb:cc:dd:ee:42';
    $MOCK_PREFS{source_z1}             = 'SISAT/CBL';
    $MOCK_PREFS{source_z2}             = 'Z2NET';
    $MOCK_PREFS{power_off_on_idle_z1}  = 1;
    $MOCK_PREFS{idle_timeout_z1}       = 10;
    $MOCK_PREFS{power_off_on_idle_z2}  = 1;
    $MOCK_PREFS{idle_timeout_z2}       = 5;
    $MOCK_PREFS{telnet_enabled}        = 0;

    # Put AVR Zone 1 ON on SAT/CBL and Zone 2 ON on NET
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z1, { power => 'ON', input => 'SAT/CBL' }, 'http');
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'Z2', $z2, { power => 'ON', input => 'NET' },     'http');

    # 2a. Disabled idle power-off or timeout=0 skips scheduling
    $MOCK_PREFS{power_off_on_idle_z1} = 0;
    @TIMERS_SCHEDULED = ();
    Plugins::MarantzHTTP::Plugin::_scheduleIdlePowerOff(1, 'MV', $z1, 'Test Disabled');
    is(scalar(grep { $_->{active} } @TIMERS_SCHEDULED), 0, 'Idle timer not scheduled when power_off_on_idle=0');

    $MOCK_PREFS{power_off_on_idle_z1} = 1;
    $MOCK_PREFS{idle_timeout_z1}      = 0;
    @TIMERS_SCHEDULED = ();
    Plugins::MarantzHTTP::Plugin::_scheduleIdlePowerOff(1, 'MV', $z1, 'Test Zero Timeout');
    is(scalar(grep { $_->{active} } @TIMERS_SCHEDULED), 0, 'Idle timer not scheduled when idle_timeout=0');
    $MOCK_PREFS{idle_timeout_z1} = 10;

    # 2b. Safety abort if player resumed playing before timer fired
    @HTTP_REQUESTS = ();
    $z1->set_state('playing');
    Plugins::MarantzHTTP::Plugin::_executeIdlePowerOff(1, 'MV', $z1, 10);
    is(scalar(@HTTP_REQUESTS), 0, 'Idle auto-standby aborts if player is actively playing');

    # 2c. Safety abort if AVR is currently switched to another input (e.g., TV)
    $z1->set_state('paused');
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z1, { power => 'ON', input => 'TV' }, 'http');
    @HTTP_REQUESTS = ();
    Plugins::MarantzHTTP::Plugin::_executeIdlePowerOff(1, 'MV', $z1, 10);
    is(scalar(@HTTP_REQUESTS), 0, 'Idle auto-standby aborts when AVR is active on another input (TV)');

    # 2d. Safety abort if AVR is already in STANDBY
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z1, { power => 'STANDBY' }, 'http');
    @HTTP_REQUESTS = ();
    Plugins::MarantzHTTP::Plugin::_executeIdlePowerOff(1, 'MV', $z1, 10);
    is(scalar(@HTTP_REQUESTS), 0, 'Idle auto-standby aborts when AVR is already in STANDBY');

    @TIMERS_SCHEDULED = ();
    Plugins::MarantzHTTP::Plugin::_scheduleIdlePowerOff(1, 'MV', $z1, 'Already Standby');
    is(scalar(grep { $_->{active} } @TIMERS_SCHEDULED), 0, '_scheduleIdlePowerOff skips scheduling when zone already STANDBY');

    # 2e. Active zone isolation: Zone 1 sends ZMOFF only; Zone 2 sends Z2OFF only (never PWSTANDBY)
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z1, { power => 'ON', input => 'SAT/CBL' }, 'http');
    @HTTP_REQUESTS = ();
    Plugins::MarantzHTTP::Plugin::_executeIdlePowerOff(1, 'MV', $z1, 10);
    is(scalar(@HTTP_REQUESTS), 1, 'Idle auto-standby sends exactly 1 power-off request for Zone 1');
    is($HTTP_REQUESTS[0], 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?ZMOFF', 'Main Zone idle sends ZMOFF (leaves Zone 2 untouched)');

    @HTTP_REQUESTS = ();
    Plugins::MarantzHTTP::Plugin::_executeIdlePowerOff(1, 'Z2', $z2, 5);
    is(scalar(@HTTP_REQUESTS), 1, 'Idle auto-standby sends exactly 1 power-off request for Zone 2');
    is($HTTP_REQUESTS[0], 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?Z2OFF', 'Zone 2 idle sends Z2OFF (leaves Main Zone untouched)');

    # 2f. Unknown source must fail closed: do not send power-off without a
    # confirmed current input. Receiver 2 / Zone 2 has not reported a source.
    $MOCK_PREFS{r2_enabled}   = 1;
    $MOCK_PREFS{r2_ip}        = '192.168.1.102';
    $MOCK_PREFS{r2_port}      = '8080';
    $MOCK_PREFS{r2_source_z2} = 'Z2NET';
    @HTTP_REQUESTS = ();
    Plugins::MarantzHTTP::Plugin::_executeIdlePowerOff(2, 'Z2', $z2, 5);
    is(scalar(@HTTP_REQUESTS), 0,
        'Idle auto-standby aborts when current receiver source is unknown');
    $MOCK_PREFS{r2_enabled} = 0;
}

# ==========================================================================
# 3. Telnet Keepalive, Line Buffering, & Exponential Reconnect Backoff
# ==========================================================================
{
    reset_env();
    require Socket;
    require Fcntl;

    my $read_nonblock = sub {
        my ($sock) = @_;
        my $buf = '';
        while (1) {
            my $chunk = '';
            my $n = sysread($sock, $chunk, 4096);
            last unless defined $n && $n > 0;
            $buf .= $chunk;
        }
        return $buf;
    };

    my $z1 = Mock::Client->new(id => 'aa:bb:cc:dd:ee:51', name => 'TelnetKeepalive', vol => 20);
    @MOCK_CLIENTS = ($z1);

    $MOCK_PREFS{ip}                    = '192.168.1.100';
    $MOCK_PREFS{port}                  = '8080';
    $MOCK_PREFS{r2_enabled}            = 0;
    $MOCK_PREFS{mac_z1}                = 'aa:bb:cc:dd:ee:51';
    $MOCK_PREFS{sync_volume}           = 1;
    $MOCK_PREFS{telnet_enabled}        = 1;
    $MOCK_PREFS{poll_interval}         = 2;
    $MOCK_PREFS{standby_poll_interval} = 15;

    socketpair(my $avr_sock, my $plugin_sock, Socket::AF_UNIX(), Socket::SOCK_STREAM(), Socket::PF_UNSPEC())
        or die "socketpair failed: $!";
    for my $s ($avr_sock, $plugin_sock) {
        my $fl = fcntl($s, Fcntl::F_GETFL(), 0);
        fcntl($s, Fcntl::F_SETFL(), $fl | Fcntl::O_NONBLOCK()) if defined $fl;
    }

    # 3a. Keepalive probe (PW?) sent after >= 90s silence
    my $now = time();
    Plugins::MarantzHTTP::Plugin::_setTelnetTestConnection(1, $plugin_sock, '192.168.1.100', 23, {
        last_rx_time   => $now - 92,
        keepalive_sent => 0,
    });

    Plugins::MarantzHTTP::Plugin::_checkTelnetKeepalive(1);
    is($read_nonblock->($avr_sock), "PW?\r", '_checkTelnetKeepalive sends PW?\\r after 92s silence');
    my $st = Plugins::MarantzHTTP::Plugin::_getTelnetTestState(1);
    is($st->{keepalive_sent}, 1, 'keepalive_sent flag set to 1 after probe');
    is(Plugins::MarantzHTTP::Plugin::getTelnetStatus(1), 'connected', 'Telnet remains connected while awaiting keepalive response');

    # 3b. Partial line buffering across _onTelnetReadable calls resets keepalive_sent
    syswrite($avr_sock, "PWON\rMV");
    Plugins::MarantzHTTP::Plugin::_onTelnetReadable(1, $plugin_sock);
    is($st->{keepalive_sent}, 0, 'Receiving data via _onTelnetReadable clears keepalive_sent');
    is($st->{buffer}, 'MV', 'Partial Telnet command remains buffered until CR/LF');

    syswrite($avr_sock, "37\r");
    Plugins::MarantzHTTP::Plugin::_onTelnetReadable(1, $plugin_sock);
    is($st->{buffer}, '', 'Buffer cleared after completing split MV37\\r line');
    is($z1->volume(), 37, 'Split Telnet frame MV + 37\\r updates client volume to 37');

    # 3c. Unbounded buffer protection (> 8192 bytes without newline truncates to 1024)
    syswrite($avr_sock, ('X' x 9000));
    for (1 .. 3) {
        Plugins::MarantzHTTP::Plugin::_onTelnetReadable(1, $plugin_sock);
    }
    is(length($st->{buffer}), 1024, 'Oversized line-less Telnet stream is bounded to 1024 bytes');
    $st->{buffer} = '';

    # 3d. Keepalive timeout (>= 105s with keepalive_sent=1) disconnects & schedules 5s reconnect
    $st->{last_rx_time}   = time() - 106;
    $st->{keepalive_sent} = 1;
    @TIMERS_SCHEDULED     = ();
    Plugins::MarantzHTTP::Plugin::_checkTelnetKeepalive(1);
    is(Plugins::MarantzHTTP::Plugin::getTelnetStatus(1), 'reconnecting', 'Keepalive timeout disconnects Telnet and enters reconnecting');
    ok(scalar(grep { $_ eq 'read' } @SELECT_REMOVED) >= 1, 'Keepalive disconnect cleans up Select read watcher');

    # Verify adaptive polling fell back from 30s Telnet resync to 2s active HTTP polling
    is(Plugins::MarantzHTTP::Plugin::_effectiveReceiverPollInterval(1), 2, 'Disconnect restores fast 2s active HTTP polling interval');

    # 3e. Exponential reconnect backoff: 5 -> 10 -> 20 -> 40 -> 60 (capped at 60)
    is($st->{backoff}, 10, 'First reconnect scheduled at 5s and advances backoff to 10s');
    for my $expected_next (20, 40, 60, 60) {
        delete $st->{reconnect_timer};
        Plugins::MarantzHTTP::Plugin::_scheduleTelnetReconnect(1);
        is($st->{backoff}, $expected_next, "Exponential backoff advances/caps cleanly at ${expected_next}s");
    }

    close($avr_sock);
    reset_env();
}


# ==========================================================================
# 4. HTTP callback handling and buffered non-blocking Telnet writes
# ==========================================================================
{
    reset_env();

    # Exercise the actual asynchronous HTTP success and error callbacks.
    @HTTP_CLIENTS = ();
    $HTTP_RESPONSE_CODE_READ = 0;
    Plugins::MarantzHTTP::Plugin::_sendHttpRequest('http://receiver.local/test');
    is(scalar(@HTTP_CLIENTS), 1, '_sendHttpRequest creates an async HTTP client');
    is($HTTP_CLIENTS[0]->{opts}->{timeout}, 3, 'HTTP callback client uses the configured timeout');
    $HTTP_CLIENTS[0]->{cb}->(bless({ code => 204 }, 'Mock::HTTPResponse'));
    is($HTTP_RESPONSE_CODE_READ, 1, 'HTTP success callback reads the real response status');
    ok(Plugins::MarantzHTTP::Plugin::_isSuccessfulHttpStatus(204), '2xx HTTP response is classified as successful');
    ok(!Plugins::MarantzHTTP::Plugin::_isSuccessfulHttpStatus(503), '5xx HTTP response is classified as unsuccessful');

    Plugins::MarantzHTTP::Plugin::_sendHttpRequest('http://receiver.local/failure');
    $HTTP_CLIENTS[1]->{cb}->(bless({ code => 503 }, 'Mock::HTTPResponse'));
    is($HTTP_RESPONSE_CODE_READ, 2, 'HTTP response callback also reads a server-error status');
    $HTTP_CLIENTS[0]->{err_cb}->($HTTP_CLIENTS[0], 'connection refused');
    ok(1, 'HTTP error callback can be invoked with a transport failure');

    # Simulate a short write followed by EAGAIN, then writable readiness.
    require Socket;
    socketpair(my $peer, my $plugin_sock, Socket::AF_UNIX(), Socket::SOCK_STREAM(), Socket::PF_UNSPEC())
        or die "socketpair failed: $!";
    Plugins::MarantzHTTP::Plugin::_setTelnetTestConnection(1, $plugin_sock, 'receiver.local', 23);
    my $state = Plugins::MarantzHTTP::Plugin::_getTelnetTestState(1);
    my $write_calls = 0;
    @SELECT_WRITE_CALLBACKS = ();
    {
        no warnings 'redefine';
        local *Plugins::MarantzHTTP::Plugin::_writeTelnetBytes = sub {
            my ($sock, $payload) = @_;
            $write_calls++;
            if ($write_calls == 1) {
                syswrite($sock, substr($payload, 0, 2));
                return 2; # emulate a short successful write
            }
            if ($write_calls == 2) {
                $! = Errno::EAGAIN();
                return undef;
            }
            return syswrite($sock, $payload);
        };
        ok(Plugins::MarantzHTTP::Plugin::_sendTelnetRaw(1, 'MSSTEREO'), 'Telnet command is accepted when only part can be written immediately');
        is($state->{write_buffer}, "STEREO\r", 'Unwritten command suffix remains queued after short write and EAGAIN');
        ok(scalar(@SELECT_WRITE_CALLBACKS) > 0, 'Pending Telnet bytes register a writable callback');
        $SELECT_WRITE_CALLBACKS[-1]->();
        is($state->{write_buffer}, '', 'Writable callback drains the remaining Telnet bytes');
    }
    my $received = '';
    sysread($peer, $received, 128);
    is($received, "MSSTEREO\r", 'Peer receives the complete command in order across the partial write and retry');
    close($peer);
    Plugins::MarantzHTTP::Plugin::_setTelnetTestConnection(1, undef);
    reset_env();
}

print "1..$test_num\n";
exit($failures ? 1 : 0);
