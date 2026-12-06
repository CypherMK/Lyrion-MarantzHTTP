use strict;
use warnings;
use Cwd qw(abs_path);

my $test_num = 0;
my $failures = 0;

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

BEGIN {
    $INC{'Slim/Web/Settings.pm'} = __FILE__;
    package Slim::Web::Settings;
    sub name {}

    $INC{'Slim/Utils/Prefs.pm'} = __FILE__;
    package Slim::Utils::Prefs;
    use Exporter 'import';
    our @EXPORT = qw(preferences);
    sub preferences { return bless {}, 'Mock::SettingsPrefs'; }
    package Mock::SettingsPrefs;
    our %STORE;
    sub get { my ($s, $k) = @_; return exists $STORE{$k} ? $STORE{$k} : ''; }
    sub set { my ($s, $k, $v) = @_; $STORE{$k} = $v; }
    sub init {}
    sub setChange {}

    $INC{'Slim/Utils/Log.pm'} = __FILE__;
    package Slim::Utils::Log;
    use Exporter 'import';
    our @EXPORT = qw(logger);
    sub logger { return bless {}, 'Mock::SettingsLog'; }
    sub addLogCategory { return bless {}, 'Mock::SettingsLog'; }
    package Mock::SettingsLog;
    sub is_debug { 0 }
    sub is_info  { 0 }
    sub debug {}
    sub info  {}
    sub warn  {}
    sub error {}

    unless ($INC{'JSON/XS.pm'} || $INC{'JSON.pm'} || $INC{'JSON/PP.pm'}) {
        $INC{'JSON/PP.pm'} = __FILE__;
        package JSON::PP;
        sub _enc {
            my $v = shift;
            return 'null' unless defined $v;
            if (ref($v) eq 'ARRAY') { return '[' . join(',', map { _enc($_) } @$v) . ']'; }
            if (ref($v) eq 'HASH') {
                return '{' . join(',', map {
                    (my $k = $_) =~ s/"/\\"/g;
                    '"' . $k . '":' . _enc($v->{$_});
                } sort keys %$v) . '}';
            }
            if ($v =~ /^-?\d+(?:\.\d+)?$/ && $v !~ /^0\d/) { return $v; }
            (my $s = "$v") =~ s/\\/\\\\/g;
            $s =~ s/"/\\"/g;
            return '"' . $s . '"';
        }
        sub encode_json { return _enc(shift); }
    }

    $INC{'Slim/Networking/SimpleAsyncHTTP.pm'} = __FILE__;
    package Slim::Networking::SimpleAsyncHTTP;
    our @MOCK_HTTP_RESPONSES;
    sub new {
        my ($cls, $cb, $ecb, $opts) = @_;
        return bless { cb => $cb, ecb => $ecb, opts => $opts }, $cls;
    }
    sub get {
        my ($self, $url) = @_;
        my $handler = shift @MOCK_HTTP_RESPONSES;
        if ($handler && $handler->{ok}) {
            my $res = bless { body => $handler->{body} }, 'Mock::HttpRes';
            $self->{cb}->($res) if $self->{cb};
        } else {
            $self->{ecb}->($self, ($handler && $handler->{err}) || 'HTTP error') if $self->{ecb};
        }
    }
    sub post {
        my ($self, $url, @args) = @_;
        $self->get($url);
    }
    package Mock::HttpRes;
    sub content { $_[0]->{body} }
    sub result  { $_[0]->{body} }

    $INC{'Slim/Utils/Timers.pm'} = __FILE__;
    package Slim::Utils::Timers;
    sub setTimer {}
    sub killTimers {}

    $INC{'Slim/Plugin/Base.pm'} = __FILE__;
    package Slim::Plugin::Base;
    sub initPlugin {}

    $INC{'Slim/Control/Request.pm'} = __FILE__;
    package Slim::Control::Request;
    sub subscribe {}

    $INC{'Slim/Player/Client.pm'} = __FILE__;
    package Slim::Player::Client;
    sub clients { () }

    $INC{'Slim/Utils/Strings.pm'} = __FILE__;
    package Slim::Utils::Strings;
    use Exporter 'import';
    our @EXPORT_OK = qw(string);
    sub string { return shift; }
}

package main;

require "$plugin_root/MarantzHTTP/Settings.pm";

my $params = {
    pref_ip                   => '  http://192.168.1.50/goform  ',
    pref_port                 => 'abc8081',
    pref_poll_interval        => '99',
    pref_standby_poll_interval => '2',
    pref_telnet_port          => '99999',
    pref_mac_z1               => ' __MANUAL__ ',
    pref_room_preset_z1       => ' __CUSTOM__ ',
    pref_dynamic_playlist_z1  => ' __CUSTOM__ ',
    pref_power_volume_z1      => '120',
    pref_idle_timeout_z1      => '',
    pref_r2_poll_interval     => '0',
    pref_r2_dynamic_playlist_z2 => ' dplccustom_jazz ',
    pref_r2_power_volume_z2   => '',
    pref_max_volume_z1        => '120',
    pref_max_volume_z2        => '',
    pref_r2_max_volume_z1     => 'abc70',
    pref_r2_max_volume_z2     => '0',
    pref_quick_select_z1      => ' mssmart2 ',
    pref_quick_select_z2      => 'quick3',
    pref_r2_quick_select_z1   => 'INVALID_CMD',
    pref_r2_quick_select_z2   => 'NONE',
    pref_startup_delay_z1     => ' 3,5 ',
    pref_startup_delay_z2     => '99',
    pref_r2_startup_delay_z1  => '0',
    pref_r2_startup_delay_z2  => '',
    pref_hidden_sources       => '  DVD ; AUX1  ',
    pref_r2_hidden_sources    => '   PHONO  ',
};

Plugins::MarantzHTTP::Settings::_sanitizeSubmittedParams($params);

is($params->{pref_ip},                    '192.168.1.50',    'Sanitizes receiver IP');
is($params->{pref_port},                  '8081',            'Sanitizes receiver HTTP port');
is($params->{pref_poll_interval},         '10',              'Clamps poll_interval max to 10');
is($params->{pref_r2_poll_interval},      '1',               'Clamps poll_interval min to 1');
is($params->{pref_standby_poll_interval}, '5',               'Clamps standby_poll_interval min non-zero to 5');
is($params->{pref_telnet_port},           '23',              'Resets invalid telnet port > 65535 to 23');
is($params->{pref_mac_z1},                '',                'Clears __MANUAL__ MAC sentinel');
is($params->{pref_room_preset_z1},        '',                'Clears __CUSTOM__ room_preset sentinel');
is($params->{pref_dynamic_playlist_z1},   '',                'Clears __CUSTOM__ dynamic_playlist sentinel');
is($params->{pref_power_volume_z1},       '98',              'Clamps power_volume max to 98');
is($params->{pref_r2_power_volume_z2},    '30',              'Defaults empty Z2 power_volume to 30');
is($params->{pref_idle_timeout_z1},       '10',              'Defaults empty idle_timeout to 10');
is($params->{pref_r2_dynamic_playlist_z2}, 'dplccustom_jazz', 'Preserves & trims valid custom dynamic playlist ID');

is($params->{pref_max_volume_z1},          '98',              'Clamps max_volume_z1 max to 98');
is($params->{pref_max_volume_z2},          '98',              'Defaults empty max_volume_z2 to 98');
is($params->{pref_r2_max_volume_z1},       '70',              'Sanitizes r2_max_volume_z1 digits to 70');
is($params->{pref_r2_max_volume_z2},       '0',               'Preserves valid max_volume 0');
is(Plugins::MarantzHTTP::Settings::formatVolumeWithDb(0),  '0 (-80 dB)',  'Formats 0 as 0 (-80 dB)');
is(Plugins::MarantzHTTP::Settings::formatVolumeWithDb(40), '40 (-40 dB)', 'Formats 40 as 40 (-40 dB)');
is(Plugins::MarantzHTTP::Settings::formatVolumeWithDb(70), '70 (-10 dB)', 'Formats 70 as 70 (-10 dB)');
is(Plugins::MarantzHTTP::Settings::formatVolumeWithDb(80), '80 (0 dB)',   'Formats 80 as 80 (0 dB)');
is(Plugins::MarantzHTTP::Settings::formatVolumeWithDb(98), '98 (+18 dB)', 'Formats 98 as 98 (+18 dB)');
my $vol_opts = Plugins::MarantzHTTP::Settings::getVolumeOptions();
is(scalar(@$vol_opts), 99, 'getVolumeOptions returns 99 entries (0..98)');
is($vol_opts->[0]{value},  '98',          'First volume option is 98');
is($vol_opts->[0]{label},  '98 (+18 dB)', 'First volume option label is 98 (+18 dB)');
is($vol_opts->[-1]{value}, '0',           'Last volume option is 0');
is($vol_opts->[-1]{label}, '0 (-80 dB)',  'Last volume option label is 0 (-80 dB)');


is($params->{pref_quick_select_z1},      'MSSMART2', '_sanitize trims/uppers MSSMART2');
is($params->{pref_quick_select_z2},      'Z2QUICK3', '_sanitize prefixes Zone 2 shorthand quick3 -> Z2QUICK3');
is($params->{pref_r2_quick_select_z1},   '',         '_sanitize clears invalid quick_select');
is($params->{pref_r2_quick_select_z2},   '',         '_sanitize clears NONE quick_select');
is($params->{pref_startup_delay_z1},     '3.5',      '_sanitize normalizes comma decimal 3,5 -> 3.5');
is($params->{pref_startup_delay_z2},     '15',       '_sanitize clamps startup_delay max to 15');
is($params->{pref_r2_startup_delay_z1},  '0',        '_sanitize preserves 0 startup_delay');
is($params->{pref_r2_startup_delay_z2},  '1.2',      '_sanitize defaults empty startup_delay to 1.2');

my $qs_z1 = Plugins::MarantzHTTP::Settings::getDefaultQuickSelectsZ1();
my $qs_z2 = Plugins::MarantzHTTP::Settings::getDefaultQuickSelectsZ2();
is(scalar(@$qs_z1), 9,          'getDefaultQuickSelectsZ1 has 9 presets (4 Marantz + 5 Denon)');
is($qs_z1->[0]{value}, 'MSSMART1', 'First Z1 option is MSSMART1');
is($qs_z1->[-1]{value}, 'MSQUICK5','Last Z1 option is MSQUICK5');
is(scalar(@$qs_z2), 9,          'getDefaultQuickSelectsZ2 has 9 presets (4 Marantz + 5 Denon)');
is($qs_z2->[0]{value}, 'Z2SMART1', 'First Z2 option is Z2SMART1');
is($qs_z2->[-1]{value}, 'Z2QUICK5','Last Z2 option is Z2QUICK5');

my %pnames = map { $_ => 1 } Plugins::MarantzHTTP::Settings::_buildPrefNames();
for my $k (qw(
    quick_select_z1 quick_select_z2 r2_quick_select_z1 r2_quick_select_z2
    startup_delay_z1 startup_delay_z2 r2_startup_delay_z1 r2_startup_delay_z2
    hidden_sources r2_hidden_sources
)) {
    is($pnames{$k} ? 1 : 0, 1, "_buildPrefNames includes $k");
}
is($params->{pref_hidden_sources}, 'DVD ; AUX1', '_sanitize trims hidden_sources');
is($params->{pref_r2_hidden_sources}, 'PHONO', '_sanitize trims r2_hidden_sources');

# fetchCustomNamesAjax tests (missing IP, AppCommand.xml primary, MainZoneXml.xml fallback)
require "$plugin_root/MarantzHTTP/Plugin.pm";
$INC{'Plugins/MarantzHTTP/Plugin.pm'} = "$plugin_root/MarantzHTTP/Plugin.pm";

{
    my $out_missing;
    Plugins::MarantzHTTP::Settings::fetchCustomNamesAjax(undef, { rec => 1, ip => '' }, sub { $out_missing = ${ $_[2] }; });
    is(($out_missing =~ /"success":0/ && $out_missing =~ /not configured/) ? 1 : 0, 1,
        'fetchCustomNamesAjax rejects missing IP cleanly');

    @Slim::Networking::SimpleAsyncHTTP::MOCK_HTTP_RESPONSES = (
        {
            ok   => 1,
            body => '<rx><cmd id="1"><function><name>SAT/CBL</name><rename>Ziggo</rename></function><function><name>GAME</name><rename>PS5</rename></function></cmd></rx>',
        },
    );
    my $out_app;
    Plugins::MarantzHTTP::Settings::fetchCustomNamesAjax(undef, { rec => 1, ip => '192.168.1.100', port => '8080' }, sub { $out_app = ${ $_[2] }; });
    is(($out_app =~ /"success":1/ && $out_app =~ /"method":"AppCommand\.xml"/ && $out_app =~ /CBL(?:\\)?\/SAT=Ziggo; GAME=PS5/) ? 1 : 0, 1,
        'fetchCustomNamesAjax uses AppCommand.xml when available');

    @Slim::Networking::SimpleAsyncHTTP::MOCK_HTTP_RESPONSES = (
        { ok => 0, err => '403 Forbidden' },
        {
            ok   => 1,
            body => '<item><InputFuncList><value>TV</value><value>BD</value></InputFuncList><RenameSource><value>OLED TV</value><value>Blu-ray</value></RenameSource></item>',
        },
    );
    my $out_mz;
    Plugins::MarantzHTTP::Settings::fetchCustomNamesAjax(undef, { rec => 1, ip => '192.168.1.100', port => '8080' }, sub { $out_mz = ${ $_[2] }; });
    is(($out_mz =~ /"success":1/ && $out_mz =~ /"method":"MainZoneXml\.xml"/ && $out_mz =~ /TV=OLED TV/ && $out_mz =~ /"renamed_count":1/) ? 1 : 0, 1,
        'fetchCustomNamesAjax falls back to formMainZone_MainZoneXml.xml when AppCommand.xml fails');
}

# discoverReceiversAjax test
{
    no warnings "once";
    my $captured_opts;
    local $Plugins::MarantzHTTP::Plugin::SSDP_TEST_DISCOVERY_FN = sub {
        my ($cb, $opts) = @_;
        $captured_opts = $opts;
        $cb->([
            { ip => '192.168.20.93', port => '8080', brand => 'denon', model => 'AVR-X3800H', label => 'AVR-X3800H - 192.168.20.93:8080', goform_verified => 1 },
        ], { method => 'subnet', scanned_ips => 508, scanned_subnets => ['192.168.20'], raw_packets => 0 });
    };
    my $out_disc;
    Plugins::MarantzHTTP::Settings::discoverReceiversAjax(undef, { rec => 2, ip => 'http://192.168.20.93:8080' }, sub { $out_disc = ${ $_[2] }; });
    is($captured_opts->{ip_hint}, '192.168.20.93', 'discoverReceiversAjax forwards sanitized ip_hint to discovery engine');
    is(($out_disc =~ /"success":1/ && $out_disc =~ /"count":1/ && $out_disc =~ /192\.168\.20\.93/ && $out_disc =~ /"receiver":2/ && $out_disc =~ /"method":"subnet"/) ? 1 : 0, 1,
        'discoverReceiversAjax returns JSON list and discovery method metadata');
}

# fetchCustomNamesAjax returns deleted/hidden sources from GetDeletedSource / SourceDelete
{
    @Slim::Networking::SimpleAsyncHTTP::MOCK_HTTP_RESPONSES = (
        {
            ok   => 1,
            body => '<rx><cmd id="1"><function><name>SAT/CBL</name><rename>Ziggo</rename></function><function><name>DVD</name><rename>DVD</rename></function></cmd><cmd id="2"><function><name>SAT/CBL</name><use>1</use></function><function><name>DVD</name><use>0</use></function></cmd></rx>',
        },
    );
    my $out_del;
    Plugins::MarantzHTTP::Settings::fetchCustomNamesAjax(undef, { rec => 1, ip => '192.168.1.100', port => '8080' }, sub { $out_del = ${ $_[2] }; });
    is(($out_del =~ /"success":1/ && $out_del =~ /"deleted_count":1/ && $out_del =~ /"deleted_formatted":"DVD"/) ? 1 : 0, 1,
        'fetchCustomNamesAjax returns deleted_count and deleted_formatted from GetDeletedSource');

    @Slim::Networking::SimpleAsyncHTTP::MOCK_HTTP_RESPONSES = (
        { ok => 0, err => '403 Forbidden' },
        {
            ok   => 1,
            body => '<item><InputFuncList><value>TV</value><value>BD</value><value>AUX1</value></InputFuncList><RenameSource><value>OLED TV</value><value>Blu-ray</value><value>AUX1</value></RenameSource><SourceDelete><value>USE</value><value>USE</value><value>DEL</value></SourceDelete></item>',
        },
    );
    my $out_mz_del;
    Plugins::MarantzHTTP::Settings::fetchCustomNamesAjax(undef, { rec => 1, ip => '192.168.1.100', port => '8080' }, sub { $out_mz_del = ${ $_[2] }; });
    is(($out_mz_del =~ /"success":1/ && $out_mz_del =~ /"deleted_count":1/ && $out_mz_del =~ /"deleted_formatted":"AUX1"/) ? 1 : 0, 1,
        'fetchCustomNamesAjax MainZoneXml fallback extracts SourceDelete DEL entries');
    is(Slim::Utils::Prefs::preferences('plugin.marantzhttp')->get('hidden_sources'), 'AUX1',
        'fetchCustomNamesAjax immediately persists hidden_sources pref');
}

print "1..$test_num\n";

exit($failures ? 1 : 0);
