package Plugins::MarantzHTTP::Settings;

use strict;
use warnings;
use base qw(Slim::Web::Settings);

use Slim::Utils::Prefs;
use Slim::Utils::Log;

my $prefs = preferences('plugin.marantzhttp');
my $log   = eval { logger('plugin.marantzhttp') } || eval { Slim::Utils::Log->logger('plugin.marantzhttp') };

my @RECEIVERS = (1, 2);
my @ZONE_KEYS = ('z1', 'z2');

# Cache in memory to ensure 0ms instantaneous page loads
my $cached_playlists = [];
my $last_playlist_scan = 0;
my $cached_dynamic_playlists = [];
my $last_dynamic_scan = 0;

sub name {
    return eval { Slim::Web::HTTP::CSRF->protectName('PLUGIN_MARANTZHTTP') } || 'PLUGIN_MARANTZHTTP';
}

sub page {
    return eval { Slim::Web::HTTP::CSRF->protectURI('plugins/MarantzHTTP/settings/basic.html') } || 'plugins/MarantzHTTP/settings/basic.html';
}

sub _recPrefix { return (($_[0] || 1) == 2) ? 'r2_' : ''; }

sub _buildPrefNames {
    my @names;
    for my $rec (@RECEIVERS) {
        my $prefix = _recPrefix($rec);
        push @names, 'r2_enabled' if $rec == 2;
        push @names, map { "$prefix$_" } qw(ip port sync_volume force_volume_control poll_interval standby_poll_interval telnet_enabled telnet_port custom_names hidden_sources receiver_brand room_eq_type);

        for my $z (@ZONE_KEYS) {
            my @props = qw(mac power_on source quick_select startup_delay);
            push @props, qw(set_sound_mode_on_power sound_mode set_room_preset_on_power room_preset) if $z eq 'z1';
            push @props, qw(
                set_volume_on_power power_volume max_volume pause_on_off_or_source resume_on_source power_off_on_standby power_off_on_idle idle_timeout
                play_playlist_on_power playlist_type playlist dynamic_playlist shuffle play_only_if_empty
            );
            push @names, map { "${prefix}${_}_${z}" } @props;
        }
    }
    return @names;
}

sub prefs {
    return ($prefs, _buildPrefNames());
}

sub formatVolumeWithDb {
    my $val = shift;
    $val = 0 unless defined $val && $val ne '';
    my $v = int($val);
    $v = 0  if $v < 0;
    $v = 98 if $v > 98;
    my $db = $v - 80;
    my $db_str = ($db > 0) ? "+$db dB" : "$db dB";
    return "$v ($db_str)";
}

sub getVolumeOptions {
    my @opts;
    for my $v (reverse 0 .. 98) {
        push @opts, {
            value => "$v",
            label => formatVolumeWithDb($v),
        };
    }
    return \@opts;
}

# Standard input sources available on Marantz & Denon AVRs
sub getDefaultSourcesZ1 {
    return [
        { value => 'SISAT/CBL',       name => 'CBL/SAT' },
        { value => 'SIMPLAY',         name => 'Media Player' },
        { value => 'SICD',            name => 'CD' },
        { value => 'SIAUX1',          name => 'AUX 1' },
        { value => 'SIAUX2',          name => 'AUX 2' },
        { value => 'SIBD',            name => 'Blu-ray' },
        { value => 'SIDVD',           name => 'DVD' },
        { value => 'SITV',            name => 'TV Audio' },
        { value => 'SIHEOS',          name => 'HEOS / Network' },
        { value => 'SISERVER',        name => 'Media Server' },
        { value => 'SINET',           name => 'Internet Radio' },
        { value => 'SIBT',            name => 'Bluetooth' },
        { value => 'SIGAME',          name => 'Game' },
        { value => 'SIPHONO',         name => 'Phono' },
        { value => 'SITUNER',         name => 'Tuner' },
        { value => 'SI8K',            name => '8K HDMI' },
        { value => 'SIUSB/IPOD',      name => 'USB' },
    ];
}

# Supported sound modes on Marantz AVR (matching receiver capabilities)
sub getDefaultSoundModesZ1 {
    return [
        { value => 'MSSTEREO',        name => 'Stereo',          desc => 'Stereo 2-channel playback (with subwoofer/bass management)' },
        { value => 'MSDIRECT',        name => 'Direct',          desc => 'Direct pure playback (shortest signal path)' },
        { value => 'MSPURE DIRECT',   name => 'Pure Direct',     desc => 'Pure Direct (maximum sound quality, display off)' },
        { value => 'MSMCH STEREO',    name => 'Multi Ch Stereo', desc => 'Multi Channel / All Channel Stereo (all speakers)' },
        { value => 'MSDOLBY DIGITAL', name => 'Dolby Surround',  desc => 'Dolby Surround upmixing' },
        { value => 'MSDTS SURROUND',  name => 'DTS Neural:X',    desc => 'DTS Neural:X multi-channel upmixing' },
        { value => 'MSVIRTUAL',       name => 'Virtual',         desc => 'Virtual surround playback' },
    ];
}

# Supported Dirac Live & Audyssey room calibration presets on Marantz/Denon AVR
sub getDefaultRoomPresetsZ1 {
    return [
        { value => 'SPPR 1',            name => 'Speaker Preset 1',         desc => 'Speaker Preset 1 (default Audyssey or Dirac Slot 1 calibration)' },
        { value => 'SPPR 2',            name => 'Speaker Preset 2',         desc => 'Speaker Preset 2 (Dirac Slot 2 or alternative configuration)' },
        { value => 'PSDIRAC 1',         name => 'Dirac Live - Slot 1',      desc => 'Activates Dirac Live filter slot 1' },
        { value => 'PSDIRAC 2',         name => 'Dirac Live - Slot 2',      desc => 'Activates Dirac Live filter slot 2' },
        { value => 'PSDIRAC 3',         name => 'Dirac Live - Slot 3',      desc => 'Activates Dirac Live filter slot 3' },
        { value => 'PSDIRAC OFF',       name => 'Dirac Live - Off',         desc => 'Disables Dirac Live filter' },
        { value => 'PSMULTEQ:AUDYSSEY', name => 'Audyssey - Reference',     desc => 'Audyssey MultEQ Reference target curve' },
        { value => 'PSMULTEQ:FLAT',     name => 'Audyssey - Flat',          desc => 'Audyssey Flat target curve' },
        { value => 'PSMULTEQ:BYP.LR',   name => 'Audyssey - L/R Bypass',    desc => 'Audyssey MultEQ active with Front L/R bypass' },
        { value => 'PSMULTEQ:OFF',      name => 'Audyssey - Off',           desc => 'Disables Audyssey MultEQ room correction' },
        { value => 'PSDYNEQ ON',        name => 'Audyssey Dynamic EQ - On', desc => 'Enables Audyssey Dynamic EQ' },
        { value => 'PSDYNEQ OFF',       name => 'Audyssey Dynamic EQ - Off',desc => 'Disables Audyssey Dynamic EQ' },
    ];
}

sub getDefaultSourcesZ2 {
    return [
        { value => 'Z2NET',          name => 'HEOS / Network' },
        { value => 'Z2SERVER',       name => 'Media Server' },
        { value => 'Z2SAT/CBL',      name => 'CBL/SAT' },
        { value => 'Z2MPLAY',        name => 'Media Player' },
        { value => 'Z2CD',           name => 'CD' },
        { value => 'Z2AUX1',         name => 'AUX 1' },
        { value => 'Z2AUX2',         name => 'AUX 2' },
        { value => 'Z2BD',           name => 'Blu-ray' },
        { value => 'Z2DVD',          name => 'DVD' },
        { value => 'Z2TV',           name => 'TV Audio' },
        { value => 'Z2BT',           name => 'Bluetooth' },
        { value => 'Z2TUNER',        name => 'Tuner' },
        { value => 'Z2SOURCE',       name => 'Follow Main Zone' },
    ];
}

# Smart Select (Marantz) / Quick Select (Denon) presets
sub getDefaultQuickSelectsZ1 {
    return [
        { value => 'MSSMART1', name => 'Marantz Smart Select 1 (MSSMART1)' },
        { value => 'MSSMART2', name => 'Marantz Smart Select 2 (MSSMART2)' },
        { value => 'MSSMART3', name => 'Marantz Smart Select 3 (MSSMART3)' },
        { value => 'MSSMART4', name => 'Marantz Smart Select 4 (MSSMART4)' },
        { value => 'MSQUICK1', name => 'Denon Quick Select 1 (MSQUICK1)' },
        { value => 'MSQUICK2', name => 'Denon Quick Select 2 (MSQUICK2)' },
        { value => 'MSQUICK3', name => 'Denon Quick Select 3 (MSQUICK3)' },
        { value => 'MSQUICK4', name => 'Denon Quick Select 4 (MSQUICK4)' },
        { value => 'MSQUICK5', name => 'Denon Quick Select 5 (MSQUICK5)' },
    ];
}

sub getFilteredQuickSelects {
    my ($zone, $brand) = @_;
    my $list = ($zone && uc($zone) eq 'Z2') ? getDefaultQuickSelectsZ2() : getDefaultQuickSelectsZ1();
    my $b = lc($brand || 'unknown');
    if ($b eq 'marantz') {
        return [ grep { $_->{value} =~ /^(?:MS|Z2)SMART/i } @$list ];
    } elsif ($b eq 'denon') {
        return [ grep { $_->{value} =~ /^(?:MS|Z2)QUICK/i } @$list ];
    }
    return [ @$list ];
}

sub getFilteredRoomPresets {
    my ($room_eq) = @_;
    my $list = getDefaultRoomPresetsZ1();
    my $eq = lc($room_eq || 'both');
    return [] if $eq eq 'none';
    if ($eq eq 'dirac') {
        return [ grep { $_->{value} =~ /^(?:SPPR|PSDIRAC)/i } @$list ];
    } elsif ($eq eq 'audyssey') {
        return [ grep { $_->{value} =~ /^(?:SPPR|PSMULTEQ|PSDYNEQ)/i } @$list ];
    }
    return [ @$list ];
}

sub getDefaultQuickSelectsZ2 {
    return [
        { value => 'Z2SMART1', name => 'Marantz Zone 2 Smart Select 1 (Z2SMART1)' },
        { value => 'Z2SMART2', name => 'Marantz Zone 2 Smart Select 2 (Z2SMART2)' },
        { value => 'Z2SMART3', name => 'Marantz Zone 2 Smart Select 3 (Z2SMART3)' },
        { value => 'Z2SMART4', name => 'Marantz Zone 2 Smart Select 4 (Z2SMART4)' },
        { value => 'Z2QUICK1', name => 'Denon Zone 2 Quick Select 1 (Z2QUICK1)' },
        { value => 'Z2QUICK2', name => 'Denon Zone 2 Quick Select 2 (Z2QUICK2)' },
        { value => 'Z2QUICK3', name => 'Denon Zone 2 Quick Select 3 (Z2QUICK3)' },
        { value => 'Z2QUICK4', name => 'Denon Zone 2 Quick Select 4 (Z2QUICK4)' },
        { value => 'Z2QUICK5', name => 'Denon Zone 2 Quick Select 5 (Z2QUICK5)' },
    ];
}

# Fast, non-blocking scan of LMS in-memory playlists and playlist folder
sub getAvailablePlaylists {
    my $force = shift || 0;
    my $now = time();

    if (!$force && $cached_playlists && ($now - $last_playlist_scan < 60)) {
        return $cached_playlists;
    }

    my %playlists;

    eval {
        require Slim::Control::Request;
        my $req = Slim::Control::Request::executeRequest(undef, ['playlists', 0, 1000]);
        if ($req) {
            my $loop = $req->getResultLoop('playlists_loop') || [];
            for my $item (@$loop) {
                my $title = $item->{playlist} || $item->{title} || '';
                my $url   = $item->{url} || $item->{id} || '';
                my $id    = $url || $title;
                if ($id) {
                    $playlists{$id} = {
                        id    => $id,
                        title => $title || $id,
                        url   => $url,
                    };
                }
            }
        }
    };

    eval {
        my $playlistdir = Slim::Utils::Prefs::preferences('server')->get('playlistdir');
        if ($playlistdir && -d $playlistdir && opendir(my $dh, $playlistdir)) {
            my $count = 0;
            while (my $file = readdir($dh)) {
                last if ++$count > 100;
                next if $file =~ /^\./ || $file !~ /\.(m3u|m3u8|pls|cue)$/i;
                require File::Spec;
                my $full_path = File::Spec->catfile($playlistdir, $file);
                (my $title = $file) =~ s/\.[^.]+$//;
                $playlists{$full_path} ||= {
                    id    => $full_path,
                    title => "$title ($file)",
                    url   => "file://$full_path",
                };
            }
            closedir($dh);
        }
    };

    my @sorted = sort { lc($a->{title}) cmp lc($b->{title}) } values %playlists;
    $cached_playlists = \@sorted;
    $last_playlist_scan = $now;
    return $cached_playlists;
}

sub _stripDynamicPrefix {
    my $str = lc(defined $_[0] ? $_[0] : '');
    $str =~ s/^\s+|\s+$//g;
    $str =~ s/\.(sql|dpl|xml)$//i;
    $str =~ s/^(dplccustom_|dplcustom_|dplusercustom_|sqlplaylist_|dynamicplaylist_|custom_|dplc_|dpl_|sql_)//i;
    return $str;
}

sub _cleanDynamicId {
    my $clean = _stripDynamicPrefix(shift);
    $clean =~ s/[^a-z0-9]//g;
    return $clean;
}

sub _cleanDynamicTitle {
    my $title = lc(defined $_[0] ? $_[0] : '');
    $title =~ s/\s*\([^)]*\)\s*$//;
    my $clean = _stripDynamicPrefix($title);
    $clean =~ s/[^a-z0-9]//g;
    return $clean;
}

sub _matchesDynamicId {
    my ($a, $b) = @_;
    return 0 unless defined $a && defined $b;
    my ($ca, $cb) = (_cleanDynamicId($a), _cleanDynamicId($b));
    return ($ca ne '' && $ca eq $cb) ? 1 : 0;
}

sub _formatDynamicDisplayTitle {
    my $id = shift;
    my $disp = $id;
    $disp =~ s/\.(sql|dpl|xml)$//i;
    $disp =~ s/^(dplccustom_|dplcustom_|dplusercustom_|sqlplaylist_|dynamicplaylist_|custom_|dplc_|dpl_|sql_)//i;
    return ucfirst($disp);
}

sub _mergeDynamicPlaylistEntry {
    my ($store, $id, $title) = @_;
    return unless $id;

    my $clean_k = _cleanDynamicId($id);
    my $clean_t = _cleanDynamicTitle($title);

    for my $k (keys %$store) {
        if (_matchesDynamicId($k, $id) ||
            ($clean_t ne '' && _cleanDynamicTitle($store->{$k}->{title}) eq $clean_t)) {
            if ($id =~ /^(dplccustom_|sqlplaylist_)/i && $store->{$k}->{id} !~ /^(dplccustom_|sqlplaylist_)/i) {
                $store->{$k}->{id} = $id;
            }
            return;
        }
    }

    my $entry_key = $clean_k || lc($id);
    $store->{$entry_key} = {
        id       => $id,
        title    => "$title ($id)",
        clean_id => $clean_k,
    };
}

# Scan available dynamic playlists from Dynamic Playlists plugin (v4.7.1) and Dynamic Playlist Creator (DPLC)
sub getAvailableDynamicPlaylists {
    my $force = shift || 0;
    my $now = time();

    if (!$force && $cached_dynamic_playlists && scalar(@$cached_dynamic_playlists) > 0 && ($now - $last_dynamic_scan < 60)) {
        return $cached_dynamic_playlists;
    }

    my %dynamic_playlists;

    # 1. Disk scan for custom Dynamic Playlist Creator (DPLC) & SQLPlayList files
    eval {
        require File::Spec;
        my @candidate_dirs;
        my @prefs_dirs;
        eval {
            push @prefs_dirs, Slim::Utils::OSDetect::dirsFor('prefs') if Slim::Utils::OSDetect->can('dirsFor');
        };
        push @prefs_dirs, '/var/lib/squeezeboxserver/prefs', '/etc/squeezeboxserver/prefs', '/var/lib/squeezeboxserver/cache';

        for my $pd (@prefs_dirs) {
            next unless $pd && -d $pd;
            for my $sub (
                ['DynamicPlaylistCreator'], ['dynamicplaylistcreator'],
                ['plugin', 'DynamicPlaylistCreator'], ['plugin', 'dynamicplaylistcreator'],
                ['plugin', 'dynamicplaylists'],
                ['SQLPlaylist'], ['plugin', 'SQLPlaylist'], ['plugin', 'sqlplaylist']
            ) {
                push @candidate_dirs, File::Spec->catdir($pd, @$sub);
            }
        }

        eval {
            my $dplc_custom = Slim::Utils::Prefs::preferences('plugin.dynamicplaylistcreator')->get('customdir');
            push @candidate_dirs, $dplc_custom if $dplc_custom && -d $dplc_custom;
            my $dplc_parent = Slim::Utils::Prefs::preferences('plugin.dynamicplaylistcreator')->get('parentfolder');
            if ($dplc_parent && -d $dplc_parent) {
                push @candidate_dirs, File::Spec->catdir($dplc_parent, 'DynamicPlaylistCreator'), $dplc_parent;
            }
            for my $pname ('plugin.dynamicplaylist', 'plugin.sqlplaylist') {
                my $cdir = Slim::Utils::Prefs::preferences($pname)->get('customdir');
                push @candidate_dirs, $cdir if $cdir && -d $cdir;
            }
        };

        eval {
            my $playlistdir = Slim::Utils::Prefs::preferences('server')->get('playlistdir');
            if ($playlistdir && -d $playlistdir) {
                for my $sub (qw(DynamicPlaylistCreator dynamicplaylistcreator DynamicPlayLists dynamicplaylists dynamic SQLPlaylist sqlplaylist)) {
                    push @candidate_dirs, File::Spec->catdir($playlistdir, $sub);
                }
                push @candidate_dirs, $playlistdir;
            }
        };

        my %seen_dirs;
        for my $dir (@candidate_dirs) {
            next unless $dir && -d $dir && !$seen_dirs{$dir}++;
            next unless opendir(my $dh, $dir);
            my @files = readdir($dh);
            closedir($dh);

            for my $file (@files) {
                next if $file =~ /^\./ || $file !~ /\.(sql|dpl)$/i;
                (my $base = $file) =~ s/\.[^.]+$//;

                my $clean_title = '';
                for my $xp (File::Spec->catfile($dir, "$base.xml"), File::Spec->catfile($dir, "$base.customvalues.xml")) {
                    if (-f $xp && open(my $xfh, '<', $xp)) {
                        my $xml_content = do { local $/; <$xfh> };
                        close($xfh);
                        if ($xml_content =~ /<name>(.*?)<\/name>/i || $xml_content =~ /<title>(.*?)<\/title>/i) {
                            $clean_title = $1;
                            last;
                        }
                    }
                }

                if (!$clean_title && open(my $sfh, '<', File::Spec->catfile($dir, $file))) {
                    my $lines = 0;
                    while (my $line = <$sfh>) {
                        last if ++$lines > 30;
                        if ($line =~ /--\s*(?:Playlist(?:Name)?|Name)\s*:\s*(.*)/i) {
                            ($clean_title = $1) =~ s/^\s+|\s+$//g;
                            last;
                        }
                    }
                    close($sfh);
                }

                if (!$clean_title) {
                    ($clean_title = $base) =~ s/_/ /g;
                    $clean_title =~ s/\b(\w)/\U$1/g;
                }

                my $is_sqlplaylist = ($dir =~ /sqlplaylist/i);
                my $full_id = ($is_sqlplaylist ? 'sqlplaylist_' : 'dplccustom_') . lc($base);
                my $canonical_key = _cleanDynamicId($full_id) || lc($full_id);
                $dynamic_playlists{$canonical_key} = {
                    id       => $full_id,
                    title    => "$clean_title ($full_id)",
                    raw_name => $base,
                    clean_id => _cleanDynamicId($full_id),
                    source   => $is_sqlplaylist ? 'SQLPlaylist' : 'Dynamic Playlist Creator',
                };
            }
        }
    };

    # 2. Query Dynamic Playlists via LMS Slim::Control::Request
    eval {
        require Slim::Control::Request;
        my $client = eval {
            Slim::Player::Client::getClient($prefs->get('mac_z1'))
            || Slim::Player::Client::getClient($prefs->get('r2_mac_z1'))
            || Slim::Player::Client::getFirst();
        };

        for my $cmd (
            ['dynamicplaylist', 'playlists', 0, 1000],
            ['dynamicplaylists', 0, 1000],
            ['dynamicplaylist', 'items', 0, 1000],
        ) {
            my $req = Slim::Control::Request::executeRequest($client, $cmd);
            next unless $req;
            for my $loop_name (qw(playlists_loop dynamicplaylists_loop playlist_loop item_loop items_loop loop)) {
                my $loop = $req->getResultLoop($loop_name);
                next unless $loop && ref($loop) eq 'ARRAY' && scalar(@$loop) > 0;
                for my $item (@$loop) {
                    my $id    = ref($item) eq 'HASH' ? ($item->{id} || $item->{playlist} || $item->{cmd}) : $item;
                    my $title = ref($item) eq 'HASH' ? ($item->{title} || $item->{name} || $id) : $id;
                    _mergeDynamicPlaylistEntry(\%dynamic_playlists, $id, $title);
                }
            }
        }
    };

    # 3. Direct Perl module examination for active Dynamic Playlists
    eval {
        require Slim::Utils::PluginManager;
        for my $pkg ('Plugins::DynamicPlayLists::Plugin', 'Plugins::DynamicPlaylistCreator::Plugin', 'Plugins::SQLPlayList::Plugin') {
            next unless (Slim::Utils::PluginManager->isEnabled($pkg) || eval "require $pkg; 1") && $pkg->can('getPlaylists');
            my $client = eval { Slim::Player::Client::getFirst() };
            my $list   = eval { $pkg->getPlaylists($client) };
            next unless $list && ref($list) eq 'ARRAY';
            for my $item (@$list) {
                my $id   = ref($item) eq 'HASH' ? ($item->{id} || $item->{name}) : $item;
                my $name = ref($item) eq 'HASH' ? ($item->{title} || $item->{name} || $id) : $id;
                _mergeDynamicPlaylistEntry(\%dynamic_playlists, $id, $name);
            }
        }
    };

    # 4. Retain currently configured manual playlist preferences
    for my $rec (@RECEIVERS) {
        my $prefix = _recPrefix($rec);
        for my $z (@ZONE_KEYS) {
            my $saved = $prefs->get("${prefix}dynamic_playlist_${z}");
            next unless $saved && $saved ne '' && $saved ne '__CUSTOM__';
            my $already = grep { _matchesDynamicId($_, $saved) || _matchesDynamicId($dynamic_playlists{$_}->{id}, $saved) } keys %dynamic_playlists;
            next if $already;
            my $clean_k = _cleanDynamicId($saved) || lc($saved);
            $dynamic_playlists{$clean_k} = {
                id       => $saved,
                title    => _formatDynamicDisplayTitle($saved) . " ($saved)",
                clean_id => $clean_k,
            };
        }
    }

    # 5. Fallback presets
    if (scalar(keys %dynamic_playlists) == 0) {
        for my $p (
            { id => 'randomtracks',           title => 'Random Tracks (randomtracks)' },
            { id => 'toprated',               title => 'Top Rated (toprated)' },
            { id => 'forgottenfavorites',     title => 'Forgotten Favorites (forgottenfavorites)' },
            { id => 'unplayedtracks',         title => 'Unplayed Tracks (unplayedtracks)' },
        ) {
            $dynamic_playlists{_cleanDynamicId($p->{id}) || lc($p->{id})} = $p;
        }
    }

    # 6. Deduplicate entries
    my (%seen_id, %seen_title, @deduped);
    for my $p (values %dynamic_playlists) {
        next unless $p && ref($p) eq 'HASH' && $p->{id};
        my $clean_id    = _cleanDynamicId($p->{id});
        my $clean_title = _cleanDynamicTitle($p->{title} || $p->{id});
        next if ($clean_id ne '' && $seen_id{$clean_id}++);
        next if ($clean_title ne '' && $seen_title{$clean_title}++);
        push @deduped, $p;
    }

    my @sorted = sort { lc($a->{title}) cmp lc($b->{title}) } @deduped;
    $cached_dynamic_playlists = \@sorted;
    $last_dynamic_scan = $now;
    return $cached_dynamic_playlists;
}

sub _sendJsonResponse {
    my ($classOrClient, $params, $callback, $httpClient, $response, $data, $fallback_json) = @_;

    my $json_text = eval {
        require JSON::XS;
        JSON::XS::encode_json($data);
    } || eval {
        require JSON;
        JSON::encode_json($data);
    } || eval {
        require JSON::PP;
        JSON::PP::encode_json($data);
    } || $fallback_json || '{}';

    if (!defined $response && defined $httpClient && eval { $httpClient->can('content_type') }) {
        $response = $httpClient;
    }

    if (defined $response && ref($response) && eval { $response->can('content_type') }) {
        $response->content_type('application/json; charset=utf-8');
        eval { $response->header('Cache-Control' => 'no-cache, no-store, must-revalidate'); };
        eval { $response->header('Pragma' => 'no-cache'); };
    }

    return $callback->($classOrClient, $params, \$json_text, $httpClient, $response) if ref($callback) eq 'CODE';
    return \$json_text;
}

sub _sanitizeIp {
    my $ip = shift;
    return '' unless defined $ip;
    $ip =~ s/^\s+|\s+$//g;
    $ip =~ s{^https?://}{}i;
    $ip =~ s{/.*$}{};
    $ip =~ s{:[0-9]+$}{};
    return $ip;
}

sub _sanitizePort {
    my $port = shift;
    return '8080' unless defined $port;
    $port =~ s/^\s+|\s+$//g;
    $port =~ s/[^0-9]//g;
    return $port ne '' ? $port : '8080';
}

sub _normalizeMac {
    my $mac = lc(defined $_[0] ? $_[0] : '');
    $mac =~ s/[^a-f0-9]//g;
    return $mac;
}

# AJAX endpoint to return playlists JSON for dynamic button refresh
sub getPlaylistsAjax {
    my ($classOrClient, $params, $callback, $httpClient, $response) = @_;

    my $has_dpl_plugin = 0;
    eval {
        require Slim::Utils::PluginManager;
        $has_dpl_plugin = Slim::Utils::PluginManager->isEnabled('Plugins::DynamicPlayLists::Plugin') ? 1 : 0;
    };

    return _sendJsonResponse($classOrClient, $params, $callback, $httpClient, $response, {
        success              => 1,
        playlists            => getAvailablePlaylists(1),
        dynamic_playlists    => getAvailableDynamicPlaylists(1),
        dpl_plugin_installed => $has_dpl_plugin,
    }, '{"success":1,"playlists":[],"dynamic_playlists":[]}');
}

# AJAX endpoint to fetch custom renamed input sources from receiver
# Fallback order: POST AppCommand.xml -> GET formMainZone_MainZoneXml.xml -> Telnet SSFUN ?
sub fetchCustomNamesAjax {
    my ($classOrClient, $params, $callback, $httpClient, $response) = @_;
    my $rec_idx    = (defined $params && defined $params->{rec} && $params->{rec} =~ /^\s*2\s*$/) ? 2 : 1;
    my $prefix     = _recPrefix($rec_idx);
    my $default_ip = $prefs->get("${prefix}ip");
    my $def_port   = $prefs->get("${prefix}port") || '8080';
    my $def_tport  = $prefs->get("${prefix}telnet_port") || '23';
    my $ip         = _sanitizeIp((defined $params && $params->{ip}) ? $params->{ip} : $default_ip);
    my $port       = _sanitizePort((defined $params && $params->{port}) ? $params->{port} : $def_port);
    my $tport      = _sanitizePort((defined $params && $params->{telnet_port}) ? $params->{telnet_port} : $def_tport);
    $tport = '23' if !$tport || $tport > 65535;

    my $reply = sub {
        return _sendJsonResponse($classOrClient, $params, $callback, $httpClient, $response, shift, '{"success":0}');
    };

    unless ($ip) {
        return $reply->({
            success  => 0,
            receiver => $rec_idx,
            error    => "Receiver $rec_idx IP address is not configured",
        });
    }

    eval { require Plugins::MarantzHTTP::Plugin; } unless Plugins::MarantzHTTP::Plugin->can('parseAppCommandRenameXml');

    my $reply_with_entries = sub {
        my ($method, $entries) = @_;
        $entries ||= [];
        my @active  = grep { !$_->{deleted} } @$entries;
        my @deleted = grep {  $_->{deleted} } @$entries;
        my @renamed = grep { $_->{renamed} } @active;
        my $formatted         = join('; ', map { "$_->{key}=$_->{name}" } @renamed);
        my $deleted_formatted = join('; ', map { $_->{key} } @deleted);
        my $rp = _recPrefix($rec_idx);
        if ($method ne 'Telnet SSFUN') {
            eval { $prefs->set("${rp}hidden_sources", $deleted_formatted); };
        } else {
            $deleted_formatted = $prefs->get("${rp}hidden_sources") || '';
        }
        return $reply->({
            success           => 1,
            receiver          => $rec_idx,
            method            => $method,
            total_sources     => scalar(@active),
            renamed_count     => scalar(@renamed),
            renamed           => [ map { { key => $_->{key}, norm => $_->{norm}, name => $_->{name} } } @renamed ],
            formatted         => $formatted,
            deleted_count     => scalar(@deleted),
            deleted           => [ map { { key => $_->{key}, norm => $_->{norm}, name => $_->{name} } } @deleted ],
            deleted_formatted => $deleted_formatted,
        });
    };

    my $try_telnet = sub {
        eval {
            Plugins::MarantzHTTP::Plugin::queryTelnetSourceNamesAsync($rec_idx, $ip, $tport, sub {
                my $lines = shift || [];
                my $entries = Plugins::MarantzHTTP::Plugin::parseTelnetSsfunLines($lines);
                if (@$entries) {
                    $reply_with_entries->('Telnet SSFUN', $entries);
                } else {
                    $reply->({
                        success  => 0,
                        receiver => $rec_idx,
                        error    => "Receiver $rec_idx did not return source names via HTTP or Telnet ($ip:$port / $tport)",
                    });
                }
            });
        };
        if ($@) {
            $reply->({
                success  => 0,
                receiver => $rec_idx,
                error    => "Fetch error: $@",
            });
        }
    };

    my $try_mainzone = sub {
        my ($mz_port, $next_cb) = @_;
        my $mz_url = "http://$ip:$mz_port/goform/formMainZone_MainZoneXml.xml";
        eval {
            require Slim::Networking::SimpleAsyncHTTP;
            my $http = Slim::Networking::SimpleAsyncHTTP->new(
                sub {
                    my $res = shift;
                    my $xml = eval { $res->content() } || eval { $res->result() } || '';
                    my $entries = Plugins::MarantzHTTP::Plugin::parseMainZoneRenameXml($xml);
                    if (@$entries) {
                        $reply_with_entries->('MainZoneXml.xml', $entries);
                    } else {
                        $next_cb->();
                    }
                },
                sub { $next_cb->(); },
                { timeout => 3 }
            );
            $http->get($mz_url);
        };
        if ($@) {
            $next_cb->();
        }
    };

    my $try_mainzone_chain = sub {
        $try_mainzone->($port, sub {
            if ($port ne '80') {
                $try_mainzone->('80', $try_telnet);
            } else {
                $try_telnet->();
            }
        });
    };

    # Step 1: POST AppCommand.xml (2016+ Denon/Marantz receivers)
    my $app_url  = "http://$ip:$port/goform/AppCommand.xml";
    my $app_body = qq{<?xml version="1.0" encoding="utf-8"?><tx><cmd id="1">GetRenameSource</cmd><cmd id="2">GetDeletedSource</cmd></tx>};
    eval {
        require Slim::Networking::SimpleAsyncHTTP;
        my $http = Slim::Networking::SimpleAsyncHTTP->new(
            sub {
                my $res = shift;
                my $xml = eval { $res->content() } || eval { $res->result() } || '';
                my $entries = Plugins::MarantzHTTP::Plugin::parseAppCommandRenameXml($xml);
                if (@$entries) {
                    $reply_with_entries->('AppCommand.xml', $entries);
                } else {
                    $try_mainzone_chain->();
                }
            },
            sub { $try_mainzone_chain->(); },
            { timeout => 3 }
        );
        $http->post($app_url, 'Content-Type' => 'text/xml; charset=utf-8', $app_body);
    };
    if ($@) {
        $try_mainzone_chain->();
    }
    return undef;
}

# AJAX endpoint to discover Denon & Marantz AVRs on the local network via SSDP + subnet fallback
sub discoverReceiversAjax {
    my ($classOrClient, $params, $callback, $httpClient, $response) = @_;

    my $rec_idx = (defined $params && defined $params->{rec} && $params->{rec} =~ /^\s*2\s*$/) ? 2 : 1;
    my $timeout = (defined $params && $params->{timeout} && $params->{timeout} =~ /^\d+(?:\.\d+)?$/)
        ? (0 + $params->{timeout})
        : 1.6;
    $timeout = 0.4 if $timeout < 0.4;
    $timeout = 4.0 if $timeout > 4.0;

    my $ip_hint = (defined $params && $params->{ip}) ? _sanitizeIp($params->{ip}) : '';
    my $client_ip = '';
    if (defined $httpClient && ref($httpClient)) {
        $client_ip = eval { $httpClient->peerhost() } || '';
        $client_ip = _sanitizeIp($client_ip) if $client_ip;
    }

    my $reply = sub {
        return _sendJsonResponse($classOrClient, $params, $callback, $httpClient, $response, shift, '{"success":0,"count":0,"receivers":[]}');
    };

    eval { require Plugins::MarantzHTTP::Plugin; } unless Plugins::MarantzHTTP::Plugin->can('discoverReceiversAsync');

    my $sync_result;
    eval {
        Plugins::MarantzHTTP::Plugin::discoverReceiversAsync(sub {
            my ($receivers, $meta) = @_;
            $receivers ||= [];
            $meta      ||= {};
            my $payload = {
                success         => ($meta->{error} ? 0 : 1),
                receiver        => $rec_idx,
                count           => scalar(@$receivers),
                receivers       => $receivers,
                method          => $meta->{method} || 'ssdp',
                scanned_ips     => $meta->{scanned_ips} || 0,
                scanned_subnets => $meta->{scanned_subnets} || [],
                raw_packets     => $meta->{raw_packets} || 0,
                ($meta->{error} ? (error => $meta->{error}) : ()),
            };
            $sync_result = $reply->($payload);
        }, {
            timeout   => $timeout,
            ip_hint   => $ip_hint,
            client_ip => $client_ip,
        });
    };
    if ($@) {
        return $reply->({
            success   => 0,
            receiver  => $rec_idx,
            count     => 0,
            receivers => [],
            error     => "Discovery error: $@",
        });
    }
    return $sync_result;
}

# AJAX endpoint to detect receiver capabilities (supports rec=1 or rec=2, or custom IP/port)
sub detectReceiverAjax {
    my ($classOrClient, $params, $callback, $httpClient, $response) = @_;

    my $rec_idx    = (defined $params && defined $params->{rec} && $params->{rec} =~ /^\s*2\s*$/) ? 2 : 1;
    my $prefix     = _recPrefix($rec_idx);
    my $default_ip = $prefs->get("${prefix}ip");
    my $def_port   = $prefs->get("${prefix}port") || '8080';

    my $ip   = _sanitizeIp((defined $params && $params->{ip}) ? $params->{ip} : $default_ip);
    my $port = _sanitizePort((defined $params && $params->{port}) ? $params->{port} : $def_port);

    my $sound_modes = getDefaultSoundModesZ1();
    my $reply = sub {
        return _sendJsonResponse($classOrClient, $params, $callback, $httpClient, $response, shift, '{"success":0}');
    };

    unless ($ip) {
        return $reply->({
            success     => 0,
            receiver    => $rec_idx,
            error       => "Receiver $rec_idx IP address is not configured",
            sound_modes => $sound_modes,
        });
    }

    my $url_status   = "http://$ip:$port/goform/formMainZone_MainZoneXmlStatusLite.xml";
    my $url_fallback = "http://$ip:$port/goform/formMainZone_MainZoneXmlStatus.xml";

    my $parse_and_reply = sub {
        my $content = shift;
        my $power = 'UNKNOWN';
        if ($content =~ /<ZonePower>(?:<value>)?([^<]+)/i || $content =~ /<Power>(?:<value>)?([^<]+)/i) {
            $power = uc($1);
        }

        my $surround = '';
        if ($content =~ /<selectSurround>(?:<value>)?([^<]+)/i || $content =~ /<SurroundMode>(?:<value>)?([^<]+)/i) {
            ($surround = uc($1)) =~ s/^\s+|\s+$//g;
        }

        my $model = "Marantz / Denon AVR ($rec_idx)";
        if ($content =~ /<ModelName>(?:<value>)?([^<]+)/i || $content =~ /<ManualModelName>(?:<value>)?([^<]+)/i || $content =~ /<DeviceModel>(?:<value>)?([^<]+)/i || $content =~ /<FriendlyName>(?:<value>)?([^<]+)/i) {
            ($model = $1) =~ s/^\s+|\s+$//g;
        }
        my $detected_brand = '';
        if ($content =~ /<BrandCode>(?:<value>)?\s*(\d+)\s*<\/(?:value|BrandCode)>/i) {
            $detected_brand = (int($1) == 0) ? 'denon' : (int($1) == 1 ? 'marantz' : '');
        }
        eval {
            require Plugins::MarantzHTTP::Plugin;
            Plugins::MarantzHTTP::Plugin::_recordReceiverDeviceInfo($rec_idx, $content);
            $detected_brand ||= Plugins::MarantzHTTP::Plugin::detectBrandFromText($model);
            $detected_brand ||= Plugins::MarantzHTTP::Plugin::getEffectiveReceiverBrand($rec_idx);
        };

        my $detected_cmd = 'MSSTEREO';
        if ($surround) {
            if    ($surround =~ /PURE.*DIRECT/i || $surround eq 'PURE DIRECT') { $detected_cmd = 'MSPURE DIRECT'; }
            elsif ($surround =~ /DIRECT/i)                                    { $detected_cmd = 'MSDIRECT'; }
            elsif ($surround =~ /(?:MCH|MULTI|ALL).*STEREO/i || $surround eq 'MULTI CH STEREO' || $surround eq 'MCH STEREO') { $detected_cmd = 'MSMCH STEREO'; }
            elsif ($surround =~ /DOLBY/i)                                     { $detected_cmd = 'MSDOLBY DIGITAL'; }
            elsif ($surround =~ /NEURAL/i || $surround eq 'DTS SURROUND')     { $detected_cmd = 'MSDTS SURROUND'; }
            elsif ($surround =~ /VIRTUAL/i)                                   { $detected_cmd = 'MSVIRTUAL'; }
            elsif ($surround =~ /STEREO/i)                                    { $detected_cmd = 'MSSTEREO'; }
            else                                                              { $detected_cmd = "MS$surround"; }
        }

        my $telnet_status = 'disabled';
        eval {
            require Plugins::MarantzHTTP::Plugin;
            $telnet_status = Plugins::MarantzHTTP::Plugin::getTelnetStatus($rec_idx);
        };

        my $send_final = sub {
            my ($final_model, $final_brand) = @_;
            my $room_eq = eval {
                require Plugins::MarantzHTTP::Plugin;
                Plugins::MarantzHTTP::Plugin::getEffectiveRoomEq($rec_idx);
            } || 'both';
            $reply->({
                success            => 1,
                receiver           => $rec_idx,
                ip                 => $ip,
                port               => $port,
                model              => $final_model,
                detected_brand     => ($final_brand && $final_brand ne 'unknown') ? $final_brand : '',
                room_eq            => $room_eq,
                power              => $power,
                current_sound_mode => $surround || 'Stereo',
                detected_cmd       => $detected_cmd,
                sound_modes        => $sound_modes,
                telnet_status      => $telnet_status,
            });
        };

        if (!$detected_brand || $detected_brand eq 'unknown') {
            my $di_url = "http://$ip:$port/goform/Deviceinfo.xml";
            my $di_http = Slim::Networking::SimpleAsyncHTTP->new(
                sub {
                    my $dres = shift;
                    my $dc = eval { $dres->content() } || eval { $dres->result() } || '';
                    my $dm = $model;
                    my $db = $detected_brand;
                    if ($dc) {
                        eval {
                            require Plugins::MarantzHTTP::Plugin;
                            Plugins::MarantzHTTP::Plugin::_recordReceiverDeviceInfo($rec_idx, $dc);
                            $dm = Plugins::MarantzHTTP::Plugin::getDetectedReceiverModel($rec_idx) || $dm;
                            $db = Plugins::MarantzHTTP::Plugin::getEffectiveReceiverBrand($rec_idx);
                        };
                    }
                    $send_final->($dm, $db);
                },
                sub { $send_final->($model, $detected_brand); },
                { timeout => 2 }
            );
            $di_http->get($di_url);
            return;
        }
        $send_final->($model, $detected_brand);
    };

    eval {
        require Slim::Networking::SimpleAsyncHTTP;
        my $http = Slim::Networking::SimpleAsyncHTTP->new(
            sub {
                my $res = shift;
                my $content = eval { $res->content() } || eval { $res->result() } || '';
                $parse_and_reply->($content);
            },
            sub {
                my ($http, $err) = @_;
                my $http2 = Slim::Networking::SimpleAsyncHTTP->new(
                    sub {
                        my $res2 = shift;
                        my $c2 = eval { $res2->content() } || eval { $res2->result() } || '';
                        $parse_and_reply->($c2);
                    },
                    sub {
                        my ($h2, $err2) = @_;
                        $reply->({
                            success     => 0,
                            receiver    => $rec_idx,
                            error       => $err2 || $err || "Connection timed out or Receiver $rec_idx unreachable at $ip:$port",
                            ip          => $ip,
                            port        => $port,
                            sound_modes => $sound_modes,
                        });
                    },
                    { timeout => 3 }
                );
                $http2->get($url_fallback);
            },
            { timeout => 3 }
        );
        $http->get($url_status);
    };

    if ($@) {
        return $reply->({
            success     => 0,
            receiver    => $rec_idx,
            error       => "HTTP error: $@",
            sound_modes => $sound_modes,
        });
    }
    return undef;
}

sub _decodeJsonText {
    my $raw = shift;
    return undef unless defined $raw && $raw ne '';

    my $decoded = eval {
        require JSON::XS;
        JSON::XS::decode_json($raw);
    };
    return $decoded if !$@ && defined $decoded;

    $decoded = eval {
        require JSON;
        JSON::decode_json($raw);
    };
    return $decoded if !$@ && defined $decoded;

    $decoded = eval {
        require JSON::PP;
        JSON::PP->new->utf8(0)->decode($raw);
    };
    return $decoded if !$@ && defined $decoded;

    $decoded = eval {
        require JSON::PP;
        JSON::PP::decode_json($raw);
    };
    return $decoded if !$@ && defined $decoded;

    return undef;
}

sub _isBoolPrefKey {
    my $k = shift || '';
    return 1 if $k eq 'r2_enabled';
    return 1 if $k =~ /^(?:r2_)?(?:sync_volume|force_volume_control|telnet_enabled)$/;
    return 1 if $k =~ /^(?:r2_)?(?:power_on|set_sound_mode_on_power|set_room_preset_on_power|set_volume_on_power|pause_on_off_or_source|resume_on_source|power_off_on_standby|power_off_on_idle|play_playlist_on_power|shuffle|play_only_if_empty)_z[12]$/;
    return 0;
}

sub _buildBackupPayload {
    my %pref_map;
    for my $k (_buildPrefNames()) {
        my $v = $prefs->get($k);
        if (_isBoolPrefKey($k)) {
            $pref_map{$k} = $v ? 1 : 0;
        } else {
            $pref_map{$k} = defined $v ? "$v" : '';
        }
    }

    my @t = gmtime(time());
    my $iso = sprintf('%04d-%02d-%02dT%02d:%02d:%02dZ', $t[5] + 1900, $t[4] + 1, $t[3], $t[2], $t[1], $t[0]);
    my $ver = '2.6.3';
    eval {
        no warnings 'once';
        $ver = $Plugins::MarantzHTTP::Plugin::VERSION if defined $Plugins::MarantzHTTP::Plugin::VERSION;
    };

    return {
        success     => 1,
        plugin      => 'MarantzHTTP',
        version     => $ver,
        exported_at => $iso,
        pref_count  => scalar(keys %pref_map),
        prefs       => \%pref_map,
    };
}

# AJAX endpoint to export all MarantzHTTP plugin preferences as JSON
sub exportBackupAjax {
    my ($classOrClient, $params, $callback, $httpClient, $response) = @_;

    my $resp_obj = $response;
    if (!defined $resp_obj && defined $httpClient && eval { $httpClient->can('header') }) {
        $resp_obj = $httpClient;
    }
    if ($params && $params->{download} && defined $resp_obj && ref($resp_obj) && eval { $resp_obj->can('header') }) {
        eval { $resp_obj->header('Content-Disposition' => 'attachment; filename="marantzhttp-backup.json"'); };
    }

    return _sendJsonResponse($classOrClient, $params, $callback, $httpClient, $response, _buildBackupPayload(), '{"success":0,"prefs":{}}');
}

# AJAX endpoint to validate, sanitize, and restore MarantzHTTP plugin preferences from JSON
sub restoreBackupAjax {
    my ($classOrClient, $params, $callback, $httpClient, $response) = @_;

    my $reply = sub {
        return _sendJsonResponse($classOrClient, $params, $callback, $httpClient, $response, shift, '{"success":0}');
    };

    my $raw_json = '';
    if ($params && ref($params) eq 'HASH') {
        for my $field (qw(backup_json json data)) {
            if (defined $params->{$field} && $params->{$field} ne '') {
                $raw_json = $params->{$field};
                last;
            }
        }
    }
    if ($raw_json eq '' && defined $httpClient && ref($httpClient)) {
        for my $method (qw(requestBody content body)) {
            if (eval { $httpClient->can($method) }) {
                my $cand = eval { $httpClient->$method() };
                if (defined $cand && !ref($cand) && $cand =~ /^\s*\{/) {
                    $raw_json = $cand;
                    last;
                }
            }
        }
    }

    if (!defined $raw_json || $raw_json =~ /^\s*$/) {
        return $reply->({
            success => 0,
            error   => 'Backup JSON is empty',
        });
    }

    my $decoded = _decodeJsonText($raw_json);
    if (!$decoded || ref($decoded) ne 'HASH') {
        return $reply->({
            success => 0,
            error   => 'Invalid JSON backup format',
        });
    }

    if (defined $decoded->{plugin} && $decoded->{plugin} ne '' && $decoded->{plugin} ne 'MarantzHTTP') {
        return $reply->({
            success => 0,
            error   => "Incompatible backup plugin: $decoded->{plugin} (expected MarantzHTTP)",
        });
    }

    my $source_prefs = (exists $decoded->{prefs} && ref($decoded->{prefs}) eq 'HASH')
        ? $decoded->{prefs}
        : $decoded;

    my %allowed = map { $_ => 1 } _buildPrefNames();
    my %meta_keys = map { $_ => 1 } qw(success plugin version exported_at pref_count prefs);
    my $san_params = {};
    my @matched_keys;
    my @skipped_keys;

    for my $k (sort keys %$source_prefs) {
        if (!$allowed{$k}) {
            push @skipped_keys, $k unless $meta_keys{$k};
            next;
        }
        my $v = $source_prefs->{$k};
        next if ref($v);
        $san_params->{"pref_$k"} = defined $v ? "$v" : '';
        push @matched_keys, $k;
    }

    if (scalar(@matched_keys) == 0) {
        return $reply->({
            success => 0,
            error   => 'No valid MarantzHTTP preferences found in backup',
        });
    }

    _sanitizeSubmittedParams($san_params);

    my %restored_prefs;
    for my $k (@matched_keys) {
        my $val = $san_params->{"pref_$k"};
        if (_isBoolPrefKey($k)) {
            $val = (defined $val && $val ne '' && $val ne '0' && lc($val) ne 'false') ? 1 : 0;
        } else {
            $val = defined $val ? "$val" : '';
        }
        $prefs->set($k, $val);
        $restored_prefs{$k} = $val;
    }

    eval {
        require Plugins::MarantzHTTP::Plugin;
        Plugins::MarantzHTTP::Plugin::syncTelnetConnections();
        Plugins::MarantzHTTP::Plugin::checkAndManagePolling();
        Plugins::MarantzHTTP::Plugin::pollActiveMarantzZones();
    };

    return $reply->({
        success        => 1,
        restored_count => scalar(@matched_keys),
        skipped_count  => scalar(@skipped_keys),
        skipped_keys   => \@skipped_keys,
        prefs          => \%restored_prefs,
    });
}

# Non-blocking page render: zero network delays, instant load time
sub beforeRender {
    my ($class, $params) = @_;

    $params->{volume_options} = getVolumeOptions();

    for my $rec (@RECEIVERS) {
        my $rp = _recPrefix($rec);
        my $custom_raw = $prefs->get("${rp}custom_names") || '';
        my $apply_custom = sub {
            my $list = shift;
            return [ map {
                my $c = '';
                eval {
                    require Plugins::MarantzHTTP::Plugin;
                    $c = Plugins::MarantzHTTP::Plugin::getCustomInputLabel($rec, $_->{value}, '');
                };
                { value => $_->{value}, default_name => $_->{name}, name => ($c ? "$c ($_->{name})" : $_->{name}) };
            } @$list ];
        };
        $params->{"sources_${rp}z1"}       = $apply_custom->(getDefaultSourcesZ1());
        $params->{"sources_${rp}z2"}       = $apply_custom->(getDefaultSourcesZ2());
        my $eff_brand = 'unknown';
        my $eff_eq    = 'both';
        my $det_model = '';
        eval {
            require Plugins::MarantzHTTP::Plugin;
            $eff_brand = Plugins::MarantzHTTP::Plugin::getEffectiveReceiverBrand($rec);
            $eff_eq    = Plugins::MarantzHTTP::Plugin::getEffectiveRoomEq($rec);
            $det_model = Plugins::MarantzHTTP::Plugin::getDetectedReceiverModel($rec);
        };
        $params->{"detected_brand_${rp}"}  = $eff_brand;
        $params->{"detected_model_${rp}"}  = $det_model;
        $params->{"effective_roomeq_${rp}"} = $eff_eq;

        my $qs1 = getFilteredQuickSelects('MV', $eff_brand);
        my $cur_qs1 = $prefs->get("${rp}quick_select_z1");
        if ($cur_qs1 && !grep { $_->{value} eq $cur_qs1 } @$qs1) {
            my ($orig) = grep { $_->{value} eq $cur_qs1 } @{ getDefaultQuickSelectsZ1() };
            unshift @$qs1, $orig || { value => $cur_qs1, name => "$cur_qs1 (Saved)" };
        }
        $params->{"quick_selects_${rp}z1"} = $qs1;

        my $qs2 = getFilteredQuickSelects('Z2', $eff_brand);
        my $cur_qs2 = $prefs->get("${rp}quick_select_z2");
        if ($cur_qs2 && !grep { $_->{value} eq $cur_qs2 } @$qs2) {
            my ($orig) = grep { $_->{value} eq $cur_qs2 } @{ getDefaultQuickSelectsZ2() };
            unshift @$qs2, $orig || { value => $cur_qs2, name => "$cur_qs2 (Saved)" };
        }
        $params->{"quick_selects_${rp}z2"} = $qs2;

        $params->{"sound_modes_${rp}z1"}  = [ @{ getDefaultSoundModesZ1() } ];
        my $rps = ($eff_eq eq 'none') ? getDefaultRoomPresetsZ1() : getFilteredRoomPresets($eff_eq);
        $params->{"room_presets_${rp}z1"} = $rps;

        my $sm_val = $prefs->get("${rp}sound_mode_z1");
        my $sm_list = $params->{"sound_modes_${rp}z1"};
        if ($sm_val && !grep { $_->{value} eq $sm_val } @$sm_list) {
            unshift @$sm_list, { value => $sm_val, name => "$sm_val (Custom)", desc => 'Custom sound mode' };
        }

        my $rp_val = $prefs->get("${rp}room_preset_z1");
        my $rp_list = $params->{"room_presets_${rp}z1"};
        if ($rp_val && !grep { $_->{value} eq $rp_val } @$rp_list) {
            unshift @$rp_list, { value => $rp_val, name => "$rp_val (Custom)", desc => 'Custom room preset' };
        }
    }

    $params->{available_playlists}         = [ @{ getAvailablePlaylists() } ];
    $params->{available_dynamic_playlists} = [ @{ getAvailableDynamicPlaylists() } ];

    my $has_dpl_plugin = 0;
    eval {
        require Slim::Utils::PluginManager;
        $has_dpl_plugin = Slim::Utils::PluginManager->isEnabled('Plugins::DynamicPlayLists::Plugin') ? 1 : 0;
    };
    $params->{dpl_plugin_installed} = $has_dpl_plugin;

    for my $rec (@RECEIVERS) {
        my $rp = _recPrefix($rec);
        for my $z (@ZONE_KEYS) {
            my $cur_dpl = $prefs->get("${rp}dynamic_playlist_${z}");
            if ($cur_dpl && $cur_dpl ne '' && $cur_dpl ne '__CUSTOM__') {
                unless (grep { _matchesDynamicId($_->{id}, $cur_dpl) } @{$params->{available_dynamic_playlists}}) {
                    unshift @{$params->{available_dynamic_playlists}}, {
                        id    => $cur_dpl,
                        title => _formatDynamicDisplayTitle($cur_dpl) . " ($cur_dpl)",
                    };
                }
            }

            my $cur_pl = $prefs->get("${rp}playlist_${z}");
            if ($cur_pl && !grep { $_->{id} eq $cur_pl } @{$params->{available_playlists}}) {
                (my $display = $cur_pl) =~ s{^.*/}{};
                unshift @{$params->{available_playlists}}, { id => $cur_pl, title => "$display (Saved)", url => $cur_pl };
            }
        }
    }

    # Discover and list currently connected LMS players for 1-click selection
    my (@players, %seen_macs);
    if (eval { require Slim::Player::Client; 1; }) {
        for my $c (Slim::Player::Client::clients()) {
            next unless $c;
            my $mac = _normalizeMac($c->id());
            next unless $mac;
            $seen_macs{$mac} = 1;
            my $name = eval { $c->name() } || $mac;
            my $display_mac = join(':', $mac =~ /../g);
            push @players, { id => $display_mac, name => "$name ($display_mac)" };
        }
    }

    # Preserve offline saved MACs across all 4 zones
    my %cur_macs;
    for my $rec (@RECEIVERS) {
        my $rp = _recPrefix($rec);
        for my $z (@ZONE_KEYS) {
            my $sel_key = "selected_${rp}${z}";
            my $clean = _normalizeMac($prefs->get("${rp}mac_${z}"));
            $cur_macs{$sel_key} = $clean;
            if ($clean && !$seen_macs{$clean}) {
                my $display = join(':', $clean =~ /../g);
                push @players, { id => $display, name => "$display (Offline / Saved)" };
                $seen_macs{$clean} = 1;
            }
        }
    }

    for my $p (@players) {
        my $clean = _normalizeMac($p->{id});
        for my $sel_key (keys %cur_macs) {
            $p->{$sel_key} = ($cur_macs{$sel_key} && $clean eq $cur_macs{$sel_key}) ? 1 : 0;
        }
    }

    $params->{available_players} = \@players;
}

sub _sanitizeSubmittedParams {
    my $params = shift;
    return unless $params && ref($params) eq 'HASH';

    for my $rec (@RECEIVERS) {
        my $rp = _recPrefix($rec);
        my ($ip_key, $port_key) = ("pref_${rp}ip", "pref_${rp}port");
        $params->{$ip_key}   = _sanitizeIp($params->{$ip_key})     if defined $params->{$ip_key};
        $params->{$port_key} = _sanitizePort($params->{$port_key}) if defined $params->{$port_key};
        my $cn_key = "pref_${rp}custom_names";
        if (defined $params->{$cn_key}) {
            $params->{$cn_key} =~ s/^\s+|\s+$//g;
        }
        my $hs_key = "pref_${rp}hidden_sources";
        if (defined $params->{$hs_key}) {
            $params->{$hs_key} =~ s/^\s+|\s+$//g;
        }

        my $poll_key = "pref_${rp}poll_interval";
        if (defined $params->{$poll_key}) {
            $params->{$poll_key} =~ s/^\s+|\s+$//g;
            $params->{$poll_key} =~ s/[^0-9]//g;
            if ($params->{$poll_key} eq '') {
                $params->{$poll_key} = '2';
            } else {
                my $pval = int($params->{$poll_key});
                $pval = 1  if $pval < 1;
                $pval = 10 if $pval > 10;
                $params->{$poll_key} = "$pval";
            }
        }

        my $standby_key = "pref_${rp}standby_poll_interval";
        if (defined $params->{$standby_key}) {
            $params->{$standby_key} =~ s/^\s+|\s+$//g;
            $params->{$standby_key} =~ s/[^0-9]//g;
            if ($params->{$standby_key} eq '') {
                $params->{$standby_key} = '15';
            } else {
                my $val = int($params->{$standby_key});
                if ($val > 0) {
                    $val = 5  if $val < 5;
                    $val = 60 if $val > 60;
                }
                $params->{$standby_key} = "$val";
            }
        }

        my $brand_key = "pref_${rp}receiver_brand";
        if (defined $params->{$brand_key}) {
            my $b = lc($params->{$brand_key});
            $params->{$brand_key} = ($b eq 'marantz' || $b eq 'denon') ? $b : 'auto';
        }

        my $eq_key = "pref_${rp}room_eq_type";
        if (defined $params->{$eq_key}) {
            my $e = lc($params->{$eq_key});
            $params->{$eq_key} = ($e =~ /^(?:dirac|audyssey|both|none)$/) ? $e : 'auto';
        }

        my $tport_key = "pref_${rp}telnet_port";
        if (defined $params->{$tport_key}) {
            $params->{$tport_key} =~ s/^\s+|\s+$//g;
            $params->{$tport_key} =~ s/[^0-9]//g;
            if ($params->{$tport_key} eq '') {
                $params->{$tport_key} = '23';
            } else {
                my $tport = int($params->{$tport_key});
                $tport = 23 if $tport < 1 || $tport > 65535;
                $params->{$tport_key} = "$tport";
            }
        }

        for my $z (@ZONE_KEYS) {
            my $mac_key = "pref_${rp}mac_${z}";
            if (defined $params->{$mac_key}) {
                $params->{$mac_key} =~ s/^\s+|\s+$//g;
                $params->{$mac_key} = '' if $params->{$mac_key} eq '__MANUAL__';
            }

            for my $custom_prop (qw(room_preset dynamic_playlist)) {
                next if $custom_prop eq 'room_preset' && $z ne 'z1';
                my $ckey = "pref_${rp}${custom_prop}_${z}";
                if (defined $params->{$ckey}) {
                    $params->{$ckey} =~ s/^\s+|\s+$//g;
                    $params->{$ckey} = '' if $params->{$ckey} eq '__CUSTOM__';
                }
            }

            my $pvol_key = "pref_${rp}power_volume_${z}";
            if (defined $params->{$pvol_key}) {
                $params->{$pvol_key} =~ s/^\s+|\s+$//g;
                $params->{$pvol_key} =~ s/[^0-9]//g;
                if ($params->{$pvol_key} eq '') {
                    $params->{$pvol_key} = ($z eq 'z2') ? '30' : '40';
                } else {
                    my $v = int($params->{$pvol_key});
                    $v = 98 if $v > 98;
                    $params->{$pvol_key} = "$v";
                }
            }


            my $max_vol_key = "pref_${rp}max_volume_${z}";
            if (defined $params->{$max_vol_key}) {
                $params->{$max_vol_key} =~ s/^\s+|\s+$//g;
                $params->{$max_vol_key} =~ s/[^0-9]//g;
                if ($params->{$max_vol_key} eq '') {
                    $params->{$max_vol_key} = '98';
                } else {
                    my $mv = int($params->{$max_vol_key});
                    $mv = 98 if $mv > 98;
                    $params->{$max_vol_key} = "$mv";
                }
            }

            my $qs_key = "pref_${rp}quick_select_${z}";
            if (defined $params->{$qs_key}) {
                my $qs = uc($params->{$qs_key});
                $qs =~ s/^\s+|\s+$//g;
                $qs =~ s/^\?//;
                if ($qs eq '' || $qs eq 'NONE' || $qs eq '0') {
                    $params->{$qs_key} = '';
                } else {
                    if ($qs =~ /^(?:SMART|QUICK)[1-5]$/) {
                        $qs = ($z eq 'z2' ? 'Z2' : 'MS') . $qs;
                    }
                    if ($z eq 'z2') {
                        $params->{$qs_key} = ($qs =~ /^Z2(?:SMART|QUICK)[1-5]$/) ? $qs : '';
                    } else {
                        $params->{$qs_key} = ($qs =~ /^MS(?:SMART|QUICK)[1-5]$/) ? $qs : '';
                    }
                }
            }

            my $delay_key = "pref_${rp}startup_delay_${z}";
            if (defined $params->{$delay_key}) {
                my $dstr = $params->{$delay_key};
                $dstr =~ s/^\s+|\s+$//g;
                $dstr =~ s/,/./g;
                $dstr =~ s/[^0-9.]//g;
                if ($dstr =~ /^(\d+(?:\.\d+)?)/) {
                    my $d = 0 + $1;
                    $d = 0  if $d < 0;
                    $d = 15 if $d > 15;
                    $d = int($d * 10 + 0.5) / 10;
                    $params->{$delay_key} = "$d";
                } else {
                    $params->{$delay_key} = '1.2';
                }
            }

            my $timeout_key = "pref_${rp}idle_timeout_${z}";
            if (defined $params->{$timeout_key}) {
                $params->{$timeout_key} =~ s/^\s+|\s+$//g;
                $params->{$timeout_key} =~ s/[^0-9]//g;
                if ($params->{$timeout_key} eq '') {
                    $params->{$timeout_key} = '10';
                } else {
                    my $to = int($params->{$timeout_key});
                    $to = 180 if $to > 180;
                    $params->{$timeout_key} = "$to";
                }
            }
        }
    }
}

# Input sanitization before saving settings
sub handler {
    my ($class, $client, $params, $callback, @args) = @_;

    if ($params->{'saveSettings'}) {
        for my $rec (@RECEIVERS) {
            my $rp = _recPrefix($rec);
            my $fvc_key = "pref_${rp}force_volume_control";
            $params->{$fvc_key} = '0' unless defined $params->{$fvc_key};
        }
        _sanitizeSubmittedParams($params);
    }

    my $res = $class->SUPER::handler($client, $params, $callback, @args);

    if ($params->{'saveSettings'}) {
        eval {
            require Plugins::MarantzHTTP::Plugin;
            Plugins::MarantzHTTP::Plugin::syncTelnetConnections();
            Plugins::MarantzHTTP::Plugin::checkAndManagePolling();
            Plugins::MarantzHTTP::Plugin::pollActiveMarantzZones();
        };
    }

    return $res;
}

1;
