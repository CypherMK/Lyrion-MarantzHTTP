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

sub ok {
    my ($cond, $desc) = @_;
    return is($cond ? 1 : 0, 1, $desc);
}

my $script_dir  = abs_path($0);
$script_dir     =~ s{/[^/]+$}{};
my $plugin_root = abs_path("$script_dir/..");
unshift @INC, $plugin_root;

my %REGISTERED_PAGES;
my %LAST_HEADERS;
my $LAST_CONTENT_TYPE = '';

BEGIN {
    $INC{'Slim/Web/Settings.pm'} = __FILE__;
    package Slim::Web::Settings;
    sub new { bless {}, shift }
    sub name {}

    $INC{'Slim/Web/Pages.pm'} = __FILE__;
    package Slim::Web::Pages;
    sub addPageFunction {
        my ($cls, $path, $fn) = @_;
        $REGISTERED_PAGES{$path} = $fn;
    }
    sub addPageLinks {}

    $INC{'Slim/Utils/Prefs.pm'} = __FILE__;
    package Slim::Utils::Prefs;
    use Exporter 'import';
    our @EXPORT = qw(preferences);
    sub preferences { return bless {}, 'Mock::BackupPrefs'; }
    package Mock::BackupPrefs;
    our %STORE = (
        ip           => '192.168.1.93',
        port         => '8080',
        sync_volume  => 1,
        mac_z1       => 'aa:bb:cc:dd:ee:01',
        power_on_z1  => 1,
        power_volume_z1 => '42',
        r2_enabled   => 0,
    );
    sub get { my ($s, $k) = @_; return exists $STORE{$k} ? $STORE{$k} : ''; }
    sub set { my ($s, $k, $v) = @_; $STORE{$k} = $v; }
    sub init {
        my ($s, $hash) = @_;
        for my $k (keys %$hash) {
            $STORE{$k} = $hash->{$k} unless exists $STORE{$k};
        }
    }
    sub setChange {}

    $INC{'Slim/Utils/Log.pm'} = __FILE__;
    package Slim::Utils::Log;
    use Exporter 'import';
    our @EXPORT = qw(logger);
    sub logger { return bless {}, 'Mock::BackupLog'; }
    sub addLogCategory { return bless {}, 'Mock::BackupLog'; }
    package Mock::BackupLog;
    sub is_debug { 0 }
    sub is_info  { 0 }
    sub debug {}
    sub info  {}
    sub warn  {}
    sub error {}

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
    sub addDispatch {}

    $INC{'Slim/Control/Jive.pm'} = __FILE__;
    package Slim::Control::Jive;
    sub registerPluginMenu {}

    $INC{'Slim/Player/Client.pm'} = __FILE__;
    package Slim::Player::Client;
    sub clients { () }

    $INC{'Slim/Utils/Strings.pm'} = __FILE__;
    package Slim::Utils::Strings;
    use Exporter 'import';
    our @EXPORT_OK = qw(string);
    sub string { return shift; }

    $INC{'Slim/Networking/SimpleAsyncHTTP.pm'} = __FILE__;
    package Slim::Networking::SimpleAsyncHTTP;
    sub new { bless {}, shift }
    sub get {}
    sub post {}

    unless (eval { require JSON::XS; 1 } || eval { require JSON; 1 } || eval { require JSON::PP; 1 }) {
        $INC{'JSON/PP.pm'} = __FILE__;
        package JSON::PP;
        sub new { bless {}, shift }
        sub utf8 { $_[0] }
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
        sub _parse_val {
            my ($r) = @_;
            $$r =~ s/^\s+//;
            if ($$r =~ s/^"//) {
                my $out = '';
                while (length($$r)) {
                    my $c = substr($$r, 0, 1, '');
                    if ($c eq '"') { return $out; }
                    if ($c eq '\\') {
                        my $e = substr($$r, 0, 1, '');
                        $out .= ($e eq 'n') ? "\n" : ($e eq 'r') ? "\r" : ($e eq 't') ? "\t" : $e;
                    } else {
                        $out .= $c;
                    }
                }
                die "Unterminated string";
            }
            if ($$r =~ s/^\{//) {
                my %h;
                $$r =~ s/^\s+//;
                return \%h if $$r =~ s/^\}//;
                while (1) {
                    $$r =~ s/^\s+//;
                    die "Expected string key" unless $$r =~ /^"/;
                    my $k = _parse_val($r);
                    $$r =~ s/^\s+//;
                    die "Expected colon" unless $$r =~ s/^://;
                    $h{$k} = _parse_val($r);
                    $$r =~ s/^\s+//;
                    last if $$r =~ s/^\}//;
                    die "Expected comma" unless $$r =~ s/^,//;
                }
                return \%h;
            }
            if ($$r =~ s/^\[//) {
                my @a;
                $$r =~ s/^\s+//;
                return \@a if $$r =~ s/^\]//;
                while (1) {
                    push @a, _parse_val($r);
                    $$r =~ s/^\s+//;
                    last if $$r =~ s/^\]//;
                    die "Expected comma" unless $$r =~ s/^,//;
                }
                return \@a;
            }
            return 1 if $$r =~ s/^true\b//;
            return 0 if $$r =~ s/^false\b//;
            return undef if $$r =~ s/^null\b//;
            return 0 + $1 if $$r =~ s/^(-?\d+(?:\.\d+)?)//;
            die "Invalid JSON token near: $$r";
        }
        sub decode {
            my ($self, $raw) = @_;
            my $copy = $raw;
            my $val = _parse_val(\$copy);
            $copy =~ s/^\s+//;
            die "Trailing data" if length($copy);
            return $val;
        }
        sub decode_json { return __PACKAGE__->new->decode(shift); }
    }
}

package Mock::HttpResponse;
sub new { bless {}, shift }
sub content_type {
    my ($self, $ct) = @_;
    $LAST_CONTENT_TYPE = $ct if defined $ct;
    return $LAST_CONTENT_TYPE;
}
sub header {
    my ($self, $k, $v) = @_;
    $LAST_HEADERS{$k} = $v if defined $k && defined $v;
}

package main;

require "$plugin_root/MarantzHTTP/Plugin.pm";
$INC{'Plugins/MarantzHTTP/Plugin.pm'} = "$plugin_root/MarantzHTTP/Plugin.pm";
require "$plugin_root/MarantzHTTP/Settings.pm";
$INC{'Plugins/MarantzHTTP/Settings.pm'} = "$plugin_root/MarantzHTTP/Settings.pm";

Plugins::MarantzHTTP::Plugin->initPlugin();

ok(defined $REGISTERED_PAGES{'plugins/MarantzHTTP/backup.json'}, 'initPlugin registers plugins/MarantzHTTP/backup.json');
ok(defined $REGISTERED_PAGES{'plugins/MarantzHTTP/restore.json'}, 'initPlugin registers plugins/MarantzHTTP/restore.json');
ok(defined $REGISTERED_PAGES{'settings/plugins/MarantzHTTP/backup.json'}, 'initPlugin registers settings/plugins/MarantzHTTP/backup.json');
ok(defined $REGISTERED_PAGES{'settings/plugins/MarantzHTTP/restore.json'}, 'initPlugin registers settings/plugins/MarantzHTTP/restore.json');

# Test exportBackupAjax
{
    %LAST_HEADERS = ();
    $LAST_CONTENT_TYPE = '';
    my $resp = Mock::HttpResponse->new();
    my $json_out = '';
    Plugins::MarantzHTTP::Settings::exportBackupAjax(undef, { download => 1 }, sub {
        $json_out = ${ $_[2] };
    }, undef, $resp);

    ok($LAST_CONTENT_TYPE =~ m{application/json}i, 'exportBackupAjax sets application/json content-type');
    ok(($LAST_HEADERS{'Content-Disposition'} || '') =~ /marantzhttp-backup\.json/, 'exportBackupAjax sets download Content-Disposition header');

    my $decoded = Plugins::MarantzHTTP::Settings::_decodeJsonText($json_out);
    is(ref($decoded), 'HASH', 'exportBackupAjax returns valid JSON object');
    is($decoded->{success}, 1, 'exportBackupAjax reports success=1');
    is($decoded->{plugin}, 'MarantzHTTP', 'exportBackupAjax includes plugin=MarantzHTTP');
    is($decoded->{prefs}{ip}, '192.168.1.93', 'exportBackupAjax includes saved ip');
    is($decoded->{prefs}{power_volume_z1}, '42', 'exportBackupAjax includes saved power_volume_z1');
    is($decoded->{prefs}{sync_volume}, 1, 'exportBackupAjax normalizes bool sync_volume=1');
}

# Test restoreBackupAjax validation errors
{
    my $out_empty = '';
    Plugins::MarantzHTTP::Settings::restoreBackupAjax(undef, { backup_json => '   ' }, sub { $out_empty = ${ $_[2] }; });
    my $d_empty = Plugins::MarantzHTTP::Settings::_decodeJsonText($out_empty);
    is($d_empty->{success}, 0, 'restoreBackupAjax rejects empty backup_json');

    my $out_bad_json = '';
    Plugins::MarantzHTTP::Settings::restoreBackupAjax(undef, { backup_json => '{bad json' }, sub { $out_bad_json = ${ $_[2] }; });
    my $d_bad = Plugins::MarantzHTTP::Settings::_decodeJsonText($out_bad_json);
    is($d_bad->{success}, 0, 'restoreBackupAjax rejects malformed JSON');

    my $out_wrong_plugin = '';
    Plugins::MarantzHTTP::Settings::restoreBackupAjax(undef, { backup_json => '{"plugin":"OtherPlugin","prefs":{"ip":"10.0.0.1"}}' }, sub { $out_wrong_plugin = ${ $_[2] }; });
    my $d_wrong = Plugins::MarantzHTTP::Settings::_decodeJsonText($out_wrong_plugin);
    is($d_wrong->{success}, 0, 'restoreBackupAjax rejects backup from incompatible plugin');

    my $out_no_keys = '';
    Plugins::MarantzHTTP::Settings::restoreBackupAjax(undef, { backup_json => '{"plugin":"MarantzHTTP","prefs":{"foo_bar":"123"}}' }, sub { $out_no_keys = ${ $_[2] }; });
    my $d_nokeys = Plugins::MarantzHTTP::Settings::_decodeJsonText($out_no_keys);
    is($d_nokeys->{success}, 0, 'restoreBackupAjax rejects backup with zero recognized preference keys');
}

# Test restoreBackupAjax valid restore + sanitization + whitelist
{
    my $payload = '{"plugin":"MarantzHTTP","version":"2.6.2","prefs":{"ip":"http://10.0.0.55:8080/goform","port":"abc80","sync_volume":0,"mac_z1":"11:22:33:44:55:66","power_volume_z1":"150","startup_delay_z1":"2,5","quick_select_z1":"mssmart3","r2_enabled":1,"r2_ip":"10.0.0.56","unknown_evil_key":"hack"}}';
    my $out_ok = '';
    Plugins::MarantzHTTP::Settings::restoreBackupAjax(undef, { backup_json => $payload }, sub { $out_ok = ${ $_[2] }; });
    my $d_ok = Plugins::MarantzHTTP::Settings::_decodeJsonText($out_ok);

    is($d_ok->{success}, 1, 'restoreBackupAjax succeeds for valid MarantzHTTP backup');
    is($d_ok->{restored_count}, 9, 'restoreBackupAjax restores exact count of whitelisted keys (9)');
    is($d_ok->{skipped_count}, 1, 'restoreBackupAjax skips unknown_evil_key');
    is($Mock::BackupPrefs::STORE{ip}, '10.0.0.55', 'restoreBackupAjax sanitizes and persists ip');
    is($Mock::BackupPrefs::STORE{port}, '80', 'restoreBackupAjax sanitizes and persists port');
    is($Mock::BackupPrefs::STORE{sync_volume}, 0, 'restoreBackupAjax persists sync_volume=0');
    is($Mock::BackupPrefs::STORE{power_volume_z1}, '98', 'restoreBackupAjax clamps power_volume_z1 to 98');
    is($Mock::BackupPrefs::STORE{startup_delay_z1}, '2.5', 'restoreBackupAjax normalizes startup_delay_z1');
    is($Mock::BackupPrefs::STORE{quick_select_z1}, 'MSSMART3', 'restoreBackupAjax normalizes quick_select_z1');
    is($Mock::BackupPrefs::STORE{r2_enabled}, 1, 'restoreBackupAjax persists r2_enabled=1');
    is($Mock::BackupPrefs::STORE{r2_ip}, '10.0.0.56', 'restoreBackupAjax persists r2_ip');
    ok(!exists $Mock::BackupPrefs::STORE{unknown_evil_key}, 'restoreBackupAjax never writes unwhitelisted pref keys');
}

# Verify basic.html template structure preserves existing tabs/button and adds Backup & Restore tab
{
    my $html_path = "$plugin_root/MarantzHTTP/HTML/EN/plugins/MarantzHTTP/settings/basic.html";
    open(my $fh, '<', $html_path) or die "Cannot read $html_path: $!";
    my $html = do { local $/; <$fh> };
    close($fh);

    ok($html =~ /id="tab_btn_r1"/, 'basic.html preserves tab_btn_r1');
    ok($html =~ /id="tab_btn_r2"/, 'basic.html preserves tab_btn_r2');
    ok($html =~ /id="tab_btn_backup"/, 'basic.html adds tab_btn_backup');
    ok($html =~ /id="tab_panel_backup"/, 'basic.html adds tab_panel_backup');
    ok($html =~ /plugins\/MarantzHTTP\/control\.html/, 'basic.html preserves Open Receiver Bedieningsmenu link');
    ok($html =~ /plugins\/MarantzHTTP\/backup\.json/, 'basic.html wires backup.json endpoint');
    ok($html =~ /plugins\/MarantzHTTP\/restore\.json/, 'basic.html wires restore.json endpoint');
}

print "1..$test_num\n";
exit($failures ? 1 : 0);
