use strict;
use warnings;
use Cwd qw(abs_path);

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
our %MOCK_SERVER_PREFS;
our %MOCK_CLIENT_PREFS;
our @MOCK_CLIENTS;
our @HTTP_REQUESTS;
our %DISPATCH_TABLE;

BEGIN {
    $INC{'Slim/Plugin/Base.pm'} = __FILE__;
    package Slim::Plugin::Base;
    sub initPlugin {}

    $INC{'Slim/Control/Queries.pm'} = __FILE__;
    package Slim::Control::Queries;
    sub statusQuery {
        my $request = shift;
        my $client  = $request->client();
        return unless $client;
        my $dvc = $main::MOCK_CLIENT_PREFS{$client->id}{digitalVolumeControl};
        my $has_dig = $client->hasDigitalOut();
        if (defined($dvc) && defined($has_dig)) {
            my $use_vc = ($dvc || !$has_dig) ? 1 : 0;
            $request->addResult('digital_volume_control', $dvc + 0);
            $request->addResult('use_volume_control', $use_vc);
        }
    }

    $INC{'Slim/Control/Request.pm'} = __FILE__;
    package Slim::Control::Request;
    sub subscribe {}
    sub unsubscribe {}
    sub executeRequest { return undef; }
    sub addDispatch {
        my ($cmd_ref, $data_ref) = @_;
        my $key  = join(':', grep { $_ !~ /^_/ } @$cmd_ref);
        my $prev = $main::DISPATCH_TABLE{$key} ? $main::DISPATCH_TABLE{$key}[3] : undef;
        $main::DISPATCH_TABLE{$key} = $data_ref;
        return $prev;
    }

    $INC{'Slim/Utils/Log.pm'} = __FILE__;
    package Slim::Utils::Log;
    use Exporter 'import';
    our @EXPORT = qw(logger);
    sub logger { return bless {}, 'Mock::Logger'; }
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
    sub preferences {
        my $ns = shift || '';
        return bless { ns => $ns }, 'Mock::Prefs';
    }
    package Mock::Prefs;
    sub init {
        my ($self, $defs) = @_;
        return unless ($self->{ns} || '') eq 'plugin.marantzhttp';
        for my $k (keys %$defs) {
            $main::MOCK_PREFS{$k} = $defs->{$k} unless exists $main::MOCK_PREFS{$k};
        }
    }
    sub get {
        my ($self, $k) = @_;
        return ($self->{ns} || '') eq 'server' ? $main::MOCK_SERVER_PREFS{$k} : $main::MOCK_PREFS{$k};
    }
    sub set {
        my ($self, $k, $v) = @_;
        if (($self->{ns} || '') eq 'server') {
            $main::MOCK_SERVER_PREFS{$k} = $v;
        } else {
            $main::MOCK_PREFS{$k} = $v;
        }
    }
    sub setChange {}
    sub client {
        my ($self, $client) = @_;
        my $id = $client ? $client->id() : '';
        return bless { ns => $self->{ns}, id => $id }, 'Mock::ClientPrefs';
    }
    package Mock::ClientPrefs;
    sub get {
        my ($self, $k) = @_;
        return $main::MOCK_CLIENT_PREFS{$self->{id}}{$k};
    }
    sub set {
        my ($self, $k, $v) = @_;
        $main::MOCK_CLIENT_PREFS{$self->{id}}{$k} = $v;
    }

    $INC{'Slim/Utils/Timers.pm'} = __FILE__;
    package Slim::Utils::Timers;
    our @SCHEDULED;
    sub setTimer {
        my ($obj, $when, $sub) = @_;
        push @SCHEDULED, { obj => $obj, when => $when, sub => $sub, active => 1 };
    }
    sub killTimers {
        my ($obj, $sub) = @_;
        for my $t (@SCHEDULED) {
            $t->{active} = 0 if $t->{active} && $t->{sub} == $sub;
        }
    }

    $INC{'Slim/Player/Client.pm'} = __FILE__;
    package Slim::Player::Client;
    sub clients { return @main::MOCK_CLIENTS; }

    $INC{'Slim/Networking/SimpleAsyncHTTP.pm'} = __FILE__;
    package Slim::Networking::SimpleAsyncHTTP;
    sub new {
        my ($cls, $cb, $ecb, $opts) = @_;
        return bless { cb => $cb, ecb => $ecb, opts => $opts }, $cls;
    }
    sub get {
        my ($self, $url) = @_;
        push @main::HTTP_REQUESTS, $url;
        return 1;
    }

    $INC{'Slim/Web/Settings.pm'} = __FILE__;
    package Slim::Web::Settings;
    sub new { bless {}, shift }
    sub name {}
    sub page {}
    sub handler {}

    $INC{'Slim/Web/Pages.pm'} = __FILE__;
    package Slim::Web::Pages;
    sub addPageFunction {}
    sub addPageLinks {}

    $INC{'Slim/Control/Jive.pm'} = __FILE__;
    package Slim::Control::Jive;
    sub registerPluginMenu {}

    $INC{'Slim/Utils/Strings.pm'} = __FILE__;
    package Slim::Utils::Strings;
    use Exporter 'import';
    our @EXPORT_OK = qw(string);
    sub string { return shift; }
}

package Mock::Request;
sub new {
    my ($cls, %args) = @_;
    return bless {
        client  => $args{client},
        cmd     => $args{cmd} || ['status'],
        params  => $args{params} || {},
        results => {},
        query   => $args{query} ? 1 : 0,
    }, $cls;
}
sub client    { $_[0]->{client} }
sub getParam  { my ($self, $k) = @_; return $self->{params}{$k}; }
sub addResult { my ($self, $k, $v) = @_; $self->{results}{$k} = $v; }
sub getResult { my ($self, $k) = @_; return $self->{results}{$k}; }
sub isQuery   { $_[0]->{query} }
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
        id             => $args{id},
        name           => $args{name} || 'Player',
        vol            => $args{vol} // 35,
        power          => $args{power} // 1,
        hasDigitalOut  => $args{hasDigitalOut} // 1,
        commands       => [],
    }, $cls;
}
sub id            { $_[0]->{id} }
sub macAddress    { $_[0]->{id} }
sub name          { $_[0]->{name} }
sub power         { my ($self, $v) = @_; $self->{power} = $v if defined $v; return $self->{power}; }
sub hasDigitalOut { my ($self, $v) = @_; $self->{hasDigitalOut} = $v if defined $v; return $self->{hasDigitalOut}; }
sub isPlaying     { 0 }
sub isPaused      { 0 }
sub isStopped     { 1 }
sub volume        { my ($self, $v) = @_; $self->{vol} = $v if defined $v; return $self->{vol}; }
sub execute {
    my ($self, $cmd) = @_;
    push @{ $self->{commands} }, $cmd;
    if ($cmd && ref($cmd) eq 'ARRAY' && $cmd->[0] eq 'mixer' && ($cmd->[1] || '') eq 'volume' && defined $cmd->[2]) {
        $self->{vol} = $cmd->[2];
    }
    return 1;
}

package main;

# Pre-register LMS core status handler before Plugin.pm initPlugin
$DISPATCH_TABLE{'status'} = [1, 1, 1, \&Slim::Control::Queries::statusQuery];

require "$plugin_root/MarantzHTTP/Plugin.pm";
$INC{'Plugins/MarantzHTTP/Plugin.pm'} = "$plugin_root/MarantzHTTP/Plugin.pm";
require "$plugin_root/MarantzHTTP/Settings.pm";
$INC{'Plugins/MarantzHTTP/Settings.pm'} = "$plugin_root/MarantzHTTP/Settings.pm";

sub run_status_query {
    my $client = shift;
    my $req = Mock::Request->new(client => $client, cmd => ['status'], query => 1);
    my $fn  = $DISPATCH_TABLE{'status'}[3];
    $fn->($req);
    return $req;
}

# ==========================================================================
# 1. Status hook forces use_volume_control=1 ONLY for bound Fixed-100% players
# ==========================================================================
{
    my $bound_fixed = Mock::Client->new(id => 'aa:bb:cc:dd:ee:01', name => 'LivingRoomSL', vol => 42, hasDigitalOut => 1);
    my $bound_var   = Mock::Client->new(id => 'aa:bb:cc:dd:ee:02', name => 'Zone2Var',     vol => 30, hasDigitalOut => 1);
    my $unbound_fix = Mock::Client->new(id => 'aa:bb:cc:dd:ee:03', name => 'KitchenFix',   vol => 100, hasDigitalOut => 1);
    my $r2_fixed    = Mock::Client->new(id => 'aa:bb:cc:dd:ee:04', name => 'OfficeR2',     vol => 35, hasDigitalOut => 1);
    @MOCK_CLIENTS = ($bound_fixed, $bound_var, $unbound_fix, $r2_fixed);

    $MOCK_CLIENT_PREFS{'aa:bb:cc:dd:ee:01'}{digitalVolumeControl} = 0; # Fixed 100%
    $MOCK_CLIENT_PREFS{'aa:bb:cc:dd:ee:02'}{digitalVolumeControl} = 1; # Variable
    $MOCK_CLIENT_PREFS{'aa:bb:cc:dd:ee:03'}{digitalVolumeControl} = 0; # Fixed 100%, unbound
    $MOCK_CLIENT_PREFS{'aa:bb:cc:dd:ee:04'}{digitalVolumeControl} = 0; # Fixed 100%, Receiver 2

    %MOCK_PREFS = (
        ip                      => '192.168.1.93',
        port                    => '8080',
        sync_volume             => 1,
        force_volume_control    => 1,
        mac_z1                  => 'aa:bb:cc:dd:ee:01',
        mac_z2                  => 'aa:bb:cc:dd:ee:02',
        r2_enabled              => 1,
        r2_ip                   => '192.168.1.94',
        r2_port                 => '8080',
        r2_sync_volume          => 1,
        r2_force_volume_control => 1,
        r2_mac_z1               => 'aa:bb:cc:dd:ee:04',
    );

    Plugins::MarantzHTTP::Plugin->initPlugin();

    my $r_bf = run_status_query($bound_fixed);
    is($r_bf->getResult('use_volume_control'), 1,
        'Bound Fixed-100% player receives use_volume_control=1 when sync_volume=1 & force_volume_control=1');
    is($bound_fixed->hasDigitalOut(), 1,
        'Player hasDigitalOut() remains untouched (1) so LMS Player Audio settings remain visible');

    my $r_bv = run_status_query($bound_var);
    is($r_bv->getResult('use_volume_control'), 1,
        'Bound Variable player continues to receive use_volume_control=1');

    my $r_uf = run_status_query($unbound_fix);
    is($r_uf->getResult('use_volume_control'), 0,
        'Unbound Fixed-100% player stays use_volume_control=0');

    my $r_r2 = run_status_query($r2_fixed);
    is($r_r2->getResult('use_volume_control'), 1,
        'Receiver 2 bound Fixed-100% player receives use_volume_control=1');

    # Disable sync_volume on R1 -> bound_fixed must revert to 0
    $MOCK_PREFS{sync_volume} = 0;
    my $r_nosync = run_status_query($bound_fixed);
    is($r_nosync->getResult('use_volume_control'), 0,
        'Bound Fixed-100% player reverts to use_volume_control=0 when sync_volume=0');

    # Re-enable sync_volume, disable force_volume_control -> bound_fixed must revert to 0
    $MOCK_PREFS{sync_volume}          = 1;
    $MOCK_PREFS{force_volume_control} = 0;
    my $r_noforce = run_status_query($bound_fixed);
    is($r_noforce->getResult('use_volume_control'), 0,
        'Bound Fixed-100% player reverts to use_volume_control=0 when force_volume_control=0');

    # Unchecked checkbox saved by LMS Slim::Web::Settings sets pref to undef -> must still revert to 0
    $MOCK_PREFS{force_volume_control} = undef;
    my $r_undef_force = run_status_query($bound_fixed);
    is($r_undef_force->getResult('use_volume_control'), 0,
        'Bound Fixed-100% player reverts to use_volume_control=0 when force_volume_control=undef');

    # Restore and verify shutdownPlugin restores original status dispatch
    $MOCK_PREFS{force_volume_control} = 1;
    Plugins::MarantzHTTP::Plugin::shutdownPlugin();
    is($DISPATCH_TABLE{'status'}[3], \&Slim::Control::Queries::statusQuery,
        'shutdownPlugin restores original Slim::Control::Queries::statusQuery dispatch');
    my $r_after_shut = run_status_query($bound_fixed);
    is($r_after_shut->getResult('use_volume_control'), 0,
        'After shutdownPlugin, Fixed-100% player returns native LMS use_volume_control=0');
}

# ==========================================================================
# 2. Spurious 100% spike guard for Fixed-100% players
# ==========================================================================
{
    @HTTP_REQUESTS = ();
    my $fixed_p = Mock::Client->new(id => 'aa:bb:cc:dd:ee:11', name => 'WiiMFixed', vol => 44, hasDigitalOut => 1, power => 1);
    my $var_p   = Mock::Client->new(id => 'aa:bb:cc:dd:ee:12', name => 'Zone2Var',  vol => 95, hasDigitalOut => 1, power => 1);
    @MOCK_CLIENTS = ($fixed_p, $var_p);

    $MOCK_CLIENT_PREFS{'aa:bb:cc:dd:ee:11'}{digitalVolumeControl} = 0;
    $MOCK_CLIENT_PREFS{'aa:bb:cc:dd:ee:12'}{digitalVolumeControl} = 1;

    %MOCK_PREFS = (
        ip                    => '192.168.1.93',
        port                  => '8080',
        sync_volume           => 1,
        force_volume_control  => 1,
        telnet_enabled        => 0,
        mac_z1                => 'aa:bb:cc:dd:ee:11',
        max_volume_z1         => 80,
        set_volume_on_power_z1 => 1,
        power_volume_z1       => 40,
        mac_z2                => 'aa:bb:cc:dd:ee:12',
        max_volume_z2         => 98,
    );

    Plugins::MarantzHTTP::Plugin->initPlugin();

    # Seed AVR reported volume state at 44 via XML status handler
    Plugins::MarantzHTTP::Plugin::_handleMarantzXmlResponse(
        1, '<item><ZonePower><value>ON</value></ZonePower><MasterVolume><value>-36.0</value></MasterVolume><Mute><value>off</value></Mute></item>', 'MV', $fixed_p
    );

    # Simulate player firmware spiking mixer volume to 100 on Fixed-100% player
    @HTTP_REQUESTS = ();
    $fixed_p->volume(100);
    my $spike_req = Mock::Request->new(
        client => $fixed_p,
        cmd    => ['mixer', 'volume'],
        params => { _newvalue => '100' },
    );
    Plugins::MarantzHTTP::Plugin::volumeCallback($spike_req);

    is(scalar(@HTTP_REQUESTS), 0,
        'volumeCallback suppresses spurious 100% spike from Fixed-100% player (zero AVR HTTP commands sent)');
    is($fixed_p->volume(), 44,
        'volumeCallback restores Fixed-100% LMS slider back to AVR volume (44)');

    # Flush sync unlock timer so subsequent user action is not suppressed by loop guard
    my @pending_timers = @Slim::Utils::Timers::SCHEDULED;
    @Slim::Utils::Timers::SCHEDULED = ();
    for my $t (@pending_timers) {
        if ($t->{active} && ref($t->{sub}) eq 'CODE') {
            $t->{active} = 0;
            $t->{sub}->();
        }
    }

    # Simulate client reconnect with volume=100
    @HTTP_REQUESTS = ();
    $fixed_p->volume(100);
    my $reconn_req = Mock::Request->new(
        client => $fixed_p,
        cmd    => ['client', 'reconnect'],
    );
    Plugins::MarantzHTTP::Plugin::clientLifecycleCallback($reconn_req);
    is(scalar(@HTTP_REQUESTS), 0,
        'clientLifecycleCallback reconnect arms guard without sending MV98 to AVR');
    is($fixed_p->volume(), 44,
        'clientLifecycleCallback reconnect resyncs Fixed-100% LMS slider back to AVR volume (44)');

    # Flush sync unlock timer before testing normal user slider adjustment
    my @pending_timers2 = @Slim::Utils::Timers::SCHEDULED;
    @Slim::Utils::Timers::SCHEDULED = ();
    for my $t (@pending_timers2) {
        if ($t->{active} && ref($t->{sub}) eq 'CODE') {
            $t->{active} = 0;
            $t->{sub}->();
        }
    }

    # Normal user volume change (e.g. 52) on Fixed-100% player still controls AVR
    @HTTP_REQUESTS = ();
    $fixed_p->volume(52);
    my $user_req = Mock::Request->new(
        client => $fixed_p,
        cmd    => ['mixer', 'volume'],
        params => { _newvalue => '52' },
    );
    Plugins::MarantzHTTP::Plugin::volumeCallback($user_req);
    ok(scalar(@HTTP_REQUESTS) == 1 && $HTTP_REQUESTS[0] =~ /MV52/,
        'Normal user volume adjustment (52) on Fixed-100% player still sends MV52 to AVR');

    # Variable-volume player sending 100 still works as before (clamped to max_volume=98)
    @HTTP_REQUESTS = ();
    $var_p->volume(100);
    my $var_req = Mock::Request->new(
        client => $var_p,
        cmd    => ['mixer', 'volume'],
        params => { _newvalue => '100' },
    );
    Plugins::MarantzHTTP::Plugin::volumeCallback($var_req);
    ok(scalar(@HTTP_REQUESTS) == 1 && $HTTP_REQUESTS[0] =~ /Z298/,
        'Variable-volume player is unaffected by fixed-output 100% guard');

    Plugins::MarantzHTTP::Plugin::shutdownPlugin();
}

# ==========================================================================
# 3. Settings, Backup/Restore, UI Template, and Strings checks
# ==========================================================================
{
    my %pnames = map { $_ => 1 } Plugins::MarantzHTTP::Settings::_buildPrefNames();
    ok($pnames{force_volume_control},      'Settings::_buildPrefNames includes force_volume_control');
    ok($pnames{r2_force_volume_control},   'Settings::_buildPrefNames includes r2_force_volume_control');
    ok($pnames{power_off_on_standby_z1},   'Settings::_buildPrefNames includes power_off_on_standby_z1');
    ok($pnames{r2_power_off_on_standby_z2},'Settings::_buildPrefNames includes r2_power_off_on_standby_z2');
    ok(Plugins::MarantzHTTP::Settings::_isBoolPrefKey('force_volume_control'),
        'Settings::_isBoolPrefKey recognizes force_volume_control');
    ok(Plugins::MarantzHTTP::Settings::_isBoolPrefKey('r2_force_volume_control'),
        'Settings::_isBoolPrefKey recognizes r2_force_volume_control');
    ok(Plugins::MarantzHTTP::Settings::_isBoolPrefKey('power_off_on_standby_z1'),
        'Settings::_isBoolPrefKey recognizes power_off_on_standby_z1');
    ok(Plugins::MarantzHTTP::Settings::_isBoolPrefKey('r2_power_off_on_standby_z2'),
        'Settings::_isBoolPrefKey recognizes r2_power_off_on_standby_z2');

    # Unchecked checkbox submitted via Settings::handler normalizes missing pref to '0' (not undef)
    my $save_params = { saveSettings => 1, pref_ip => '192.168.1.93' };
    Plugins::MarantzHTTP::Settings->handler(undef, $save_params, sub {});
    is($save_params->{pref_force_volume_control}, '0',
        'Settings::handler normalizes unchecked pref_force_volume_control to 0 on saveSettings');
    is($save_params->{pref_r2_force_volume_control}, '0',
        'Settings::handler normalizes unchecked pref_r2_force_volume_control to 0 on saveSettings');

    open(my $fh_html, '<', "$plugin_root/MarantzHTTP/HTML/EN/plugins/MarantzHTTP/settings/basic.html")
        or die "Cannot open basic.html: $!";
    my $html = do { local $/; <$fh_html> };
    close($fh_html);
    ok($html =~ /force_volume_control/ && $html =~ /PLUGIN_MARANTZHTTP_FORCE_VOLUME_CONTROL/,
        'basic.html renders force_volume_control checkbox and label');
    ok($html =~ /power_off_on_standby/ && $html =~ /PLUGIN_MARANTZHTTP_POWER_OFF_ON_STANDBY_LABEL/,
        'basic.html renders power_off_on_standby checkbox and label');

    open(my $fh_str, '<', "$plugin_root/MarantzHTTP/strings.txt")
        or die "Cannot open strings.txt: $!";
    my $strings = do { local $/; <$fh_str> };
    close($fh_str);
    ok($strings =~ /PLUGIN_MARANTZHTTP_FORCE_VOLUME_CONTROL\b/ && $strings =~ /PLUGIN_MARANTZHTTP_FORCE_VOLUME_CONTROL_DESC\b/,
        'strings.txt defines PLUGIN_MARANTZHTTP_FORCE_VOLUME_CONTROL and DESC');
    ok($strings =~ /PLUGIN_MARANTZHTTP_POWER_OFF_ON_STANDBY_LABEL\b/ && $strings =~ /PLUGIN_MARANTZHTTP_POWER_OFF_ON_STANDBY_DESC\b/,
        'strings.txt defines PLUGIN_MARANTZHTTP_POWER_OFF_ON_STANDBY_LABEL and DESC');
}

print "1..$test_num\n";
exit($failures ? 1 : 0);
