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
our %MOCK_CLIENT_PREFS;
our @MOCK_CLIENTS;
our @HTTP_REQUESTS;
our @WEB_PAGES;
our @WEB_LINKS;
our @CLI_DISPATCHES;
our @JIVE_MENUS;
our @TEMPLATE_CALLS;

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
    sub filltemplatefile {
        my ($tpl, $params) = @_;
        push @main::TEMPLATE_CALLS, { template => $tpl, params => $params };
        return "RENDERED:$tpl";
    }

    $INC{'Slim/Web/Pages.pm'} = __FILE__;
    package Slim::Web::Pages;
    sub addPageFunction {
        my ($cls, $path, $fn) = @_;
        push @main::WEB_PAGES, { path => $path, fn => $fn };
    }
    sub addPageLinks {
        my ($cls, $cat, $links) = @_;
        push @main::WEB_LINKS, { category => $cat, links => $links };
    }

    $INC{'Slim/Control/Request.pm'} = __FILE__;
    package Slim::Control::Request;
    sub subscribe {}
    sub executeRequest { return undef; }
    sub addDispatch {
        my ($cmd, $spec) = @_;
        push @main::CLI_DISPATCHES, { cmd => $cmd, spec => $spec };
    }

    $INC{'Slim/Control/Jive.pm'} = __FILE__;
    package Slim::Control::Jive;
    sub registerPluginMenu {
        my ($items, $node) = @_;
        push @main::JIVE_MENUS, { items => $items, node => $node };
    }

    $INC{'Slim/Utils/Strings.pm'} = __FILE__;
    package Slim::Utils::Strings;
    use Exporter 'import';
    our @EXPORT_OK = qw(string);
    sub string { return shift; }

    $INC{'Slim/Utils/Log.pm'} = __FILE__;
    package Slim::Utils::Log;
    sub addLogCategory { return bless {}, 'Mock::Logger'; }
    sub logger { return bless {}, 'Mock::Logger'; }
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
    sub get { my ($self, $k) = @_; return $main::MOCK_PREFS{$k}; }
    sub set { my ($self, $k, $v) = @_; $main::MOCK_PREFS{$k} = $v; }
    sub setChange {}
    package Mock::ClientPrefs;
    sub get { my ($self, $k) = @_; return $main::MOCK_CLIENT_PREFS{$self->{id}}{$k}; }
    sub set { my ($self, $k, $v) = @_; $main::MOCK_CLIENT_PREFS{$self->{id}}{$k} = $v; }

    $INC{'Slim/Utils/Timers.pm'} = __FILE__;
    package Slim::Utils::Timers;
    sub setTimer {}
    sub killTimers {}

    $INC{'Slim/Player/Client.pm'} = __FILE__;
    package Slim::Player::Client;
    sub clients { return @main::MOCK_CLIENTS; }

    $INC{'Slim/Networking/SimpleAsyncHTTP.pm'} = __FILE__;
    package Slim::Networking::SimpleAsyncHTTP;
    sub new { return bless {}, shift; }
    sub get {
        my ($self, $url) = @_;
        push @main::HTTP_REQUESTS, $url;
        return 1;
    }

    # Lightweight JSON fallback only when running under minimal perl-base without JSON::PP
    unless (eval { require JSON::XS; 1 } || eval { require JSON; 1 } || eval { require JSON::PP; 1 }) {
        $INC{'JSON/PP.pm'} = __FILE__;
        package JSON::PP;
        sub _enc {
            my $v = shift;
            return 'null' unless defined $v;
            if (ref($v) eq 'HASH') {
                return '{' . join(',', map { _str($_) . ':' . _enc($v->{$_}) } sort keys %$v) . '}';
            }
            if (ref($v) eq 'ARRAY') {
                return '[' . join(',', map { _enc($_) } @$v) . ']';
            }
            return ($v =~ /^-?\d+(?:\.\d+)?$/) ? "$v" : _str($v);
        }
        sub _str {
            my $s = "$_[0]";
            $s =~ s/\\/\\\\/g;
            $s =~ s/"/\\"/g;
            $s =~ s/\n/\\n/g;
            $s =~ s/\r/\\r/g;
            return '"' . $s . '"';
        }
        sub encode_json { return _enc(shift); }
    }
}

package Mock::Client;
sub new {
    my ($cls, %args) = @_;
    return bless {
        id      => $args{id} || 'aa:bb:cc:dd:ee:01',
        name    => $args{name} || 'LivingRoom',
        vol     => $args{vol} // 40,
        playing => $args{playing} // 0,
    }, $cls;
}
sub id         { $_[0]->{id} }
sub macAddress { $_[0]->{id} }
sub name       { $_[0]->{name} }
sub isPlaying  { $_[0]->{playing} ? 1 : 0 }
sub isStopped  { $_[0]->{playing} ? 0 : 1 }
sub isPaused   { 0 }
sub volume {
    my ($self, $v) = @_;
    $self->{vol} = $v if defined $v;
    return $self->{vol};
}
sub execute {
    my ($self, $cmd) = @_;
    return unless ref($cmd) eq 'ARRAY';
    if ($cmd->[0] eq 'mixer' && $cmd->[1] eq 'volume') {
        $self->{vol} = $cmd->[2];
    } elsif ($cmd->[0] eq 'mixer' && $cmd->[1] eq 'muting') {
        my $m = $cmd->[2] ? 1 : 0;
        $main::MOCK_CLIENT_PREFS{$self->{id}}{mute} = $m;
    }
    return 1;
}

package Mock::CliRequest;
sub new {
    my ($cls, %args) = @_;
    return bless {
        client  => $args{client},
        params  => $args{params} || {},
        results => {},
        loops   => {},
        done    => 0,
    }, $cls;
}
sub client      { $_[0]->{client} }
sub getParam    { $_[0]->{params}{$_[1]} }
sub addResult   { $_[0]->{results}{$_[1]} = $_[2]; }
sub result      { $_[0]->{results}{$_[1]} }
sub addResultLoop {
    my ($self, $loop, $idx, $k, $v) = @_;
    $self->{loops}{$loop}[$idx]{$k} = $v;
}
sub setResultLoopHash {
    my ($self, $loop, $idx, $hash) = @_;
    $self->{loops}{$loop}[$idx] = $hash;
}
sub loop_items  { $_[0]->{loops}{$_[1]} || [] }
sub setStatusDone { $_[0]->{done} = 1; }
sub is_done     { $_[0]->{done} }

package Mock::HttpResponse;
sub new { bless { headers => {} }, shift }
sub content_type { my ($self, $v) = @_; $self->{ct} = $v if defined $v; $self->{ct} }
sub header       { my ($self, $k, $v) = @_; $self->{headers}{$k} = $v if defined $v; $self->{headers}{$k} }

package main;

require MarantzHTTP::Plugin;
require MarantzHTTP::Settings;
require MarantzHTTP::Control;
$INC{'Plugins/MarantzHTTP/Plugin.pm'}   = "$plugin_root/MarantzHTTP/Plugin.pm";
$INC{'Plugins/MarantzHTTP/Settings.pm'} = "$plugin_root/MarantzHTTP/Settings.pm";
$INC{'Plugins/MarantzHTTP/Control.pm'}  = "$plugin_root/MarantzHTTP/Control.pm";

# --------------------------------------------------------------------------
# 1. Registration & Target Resolution
# --------------------------------------------------------------------------
{
    Plugins::MarantzHTTP::Control::register();
    ok(scalar(grep { $_->{path} eq 'plugins/MarantzHTTP/control.html' } @WEB_PAGES) == 1, 'register() adds plugins/MarantzHTTP/control.html');
    ok(scalar(grep { $_->{path} eq 'plugins/MarantzHTTP/control.json' } @WEB_PAGES) == 1, 'register() adds plugins/MarantzHTTP/control.json');
    ok(scalar(grep { $_->{cmd}[1] eq 'status' } @CLI_DISPATCHES) == 1, 'register() dispatches marantzhttp status');
    ok(scalar(grep { $_->{cmd}[1] eq 'cmd' } @CLI_DISPATCHES) == 1,    'register() dispatches marantzhttp cmd');
    ok(scalar(grep { $_->{cmd}[1] eq 'menu' } @CLI_DISPATCHES) == 1,   'register() dispatches marantzhttp menu');
    ok(scalar(@JIVE_MENUS) == 1 && $JIVE_MENUS[0]{node} eq 'extras',   'register() adds Jive extras menu');

    %MOCK_PREFS = (
        ip           => '192.168.1.100',
        port         => '8080',
        sync_volume  => 1,
        mac_z1       => 'aa:bb:cc:dd:ee:01',
        mac_z2       => 'aa:bb:cc:dd:ee:02',
        max_volume_z1=> 70,
        max_volume_z2=> 55,
        custom_names => 'SAT/CBL=Lyrion; NET=Streamer',
        r2_enabled   => 0,
        r2_ip        => '192.168.1.101',
        r2_mac_z1    => 'aa:bb:cc:dd:ee:03',
    );
    my $c1 = Mock::Client->new(id => 'aa:bb:cc:dd:ee:01', name => 'MainPlayer', vol => 35);
    my $c2 = Mock::Client->new(id => 'aa:bb:cc:dd:ee:02', name => 'KitchenZ2',  vol => 25);
    @MOCK_CLIENTS = ($c1, $c2);

    my ($rec, $zone) = Plugins::MarantzHTTP::Control::_resolveTargetRecZone($c2, undef, undef);
    is($rec,  1,    '_resolveTargetRecZone resolves R1 from Z2 client');
    is($zone, 'Z2', '_resolveTargetRecZone resolves Z2 from Z2 client');

    ($rec, $zone) = Plugins::MarantzHTTP::Control::_resolveTargetRecZone($c1, 2, 'MV');
    is($rec, 1, '_resolveTargetRecZone falls back to R1 when r2_enabled=0');

    $MOCK_PREFS{r2_enabled} = 1;
    ($rec, $zone) = Plugins::MarantzHTTP::Control::_resolveTargetRecZone($c1, 2, 'Z2');
    is($rec,  2,    '_resolveTargetRecZone allows rec=2 when r2_enabled=1');
    is($zone, 'Z2', '_resolveTargetRecZone honors explicit zone=Z2');
}

# --------------------------------------------------------------------------
# 2. dispatchControlCommand Actions, Validation & v2.5.1 Safety Guards
# --------------------------------------------------------------------------
{
    my $c1 = $MOCK_CLIENTS[0];

    # Power ON sets grace & sends ZMON
    @HTTP_REQUESTS = ();
    my $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'power', 'on');
    is($res->{ok},      1,      'power on succeeds');
    is($res->{command}, 'ZMON', 'power on generates ZMON');
    is($res->{snapshot}{power}, 'ON', 'snapshot reflects ON');
    is($HTTP_REQUESTS[0], 'http://192.168.1.100:8080/goform/formiPhoneAppDirect.xml?ZMON', 'ZMON dispatched via HTTP');

    # Standby all
    @HTTP_REQUESTS = ();
    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'power', 'standby_all');
    is($res->{command}, 'PWSTANDBY', 'standby_all sends PWSTANDBY');
    is($res->{snapshot}{power}, 'STANDBY', 'MV marked STANDBY after PWSTANDBY');

    # Volume absolute & max_volume clamp + relative delta
    @HTTP_REQUESTS = ();
    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'volume', 85);
    is($res->{ok}, 1, 'volume 85 succeeds');
    is($res->{command}, 'MV70', 'volume 85 clamped to max_volume_z1=70');
    is($c1->volume(), 70, 'LMS client volume synced to clamped 70');

    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'volume', '-5');
    is($res->{command}, 'MV65', 'relative volume -5 calculates MV65');

    # Mute & volume while muted must NOT unmute LMS slider
    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'mute', 'on');
    is($res->{command}, 'MUON', 'mute on sends MUON');
    is($MOCK_CLIENT_PREFS{$c1->id}{mute}, 1, 'LMS mute state synced to 1');

    $c1->volume(-65);
    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'volume', 42);
    is($res->{command}, 'MV42', 'volume command still sent to AVR while muted');
    is($c1->volume(), -65, 'Muted LMS client volume not clobbered while muted');

    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'mute', 'toggle');
    is($res->{command}, 'MUOFF', 'mute toggle unmutes when muted');

    # Source, SoundMode, RoomPreset, QuickSelect, Sleep, Dimmer, Eco, Raw
    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'source', 'TV');
    is($res->{command}, 'SITV', 'source TV prefixes SI');
    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'Z2', 'source', 'NET');
    is($res->{command}, 'Z2NET', 'Z2 source NET prefixes Z2');

    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'Z2', 'soundmode', 'STEREO');
    is($res->{ok}, 0, 'soundmode rejected on Zone 2');
    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'soundmode', 'PURE DIRECT');
    is($res->{command}, 'MSPURE DIRECT', 'soundmode formats MSPURE DIRECT');

    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'roompreset', 'PSDIRAC 2');
    is($res->{command}, 'PSDIRAC 2', 'roompreset accepts PSDIRAC 2');
    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'roompreset', 'BADCMD');
    is($res->{ok}, 0, 'roompreset rejects invalid command');

    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'Z2', 'quickselect', 'SMART2');
    is($res->{command}, 'Z2SMART2', 'Z2 quickselect prefixes Z2');

    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'sleep', '180');
    is($res->{command}, 'SLP120', 'sleep timer clamped to 120');
    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'Z2', 'sleep', 'off');
    is($res->{command}, 'Z2SLPOFF', 'Z2 sleep off sends Z2SLPOFF');

    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'dimmer', 'DAR');
    is($res->{command}, 'DIM DAR', 'dimmer DAR formats DIM DAR');
    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'eco', 'AUTO');
    is($res->{command}, 'ECOAUTO', 'eco AUTO formats ECOAUTO');

    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'raw', "ZMON\r\nPWSTANDBY");
    is($res->{ok}, 0, 'raw rejects newline injection');
    $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(1, 'MV', 'raw', 'CVSW 52');
    is($res->{ok}, 1, 'raw accepts valid serial command');
}

# --------------------------------------------------------------------------
# 3. CLI Status, CLI Cmd, Jive Menu, Control Page & AJAX JSON
# --------------------------------------------------------------------------
{
    my $c1 = $MOCK_CLIENTS[0];

    my $req_status = Mock::CliRequest->new(client => $c1);
    Plugins::MarantzHTTP::Control::cliStatus($req_status);
    ok($req_status->is_done(), 'cliStatus marks request done');
    is($req_status->result('receiver'), 1, 'cliStatus returns receiver 1');
    is($req_status->result('zone'), 'MV', 'cliStatus returns zone MV');
    is(scalar(@{ $req_status->loop_items('receivers_loop') }), 4, 'cliStatus returns 4 zone snapshots when R2 enabled');

    my $req_cmd = Mock::CliRequest->new(client => $c1, params => { _action => 'volume', _value => '48' });
    Plugins::MarantzHTTP::Control::cliCmd($req_cmd);
    ok($req_cmd->is_done(), 'cliCmd marks request done');
    is($req_cmd->result('ok'), 1, 'cliCmd reports ok=1');
    is($req_cmd->result('command'), 'MV48', 'cliCmd executes MV48');

    my $req_menu = Mock::CliRequest->new(client => $c1, params => { level => 'sources' });
    Plugins::MarantzHTTP::Control::jiveMenu($req_menu);
    ok($req_menu->is_done(), 'jiveMenu marks request done');
    my $menu_items = $req_menu->loop_items('item_loop');
    ok(scalar(@$menu_items) > 10, 'jiveMenu sources returns source items');
    ok(scalar(grep { $_->{text} eq 'Lyrion' } @$menu_items) == 1, 'jiveMenu uses custom_names label Lyrion');

    my $html = Plugins::MarantzHTTP::Control::controlPage($c1, {});
    is($html, 'RENDERED:plugins/MarantzHTTP/control.html', 'controlPage renders control.html template');

    my $resp = Mock::HttpResponse->new();
    my $json_body;
    Plugins::MarantzHTTP::Control::controlAjax(
        $c1,
        { rec => 1, zone => 'MV', action => 'eco', value => 'ON' },
        sub { $json_body = ${ $_[2] }; },
        undef,
        $resp
    );
    like_json_ok: {
        ok(defined($json_body) && $json_body =~ /"ok"\s*:\s*1/ && $json_body =~ /"command"\s*:\s*"ECOON"/,
            'controlAjax returns valid JSON payload with command ECOON');
        is($resp->content_type(), 'application/json; charset=utf-8', 'controlAjax sets application/json content-type');
    }
}

{
    Plugins::MarantzHTTP::Plugin->initPlugin();
    ok(scalar(grep { $_->{path} eq 'plugins/MarantzHTTP/customnames.json' } @WEB_PAGES) >= 1, 'initPlugin() registers plugins/MarantzHTTP/customnames.json');
    ok(scalar(grep { $_->{path} eq 'plugins/MarantzHTTP/discover.json' } @WEB_PAGES) >= 1, 'initPlugin() registers plugins/MarantzHTTP/discover.json');
}

# --------------------------------------------------------------------------
# 4. Hidden Sources Filtering in Control UI & Extended Active Snapshot State
# --------------------------------------------------------------------------
{
    local $MOCK_PREFS{hidden_sources} = 'DVD; AUX1';
    my $sources_filtered = Plugins::MarantzHTTP::Control::getSourcesForZone(1, 'MV');
    ok(!grep({ $_->{value} eq 'SIDVD' || $_->{value} eq 'SIAUX1' } @$sources_filtered),
        'Control::getSourcesForZone excludes hidden_sources DVD and AUX1');
    ok(grep({ $_->{value} eq 'SITV' } @$sources_filtered),
        'Control::getSourcesForZone retains visible SITV source');

    my $req_menu_filtered = Mock::CliRequest->new(client => $MOCK_CLIENTS[0], params => { level => 'sources' });
    Plugins::MarantzHTTP::Control::jiveMenu($req_menu_filtered);
    my $items_filtered = $req_menu_filtered->loop_items('item_loop');
    ok(!grep({ $_->{text} =~ /^DVD\b/ } @$items_filtered),
        'jiveMenu excludes hidden DVD source from player extras menu');

    my $resp2 = Mock::HttpResponse->new();
    my $json_qs;
    Plugins::MarantzHTTP::Control::controlAjax(
        $MOCK_CLIENTS[0],
        { rec => 1, zone => 'MV', action => 'quickselect', value => 'MSSMART2' },
        sub { $json_qs = ${ $_[2] }; },
        undef,
        $resp2
    );
    ok(defined($json_qs) && $json_qs =~ /"quick_select"\s*:\s*"MSSMART2"/ && $json_qs =~ /"source_label"\s*:\s*"/,
        'controlAjax returns active quick_select and source_label in snapshot JSON');
    open my $cfh, '<', "$plugin_root/MarantzHTTP/HTML/EN/plugins/MarantzHTTP/control.html"
        or die "Cannot read control.html: $!";
    local $/;
    my $chtml = <$cfh>;
    close $cfh;
    ok($chtml =~ m{plugins/MarantzHTTP/settings/basic\.html} && $chtml !~ m{settings/plugins/MarantzHTTP/basic\.html},
        'control.html Instellingen button links to valid plugins/MarantzHTTP/settings/basic.html route');
}

print "1..$test_num\n";
exit($failures ? 1 : 0);
