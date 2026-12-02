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
    sub get { '' }

    $INC{'Slim/Utils/Log.pm'} = __FILE__;
    package Slim::Utils::Log;
    use Exporter 'import';
    our @EXPORT = qw(logger);
    sub logger { return bless {}, 'Mock::SettingsLog'; }
    package Mock::SettingsLog;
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


is(Plugins::MarantzHTTP::Settings::_sanitizePort('8080'), '8080', 'Accepts valid HTTP port');
is(Plugins::MarantzHTTP::Settings::_sanitizePort('65535'), '65535', 'Accepts maximum TCP port');
is(Plugins::MarantzHTTP::Settings::_sanitizePort('0'), '8080', 'Rejects port zero');
is(Plugins::MarantzHTTP::Settings::_sanitizePort('65536'), '8080', 'Rejects port above TCP range');
is(Plugins::MarantzHTTP::Settings::_sanitizePort('80x80'), '8080', 'Rejects non-numeric port');
is(Plugins::MarantzHTTP::Settings::_sanitizeIp('receiver.local'), 'receiver.local', 'Accepts valid receiver hostname');
is(Plugins::MarantzHTTP::Settings::_sanitizeIp('256.1.1.1'), '', 'Rejects IPv4 octets above 255');
is(Plugins::MarantzHTTP::Settings::_sanitizeIp('192.168.1.50/path'), '192.168.1.50', 'Preserves supported receiver URL cleanup');
is(Plugins::MarantzHTTP::Settings::_sanitizeIp('https://receiver.local:8080/path'), 'receiver.local', 'Accepts receiver URL with port');
is(Plugins::MarantzHTTP::Settings::_sanitizeIp('receiver.local?x=1'), '', 'Rejects query strings in receiver host');

print "1..$test_num\n";
exit($failures ? 1 : 0);
