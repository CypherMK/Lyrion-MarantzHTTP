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
our @MOCK_CLIENTS;
our @TIMERS_SCHEDULED;
our @TIMERS_KILLED;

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
    }, $cls;
}
sub client           { $_[0]->{client} }
sub getRequestString { $_[0]->{str} }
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
sub playlistLength     { scalar(@{ $_[0]->{queue} }) }
sub playlistChangeTime { $_[0]->{change_time} }
sub song_at            { my ($self, $idx) = @_; return $self->{queue}[$idx || 0]; }
sub execute {
    my ($self, $cmd) = @_;
    if ($cmd && ref($cmd) eq 'ARRAY' && $cmd->[0] && $cmd->[0] eq 'mixer' && ($cmd->[1] || '') eq 'volume' && defined $cmd->[2]) {
        $self->{vol} = $cmd->[2];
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

print "1..$test_num\n";
exit($failures ? 1 : 0);
