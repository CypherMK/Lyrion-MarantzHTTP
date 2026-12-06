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

sub is_deeply_hash {
    my ($got, $expected, $desc) = @_;
    $test_num++;
    my $match = 1;
    if (ref($got) ne 'HASH' || ref($expected) ne 'HASH') {
        $match = 0;
    } else {
        my @gk = sort keys %$got;
        my @ek = sort keys %$expected;
        if (scalar(@gk) != scalar(@ek)) {
            $match = 0;
        } else {
            for my $i (0 .. $#gk) {
                if ($gk[$i] ne $ek[$i] || ($got->{$gk[$i]} // '') ne ($expected->{$ek[$i]} // '')) {
                    $match = 0;
                    last;
                }
            }
        }
    }
    if ($match) {
        print "ok $test_num - $desc\n";
        return 1;
    } else {
        $failures++;
        print "not ok $test_num - $desc\n";
        return 0;
    }
}

sub pass { ok(1, shift); }

my $script_dir  = abs_path($0);
$script_dir     =~ s{/[^/]+$}{};
my $plugin_root = abs_path("$script_dir/..");
unshift @INC, $plugin_root;

# Lightweight LMS stubs to load and test Plugins::MarantzHTTP::Plugin directly
our %MOCK_PREFS;
our %MOCK_CLIENT_PREFS;
our @MOCK_CLIENTS;
our @TIMERS_SCHEDULED;
our @TIMERS_KILLED;
our @HTTP_REQUESTS;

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
    sub preferences { my $ns = shift || ''; return bless { ns => $ns }, 'Mock::Prefs'; }
    package Mock::Prefs;
    sub client {
        my ($self, $client) = @_;
        my $id = $client ? $client->id : '';
        return bless { ns => $self->{ns}, id => $id }, 'Mock::ClientPrefs';
    }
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
    package Mock::ClientPrefs;
    sub get { my ($self, $k) = @_; return $main::MOCK_CLIENT_PREFS{$self->{id}}{$k}; }
    sub set { my ($self, $k, $v) = @_; $main::MOCK_CLIENT_PREFS{$self->{id}}{$k} = $v; }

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
    our @MOCK_HTTP_RESPONSES;
    sub new {
        my ($cls, $cb, $err_cb, $opts) = @_;
        return bless { cb => $cb, err_cb => $err_cb, opts => $opts }, $cls;
    }
    sub get {
        my ($self, $url) = @_;
        push @main::HTTP_REQUESTS, $url;
        if (@MOCK_HTTP_RESPONSES) {
            my $next = shift @MOCK_HTTP_RESPONSES;
            if ($next && $next->{ok}) {
                my $body = $next->{body} // '';
                my $res = bless { body => $body }, 'Mock::HttpRes';
                $self->{cb}->($res) if ref($self->{cb}) eq 'CODE';
            } else {
                my $err = ($next && $next->{err}) || 'HTTP error';
                $self->{err_cb}->($self, $err) if ref($self->{err_cb}) eq 'CODE';
            }
        }
        return 1;
    }
    package Mock::HttpRes;
    sub content { $_[0]->{body} }
    sub result  { $_[0]->{body} }

    $INC{'Plugins/MarantzHTTP/Settings.pm'} = __FILE__;
    package Plugins::MarantzHTTP::Settings;
    sub getAvailableDynamicPlaylists { return []; }
}

package Mock::Song;
sub new { my ($cls, $url) = @_; bless { url => $url }, $cls; }
sub url { $_[0]->{url} }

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
        id          => $args{id} || 'aa:bb:cc:dd:ee:01',
        name        => $args{name} || 'Player',
        vol         => $args{vol} // 30,
        muted       => $args{muted} || 0,
        queue       => $args{queue} || [],
        change_time => $args{change_time} || 100,
        playing     => $args{playing} || 0,
        paused      => $args{paused}  || 0,
        stopped     => $args{stopped} // (!$args{playing} && !$args{paused} ? 1 : 0),
        on_execute  => $args{on_execute},
    }, $cls;
}
sub id                 { $_[0]->{id} }
sub macAddress         { $_[0]->{id} }
sub name               { $_[0]->{name} }
sub isPlaying          { $_[0]->{playing} ? 1 : 0 }
sub isPaused           { $_[0]->{paused}  ? 1 : 0 }
sub isStopped          { $_[0]->{stopped} ? 1 : 0 }
sub volume             { my ($self, $v) = @_; $self->{vol} = $v if defined $v; return $self->{vol}; }
sub set_mute_state     { my ($self, $m) = @_; $main::MOCK_CLIENT_PREFS{$self->{id}}{mute} = ($m ? 1 : 0); }
sub get_mute_state     { my ($self) = @_; return $main::MOCK_CLIENT_PREFS{$self->{id}}{mute} ? 1 : 0; }
sub mute {
    # Real LMS Slim::Player::Player::mute() toggles/negates volume and is NEVER a getter!
    my ($self) = @_;
    my $m = $main::MOCK_CLIENT_PREFS{$self->{id}}{mute} ? 1 : 0;
    my $v = ($self->{vol} || 0) * -1;
    $v = 0 if $v < 0 && !$m;
    $self->{vol} = $v;
    return 1;
}
sub playlistLength     { scalar(@{ $_[0]->{queue} }) }
sub playlistChangeTime { $_[0]->{change_time} }
sub song_at            { my ($self, $idx) = @_; return $self->{queue}[$idx || 0]; }
sub execute {
    my ($self, $cmd) = @_;
    if ($cmd && ref($cmd) eq 'ARRAY' && $cmd->[0] && $cmd->[0] eq 'mixer') {
        if (($cmd->[1] || '') eq 'volume' && defined $cmd->[2]) {
            $self->{vol} = $cmd->[2];
        } elsif (($cmd->[1] || '') eq 'muting' && defined $cmd->[2]) {
            my $m = $cmd->[2] ? 1 : 0;
            $main::MOCK_CLIENT_PREFS{$self->{id}}{mute} = $m;
            $self->{vol} = $m ? -abs($self->{vol} || 0) : abs($self->{vol} || 0);
        }
    }
    if ($self->{on_execute}) {
        return $self->{on_execute}->($self, $cmd);
    }
    return 1;
}

package main;

require "$plugin_root/MarantzHTTP/Plugin.pm";

# --------------------------------------------------------------------------
# 1. Version & Metadata Consistency
# --------------------------------------------------------------------------
ok(defined $Plugins::MarantzHTTP::Plugin::VERSION && $Plugins::MarantzHTTP::Plugin::VERSION =~ /^\d+\.\d+\.\d+$/,
    "Plugin VERSION is valid semver ($Plugins::MarantzHTTP::Plugin::VERSION)");

# --------------------------------------------------------------------------
# 2. Client Binding & Offline MAC Safety
# --------------------------------------------------------------------------
{
    my $z2_client = Mock::Client->new(id => '00:11:22:33:44:02', name => 'Kitchen');
    my $r2_client = Mock::Client->new(id => '00:11:22:33:44:03', name => 'Office');
    @MOCK_CLIENTS = ($z2_client, $r2_client);

    $MOCK_PREFS{mac_z1}     = '00:11:22:33:44:01';
    $MOCK_PREFS{mac_z2}     = '00:11:22:33:44:02';
    $MOCK_PREFS{r2_enabled} = 1;
    $MOCK_PREFS{r2_mac_z1}  = '00:11:22:33:44:03';

    my $got = Plugins::MarantzHTTP::Plugin::_getClientForReceiverZone(1, 'MV');
    is($got, undef, 'Offline configured mac_z1 returns undef instead of hijacking another zone/receiver');

    my $living = Mock::Client->new(id => '00:11:22:33:44:01', name => 'Living');
    @MOCK_CLIENTS = ($z2_client, $r2_client, $living);
    $got = Plugins::MarantzHTTP::Plugin::_getClientForReceiverZone(1, 'MV');
    is($got ? $got->name : undef, 'Living', 'Online configured mac_z1 returns matching client');

    $MOCK_PREFS{mac_z1} = '';
    @MOCK_CLIENTS = ($z2_client, $r2_client);
    $got = Plugins::MarantzHTTP::Plugin::_getClientForReceiverZone(1, 'MV');
    is($got, undef, 'Empty mac_z1 does not hijack mac_z2 or r2_mac_z1');
}

# --------------------------------------------------------------------------
# 3. Dynamic Playlist Activation With Non-Empty Queue
# --------------------------------------------------------------------------
{
    my @tried_cmds;
    my $client = Mock::Client->new(
        id    => '00:11:22:33:44:10',
        name  => 'Living',
        queue => [ Mock::Song->new('file:///old_track.flac') ],
        change_time => 500,
        on_execute => sub {
            my ($self, $cmd) = @_;
            if ($cmd->[0] eq 'dynamicplaylist' && $cmd->[1] eq 'playlist' && $cmd->[2] eq 'play') {
                my $cid = $cmd->[3];
                push @tried_cmds, $cid;
                if ($cid eq 'dplccustom_myhits') {
                    $self->{queue} = [ Mock::Song->new('file:///new_dynamic_hit.flac') ];
                    $self->{change_time} = 501;
                }
            }
        },
    );

    Plugins::MarantzHTTP::Plugin::_loadAndPlayDynamicPlaylist($client, 'MyHits', 0);
    ok((grep { $_ eq 'dplccustom_myhits' } @tried_cmds), 'Candidate loop skips failing candidate when queue non-empty');
    is($client->song_at(0)->url, 'file:///new_dynamic_hit.flac', 'Dynamic playlist replaces existing queue');
}

# --------------------------------------------------------------------------
# 4. Zone & Volume-Sync Timer Lifecycle
# --------------------------------------------------------------------------
{
    @TIMERS_SCHEDULED = ();
    @TIMERS_KILLED    = ();
    Plugins::MarantzHTTP::Plugin::_cancelZoneTimers('1:MV');

    my $cb = sub { 1 };
    Plugins::MarantzHTTP::Plugin::_scheduleZoneTimer('1:MV', time() + 5, $cb);
    Plugins::MarantzHTTP::Plugin::_cancelZoneTimers('1:MV');
    is(scalar(@TIMERS_KILLED), 1, '_scheduleZoneTimer tracks callbacks without pre-init and _cancelZoneTimers kills them');
}

{
    @TIMERS_SCHEDULED = ();
    @TIMERS_KILLED    = ();
    my $client = Mock::Client->new(id => '00:11:22:33:44:99', name => 'SyncTest');

    Plugins::MarantzHTTP::Plugin::_applyLmsVolumeSync($client, 40, time() + 1.5, 'sync 1');
    Plugins::MarantzHTTP::Plugin::_applyLmsVolumeSync($client, 42, time() + 1.5, 'sync 2');

    is(scalar(@TIMERS_KILLED), 1, 'Rapid second volume sync kills previous unlock timer');
    my @active = grep { $_->{active} } @TIMERS_SCHEDULED;
    is(scalar(@active), 1, 'Only latest unlock timer remains active');
    $active[0]->{sub}->();
    pass('Latest unlock callback runs cleanly');
}

# --------------------------------------------------------------------------
# 5. Preference Watchlist
# --------------------------------------------------------------------------
{
    my %keys = map { $_ => 1 } Plugins::MarantzHTTP::Plugin::_allChangePrefKeys();
    for my $expected (qw(
        pause_on_off_or_source_z1 resume_on_source_z1 set_volume_on_power_z1 power_volume_z1
        r2_pause_on_off_or_source_z2 r2_resume_on_source_z2 r2_set_volume_on_power_z2 r2_power_volume_z2
    )) {
        ok($keys{$expected}, "_allChangePrefKeys includes $expected");
    }
}

# --------------------------------------------------------------------------
# 6. Telnet Line Parser (Marantz & Denon)
# --------------------------------------------------------------------------
is_deeply_hash(Plugins::MarantzHTTP::Plugin::parseTelnetLine('PWSTANDBY'), { zone => 'ALL', power => 'STANDBY' }, 'PWSTANDBY sets ALL to STANDBY');
is(Plugins::MarantzHTTP::Plugin::parseTelnetLine('PWON'), undef, 'PWON ignored in favor of ZMON/Z2ON');
is_deeply_hash(Plugins::MarantzHTTP::Plugin::parseTelnetLine('ZMON'),  { zone => 'MV', power => 'ON' },      'ZMON parses Main Zone ON');
is_deeply_hash(Plugins::MarantzHTTP::Plugin::parseTelnetLine('ZMOFF'), { zone => 'MV', power => 'STANDBY' }, 'ZMOFF parses Main Zone STANDBY');
is(Plugins::MarantzHTTP::Plugin::parseTelnetLine('MVMAX 80'), undef, 'MVMAX limit line ignored');
is_deeply_hash(Plugins::MarantzHTTP::Plugin::parseTelnetLine('MV50'),  { zone => 'MV', volume => 50 }, 'MV50 parses as 50');
is_deeply_hash(Plugins::MarantzHTTP::Plugin::parseTelnetLine('MV455'), { zone => 'MV', volume => 46 }, 'MV455 half-dB rounds to 46');
is_deeply_hash(Plugins::MarantzHTTP::Plugin::parseTelnetLine('MV99'),  { zone => 'MV', volume => 0 },  'MV99 maps to 0');
is_deeply_hash(Plugins::MarantzHTTP::Plugin::parseTelnetLine('SISAT/CBL'), { zone => 'MV', input => 'SAT/CBL' }, 'SISAT/CBL parses Main Zone input');
is_deeply_hash(Plugins::MarantzHTTP::Plugin::parseTelnetLine('MSSTEREO'),  { zone => 'MV', surround => 'STEREO' }, 'MSSTEREO parses surround mode');
is_deeply_hash(Plugins::MarantzHTTP::Plugin::parseTelnetLine('Z2ON'),  { zone => 'Z2', power => 'ON' },      'Z2ON parses Zone 2 ON');
is_deeply_hash(Plugins::MarantzHTTP::Plugin::parseTelnetLine('Z2OFF'), { zone => 'Z2', power => 'STANDBY' }, 'Z2OFF parses Zone 2 STANDBY');
is_deeply_hash(Plugins::MarantzHTTP::Plugin::parseTelnetLine('Z2NET'), { zone => 'Z2', input => 'NET' },     'Z2NET parses Zone 2 input');
is(Plugins::MarantzHTTP::Plugin::parseTelnetLine('Z2SMART1'), undef, 'Z2SMART1 ignored (not misclassified as input)');
is(Plugins::MarantzHTTP::Plugin::parseTelnetLine('Z2QUICK2'), undef, 'Z2QUICK2 ignored (not misclassified as input)');

# --------------------------------------------------------------------------
# 7. XML Volume Parser (Relative dB, Absolute, --, Zone 2)
# --------------------------------------------------------------------------
is(Plugins::MarantzHTTP::Plugin::_extractVolumeFromXml('<item><MasterVolume><value>-40.0</value></MasterVolume></item>', 'MV'), 40, 'XML relative -40.0 dB -> 40');
is(Plugins::MarantzHTTP::Plugin::_extractVolumeFromXml('<item><MasterVolume><value>-39.5</value></MasterVolume></item>', 'MV'), 41, 'XML relative -39.5 dB -> 41');
is(Plugins::MarantzHTTP::Plugin::_extractVolumeFromXml('<item><VolumeDisplay><value>Relative</value></VolumeDisplay><MasterVolume><value>0.0</value></MasterVolume></item>', 'MV'), 80, 'XML relative 0.0 dB -> 80');
is(Plugins::MarantzHTTP::Plugin::_extractVolumeFromXml('<item><MasterVolume><value>+5.0</value></MasterVolume></item>', 'MV'), 85, 'XML relative +5.0 dB -> 85');
is(Plugins::MarantzHTTP::Plugin::_extractVolumeFromXml('<item><VolumeDisplay><value>Absolute</value></VolumeDisplay><MasterVolume><value>45.5</value></MasterVolume></item>', 'MV'), 46, 'XML absolute 45.5 -> 46');
is(Plugins::MarantzHTTP::Plugin::_extractVolumeFromXml('<item><MasterVolume><value>--</value></MasterVolume></item>', 'MV'), 0, 'XML -- -> 0');
is(Plugins::MarantzHTTP::Plugin::_extractVolumeFromXml('<item><Zone2Volume><value>-50.0</value></Zone2Volume></item>', 'Z2'), 30, 'XML Zone2Volume -50.0 dB -> 30');

# --------------------------------------------------------------------------
# 8. Source Matching & Command Encoding
# --------------------------------------------------------------------------
is(Plugins::MarantzHTTP::Plugin::_isSourceMatch('SISAT/CBL', 'CBL/SAT'), 1, 'Source match handles SISAT/CBL vs CBL/SAT');
is(Plugins::MarantzHTTP::Plugin::_isSourceMatch('SINET', 'HEOS'), 1, 'Source match handles SINET vs HEOS alias');
is(Plugins::MarantzHTTP::Plugin::_isSourceMatch('Z2NET', 'NET'), 1, 'Source match handles Z2NET vs NET');
is(Plugins::MarantzHTTP::Plugin::_isSourceMatch('SISAT/CBL', 'TV'), 0, 'Source match rejects SISAT/CBL vs TV');
is(Plugins::MarantzHTTP::Plugin::_encodeDirectCmdParam('MSPURE DIRECT'), 'MSPURE%20DIRECT', 'Command URL encodes space properly');
is(Plugins::MarantzHTTP::Plugin::_cleanCmdParam('NONE'), '', '_cleanCmdParam treats NONE as empty');

# --------------------------------------------------------------------------
# 9. v2.2.3 Bugfixes: r2_enabled fallback, pause clears playing flag, vol clamp
# --------------------------------------------------------------------------
{
    my $solo = Mock::Client->new(id => 'aa:bb:cc:dd:ee:77', name => 'Solo');
    @MOCK_CLIENTS           = ($solo);
    $MOCK_PREFS{ip}         = '192.168.1.100';
    $MOCK_PREFS{mac_z1}     = '';
    $MOCK_PREFS{mac_z2}     = '';
    $MOCK_PREFS{r2_enabled} = 0;
    $MOCK_PREFS{r2_mac_z1}  = 'aa:bb:cc:dd:ee:77';

    my ($rec, $zone) = Plugins::MarantzHTTP::Plugin::getClientBinding($solo);
    is($rec,  1,    'getClientBinding ignores stale r2_mac_z1 when r2_enabled=0 (rec=1)');
    is($zone, 'MV', 'getClientBinding ignores stale r2_mac_z1 when r2_enabled=0 (zone=MV)');

    $MOCK_PREFS{r2_enabled} = 1;
    ($rec, $zone) = Plugins::MarantzHTTP::Plugin::getClientBinding($solo);
    is($rec,  2,    'getClientBinding binds Receiver 2 when r2_enabled=1 (rec=2)');
    is($zone, 'MV', 'getClientBinding binds Receiver 2 when r2_enabled=1 (zone=MV)');

    # Reset for pause / idle-standby test
    $MOCK_PREFS{r2_enabled} = 0;
    $MOCK_PREFS{mac_z1}     = 'aa:bb:cc:dd:ee:77';
    $MOCK_PREFS{r2_mac_z1}  = '';
    $MOCK_PREFS{sync_volume} = 1;

    $solo->{playing} = 0;
    $solo->{paused}  = 1;
    $solo->{stopped} = 0;

    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $solo, { power => 'ON', volume => 100 }, 'http');
    is($solo->volume, 98, '_applyMarantzZoneState clamps AVR volume > 98 down to 98');

    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $solo, { power => 'STANDBY', volume => 40 }, 'http');
    # Simulate stale playing flag before pause callback
    my $req = Mock::Request->new(client => $solo, cmd => ['pause'], str => 'pause');
    Plugins::MarantzHTTP::Plugin::playbackCallback($req);
    is(Plugins::MarantzHTTP::Plugin::_isReceiverIdleStandby(1), 1, 'Paused player with AVR in STANDBY allows standby polling cadence');
}

# --------------------------------------------------------------------------
# 10. Telnet Outbound Command Dispatch & Automatic HTTP Fallback
# --------------------------------------------------------------------------
{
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

    socketpair(my $avr_sock, my $plugin_sock, Socket::AF_UNIX(), Socket::SOCK_STREAM(), Socket::PF_UNSPEC())
        or die "socketpair failed: $!";
    for my $s ($avr_sock, $plugin_sock) {
        my $fl = fcntl($s, Fcntl::F_GETFL(), 0);
        fcntl($s, Fcntl::F_SETFL(), $fl | Fcntl::O_NONBLOCK()) if defined $fl;
    }

    my $z1_client = Mock::Client->new(id => 'aa:bb:cc:dd:ee:11', name => 'LivingRoom', vol => 30);
    my $z2_client = Mock::Client->new(id => 'aa:bb:cc:dd:ee:22', name => 'Kitchen',    vol => 25);
    @MOCK_CLIENTS = ($z1_client, $z2_client);

    $MOCK_PREFS{ip}                    = '192.168.1.100';
    $MOCK_PREFS{port}                  = '8080';
    $MOCK_PREFS{r2_enabled}            = 0;
    $MOCK_PREFS{mac_z1}                = 'aa:bb:cc:dd:ee:11';
    $MOCK_PREFS{mac_z2}                = 'aa:bb:cc:dd:ee:22';
    $MOCK_PREFS{sync_volume}           = 1;
    $MOCK_PREFS{telnet_enabled}        = 1;
    $MOCK_PREFS{power_on_z1}           = 1;
    $MOCK_PREFS{source_z1}             = 'SISAT/CBL';
    $MOCK_PREFS{power_off_on_idle_z1}  = 1;
    $MOCK_PREFS{idle_timeout_z1}       = 10;

    Plugins::MarantzHTTP::Plugin::_setTelnetTestConnection(1, $plugin_sock, '192.168.1.100', 23);

    # 10a. _sendCommand uses Telnet when connected (0 HTTP requests)
    @HTTP_REQUESTS = ();
    my $t_sm = Plugins::MarantzHTTP::Plugin::_sendCommand('192.168.1.100', '8080', 'MSSTEREO', 'Sound Mode', 1);
    is($t_sm, 'telnet', '_sendCommand dispatches via Telnet when connected');
    is($read_nonblock->($avr_sock), "MSSTEREO\r", 'Telnet socket received raw MSSTEREO\\r');
    is(scalar(@HTTP_REQUESTS), 0, 'No HTTP request sent when Telnet dispatch succeeded');

    # Preserves spaces unencoded over Telnet (unlike HTTP URL encoding)
    Plugins::MarantzHTTP::Plugin::_sendCommand('192.168.1.100', '8080', 'MSPURE DIRECT', 'Sound Mode', 1);
    is($read_nonblock->($avr_sock), "MSPURE DIRECT\r", 'Telnet preserves unencoded space in MSPURE DIRECT\\r');

    # 10b. volumeCallback uses Telnet for MV and Z2
    @HTTP_REQUESTS = ();
    $z1_client->volume(45);
    my $vol_req1 = Mock::Request->new(client => $z1_client, cmd => ['mixer', 'volume'], str => 'mixer volume 45');
    Plugins::MarantzHTTP::Plugin::volumeCallback($vol_req1);
    is($read_nonblock->($avr_sock), "MV45\r", 'volumeCallback sends MV45\\r over Telnet for Main Zone');

    $z2_client->volume(28);
    my $vol_req2 = Mock::Request->new(client => $z2_client, cmd => ['mixer', 'volume'], str => 'mixer volume 28');
    Plugins::MarantzHTTP::Plugin::volumeCallback($vol_req2);
    is($read_nonblock->($avr_sock), "Z228\r", 'volumeCallback sends Z228\\r over Telnet for Zone 2');
    is(scalar(@HTTP_REQUESTS), 0, 'volumeCallback emits 0 HTTP requests while Telnet connected');

    # 10c. Rapid volume drag echo guard ignores stale intermediate Telnet echo within 0.8s
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z1_client, { volume => 40 }, 'telnet');
    is($z1_client->volume(), 45, 'Rapid volume drag echo guard prevents backward snap on in-flight MV40');

    # 10d. _sendPowerSourceAndVolume uses Telnet for immediate & scheduled power/source commands
    @HTTP_REQUESTS    = ();
    @TIMERS_SCHEDULED = ();
    Plugins::MarantzHTTP::Plugin::_sendPowerSourceAndVolume(1, '192.168.1.100', '8080', 'ZMON', 'SISAT/CBL', 'MV', undef, $z1_client, 0);
    is($read_nonblock->($avr_sock), "ZMON\r", 'Power-ON sends ZMON\\r over Telnet');
    # Fire scheduled source retry timers
    for my $t (@TIMERS_SCHEDULED) {
        $t->{sub}->() if $t->{active};
    }
    is($read_nonblock->($avr_sock), "SISAT/CBL\rSISAT/CBL\r", 'Scheduled source commands dispatch via Telnet');
    is(scalar(@HTTP_REQUESTS), 0, 'Startup power/source sequence sends 0 HTTP requests when Telnet connected');

    # 10e. _executeIdlePowerOff uses Telnet when connected
    @HTTP_REQUESTS = ();
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z1_client, { power => 'ON', input => 'SAT/CBL' }, 'telnet');
    $z1_client->{playing} = 0;
    $z1_client->{paused}  = 1;
    Plugins::MarantzHTTP::Plugin::_executeIdlePowerOff(1, 'MV', $z1_client, 10);
    is($read_nonblock->($avr_sock), "ZMOFF\r", '_executeIdlePowerOff sends ZMOFF\\r over Telnet');
    is(scalar(@HTTP_REQUESTS), 0, 'Idle auto-standby sends 0 HTTP requests when Telnet connected');

    # 10f. Disabling telnet_enabled falls back to HTTP even if socket exists
    @HTTP_REQUESTS = ();
    $MOCK_PREFS{telnet_enabled} = 0;
    my $t_http = Plugins::MarantzHTTP::Plugin::_sendCommand('192.168.1.100', '8080', 'MSDIRECT', 'Sound Mode', 1);
    is($t_http, 'http', '_sendCommand uses HTTP when telnet_enabled=0');
    is($read_nonblock->($avr_sock), '', 'Nothing written to Telnet socket when telnet_enabled=0');
    is($HTTP_REQUESTS[0], 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?MSDIRECT', 'HTTP fallback URL is properly formatted');

    # 10g. Broken Telnet socket mid-write automatically falls back to HTTP without dropping command
    @HTTP_REQUESTS = ();
    $MOCK_PREFS{telnet_enabled} = 1;
    close($avr_sock); # Force EPIPE on next syswrite
    $z1_client->volume(51);
    my $vol_req_fail = Mock::Request->new(client => $z1_client, cmd => ['mixer', 'volume'], str => 'mixer volume 51');
    Plugins::MarantzHTTP::Plugin::volumeCallback($vol_req_fail);
    is(scalar(@HTTP_REQUESTS), 1, 'Broken Telnet socket automatically falls back to HTTP for volumeCallback');
    is($HTTP_REQUESTS[0], 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?MV51', 'Fallback HTTP URL carries exact MV51 command');
    is(Plugins::MarantzHTTP::Plugin::getTelnetStatus(1), 'reconnecting', 'Telnet status transitions to reconnecting after write error');

    Plugins::MarantzHTTP::Plugin::_setTelnetTestConnection(1, undef);
}


# --------------------------------------------------------------------------
# 11. Bidirectional Mute Sync & Real-LMS Volume Regression Guards
# --------------------------------------------------------------------------
{
    is_deeply_hash(Plugins::MarantzHTTP::Plugin::parseTelnetLine('MUON'),
        { zone => 'MV', mute => 1 }, 'MUON parses Main Zone mute=1');
    is_deeply_hash(Plugins::MarantzHTTP::Plugin::parseTelnetLine('MUOFF'),
        { zone => 'MV', mute => 0 }, 'MUOFF parses Main Zone mute=0');
    is_deeply_hash(Plugins::MarantzHTTP::Plugin::parseTelnetLine('Z2MUON'),
        { zone => 'Z2', mute => 1 }, 'Z2MUON parses Zone 2 mute=1');
    is_deeply_hash(Plugins::MarantzHTTP::Plugin::parseTelnetLine('Z2MUOFF'),
        { zone => 'Z2', mute => 0 }, 'Z2MUOFF parses Zone 2 mute=0');

    is(Plugins::MarantzHTTP::Plugin::_extractMuteFromXml('<item><Mute><value>on</value></Mute></item>', 'MV'),
        1, 'XML <Mute><value>on</value></Mute> extracts 1');
    is(Plugins::MarantzHTTP::Plugin::_extractMuteFromXml('<item><Mute><value>off</value></Mute></item>', 'MV'),
        0, 'XML <Mute><value>off</value></Mute> extracts 0');
    is(Plugins::MarantzHTTP::Plugin::_extractMuteFromXml('<item><Zone2Mute><value>ON</value></Zone2Mute></item>', 'Z2'),
        1, 'XML <Zone2Mute><value>ON</value></Zone2Mute> extracts 1 for Z2');

    %MOCK_CLIENT_PREFS = ();
    my $z1_client = Mock::Client->new(id => 'aa:bb:cc:dd:ee:31', name => 'MuteMain', vol => 42);
    my $z2_client = Mock::Client->new(id => 'aa:bb:cc:dd:ee:32', name => 'MuteZ2',   vol => 25);
    $z1_client->set_mute_state(0);
    $z2_client->set_mute_state(0);
    @MOCK_CLIENTS = ($z1_client, $z2_client);
    %MOCK_PREFS = (
        ip             => '192.168.1.100',
        port           => '8080',
        sync_volume    => 1,
        telnet_enabled => 0,
        mac_z1         => 'aa:bb:cc:dd:ee:31',
        mac_z2         => 'aa:bb:cc:dd:ee:32',
    );

    # Regression: polling unmuted AVR must NEVER call $client->mute() or zero LMS volume
    Plugins::MarantzHTTP::Plugin::_handleMarantzXmlResponse(
        1, '<item><ZonePower><value>ON</value></ZonePower><MasterVolume><value>-38.0</value></MasterVolume><Mute><value>off</value></Mute></item>', 'MV', $z1_client
    );
    is($z1_client->volume(), 42, 'Unmuted XML poll preserves LMS volume 42 without calling $client->mute()');
    is($z1_client->get_mute_state(), 0, 'Unmuted XML poll keeps LMS mute state 0');

    # Subsequent LMS slider drag immediately sends MV55 to AVR (not suppressed by loop guard)
    @HTTP_REQUESTS = ();
    $z1_client->volume(55);
    Plugins::MarantzHTTP::Plugin::volumeCallback(Mock::Request->new(
        client => $z1_client, cmd => ['mixer', 'volume'], str => 'mixer volume 55'
    ));
    is($HTTP_REQUESTS[0], 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?MV55',
        'LMS slider move to 55 after XML poll sends MV55 to AVR');

    # LMS -> AVR via HTTP
    @HTTP_REQUESTS = ();
    $z1_client->set_mute_state(1);
    Plugins::MarantzHTTP::Plugin::mutingCallback(Mock::Request->new(
        client => $z1_client, cmd => ['mixer', 'muting'], str => 'mixer muting 1', params => { _newvalue => 1 }
    ));
    is($HTTP_REQUESTS[0], 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?MUON',
        'mutingCallback sends MUON via HTTP for Main Zone');

    # Toggle without explicit 0/1 parameter reads updated server pref
    @HTTP_REQUESTS = ();
    $z1_client->set_mute_state(0);
    Plugins::MarantzHTTP::Plugin::mutingCallback(Mock::Request->new(
        client => $z1_client, cmd => ['mixer', 'muting'], str => 'mixer muting toggle', params => { _newvalue => 'toggle' }
    ));
    is($HTTP_REQUESTS[0], 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?MUOFF',
        'mutingCallback toggle reads updated server mute pref and sends MUOFF');

    @HTTP_REQUESTS = ();
    $z2_client->set_mute_state(0);
    Plugins::MarantzHTTP::Plugin::mutingCallback(Mock::Request->new(
        client => $z2_client, cmd => ['mixer', 'muting'], str => 'mixer muting 0', params => { _newvalue => 0 }
    ));
    is($HTTP_REQUESTS[0], 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?Z2MUOFF',
        'mutingCallback sends Z2MUOFF via HTTP for Zone 2');

    # LMS -> AVR via Telnet + 0.8s in-flight echo guard
    require Socket;
    require Fcntl;
    socketpair(my $avr_sock, my $plugin_sock, Socket::AF_UNIX(), Socket::SOCK_STREAM(), Socket::PF_UNSPEC())
        or die "socketpair failed: $!";
    for my $s ($avr_sock, $plugin_sock) {
        my $fl = fcntl($s, Fcntl::F_GETFL(), 0);
        fcntl($s, Fcntl::F_SETFL(), $fl | Fcntl::O_NONBLOCK()) if defined $fl;
    }
    $MOCK_PREFS{telnet_enabled} = 1;
    Plugins::MarantzHTTP::Plugin::_setTelnetTestConnection(1, $plugin_sock, '192.168.1.100', 23);

    @HTTP_REQUESTS = ();
    $z1_client->set_mute_state(1);
    $z1_client->volume(-55);
    Plugins::MarantzHTTP::Plugin::mutingCallback(Mock::Request->new(
        client => $z1_client, cmd => ['mixer', 'muting'], str => 'mixer muting 1', params => { _newvalue => 1 }
    ));
    my $buf = '';
    sysread($avr_sock, $buf, 1024);
    is($buf, "MUON\r", 'mutingCallback dispatches MUON\r over Telnet');
    is(scalar(@HTTP_REQUESTS), 0, 'mutingCallback emits 0 HTTP requests while Telnet connected');

    # In-flight stale Telnet MUOFF echo within 0.8s is ignored
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $z1_client, { mute => 0 }, 'telnet');
    is($z1_client->get_mute_state(), 1, 'In-flight Telnet MUOFF echo does not unmute LMS within 0.8s');

    # While AVR & LMS are both muted, XML poll with MasterVolume must NOT unmute LMS
    $MOCK_PREFS{telnet_enabled} = 0;
    Plugins::MarantzHTTP::Plugin::_setTelnetTestConnection(1, undef);
    Plugins::MarantzHTTP::Plugin::_handleMarantzXmlResponse(
        1, '<item><ZonePower><value>ON</value></ZonePower><MasterVolume><value>-25.0</value></MasterVolume><Mute><value>on</value></Mute></item>', 'MV', $z1_client
    );
    is($z1_client->get_mute_state(), 1, 'Muted XML poll keeps LMS muted without fighting mixer volume');
    is($z1_client->volume(), -55, 'Muted XML poll does not overwrite negated muted volume');

    # AVR -> LMS via HTTP XML unmutes LMS & loop guard blocks echo back
    @HTTP_REQUESTS = ();
    Plugins::MarantzHTTP::Plugin::_handleMarantzXmlResponse(
        1, '<item><ZonePower><value>ON</value></ZonePower><MasterVolume><value>-25.0</value></MasterVolume><Mute><value>off</value></Mute></item>', 'MV', $z1_client
    );
    is($z1_client->get_mute_state(), 0, 'HTTP XML <Mute>off</Mute> unmutes LMS client');
    is($z1_client->volume(), 55, 'Unmuting restores positive LMS volume 55');

    Plugins::MarantzHTTP::Plugin::mutingCallback(Mock::Request->new(
        client => $z1_client, cmd => ['mixer', 'muting'], str => 'mixer muting 0', params => { _newvalue => 0 }
    ));
    is(scalar(@HTTP_REQUESTS), 0, 'Mute loop guard prevents echoing Marantz-synced mute back to AVR');

    # Negative volume on muted LMS client does not send MV00
    @HTTP_REQUESTS = ();
    $z1_client->volume(-55);
    Plugins::MarantzHTTP::Plugin::volumeCallback(Mock::Request->new(
        client => $z1_client, cmd => ['mixer', 'volume'], str => 'mixer volume -55'
    ));
    is(scalar(@HTTP_REQUESTS), 0, 'Negative LMS volume (muted state) does not send MV00 to AVR');
}

# ============================================================================
# 9. Per-Receiver & Per-Zone Max Volume Limit
# ============================================================================
{
    Plugins::MarantzHTTP::Plugin::shutdownPlugin();
    %MOCK_PREFS = ();
    %MOCK_CLIENT_PREFS = ();
    @TIMERS_SCHEDULED = ();
    @HTTP_REQUESTS = ();
    my $r1_z1 = Mock::Client->new(id => 'aa:bb:cc:dd:ee:71', name => 'R1Main', vol => 30);
    my $r1_z2 = Mock::Client->new(id => 'aa:bb:cc:dd:ee:72', name => 'R1Zone2', vol => 25);
    my $r2_z1 = Mock::Client->new(id => 'aa:bb:cc:dd:ee:73', name => 'R2Main', vol => 35);
    @MOCK_CLIENTS = ($r1_z1, $r1_z2, $r2_z1);

    $MOCK_PREFS{ip}               = '192.168.1.100';
    $MOCK_PREFS{port}             = '8080';
    $MOCK_PREFS{sync_volume}      = 1;
    $MOCK_PREFS{mac_z1}           = 'aa:bb:cc:dd:ee:71';
    $MOCK_PREFS{mac_z2}           = 'aa:bb:cc:dd:ee:72';
    $MOCK_PREFS{max_volume_z1}    = 65;
    $MOCK_PREFS{max_volume_z2}    = 50;
    $MOCK_PREFS{r2_enabled}       = 1;
    $MOCK_PREFS{r2_ip}            = '192.168.1.101';
    $MOCK_PREFS{r2_port}          = '8080';
    $MOCK_PREFS{r2_sync_volume}   = 1;
    $MOCK_PREFS{r2_mac_z1}        = 'aa:bb:cc:dd:ee:73';
    $MOCK_PREFS{r2_max_volume_z1} = 70;

    my %ck = map { $_ => 1 } Plugins::MarantzHTTP::Plugin::_allChangePrefKeys();
    for my $k (qw(max_volume_z1 max_volume_z2 r2_max_volume_z1 r2_max_volume_z2)) {
        ok($ck{$k}, "_allChangePrefKeys includes $k");
    }

    # R1 Z1 clamped to 65
    @HTTP_REQUESTS = ();
    @TIMERS_SCHEDULED = ();
    $r1_z1->volume(82);
    Plugins::MarantzHTTP::Plugin::volumeCallback(Mock::Request->new(
        client => $r1_z1, cmd => ['mixer', 'volume'], str => 'mixer volume 82'
    ));
    is($HTTP_REQUESTS[0], 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?MV65', 'R1 Z1 volumeCallback clamps 82 -> MV65');
    is($r1_z1->volume(), 65, 'R1 Z1 LMS volume snapped back to max 65');

    # Expire the 1.5s sync unlock timer, keeping the 3s echo guard active at 65
    for my $t (@TIMERS_SCHEDULED) {
        $t->{sub}->() if $t->{active};
    }

    # Echo guard still suppresses redundant AVR call when already at 65, while snapping slider back
    @HTTP_REQUESTS = ();
    $r1_z1->volume(84);
    Plugins::MarantzHTTP::Plugin::volumeCallback(Mock::Request->new(
        client => $r1_z1, cmd => ['mixer', 'volume'], str => 'mixer volume 84'
    ));
    is(scalar(@HTTP_REQUESTS), 0, 'Echo guard suppresses duplicate MV65 to AVR when already synced at max');
    is($r1_z1->volume(), 65, 'Slider still snapped back to 65 even when AVR call suppressed');

    # R1 Z2 clamped to 50 independently
    @HTTP_REQUESTS = ();
    $r1_z2->volume(75);
    Plugins::MarantzHTTP::Plugin::volumeCallback(Mock::Request->new(
        client => $r1_z2, cmd => ['mixer', 'volume'], str => 'mixer volume 75'
    ));
    is($HTTP_REQUESTS[0], 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?Z250', 'R1 Z2 volumeCallback clamps 75 -> Z250');
    is($r1_z2->volume(), 50, 'R1 Z2 LMS volume snapped back to max 50');

    # R2 Z1 clamped to 70 independently
    @HTTP_REQUESTS = ();
    $r2_z1->volume(88);
    Plugins::MarantzHTTP::Plugin::volumeCallback(Mock::Request->new(
        client => $r2_z1, cmd => ['mixer', 'volume'], str => 'mixer volume 88'
    ));
    is($HTTP_REQUESTS[0], 'http://192.168.1.101:8080/goform/formiPhoneAppDirect.xml?MV70', 'R2 Z1 volumeCallback clamps 88 -> MV70');
    is($r2_z1->volume(), 70, 'R2 Z1 LMS volume snapped back to max 70');

    # Power-on initial volume clamped to zone max_volume (ensure receiver starts from STANDBY)
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $r1_z1, { power => 'STANDBY' }, 'http');
    $MOCK_PREFS{set_volume_on_power_z1} = 1;
    $MOCK_PREFS{power_volume_z1}        = 75;
    $MOCK_PREFS{max_volume_z1}          = 60;
    $MOCK_PREFS{power_on_z1}            = 1;
    $MOCK_PREFS{source_z1}              = 'SISAT/CBL';
    @TIMERS_SCHEDULED = ();
    @HTTP_REQUESTS    = ();
    Plugins::MarantzHTTP::Plugin::ensurePowerAndSource($r1_z1, 1, 'MV', 'Max Volume Power-On Test');
    @HTTP_REQUESTS = ();
    for my $t (@TIMERS_SCHEDULED) {
        $t->{sub}->() if $t->{active};
    }
    ok(scalar(grep { $_ eq 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?MV60' } @HTTP_REQUESTS) == 1,
        'Power-on volume 75 is clamped to max_volume_z1 (MV60)');
    ok(scalar(grep { $_ eq 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?MV75' } @HTTP_REQUESTS) == 0,
        'Unclamped MV75 is not sent when max_volume_z1=60');
}


# --------------------------------------------------------------------------
# 13. v2.4.0: Version Sync, Telnet Smart/Quick Ignore, Startup Delay & Quick Select
# --------------------------------------------------------------------------
{
    ok($Plugins::MarantzHTTP::Plugin::VERSION =~ /^\d+\.\d+\.\d+$/, 'Plugin VERSION uses valid semver (' . $Plugins::MarantzHTTP::Plugin::VERSION . ')');

    open my $ix_fh, '<', "$plugin_root/MarantzHTTP/install.xml" or die "Cannot open install.xml: $!";
    local $/;
    my $ix_content = <$ix_fh>;
    close $ix_fh;
    my ($install_ver) = ($ix_content =~ m{<version>([^<]+)</version>});
    is($install_ver, $Plugins::MarantzHTTP::Plugin::VERSION, 'install.xml version matches Plugin.pm VERSION (' . $Plugins::MarantzHTTP::Plugin::VERSION . ')');

    is(Plugins::MarantzHTTP::Plugin::parseTelnetLine('MSSMART1'), undef, 'MSSMART1 ignored in MV surround parser');
    is(Plugins::MarantzHTTP::Plugin::parseTelnetLine('MSQUICK3'), undef, 'MSQUICK3 ignored in MV surround parser');

    my %ck2 = map { $_ => 1 } Plugins::MarantzHTTP::Plugin::_allChangePrefKeys();
    for my $k (qw(
        quick_select_z1 quick_select_z2 r2_quick_select_z1 r2_quick_select_z2
        startup_delay_z1 startup_delay_z2 r2_startup_delay_z1 r2_startup_delay_z2
    )) {
        ok($ck2{$k}, "_allChangePrefKeys includes $k");
    }

    my $r1_z1 = Mock::Client->new(id => 'aa:bb:cc:dd:ee:81', name => 'R1MainQS', vol => 30);
    my $r1_z2 = Mock::Client->new(id => 'aa:bb:cc:dd:ee:82', name => 'R1Zone2QS', vol => 25);
    my $r2_z1 = Mock::Client->new(id => 'aa:bb:cc:dd:ee:83', name => 'R2MainQS', vol => 35);
    @MOCK_CLIENTS = ($r1_z1, $r1_z2, $r2_z1);

    %MOCK_PREFS = (
        ip                       => '192.168.1.100',
        port                     => '8080',
        sync_volume              => 1,
        telnet_enabled           => 0,
        mac_z1                   => 'aa:bb:cc:dd:ee:81',
        mac_z2                   => 'aa:bb:cc:dd:ee:82',
        power_on_z1              => 1,
        source_z1                => 'SISAT/CBL',
        quick_select_z1          => '',
        startup_delay_z1         => '4.0',
        set_sound_mode_on_power_z1  => 1,
        sound_mode_z1            => 'MSSTEREO',
        set_room_preset_on_power_z1 => 1,
        room_preset_z1           => 'SPPR 2',
        set_volume_on_power_z1   => 1,
        power_volume_z1          => 48,
        max_volume_z1            => 80,
        power_on_z2              => 1,
        source_z2                => 'Z2NET',
        quick_select_z2          => 'Z2QUICK1',
        startup_delay_z2         => '2.5',
        r2_enabled               => 1,
        r2_ip                    => '192.168.1.101',
        r2_port                  => '8080',
        r2_sync_volume           => 1,
        r2_mac_z1                => 'aa:bb:cc:dd:ee:83',
        r2_power_on_z1           => 1,
        r2_source_z1             => 'SIMPLAY',
        r2_quick_select_z1       => 'MSSMART1',
        r2_startup_delay_z1      => '3.0',
    );

    is(Plugins::MarantzHTTP::Plugin::_getZoneStartupDelay(1, 'MV'), 4,   '_getZoneStartupDelay parses 4.0');
    is(Plugins::MarantzHTTP::Plugin::_getZoneStartupDelay(1, 'Z2'), 2.5, '_getZoneStartupDelay parses 2.5');
    $MOCK_PREFS{startup_delay_z2} = '25';
    is(Plugins::MarantzHTTP::Plugin::_getZoneStartupDelay(1, 'Z2'), 15,  '_getZoneStartupDelay clamps >15 to 15');
    $MOCK_PREFS{startup_delay_z2} = '2,5';
    is(Plugins::MarantzHTTP::Plugin::_getZoneStartupDelay(1, 'Z2'), 2.5, '_getZoneStartupDelay normalizes comma 2,5 -> 2.5');
    $MOCK_PREFS{startup_delay_z2} = 'bad';
    is(Plugins::MarantzHTTP::Plugin::_getZoneStartupDelay(1, 'Z2'), 1.2, '_getZoneStartupDelay falls back invalid -> 1.2');
    $MOCK_PREFS{startup_delay_z2} = '2.5';

    # Custom startup_delay=4.0 schedules source +4.0s, sound mode +4.3s, room preset +4.6s, volume +4.9s, source retry +6.0s
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $r1_z1, { power => 'STANDBY' }, 'http');
    Plugins::MarantzHTTP::Plugin::_resetTestPowerDebounce();
    @TIMERS_SCHEDULED = ();
    @HTTP_REQUESTS    = ();
    my $t0 = time();
    Plugins::MarantzHTTP::Plugin::ensurePowerAndSource($r1_z1, 1, 'MV', 'Startup Delay Test');
    is($HTTP_REQUESTS[0], 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?ZMON', 'Immediate Power ON ZMON dispatched');

    my @active_timers = grep { $_->{active} } @TIMERS_SCHEDULED;
    is(scalar(@active_timers), 5, 'Custom startup_delay=4.0 scheduled 5 zone startup timers (src, src_retry, sm, rp, vol)');
    my @offsets = map { sprintf("%.1f", $_->{when} - $t0) } @active_timers;
    # Verify expected exact timing ordering relative to $t0 (allowing 1s boundary tick if time() rolled)
    my $dt_sm_src  = sprintf("%.1f", $active_timers[2]{when} - $active_timers[0]{when});
    my $dt_rp_src  = sprintf("%.1f", $active_timers[3]{when} - $active_timers[0]{when});
    my $dt_vol_src = sprintf("%.1f", $active_timers[4]{when} - $active_timers[0]{when});
    my $dt_ret_src = sprintf("%.1f", $active_timers[1]{when} - $active_timers[0]{when});
    ok(($active_timers[0]{when} - $t0) >= 3.5 && ($active_timers[0]{when} - $t0) <= 5.0, 'First startup timer scheduled ~4.0s after trigger');
    is($dt_ret_src, '2.0', 'Source retry scheduled +2.0s after custom startup_delay');
    is($dt_sm_src,  '0.3', 'Sound mode scheduled +0.3s after custom startup_delay');
    is($dt_rp_src,  '0.6', 'Room preset scheduled +0.6s after custom startup_delay');
    is($dt_vol_src, '0.9', 'Initial volume scheduled +0.9s after custom startup_delay');

    @HTTP_REQUESTS = ();
    for my $t (@active_timers) { $t->{sub}->(); }
    is(scalar(grep { $_ eq 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?MSSTEREO' } @HTTP_REQUESTS), 1, 'Delayed MSSTEREO executed');
    is(scalar(grep { $_ eq 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?SPPR%202' } @HTTP_REQUESTS),   1, 'Delayed SPPR 2 executed');
    is(scalar(grep { $_ eq 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?MV48' } @HTTP_REQUESTS),     1, 'Delayed MV48 executed');

    # Grace period dynamically expands for high startup_delay
    $MOCK_PREFS{startup_delay_z1} = '10';
    ok(Plugins::MarantzHTTP::Plugin::_getZoneFailSafeGraceSec(1, 'MV') >= 22, 'Fail-safe grace scales up >=22s when startup_delay=10s');
    $MOCK_PREFS{startup_delay_z1} = '1.2';
    is(Plugins::MarantzHTTP::Plugin::_getZoneFailSafeGraceSec(1, 'MV'), 15, 'Fail-safe grace stays 15s for default startup_delay=1.2s');

    # Smart Select on R1 MV from STANDBY sends MSSMART2 instead of SISAT/CBL
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $r1_z1, { power => 'STANDBY' }, 'http');
    $MOCK_PREFS{quick_select_z1}            = 'MSSMART2';
    $MOCK_PREFS{set_sound_mode_on_power_z1} = 0;
    $MOCK_PREFS{set_room_preset_on_power_z1}= 0;
    $MOCK_PREFS{set_volume_on_power_z1}     = 0;
    @TIMERS_SCHEDULED = ();
    @HTTP_REQUESTS    = ();
    Plugins::MarantzHTTP::Plugin::_resetTestPowerDebounce('1:MV');
    Plugins::MarantzHTTP::Plugin::ensurePowerAndSource($r1_z1, 1, 'MV', 'Smart Select Wake Test');
    is($HTTP_REQUESTS[0], 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?ZMON', 'Smart Select wake sends ZMON first');
    @HTTP_REQUESTS = ();
    for my $t (@TIMERS_SCHEDULED) { $t->{sub}->() if $t->{active}; }
    is(scalar(grep { $_ eq 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?MSSMART2' } @HTTP_REQUESTS), 1,
        'Smart Select MSSMART2 dispatched once on wake');
    is(scalar(grep { $_ eq 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?SISAT/CBL' } @HTTP_REQUESTS), 0,
        'Manual SISAT/CBL suppressed when Smart Select MSSMART2 is active');

    # Quick Select when AVR already ON dispatches immediately
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $r1_z1, { power => 'ON', input => 'TV' }, 'http');
    $MOCK_PREFS{quick_select_z1} = 'MSQUICK3';
    Plugins::MarantzHTTP::Plugin::_resetTestPowerDebounce('1:MV');
    @HTTP_REQUESTS = ();
    @TIMERS_SCHEDULED = ();
    Plugins::MarantzHTTP::Plugin::ensurePowerAndSource($r1_z1, 1, 'MV', 'Quick Select Already-ON Test');
    is($HTTP_REQUESTS[1], 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?MSQUICK3',
        'Quick Select MSQUICK3 dispatched immediately when AVR already ON');
    is(scalar(grep { $_->{active} } @TIMERS_SCHEDULED), 0, 'Quick Select already ON schedules no redundant source retry timer');

    # Zone 2 Quick Select (Z2QUICK1) and Receiver 2 Smart Select (MSSMART1)
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'Z2', $r1_z2, { power => 'STANDBY' }, 'http');
    @TIMERS_SCHEDULED = ();
    @HTTP_REQUESTS    = ();
    Plugins::MarantzHTTP::Plugin::ensurePowerAndSource($r1_z2, 1, 'Z2', 'Z2 Quick Select Test');
    @HTTP_REQUESTS = ();
    for my $t (@TIMERS_SCHEDULED) { $t->{sub}->() if $t->{active}; }
    is(scalar(grep { $_ eq 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?Z2QUICK1' } @HTTP_REQUESTS), 1,
        'Zone 2 Quick Select Z2QUICK1 dispatched');

    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(2, 'MV', $r2_z1, { power => 'STANDBY' }, 'http');
    @TIMERS_SCHEDULED = ();
    @HTTP_REQUESTS    = ();
    Plugins::MarantzHTTP::Plugin::ensurePowerAndSource($r2_z1, 2, 'MV', 'R2 Smart Select Test');
    @HTTP_REQUESTS = ();
    for my $t (@TIMERS_SCHEDULED) { $t->{sub}->() if $t->{active}; }
    is(scalar(grep { $_ eq 'http://192.168.1.101:8080/goform/formiPhoneAppDirect.xml?MSSMART1' } @HTTP_REQUESTS), 1,
        'Receiver 2 Smart Select MSSMART1 dispatched to R2 IP');
}


# --------------------------------------------------------------------------
# 14. v2.5.1 Bugfixes: loadtracks/loadalbum, source aliases, max_volume clamp, XML entities
# --------------------------------------------------------------------------
{
    Plugins::MarantzHTTP::Plugin::shutdownPlugin();
    %MOCK_PREFS = (
        ip             => '192.168.1.100',
        port           => '8080',
        sync_volume    => 1,
        telnet_enabled => 0,
        mac_z1         => 'aa:bb:cc:dd:ee:91',
        power_on_z1    => 1,
        source_z1      => 'SIHEOS',
        max_volume_z1  => 62,
        custom_names   => 'NET=Lyrion Stream; MEDIAPLAYER=Kodi',
    );
    my $c91 = Mock::Client->new(id => 'aa:bb:cc:dd:ee:91', name => 'V251Test', vol => 30);
    $c91->{playing} = 0;
    @MOCK_CLIENTS = ($c91);

    # loadtracks and loadalbum wake stopped player
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $c91, { power => 'STANDBY' }, 'http');
    Plugins::MarantzHTTP::Plugin::_resetTestPowerDebounce('1:MV');
    @HTTP_REQUESTS = ();
    Plugins::MarantzHTTP::Plugin::playTriggerCallback(Mock::Request->new(
        client => $c91, cmd => ['playlist', 'loadtracks'], str => 'playlist loadtracks album_id:12'
    ));
    is($HTTP_REQUESTS[0], 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?ZMON',
        'playlist loadtracks wakes AVR from stopped state');

    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $c91, { power => 'STANDBY' }, 'http');
    Plugins::MarantzHTTP::Plugin::_resetTestPowerDebounce('1:MV');
    @HTTP_REQUESTS = ();
    Plugins::MarantzHTTP::Plugin::playTriggerCallback(Mock::Request->new(
        client => $c91, cmd => ['playlist', 'loadalbum'], str => 'playlist loadalbum genre:*'
    ));
    is($HTTP_REQUESTS[0], 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?ZMON',
        'playlist loadalbum wakes AVR from stopped state');

    # Source matching: GAME must NOT match GAME2; AUX1 must NOT match AUX10
    is(Plugins::MarantzHTTP::Plugin::_isSourceMatch('SIGAME', 'GAME2'), 0, 'SIGAME does not false-match GAME2');
    is(Plugins::MarantzHTTP::Plugin::_isSourceMatch('SIAUX1', 'AUX10'), 0, 'SIAUX1 does not false-match AUX10');
    is(Plugins::MarantzHTTP::Plugin::_isSourceMatch('SIGAME', 'GAME1'), 1, 'SIGAME matches GAME1 alias');

    # Custom input names share HEOS/MPLAY aliases
    is(Plugins::MarantzHTTP::Plugin::getCustomInputLabel(1, 'SIHEOS', 'HEOS'), 'Lyrion Stream',
        'custom_names NET=Lyrion Stream resolves for SIHEOS');
    is(Plugins::MarantzHTTP::Plugin::getCustomInputLabel(1, 'SIMPLAY', 'MPLAY'), 'Kodi',
        'custom_names MEDIAPLAYER=Kodi resolves for SIMPLAY');

    # Hardware AVR volume above max_volume is clamped when synced to LMS
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $c91, { power => 'ON', volume => 78 }, 'http');
    is($c91->volume(), 62, 'AVR volume 78 above max_volume_z1=62 is clamped to 62 on LMS');

    # XML entity decoding & self-closing tag safety
    my $xml = '<item><Mute/><ModelName><value>Marantz &amp; Co &quot;Cinema 50&quot;</value></ModelName><FriendlyName>AT&amp;T Living</FriendlyName></item>';
    is(Plugins::MarantzHTTP::Plugin::_extractXmlTagValue($xml, 'Mute'), undef, 'Self-closing <Mute/> returns undef without swallowing');
    is(Plugins::MarantzHTTP::Plugin::_extractXmlTagValue($xml, 'ModelName'), 'Marantz & Co "Cinema 50"', 'XML entities decoded inside <value>');
    is(Plugins::MarantzHTTP::Plugin::_extractXmlTagValue($xml, 'FriendlyName'), 'AT&T Living', 'XML entities decoded in plain element');
}

# --------------------------------------------------------------------------
# 15. Auto-fetch custom input names: XML / Telnet parsers & safe merge
# --------------------------------------------------------------------------
{
    is(Plugins::MarantzHTTP::Plugin::canonicalCustomSourceKey('SAT/CBL'),      'CBL/SAT', 'canonical key SAT/CBL -> CBL/SAT');
    is(Plugins::MarantzHTTP::Plugin::canonicalCustomSourceKey('MEDIA PLAYER'), 'MPLAY',   'canonical key MEDIA PLAYER -> MPLAY');
    is(Plugins::MarantzHTTP::Plugin::canonicalCustomSourceKey('BLURAY'),       'BD',      'canonical key BLURAY -> BD');
    is(Plugins::MarantzHTTP::Plugin::canonicalCustomSourceKey('USB/IPOD'),     'USB',     'canonical key USB/IPOD -> USB');

    my $app_xml = q{<?xml version="1.0" encoding="utf-8"?>
<rx>
  <cmd id="1">
    <function><name>SAT/CBL</name><rename>Ziggo &amp; Co</rename></function>
    <function><name>BD</name><rename>Blu-ray</rename></function>
    <function><name>GAME</name><rename>PS5</rename></function>
    <function><name>AUX1</name><rename>Switch; Slot=1</rename></function>
    <function><name>CD</name><rename>Platenspeler</rename></function>
  </cmd>
  <cmd id="2">
    <function><name>CD</name><use>0</use></function>
    <function><name>GAME</name><use>1</use></function>
  </cmd>
</rx>};
    my $app_entries = Plugins::MarantzHTTP::Plugin::parseAppCommandRenameXml($app_xml);
    is(scalar(@$app_entries), 5, 'parseAppCommandRenameXml extracts all 5 entries');
    my %app_map = map { $_->{key} => $_ } @$app_entries;
    is($app_map{'CBL/SAT'}{name},    'Ziggo & Co',      'AppCommand decodes XML entities');
    is($app_map{'CBL/SAT'}{renamed}, 1,                 'AppCommand marks Ziggo & Co as renamed');
    is($app_map{'BD'}{renamed},      0,                 'AppCommand skips unchanged Blu-ray default');
    is($app_map{'AUX1'}{name},       'Switch, Slot:1', 'AppCommand sanitizes ; and = delimiters');
    is($app_map{'CD'}{deleted},      1,                 'AppCommand marks GetDeletedSource use=0 as deleted');
    is($app_map{'CD'}{renamed},      0,                 'Deleted CD source is excluded from renamed');

    my $mz_xml = q{<item>
      <InputFuncList><value>SAT/CBL</value><value>DVD</value><value>GAME</value></InputFuncList>
      <RenameSource><value>Lyrion Box</value><value>DVD</value><value>Xbox</value></RenameSource>
      <SourceDelete><value>USE</value><value>USE</value><value>DEL</value></SourceDelete>
    </item>};
    my $mz_entries = Plugins::MarantzHTTP::Plugin::parseMainZoneRenameXml($mz_xml);
    is(scalar(@$mz_entries), 3, 'parseMainZoneRenameXml extracts 3 legacy inputs');
    is($mz_entries->[0]{key},     'CBL/SAT',    'Legacy MainZone maps SAT/CBL to CBL/SAT');
    is($mz_entries->[0]{name},    'Lyrion Box', 'Legacy MainZone keeps custom name');
    is($mz_entries->[0]{renamed}, 1,            'Legacy MainZone marks Lyrion Box renamed');
    is($mz_entries->[1]{renamed}, 0,            'Legacy MainZone skips default DVD');
    is($mz_entries->[2]{deleted}, 1,            'Legacy MainZone respects SourceDelete DEL');

    my $ssfun_entries = Plugins::MarantzHTTP::Plugin::parseTelnetSsfunLines([
        'SSFUNSAT/CBL KPN TV',
        'SSFUNBD  Blu-ray',
        'SSFUNTV OLED TV',
        'SSFUNMPLAY Apple TV',
        'SSFUNEND',
    ]);
    is(scalar(@$ssfun_entries), 4, 'parseTelnetSsfunLines parses 4 entries and ignores SSFUNEND');
    my %sf_map = map { $_->{key} => $_ } @$ssfun_entries;
    is($sf_map{'CBL/SAT'}{name},  'KPN TV',   'SSFUN parses SAT/CBL');
    is($sf_map{'BD'}{renamed},    0,          'SSFUN skips factory default Blu-ray');
    is($sf_map{'TV'}{name},       'OLED TV',  'SSFUN parses TV');
    is($sf_map{'MPLAY'}{name},    'Apple TV', 'SSFUN parses MPLAY');

    my $merged = Plugins::MarantzHTTP::Plugin::mergeCustomInputNames(
        'SAT/CBL=Oude Naam; MSSMART1=Filmavond',
        $app_entries
    );
    is($merged, 'CBL/SAT=Ziggo & Co; MSSMART1=Filmavond; GAME=PS5; AUX1=Switch, Slot:1',
        'mergeCustomInputNames updates matching alias without duplicate, keeps MSSMART1, appends new renamed inputs');

}

# --------------------------------------------------------------------------
# 16. SSDP / UPnP Network Discovery Parsing, Filtering & Async Probing
# --------------------------------------------------------------------------
{
    my $pkt1 = join("\r\n",
        'HTTP/1.1 200 OK',
        'CACHE-CONTROL: max-age=1800',
        'LOCATION: http://192.168.1.50:60006/upnp/desc/aios_device/aios_device.xml',
        'SERVER: Linux UPnP/1.0 Denon-Heos/1.0',
        'ST: urn:schemas-upnp-org:device:MediaRenderer:1',
        'USN: uuid:12345678-aaaa-bbbb-cccc-000678123456::urn:schemas-upnp-org:device:MediaRenderer:1',
        '', ''
    );
    my $p1 = Plugins::MarantzHTTP::Plugin::parseSsdpResponse($pkt1, '192.168.1.50');
    ok($p1 && $p1->{ip} eq '192.168.1.50', 'parseSsdpResponse extracts IP from HEOS SSDP response');
    is($p1->{ssdp_port}, '60006', 'parseSsdpResponse extracts port 60006 from LOCATION');
    is($p1->{st}, 'urn:schemas-upnp-org:device:MediaRenderer:1', 'parseSsdpResponse extracts ST header');

    my $pkt_legacy = "HTTP/1.1 200 OK\r\nLocation: http://192.168.1.75:80/description.xml\r\nServer: KnOS/3.2 UPnP/1.0\r\n\r\n";
    my $p2 = Plugins::MarantzHTTP::Plugin::parseSsdpResponse($pkt_legacy, '192.168.1.75');
    is($p2->{ip}, '192.168.1.75', 'parseSsdpResponse handles case-insensitive Location header');
    is($p2->{ssdp_port}, '80', 'parseSsdpResponse extracts legacy port 80');

    is(Plugins::MarantzHTTP::Plugin::parseSsdpResponse('invalid', ''), undef, 'parseSsdpResponse rejects invalid packet');

    my $desc_xml = '<root><device><friendlyName>Living Room</friendlyName><manufacturer>Marantz</manufacturer><modelName>CINEMA 50</modelName><modelNumber>CINEMA 50</modelNumber></device></root>';
    my $desc = Plugins::MarantzHTTP::Plugin::parseUpnpDeviceDescriptionXml($desc_xml);
    is($desc->{manufacturer}, 'Marantz', 'parseUpnpDeviceDescriptionXml extracts manufacturer');
    is($desc->{model_name}, 'CINEMA 50', 'parseUpnpDeviceDescriptionXml extracts modelName');
    is($desc->{brand}, 'marantz', 'parseUpnpDeviceDescriptionXml detects marantz brand');

    is(Plugins::MarantzHTTP::Plugin::isDenonMarantzCandidate({ manufacturer => 'Sonos, Inc.', model_name => 'Sonos One' }), 0,
        'isDenonMarantzCandidate filters out Sonos');
    is(Plugins::MarantzHTTP::Plugin::isDenonMarantzCandidate({ manufacturer => 'Sound United', model_name => 'AVR-X3800H' }), 1,
        'isDenonMarantzCandidate accepts Denon AVR-X3800H');
    is(Plugins::MarantzHTTP::Plugin::isDenonMarantzCandidate({ manufacturer => 'Unknown', goform_verified => 1 }), 1,
        'isDenonMarantzCandidate accepts goform_verified receiver');

    my $built = Plugins::MarantzHTTP::Plugin::buildSsdpDiscoveryList([
        { ip => '192.168.1.50', ssdp_port => '60006', brand => 'marantz', model_name => 'CINEMA 50', friendly_name => 'Living Room' },
        { ip => '192.168.1.50', ssdp_port => '8080', control_port => '8080', goform_verified => 1, brand => 'marantz', model => 'CINEMA 50', friendly_name => 'Living Room', power => 'ON' },
        { ip => '192.168.1.99', ssdp_port => '1400', manufacturer => 'Sonos, Inc.', model_name => 'Beam' },
        { ip => '192.168.1.60', ssdp_port => '80', control_port => '80', goform_verified => 1, brand => 'denon', model => 'AVR-X2200W', power => 'STANDBY' },
    ]);
    is(scalar(@$built), 2, 'buildSsdpDiscoveryList deduplicates by IP and excludes non-Denon/Marantz devices');
    is($built->[0]{ip}, '192.168.1.60', 'buildSsdpDiscoveryList sorts denon before marantz when both verified');
    is($built->[0]{port}, '80', 'buildSsdpDiscoveryList preserves verified port 80');
    is($built->[1]{port}, '8080', 'buildSsdpDiscoveryList prefers goform_verified port 8080 over 60006');
    is($built->[1]{power}, 'ON', 'buildSsdpDiscoveryList keeps power state');

    # End-to-end mock_packets discovery test with SimpleAsyncHTTP responses
    @Slim::Networking::SimpleAsyncHTTP::MOCK_HTTP_RESPONSES = (
        { ok => 1, body => '<root><device><friendlyName>Cinema Room</friendlyName><manufacturer>Marantz</manufacturer><modelName>SR6015</modelName></device></root>' },
        { ok => 1, body => '<item><ZonePower><value>ON</value></ZonePower><ModelName><value>Marantz SR6015</value></ModelName><BrandCode><value>1</value></BrandCode></item>' },
    );
    my ($disc_list, $disc_meta);
    Plugins::MarantzHTTP::Plugin::discoverReceiversAsync(sub {
        ($disc_list, $disc_meta) = @_;
    }, {
        mock_packets => [
            { raw => $pkt1, peer_ip => '192.168.1.50' },
        ],
    });
    is(scalar(@$disc_list), 1, 'discoverReceiversAsync discovers 1 receiver from mock SSDP + HTTP probe');
    is($disc_list->[0]{ip}, '192.168.1.50', 'discoverReceiversAsync returns receiver IP');
    is($disc_list->[0]{port}, '8080', 'discoverReceiversAsync resolves control port 8080 even when SSDP LOCATION was 60006');
    is($disc_list->[0]{brand}, 'marantz', 'discoverReceiversAsync resolves brand marantz');
    is($disc_list->[0]{goform_verified}, 1, 'discoverReceiversAsync marks receiver goform_verified');

    # M-SEARCH wire format CRLF verification
    my $msearch = Plugins::MarantzHTTP::Plugin::_buildSsdpSearchRequest('urn:schemas-denon-com:device:ACT-Denon:1', 2);
    ok($msearch =~ /\r\n\r\n\z/, '_buildSsdpSearchRequest ends with strict CRLFCRLF');
    my $msearch_no_crlf = $msearch;
    $msearch_no_crlf =~ s/\r\n//g;
    ok($msearch_no_crlf !~ /[\r\n]/, '_buildSsdpSearchRequest contains zero bare LF or CR characters');
    ok($msearch =~ /^M-SEARCH \* HTTP\/1\.1\r\nHOST: 239\.255\.255\.250:1900\r\nMAN: "ssdp:discover"\r\nMX: 2\r\nST: urn:schemas-denon-com:device:ACT-Denon:1\r\n\r\n\z/,
        '_buildSsdpSearchRequest produces valid SSDP request bytes');

    # XML entity decoding & expanded non-AVR filter
    my $dm_desc = Plugins::MarantzHTTP::Plugin::parseUpnpDeviceDescriptionXml(
        '<root><device><manufacturer>D&amp;M Holdings</manufacturer><modelName>AVR-X3800H</modelName></device></root>'
    );
    is($dm_desc->{manufacturer}, 'D&M Holdings', 'parseUpnpDeviceDescriptionXml decodes &amp; in manufacturer');
    is(Plugins::MarantzHTTP::Plugin::isDenonMarantzCandidate($dm_desc), 1, 'isDenonMarantzCandidate accepts D&M Holdings');
    is(Plugins::MarantzHTTP::Plugin::_isClearlyOtherManufacturer({ manufacturer => 'Synology Inc.', model_name => 'DS920+' }), 1,
        '_isClearlyOtherManufacturer filters Synology NAS');

    # Multi-subnet target derivation (VLAN hint, player IPs, Docker bridge deprioritization)
    my $targets = Plugins::MarantzHTTP::Plugin::_collectDiscoveryTargets({
        ip_hints   => ['192.168.20.93', '127.0.0.1'],
        saved_ips  => ['192.168.20.93'],
        player_ips => ['192.168.10.40'],
        client_ip  => '192.168.1.50',
        server_ips => ['172.17.0.2', '192.168.1.10'],
        max_subnets => 3,
    });
    is(join(',', @{ $targets->{direct_ips} }), '192.168.20.93', '_collectDiscoveryTargets keeps valid direct IP and skips loopback');
    is(join(',', @{ $targets->{subnets} }), '192.168.20,192.168.10,192.168.1',
        '_collectDiscoveryTargets prioritizes VLAN hint and player subnet before Docker bridge');

    my $docker_targets = Plugins::MarantzHTTP::Plugin::_collectDiscoveryTargets({
        client_ip  => '192.168.20.15',
        server_ips => ['172.17.0.2', '127.0.0.1', '169.254.1.2'],
    });
    is(join(',', @{ $docker_targets->{subnets} }), '192.168.20,172.17.0',
        '_collectDiscoveryTargets puts browser client LAN subnet ahead of Docker 172.17.0.x');

    # Subnet HTTP fallback path when SSDP returns 0 packets
    @Slim::Networking::SimpleAsyncHTTP::MOCK_HTTP_RESPONSES = (
        { ok => 0, err => '404 Not Found' },
        { ok => 1, body => '<item><ZonePower><value>STANDBY</value></ZonePower><ModelName><value>AVR-X3800H</value></ModelName><BrandCode><value>0</value></BrandCode></item>' },
    );
    my ($sub_list, $sub_meta);
    Plugins::MarantzHTTP::Plugin::discoverReceiversAsync(sub {
        ($sub_list, $sub_meta) = @_;
    }, {
        mock_packets      => [],
        ip_hint           => '192.168.20.93',
        mock_subnet_hosts => [{ ip => '192.168.20.93', port => '8080' }],
    });
    is(scalar(@$sub_list), 1, 'discoverReceiversAsync falls back to subnet HTTP probe when SSDP gets 0 packets');
    is($sub_list->[0]{ip}, '192.168.20.93', 'Subnet fallback finds cross-VLAN 192.168.20.93 via full XML fallback');
    is($sub_list->[0]{brand}, 'denon', 'Subnet fallback identifies Denon brand from BrandCode 0');
    is($sub_meta->{method}, 'subnet', 'Subnet fallback reports method=subnet');
}

# --------------------------------------------------------------------------
# 17. Hidden Source Filtering & Extended Control Snapshot State
# --------------------------------------------------------------------------
{
    Plugins::MarantzHTTP::Plugin::shutdownPlugin();
    %MOCK_PREFS = (ip => '192.168.1.100', port => '8080', hidden_sources => 'DVD; AUX1; PHONO');
    my $hmap = Plugins::MarantzHTTP::Plugin::parseHiddenSourceKeys('DVD; AUX1; SAT/CBL');
    is($hmap->{DVD}, 'DVD', 'parseHiddenSourceKeys normalizes DVD');
    is($hmap->{SATCBL}, 'CBL/SAT', 'parseHiddenSourceKeys canonicalizes SAT/CBL');

    is(Plugins::MarantzHTTP::Plugin::isSourceHiddenForReceiver(1, 'SIDVD'), 1,
        'isSourceHiddenForReceiver matches SIDVD against DVD');
    is(Plugins::MarantzHTTP::Plugin::isSourceHiddenForReceiver(1, 'SIAUX1'), 1,
        'isSourceHiddenForReceiver matches SIAUX1 against AUX1');
    is(Plugins::MarantzHTTP::Plugin::isSourceHiddenForReceiver(1, 'SITV'), 0,
        'isSourceHiddenForReceiver keeps visible SITV');

    my $raw_list = [
        { value => 'SISAT/CBL', name => 'CBL/SAT' },
        { value => 'SIDVD',     name => 'DVD' },
        { value => 'SIAUX1',    name => 'AUX 1' },
        { value => 'SITV',      name => 'TV Audio' },
    ];
    my $vis = Plugins::MarantzHTTP::Plugin::filterVisibleSources(1, $raw_list, '');
    is(join(',', map { $_->{value} } @$vis), 'SISAT/CBL,SITV',
        'filterVisibleSources strips hidden DVD and AUX1 sources');

    my $vis_keep = Plugins::MarantzHTTP::Plugin::filterVisibleSources(1, $raw_list, 'SIDVD');
    is(join(',', map { $_->{value} } @$vis_keep), 'SISAT/CBL,SIDVD,SITV',
        'filterVisibleSources keeps currently configured source even when listed as hidden');

    my $merged_hidden = Plugins::MarantzHTTP::Plugin::mergeHiddenSourceKeys('AUX2; DVD', [
        { key => 'DVD',   norm => 'DVD',   deleted => 0 },
        { key => 'PHONO', norm => 'PHONO', deleted => 1 },
        { key => 'GAME',  norm => 'GAME',  deleted => 1 },
    ]);
    is($merged_hidden, 'AUX2; PHONO; GAME',
        'mergeHiddenSourceKeys drops reactivated DVD, keeps manual AUX2, appends deleted PHONO and GAME');

    # Telnet extended state updates for active button highlighting
    Plugins::MarantzHTTP::Plugin::_handleTelnetLine(1, 'PSDYNVOL LIT');
    Plugins::MarantzHTTP::Plugin::_handleTelnetLine(1, 'DIM DAR');
    Plugins::MarantzHTTP::Plugin::_handleTelnetLine(1, 'ECOAUTO');
    Plugins::MarantzHTTP::Plugin::_handleTelnetLine(1, 'SLP030');
    Plugins::MarantzHTTP::Plugin::_handleTelnetLine(1, 'PSDIRAC 2');
    Plugins::MarantzHTTP::Plugin::_handleTelnetLine(1, 'MSSMART1');

    my $snap = Plugins::MarantzHTTP::Plugin::getControlSnapshot(1, 'MV');
    is($snap->{dynvol},       'LIT',       'Telnet PSDYNVOL LIT updates snapshot dynvol');
    is($snap->{dimmer},       'DAR',       'Telnet DIM DAR updates snapshot dimmer');
    is($snap->{eco},          'AUTO',      'Telnet ECOAUTO updates snapshot eco');
    is($snap->{sleep},        '30',        'Telnet SLP030 updates snapshot sleep');
    is($snap->{room_preset},  'PSDIRAC 2', 'Telnet PSDIRAC 2 updates snapshot room_preset');
    is($snap->{quick_select}, 'MSSMART1',  'Telnet MSSMART1 updates snapshot quick_select');
    Plugins::MarantzHTTP::Plugin::_handleMarantzXmlResponse(
        1,
        '<item><ZonePower><value>ON</value></ZonePower><InputFuncList><value>TV</value><value>DVD</value><value>AUX1</value><value>PHONO</value></InputFuncList><RenameSource><value>OLED</value><value>DVD</value><value>AUX1</value><value>PHONO</value></RenameSource><SourceDelete><value>USE</value><value>DEL</value><value>DEL</value><value>USE</value></SourceDelete></item>',
        'MV'
    );
    is($MOCK_PREFS{hidden_sources}, 'DVD; AUX1',
        '_handleMarantzXmlResponse auto-syncs SourceDelete DEL entries into hidden_sources pref');
}

print "1..$test_num\n";

exit($failures ? 1 : 0);
