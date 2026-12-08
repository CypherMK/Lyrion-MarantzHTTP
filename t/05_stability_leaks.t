use strict;
use warnings;
use Cwd qw(abs_path);
use Scalar::Util ();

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
our %MOCK_CLIENT_PREFS;
our @MOCK_CLIENTS;
our @HTTP_REQUESTS;
our @HTTP_QUEUE;
our @TIMERS_SCHEDULED;
our @TIMERS_KILLED;
our @SELECT_READS;
our @SELECT_REMOVED;
our @PLAYLISTS_EXEC;
our @UNSUBSCRIBED;
our $THROW_NEXT_HTTP_GET = 0;

BEGIN {
    $INC{'Slim/Plugin/Base.pm'} = __FILE__;
    package Slim::Plugin::Base;
    sub initPlugin {}

    $INC{'Slim/Web/Settings.pm'} = __FILE__;
    package Slim::Web::Settings;
    sub new { bless {}, shift }
    sub handler { return {} }

    $INC{'Slim/Web/HTTP.pm'} = __FILE__;
    package Slim::Web::HTTP;
    sub filltemplatefile { return "RENDERED"; }
    sub getWebroot { return '/'; }

    $INC{'Slim/Web/Pages.pm'} = __FILE__;
    package Slim::Web::Pages;
    sub addPageFunction {}
    sub addPageLinks {}

    $INC{'Slim/Control/Request.pm'} = __FILE__;
    package Slim::Control::Request;
    sub subscribe {}
    sub unsubscribe { push @main::UNSUBSCRIBED, $_[0]; }
    sub addDispatch {}
    sub executeRequest {
        my ($client, $cmd) = @_;
        push @main::PLAYLISTS_EXEC, $cmd;
        return Mock::PlaylistsReq->new();
    }

    package Mock::PlaylistsReq;
    sub new { bless {}, shift }
    sub getResultLoop { return []; }

    $INC{'Slim/Control/Jive.pm'} = __FILE__;
    package Slim::Control::Jive;
    sub registerPluginMenu {}

    $INC{'Slim/Player/Client.pm'} = __FILE__;
    package Slim::Player::Client;
    sub clients { return @main::MOCK_CLIENTS; }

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
    sub preferences {
        my $ns = shift || 'plugin.marantzhttp';
        return bless { ns => $ns }, 'Mock::Prefs';
    }
    package Mock::Prefs;
    sub init {}
    sub setChange {}
    sub get {
        my ($self, $k) = @_;
        return $main::MOCK_PREFS{$k};
    }
    sub set {
        my ($self, $k, $v) = @_;
        $main::MOCK_PREFS{$k} = $v;
    }
    sub client {
        my ($self, $client) = @_;
        my $id = $client ? $client->id() : 'default';
        return bless { id => $id }, 'Mock::ClientPrefs';
    }
    package Mock::ClientPrefs;
    sub get { return $main::MOCK_CLIENT_PREFS{$_[0]->{id}}{$_[1]}; }
    sub set { $main::MOCK_CLIENT_PREFS{$_[0]->{id}}{$_[1]} = $_[2]; }

    $INC{'Slim/Utils/Strings.pm'} = __FILE__;
    package Slim::Utils::Strings;
    use Exporter 'import';
    our @EXPORT_OK = qw(string);
    sub string { return $_[0]; }

    $INC{'Slim/Utils/Timers.pm'} = __FILE__;
    package Slim::Utils::Timers;
    sub setTimer {
        my ($obj, $when, $cb) = @_;
        push @main::TIMERS_SCHEDULED, { obj => $obj, when => $when, cb => $cb, active => 1 };
    }
    sub killTimers {
        my ($obj, $cb) = @_;
        push @main::TIMERS_KILLED, ($cb ? Scalar::Util::refaddr($cb) : 0);
        for my $t (@main::TIMERS_SCHEDULED) {
            if ($t->{active} && $t->{cb} && $cb && $t->{cb} == $cb) {
                $t->{active} = 0;
                $t->{cb} = undef;
            }
        }
    }

    $INC{'Slim/Networking/Select.pm'} = __FILE__;
    package Slim::Networking::Select;
    sub addRead    { push @main::SELECT_READS, { sock => $_[0], cb => $_[1] }; }
    sub removeRead {
        my $sock = shift;
        push @main::SELECT_REMOVED, $sock;
        @main::SELECT_READS = grep { $_->{sock} != $sock } @main::SELECT_READS;
    }
    sub addWrite {}
    sub removeWrite {}
    sub addError {}
    sub removeError {}

    $INC{'Slim/Networking/SimpleAsyncHTTP.pm'} = __FILE__;
    package Slim::Networking::SimpleAsyncHTTP;
    sub new {
        my ($cls, $ok_cb, $err_cb, $opts) = @_;
        return bless { ok_cb => $ok_cb, err_cb => $err_cb, opts => $opts }, $cls;
    }
    sub get {
        my ($self, $url) = @_;
        die "Injected transport failure" if $main::THROW_NEXT_HTTP_GET;
        push @main::HTTP_REQUESTS, { method => 'GET', url => $url };
        my $ok_cb  = delete $self->{ok_cb};
        my $err_cb = delete $self->{err_cb};
        my $resp = @main::HTTP_QUEUE ? shift(@main::HTTP_QUEUE) : { ok => 0, error => 'Mock 404' };
        if ($resp->{ok}) {
            $ok_cb->(Mock::HTTPResp->new($resp->{body} // '')) if $ok_cb;
        } else {
            $err_cb->($self, $resp->{error} // 'HTTP error') if $err_cb;
        }
    }
    sub post {
        my ($self, $url, @rest) = @_;
        push @main::HTTP_REQUESTS, { method => 'POST', url => $url };
        my $ok_cb  = delete $self->{ok_cb};
        my $err_cb = delete $self->{err_cb};
        if (@main::HTTP_QUEUE) {
            my $resp = shift @main::HTTP_QUEUE;
            if ($resp->{ok}) {
                $ok_cb->(Mock::HTTPResp->new($resp->{body} // '')) if $ok_cb;
            } else {
                $err_cb->($self, $resp->{error} // 'HTTP error') if $err_cb;
            }
        }
    }
    package Mock::HTTPResp;
    sub new { bless { body => $_[1] }, $_[0] }
    sub content { $_[0]->{body} }
    sub result  { $_[0]->{body} }
}

package Mock::Client;
sub new {
    my ($cls, %a) = @_;
    return bless {
        id       => $a{id}      || 'aa:bb:cc:dd:ee:01',
        name     => $a{name}    || 'MockPlayer',
        vol      => $a{vol}     // 40,
        playing  => $a{playing} // 0,
        paused   => $a{paused}  // 0,
        stopped  => $a{stopped} // 1,
        power    => $a{power}   // 1,
        commands => [],
    }, $cls;
}
sub id         { $_[0]->{id} }
sub macAddress { $_[0]->{id} }
sub name       { $_[0]->{name} }
sub power      { $_[0]->{power} }
sub isPlaying  { $_[0]->{playing} ? 1 : 0 }
sub isPaused   { $_[0]->{paused}  ? 1 : 0 }
sub isStopped  { $_[0]->{stopped} ? 1 : 0 }
sub volume     { my ($s, $v) = @_; $s->{vol} = $v if defined $v; return $s->{vol}; }
sub execute    {
    my ($s, $cmd) = @_;
    push @{ $s->{commands} }, $cmd;
    if ($cmd && ref($cmd) eq 'ARRAY' && $cmd->[0] eq 'mixer' && ($cmd->[1] || '') eq 'volume' && defined($cmd->[2])) {
        $s->{vol} = $cmd->[2];
    }
    return 1;
}

package Mock::Request;
sub new {
    my ($cls, %a) = @_;
    return bless \%a, $cls;
}
sub client        { $_[0]->{client} }
sub getRequestString { $_[0]->{str} || '' }
sub isQuery       { $_[0]->{is_query} ? 1 : 0 }
sub getParam      { $_[0]->{params} ? $_[0]->{params}{$_[1]} : undef }
sub isCommand     {
    my ($self, $specs) = @_;
    my $cmd = $self->{cmd} || [];
    return 0 unless @$cmd;
    if (@$specs == 2) {
        return 0 unless ($cmd->[0] || '') eq ($specs->[0][0] || '');
        my $sub = $cmd->[1] || '';
        return scalar(grep { $_ eq $sub } @{ $specs->[1] }) ? 1 : 0;
    } elsif (@$specs == 1) {
        my $p = $cmd->[0] || '';
        return scalar(grep { $_ eq $p } @{ $specs->[0] }) ? 1 : 0;
    }
    return 0;
}
sub addResult     { $_[0]->{results}{$_[1]} = $_[2]; }
sub setResultLoopHash {
    my ($self, $loop, $idx, $h) = @_;
    $self->{loops}{$loop}[$idx] = $h;
}
sub setStatusDone { $_[0]->{done} = 1; }

package main;
require "$plugin_root/MarantzHTTP/Plugin.pm";
require "$plugin_root/MarantzHTTP/Settings.pm";
require "$plugin_root/MarantzHTTP/Control.pm";

sub reset_state {
    Plugins::MarantzHTTP::Plugin::shutdownPlugin();
    @TIMERS_SCHEDULED     = ();
    @TIMERS_KILLED        = ();
    @HTTP_REQUESTS        = ();
    @HTTP_QUEUE           = ();
    @SELECT_READS         = ();
    @SELECT_REMOVED       = ();
    @UNSUBSCRIBED         = ();
    $THROW_NEXT_HTTP_GET  = 0;
    %MOCK_PREFS           = (
        ip                    => '192.168.1.100',
        port                  => '8080',
        sync_volume           => 1,
        poll_interval         => 2,
        standby_poll_interval => 15,
        mac_z1                => 'aa:bb:cc:dd:ee:01',
        source_z1             => 'SISAT/CBL',
        max_volume_z1         => 98,
        pause_on_off_or_source => 1,
        resume_on_source      => 1,
        power_off_on_idle_z1  => 1,
        idle_timeout_z1       => 10,
    );
    %MOCK_CLIENT_PREFS    = ();
    @MOCK_CLIENTS         = ();
}

# --------------------------------------------------------------------------
# 1. Scalar::Util::weaken leak tests for discovery, probing, timers
# --------------------------------------------------------------------------
{
    reset_state();

    # 1a. _probeSsdpCandidateAsync with multi-location retries leaves no cyclic refs
    @HTTP_QUEUE = (
        { ok => 1, body => '<root></root>' },
        { ok => 0, error => '404' },
        { ok => 0, error => '404' },
    );
    my $weak_cand;
    my $weak_cb;
    {
        my $cand = {
            ip        => '192.168.1.50',
            locations => ['http://192.168.1.50:60006/desc1.xml', 'http://192.168.1.50:60006/desc2.xml'],
            brand     => 'marantz',
        };
        my $cb = sub { my $r = shift; my $x = $cand->{ip}; };
        $weak_cand = $cand;
        $weak_cb   = $cb;
        Scalar::Util::weaken($weak_cand);
        Scalar::Util::weaken($weak_cb);
        Plugins::MarantzHTTP::Plugin::_probeSsdpCandidateAsync($cand, $cb);
    }
    ok(!defined($weak_cb),   '_probeSsdpCandidateAsync releases callback ref (no $try_loc cycle)');
    ok(!defined($weak_cand), '_probeSsdpCandidateAsync releases candidate ref (no $try_loc cycle)');

    # 1b. _probeCandidateMapAsync guard timer & finalizer release refs cleanly
    reset_state();
    @HTTP_QUEUE = ({ ok => 0, error => '404' }, { ok => 0, error => '404' });
    my $weak_map_cb;
    my $weak_map;
    {
        my $cands = { '192.168.1.50' => { ip => '192.168.1.50', server => 'Marantz' } };
        my $done = 0;
        my $cb = sub { $done++; my $z = $cands; };
        $weak_map    = $cands;
        $weak_map_cb = $cb;
        Scalar::Util::weaken($weak_map);
        Scalar::Util::weaken($weak_map_cb);
        Plugins::MarantzHTTP::Plugin::_probeCandidateMapAsync($cands, $cb, 2.0);
        is($done, 1, '_probeCandidateMapAsync invokes callback on completion');
    }
    ok(!defined($weak_map_cb), '_probeCandidateMapAsync releases callback ref (no guard_timer cycle)');
    ok(!defined($weak_map),    '_probeCandidateMapAsync releases candidate map ref (no cycle)');

    # 1c. _scanSubnetsForAvrAsync releases wave closures & callback after completion
    reset_state();
    my $weak_sub_cb;
    {
        my $done = 0;
        my $cb = sub { $done++; };
        $weak_sub_cb = $cb;
        Scalar::Util::weaken($weak_sub_cb);
        Plugins::MarantzHTTP::Plugin::_scanSubnetsForAvrAsync([], $cb, { mock_subnet_hosts => [] });
        is($done, 1, '_scanSubnetsForAvrAsync completes cleanly with empty scan list');
    }
    ok(!defined($weak_sub_cb), '_scanSubnetsForAvrAsync releases callback & wave closure refs');

    # 1d. discoverReceiversAsync mock completion releases callback ref
    reset_state();
    @HTTP_QUEUE = ({ ok => 0, error => '404' });
    my $weak_disc_cb;
    my $disc_done = 0;
    {
        my $cb = sub { $disc_done++; };
        $weak_disc_cb = $cb;
        Scalar::Util::weaken($weak_disc_cb);
        Plugins::MarantzHTTP::Plugin::discoverReceiversAsync($cb, {
            mock_packets => [],
            mock_subnet_hosts => [],
        });
    }
    is($disc_done, 1, 'discoverReceiversAsync invokes callback once');
    ok(!defined($weak_disc_cb), 'discoverReceiversAsync releases callback ref without leaks');

    # 1e. _scheduleZoneTimer prunes itself on execution and frees closure
    reset_state();
    my $weak_zone_cb;
    my $fired = 0;
    {
        my $payload = { marker => 'zone_timer' };
        my $sub = sub { $fired++ if $payload->{marker}; };
        $weak_zone_cb = $sub;
        Scalar::Util::weaken($weak_zone_cb);
        Plugins::MarantzHTTP::Plugin::_scheduleZoneTimer('1:MV', time() + 1, $sub);
    }
    ok(defined($weak_zone_cb), '_scheduleZoneTimer retains closure while pending');
    my $t_entry = $TIMERS_SCHEDULED[-1];
    $t_entry->{cb}->();
    $t_entry->{cb} = undef;
    is($fired, 1, 'Scheduled zone timer executed');
    ok(!defined($weak_zone_cb), '_scheduleZoneTimer self-prunes and frees closure after firing');
}

# --------------------------------------------------------------------------
# 2. Untracked Timer Management & Lifecycle Cleanup
# --------------------------------------------------------------------------
{
    reset_state();
    require Socket;
    require Fcntl;
    socketpair(my $avr_sock, my $plugin_sock, Socket::AF_UNIX(), Socket::SOCK_STREAM(), Socket::PF_UNSPEC())
        or die "socketpair: $!";
    $MOCK_PREFS{telnet_enabled} = 1;
    Plugins::MarantzHTTP::Plugin::_setTelnetTestConnection(1, $plugin_sock, '192.168.1.100', 23);

    # _sendTelnetInitialQueries called twice cancels old batch and _disconnectTelnet cancels remaining
    Plugins::MarantzHTTP::Plugin::_sendTelnetInitialQueries(1);
    my $first_batch_count = scalar(grep { $_->{active} } @TIMERS_SCHEDULED);
    ok($first_batch_count >= 7, '_sendTelnetInitialQueries tracks scheduled init query timers');

    Plugins::MarantzHTTP::Plugin::_sendTelnetInitialQueries(1);
    my $active_after_second = scalar(grep { $_->{active} } @TIMERS_SCHEDULED);
    is($active_after_second, $first_batch_count, 'Second _sendTelnetInitialQueries cancels prior pending batch');

    Plugins::MarantzHTTP::Plugin::_disconnectTelnet(1, 1);
    my $active_after_disc = scalar(grep { $_->{active} } @TIMERS_SCHEDULED);
    is($active_after_disc, 0, '_disconnectTelnet cancels all pending Telnet initial query timers');

    # Debounced follow-up refresh timer in dispatchControlCommand
    reset_state();
    @HTTP_QUEUE = ({ ok => 1, body => '' }, { ok => 1, body => '' }, { ok => 1, body => '' });
    Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'volume', '30');
    Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'volume', '31');
    Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'volume', '32');
    my $active_refresh = scalar(grep { $_->{active} } @TIMERS_SCHEDULED);
    is($active_refresh, 1, 'Rapid dispatchControlCommand calls debounce follow-up refresh to 1 active timer');

    # clientLifecycleCallback ['client', 'forget'] clears idle & zone timers
    reset_state();
    my $c1 = Mock::Client->new(id => 'aa:bb:cc:dd:ee:01', name => 'ForgetMe', playing => 0, paused => 1, stopped => 0);
    @MOCK_CLIENTS = ($c1);
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $c1, { power => 'ON', volume => 35 }, 'http');
    Plugins::MarantzHTTP::Plugin::_scheduleIdlePowerOff(1, 'MV', $c1, 'Pause');
    ok(scalar(grep { $_->{active} } @TIMERS_SCHEDULED) >= 1, 'Idle & unlock timers active before client forget');

    @MOCK_CLIENTS = ();
    my $killed_before = scalar(@TIMERS_KILLED);
    my $forget_req = Mock::Request->new(client => $c1, cmd => ['client', 'forget']);
    Plugins::MarantzHTTP::Plugin::clientLifecycleCallback($forget_req);
    ok((scalar(@TIMERS_KILLED) - $killed_before) >= 2, 'clientLifecycleCallback forget kills idle & sync_unlock timers for forgotten client');

    # shutdownPlugin unsubscribes and resets cached detection state
    Plugins::MarantzHTTP::Plugin::shutdownPlugin();
    ok(scalar(@UNSUBSCRIBED) >= 5, 'shutdownPlugin calls Slim::Control::Request::unsubscribe for plugin callbacks');
}

# --------------------------------------------------------------------------
# 3. Protocol & State Machine Bug Fixes
# --------------------------------------------------------------------------
{
    reset_state();

    # MV995 & Z2995 map to 0 (not 98!)
    my $mv995 = Plugins::MarantzHTTP::Plugin::parseTelnetLine('MV995');
    is($mv995->{volume}, 0, 'parseTelnetLine MV995 maps to volume 0 (minimum --) instead of 98');
    my $z2995 = Plugins::MarantzHTTP::Plugin::parseTelnetLine('Z2995');
    is($z2995->{volume}, 0, 'parseTelnetLine Z2995 maps to volume 0 (minimum --) instead of 98');

    # Z2 non-input tokens rejected while real sources preserved
    for my $bad (qw(Z2UP Z2DOWN Z2MAX Z2SOURCE Z2LOCKON Z2LOCKOFF Z2CH01)) {
        is(Plugins::MarantzHTTP::Plugin::parseTelnetLine($bad), undef, "parseTelnetLine rejects Zone 2 non-input status '$bad'");
    }
    my $good_om = Plugins::MarantzHTTP::Plugin::parseTelnetLine('Z2ONLINEMUSIC');
    is($good_om->{input}, 'ONLINEMUSIC', 'parseTelnetLine still accepts Z2ONLINEMUSIC');
    my $good_sat = Plugins::MarantzHTTP::Plugin::parseTelnetLine('Z2SAT/CBL');
    is($good_sat->{input}, 'SAT/CBL', 'parseTelnetLine still accepts Z2SAT/CBL');

    # Split Telnet IAC sequence across socket reads
    require Socket;
    require Fcntl;
    socketpair(my $avr_sock, my $plugin_sock, Socket::AF_UNIX(), Socket::SOCK_STREAM(), Socket::PF_UNSPEC())
        or die "socketpair: $!";
    for my $s ($avr_sock, $plugin_sock) {
        my $fl = fcntl($s, Fcntl::F_GETFL(), 0);
        fcntl($s, Fcntl::F_SETFL(), $fl | Fcntl::O_NONBLOCK()) if defined $fl;
    }
    my $c_tel = Mock::Client->new(id => 'aa:bb:cc:dd:ee:01', name => 'TelnetSplitIAC', vol => 15);
    @MOCK_CLIENTS = ($c_tel);
    Plugins::MarantzHTTP::Plugin::_setTelnetTestConnection(1, $plugin_sock, '192.168.1.100', 23);

    syswrite($avr_sock, "ZMON\r\xFF\xFB");
    Plugins::MarantzHTTP::Plugin::_onTelnetReadable(1, $plugin_sock);
    syswrite($avr_sock, "\x01MV36\r");
    Plugins::MarantzHTTP::Plugin::_onTelnetReadable(1, $plugin_sock);
    is($c_tel->volume(), 36, 'Split Telnet IAC bytes across chunks stripped cleanly without corrupting MV36');

    # STANDBY volume=0 (-- on AVR) must NOT reset LMS volume to 0
    $c_tel->volume(42);
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $c_tel, { power => 'STANDBY', volume => 0 }, 'http');
    is($c_tel->volume(), 42, '_applyMarantzZoneState does not overwrite LMS volume when AVR is in STANDBY');

    # volumeCallback ignores isQuery() and _newvalue => '?'
    @HTTP_REQUESTS = ();
    my $q1 = Mock::Request->new(client => $c_tel, cmd => ['mixer', 'volume'], is_query => 1);
    Plugins::MarantzHTTP::Plugin::volumeCallback($q1);
    my $q2 = Mock::Request->new(client => $c_tel, cmd => ['mixer', 'volume'], params => { _newvalue => '?' });
    Plugins::MarantzHTTP::Plugin::volumeCallback($q2);
    is(scalar(@HTTP_REQUESTS), 0, 'volumeCallback ignores mixer volume queries without sending AVR commands');

    # playTriggerCallback does NOT swallow pause 0 during internal auto-pause window
    reset_state();
    my $c_ap = Mock::Client->new(id => 'aa:bb:cc:dd:ee:01', name => 'AutoPause', playing => 1, paused => 0, stopped => 0);
    @MOCK_CLIENTS = ($c_ap);
    $MOCK_PREFS{power_on_z1} = 1;
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $c_ap, { power => 'ON', input => 'SAT/CBL' }, 'http');
    Plugins::MarantzHTTP::Plugin::_resetTestPowerDebounce();
    # Trigger 3 mismatches -> internal auto-pause armed
    for (1 .. 3) {
        Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $c_ap, { power => 'ON', input => 'TV' }, 'http');
    }
    $c_ap->{paused}  = 1;
    $c_ap->{playing} = 0;
    @HTTP_REQUESTS = ();
    @HTTP_QUEUE = ({ ok => 1, body => '' }, { ok => 1, body => '' });
    my $unpause_req = Mock::Request->new(
        client => $c_ap,
        cmd    => ['pause', 0],
        str    => 'pause 0',
        params => { _p0 => '0' },
    );
    Plugins::MarantzHTTP::Plugin::playTriggerCallback($unpause_req);
    ok(scalar(grep { $_->{url} =~ /SISAT/ } @HTTP_REQUESTS) >= 1,
        'playTriggerCallback pause 0 is NOT swallowed during internal auto-pause window');

    # _isReceiverIdleStandby switches to standby backoff on >= 2 HTTP errors even when last state was ON
    reset_state();
    my $c_off = Mock::Client->new(id => 'aa:bb:cc:dd:ee:01', name => 'OfflineAVR', playing => 0, paused => 1, stopped => 0);
    @MOCK_CLIENTS = ($c_off);
    Plugins::MarantzHTTP::Plugin::_applyMarantzZoneState(1, 'MV', $c_off, { power => 'ON', input => 'SAT/CBL' }, 'http');
    is(Plugins::MarantzHTTP::Plugin::_isReceiverIdleStandby(1), 0, 'Healthy ON receiver uses active polling');
    # First consume any one-time Deviceinfo.xml probe cleanly
    @HTTP_QUEUE = (
        { ok => 1, body => '<Device_Info><BrandCode>0</BrandCode><ModelName>AVR-X3800H</ModelName></Device_Info>' },
        { ok => 0, error => 'Connect timed out' },
    );
    Plugins::MarantzHTTP::Plugin::_queryMarantzStatus(1, '192.168.1.100', '8080', 'MV', 'formMainZone_MainZoneXmlStatusLite.xml', $c_off);
    @HTTP_REQUESTS = ();
    @HTTP_QUEUE = (
        { ok => 0, error => 'Connect timed out' },
    );
    Plugins::MarantzHTTP::Plugin::_queryMarantzStatus(1, '192.168.1.100', '8080', 'MV', 'formMainZone_MainZoneXmlStatusLite.xml', $c_off);
    is(scalar(@HTTP_REQUESTS), 1, '_queryMarantzStatus skips .xml fallback on transport timeout error');
    Plugins::MarantzHTTP::Plugin::_queryMarantzStatus(1, '192.168.1.100', '8080', 'MV', 'formMainZone_MainZoneXmlStatusLite.xml', $c_off);
    is(Plugins::MarantzHTTP::Plugin::_isReceiverIdleStandby(1), 1, '_isReceiverIdleStandby falls back to slow standby polling after >= 2 HTTP errors');

    # _queryMarantzStatus fallback on 404 still works, and exception clears in-flight guard
    @HTTP_REQUESTS = ();
    @HTTP_QUEUE = (
        { ok => 0, error => '404 Not Found' },
        { ok => 1, body => '<item><ZonePower><value>ON</value></ZonePower></item>' },
    );
    Plugins::MarantzHTTP::Plugin::_queryMarantzStatus(1, '192.168.1.100', '8080', 'MV', 'formMainZone_MainZoneXmlStatusLite.xml', $c_off);
    is(scalar(@HTTP_REQUESTS), 2, '_queryMarantzStatus still falls back from Lite.xml to .xml on HTTP 404');

    $THROW_NEXT_HTTP_GET = 1;
    Plugins::MarantzHTTP::Plugin::_queryMarantzStatus(1, '192.168.1.100', '8080', 'MV', 'formMainZone_MainZoneXmlStatusLite.xml', $c_off);
    $THROW_NEXT_HTTP_GET = 0;
    @HTTP_REQUESTS = ();
    @HTTP_QUEUE = ({ ok => 1, body => '<item><ZonePower><value>ON</value></ZonePower></item>' });
    Plugins::MarantzHTTP::Plugin::_queryMarantzStatus(1, '192.168.1.100', '8080', 'MV', 'formMainZone_MainZoneXmlStatusLite.xml', $c_off);
    is(scalar(@HTTP_REQUESTS), 1, 'In-flight guard cleared when SimpleAsyncHTTP->get throws');

    # _extractFirstXmlTag skips empty <value></value>
    my $empty_xml = '<item><MasterVolume><value></value></MasterVolume><ZoneVolume><value>-47.0</value></ZoneVolume></item>';
    is(Plugins::MarantzHTTP::Plugin::_extractFirstXmlTag($empty_xml, qw(MasterVolume ZoneVolume)), '-47.0',
        '_extractFirstXmlTag falls through past empty <MasterVolume><value></value></MasterVolume>');

    # dispatchControlCommand source normalizes SI/Z2 prefix across zones
    @HTTP_REQUESTS = ();
    @HTTP_QUEUE = ({ ok => 1, body => '' });
    my $z2_res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'Z2', 'source', 'SISAT/CBL');
    is($z2_res->{command}, 'Z2SAT/CBL', 'dispatchControlCommand strips SI prefix before adding Z2 prefix');
}

# --------------------------------------------------------------------------
# 4. Settings, Control & control.html Bug Fixes
# --------------------------------------------------------------------------
{
    reset_state();

    # Settings::getAvailablePlaylists caches empty list within 60s
    @PLAYLISTS_EXEC = ();
    Plugins::MarantzHTTP::Settings::getAvailablePlaylists(1);
    is(scalar(@PLAYLISTS_EXEC), 1, 'Forced playlist scan runs once');
    Plugins::MarantzHTTP::Settings::getAvailablePlaylists(0);
    is(scalar(@PLAYLISTS_EXEC), 1, 'Empty playlist cache is honored within 60s TTL');

    # fetchCustomNamesAjax preserves hidden_sources on Telnet SSFUN fallback and returns undef
    $MOCK_PREFS{hidden_sources} = 'AUX1; PHONO';
    @HTTP_QUEUE = (
        { ok => 0, error => '404' },
        { ok => 0, error => '404' },
        { ok => 0, error => '404' },
    );
    require Socket;
    socketpair(my $ts_avr, my $ts_plugin, Socket::AF_UNIX(), Socket::SOCK_STREAM(), Socket::PF_UNSPEC())
        or die "socketpair: $!";
    Plugins::MarantzHTTP::Plugin::_setTelnetTestConnection(1, $ts_plugin, '192.168.1.100', 23);
    my $custom_json;
    my $fcn_ret = Plugins::MarantzHTTP::Settings::fetchCustomNamesAjax(
        undef,
        { rec => 'bad', ip => '192.168.1.100', port => '8080' },
        sub { $custom_json = ${ $_[2] }; }
    );
    is($fcn_ret, undef, 'fetchCustomNamesAjax returns undef to Slim::Web::HTTP');
    # Complete SSFUN probe manually
    Plugins::MarantzHTTP::Plugin::_handleTelnetLine(1, 'SSFUNSAT/CBL Living TV');
    Plugins::MarantzHTTP::Plugin::_handleTelnetLine(1, 'SSFUNEND');
    is($MOCK_PREFS{hidden_sources}, 'AUX1; PHONO', 'Telnet SSFUN fallback preserves existing hidden_sources pref');

    # detectReceiverAjax returns undef & tolerates non-numeric rec
    @HTTP_QUEUE = ({ ok => 1, body => '<item><ZonePower><value>ON</value></ZonePower></item>' });
    my $det_ret = Plugins::MarantzHTTP::Settings::detectReceiverAjax(
        undef,
        { rec => 'notnum', ip => '192.168.1.100', port => '8080' },
        sub {}
    );
    is($det_ret, undef, 'detectReceiverAjax returns undef to Slim::Web::HTTP');

    # Control::jiveMenu respects max_volume = 0 and clamps negative _index / _quantity=0
    $MOCK_PREFS{max_volume_z1} = 0;
    my $vol_req = Mock::Request->new(params => { level => 'volume', rec => '1', zone => 'MV' });
    Plugins::MarantzHTTP::Control::jiveMenu($vol_req);
    my $vol_items = $vol_req->{loops}{item_loop} || [];
    my $has_preset_20 = grep { ($_->{text} || '') =~ /Volume 20/ } @$vol_items;
    is($has_preset_20, 0, 'Control::jiveMenu honors max_volume_z1=0 and hides Volume 20..60 presets');

    my $neg_req = Mock::Request->new(params => { rec => '1', zone => 'MV', _index => '-5', _quantity => '0' });
    Plugins::MarantzHTTP::Control::jiveMenu($neg_req);
    is($neg_req->{results}{offset}, 0, 'Control::jiveMenu clamps negative _index to 0');
    is(scalar(@{ $neg_req->{loops}{item_loop} || [] }), 0, 'Control::jiveMenu returns 0 items when _quantity=0');

    # control.html checks
    open my $fh, '<', "$plugin_root/MarantzHTTP/HTML/EN/plugins/MarantzHTTP/control.html"
        or die "Cannot open control.html: $!";
    local $/;
    my $html = <$fh>;
    close $fh;
    ok($html =~ /snapshot\.max_volume\.defined/,        'control.html handles max_volume=0 in TT template');
    ok($html =~ /typeof snap\.max_volume === 'number'/, 'control.html handles max_volume=0 in JS');
    ok($html =~ /pollInFlight/,                         'control.html guards polling against overlapping fetches');
    ok($html =~ /cleanupControlTimers/,                 'control.html clears poll/followup timers on unload');
    ok($html =~ /syncButtonGrid/,                       'control.html reuses grid button DOM nodes instead of rebuilding every poll');
}

print "1..$test_num\n";
exit($failures ? 1 : 0);
