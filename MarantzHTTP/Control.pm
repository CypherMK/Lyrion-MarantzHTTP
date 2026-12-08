package Plugins::MarantzHTTP::Control;

use strict;
use warnings;

use Slim::Utils::Prefs;
use Slim::Utils::Log;
use Slim::Utils::Strings qw(string);

our $POLL_WITHOUT_CLIENT = 0;

my $prefs = preferences('plugin.marantzhttp');
my $log   = eval { logger('plugin.marantzhttp') } || eval { Slim::Utils::Log->logger('plugin.marantzhttp') };

my $registered = 0;

sub _str {
    my ($key, $fallback) = @_;
    my $val = eval { string($key) };
    return ($val && $val ne $key) ? $val : ($fallback || $key);
}

sub register {
    return if $registered;
    $registered = 1;

    # 1. Web UI Control Page & AJAX API (Classic Web UI, Material Skin iframe, browser/mobile)
    eval {
        require Slim::Web::Pages;
        for my $prefix ('plugins/MarantzHTTP', 'settings/plugins/MarantzHTTP') {
            Slim::Web::Pages->addPageFunction("$prefix/control.html", \&controlPage);
            Slim::Web::Pages->addPageFunction("$prefix/control.json", \&controlAjax);
        }
        Slim::Web::Pages->addPageLinks('plugins', {
            'PLUGIN_MARANTZHTTP_CONTROL_MENU' => 'plugins/MarantzHTTP/control.html',
        });
    };

    # 2. LMS CLI & JSON-RPC Dispatch Commands
    eval {
        require Slim::Control::Request;
        Slim::Control::Request::addDispatch(
            ['marantzhttp', 'status'],
            [0, 1, 1, \&cliStatus]
        );
        Slim::Control::Request::addDispatch(
            ['marantzhttp', 'cmd', '_action', '_value'],
            [0, 0, 1, \&cliCmd]
        );
        Slim::Control::Request::addDispatch(
            ['marantzhttp', 'menu', '_index', '_quantity'],
            [0, 1, 1, \&jiveMenu]
        );
    };

    # 3. Native Jive / SqueezePlay / Material Skin / Hardware Extras Menu
    eval {
        require Slim::Control::Jive;
        if (Slim::Control::Jive->can('registerPluginMenu')) {
            Slim::Control::Jive::registerPluginMenu([{
                text    => _str('PLUGIN_MARANTZHTTP_CONTROL_MENU', 'Marantz Receiver Control'),
                id      => 'marantzhttpControlMenu',
                node    => 'extras',
                weight  => 85,
                actions => {
                    go => {
                        cmd    => ['marantzhttp', 'menu'],
                        params => { menu => 1 },
                    },
                },
            }], 'extras');
        }
    };
}

sub _resolveTargetRecZone {
    my ($client, $rec_param, $zone_param) = @_;

    my ($rec, $zone);
    if (defined $rec_param && $rec_param ne '') {
        $rec = ($rec_param =~ /^\s*2\s*$/ && $prefs->get('r2_enabled')) ? 2 : 1;
    }
    if ($zone_param) {
        $zone = (uc($zone_param) eq 'Z2') ? 'Z2' : 'MV';
    }

    if ((!$rec || !$zone) && $client) {
        my ($b_rec, $b_zone) = Plugins::MarantzHTTP::Plugin::getClientBinding($client);
        $rec  ||= $b_rec;
        $zone ||= $b_zone;
    }

    $rec  ||= 1;
    $zone ||= 'MV';
    return ($rec, $zone);
}

sub getSourcesForZone {
    my ($rec, $zone) = @_;
    require Plugins::MarantzHTTP::Settings unless Plugins::MarantzHTTP::Settings->can("getDefaultSourcesZ1");
    my $raw_list = ($zone eq 'Z2')
        ? Plugins::MarantzHTTP::Settings::getDefaultSourcesZ2()
        : Plugins::MarantzHTTP::Settings::getDefaultSourcesZ1();

    my @out;
    for my $item (@$raw_list) {
        next if Plugins::MarantzHTTP::Plugin::isSourceHiddenForReceiver($rec, $item->{value});
        my $custom = Plugins::MarantzHTTP::Plugin::getCustomInputLabel($rec, $item->{value}, '');
        push @out, {
            value => $item->{value},
            name  => $custom ? "$custom ($item->{name})" : $item->{name},
            short => $custom || $item->{name},
        };
    }
    return \@out;
}

sub getQuickSelectsForZone {
    my ($rec, $zone) = @_;
    require Plugins::MarantzHTTP::Settings unless Plugins::MarantzHTTP::Settings->can("getDefaultSourcesZ1");
    my $brand = Plugins::MarantzHTTP::Plugin::getEffectiveReceiverBrand($rec);
    return Plugins::MarantzHTTP::Settings::getFilteredQuickSelects($zone, $brand);
}

sub getSoundModes {
    require Plugins::MarantzHTTP::Settings unless Plugins::MarantzHTTP::Settings->can("getDefaultSourcesZ1");
    return Plugins::MarantzHTTP::Settings::getDefaultSoundModesZ1();
}

sub getRoomPresets {
    my ($rec) = @_;
    require Plugins::MarantzHTTP::Settings unless Plugins::MarantzHTTP::Settings->can("getDefaultSourcesZ1");
    my $room_eq = Plugins::MarantzHTTP::Plugin::getEffectiveRoomEq($rec || 1);
    return Plugins::MarantzHTTP::Settings::getFilteredRoomPresets($room_eq);
}

sub _buildPayload {
    my ($rec, $zone, $extra) = @_;
    my $snap = Plugins::MarantzHTTP::Plugin::getControlSnapshot($rec, $zone);
    my $all  = Plugins::MarantzHTTP::Plugin::getAllControlSnapshots();

    return {
        ok            => 1,
        receiver      => $rec,
        zone          => $zone,
        r2_enabled    => $prefs->get('r2_enabled') ? 1 : 0,
        snapshot      => $snap,
        snapshots     => $all,
        sources       => getSourcesForZone($rec, $zone),
        quick_selects => getQuickSelectsForZone($rec, $zone),
        sound_modes   => ($zone eq 'MV') ? getSoundModes() : [],
        room_presets  => ($zone eq 'MV') ? getRoomPresets($rec) : [],
        %{ $extra || {} },
    };
}

sub _sendJson {
    my ($client, $params, $callback, $httpClient, $response, $data) = @_;
    require Plugins::MarantzHTTP::Settings unless Plugins::MarantzHTTP::Settings->can("getDefaultSourcesZ1");
    return Plugins::MarantzHTTP::Settings::_sendJsonResponse(
        __PACKAGE__, $params, $callback, $httpClient, $response, $data, '{"ok":0}'
    );
}

sub controlPage {
    my ($client, $params, $callback, $httpClient, $response) = @_;

    my ($rec, $zone) = _resolveTargetRecZone(
        $client,
        $params ? $params->{rec}  : undef,
        $params ? $params->{zone} : undef
    );

    local $POLL_WITHOUT_CLIENT = 1;
    Plugins::MarantzHTTP::Plugin::refreshZoneStatus($rec, $zone);

    my $payload = _buildPayload($rec, $zone);
    $params ||= {};
    for my $k (keys %$payload) {
        $params->{$k} = $payload->{$k};
    }
    $params->{active_rec}  = $rec;
    $params->{active_zone} = $zone;

    return Slim::Web::HTTP::filltemplatefile('plugins/MarantzHTTP/control.html', $params);
}

sub controlAjax {
    my ($client, $params, $callback, $httpClient, $response) = @_;
    $params ||= {};

    my ($rec, $zone) = _resolveTargetRecZone($client, $params->{rec}, $params->{zone});

    if (defined $params->{action} && $params->{action} ne '') {
        my $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand(
            $rec, $zone, $params->{action}, $params->{value}
        );
        my $payload = _buildPayload($rec, $zone, {
            ok        => $res->{ok} ? 1 : 0,
            error     => $res->{error},
            action    => $res->{action},
            command   => $res->{command},
            transport => $res->{transport},
        });
        return _sendJson($client, $params, $callback, $httpClient, $response, $payload);
    }

    if ($params->{refresh}) {
        local $POLL_WITHOUT_CLIENT = 1;
        Plugins::MarantzHTTP::Plugin::refreshZoneStatus($rec, $zone);
    }

    return _sendJson($client, $params, $callback, $httpClient, $response, _buildPayload($rec, $zone));
}

# --------------------------------------------------------------------------
# LMS CLI / JSON-RPC Handlers: marantzhttp status | marantzhttp cmd
# --------------------------------------------------------------------------
sub cliStatus {
    my $request = shift;
    return unless $request;

    my ($rec, $zone) = _resolveTargetRecZone(
        $request->client(),
        $request->getParam('rec'),
        $request->getParam('zone')
    );

    if ($request->getParam('refresh')) {
        local $POLL_WITHOUT_CLIENT = 1;
        Plugins::MarantzHTTP::Plugin::refreshZoneStatus($rec, $zone);
    }

    my $snap = Plugins::MarantzHTTP::Plugin::getControlSnapshot($rec, $zone);
    for my $k (qw(receiver zone zone_label enabled ip port telnet_status power source configured_source surround volume volume_db max_volume mute client_id client_name idle_remaining)) {
        $request->addResult($k, $snap->{$k}) if defined $snap->{$k};
    }

    my $all = Plugins::MarantzHTTP::Plugin::getAllControlSnapshots();
    $request->addResult('count', scalar(@$all));
    my $idx = 0;
    for my $s (@$all) {
        $request->addResultLoop('receivers_loop', $idx, $_, $s->{$_})
            for grep { defined $s->{$_} } qw(receiver zone zone_label enabled ip port telnet_status power source surround volume volume_db max_volume mute client_name);
        $idx++;
    }

    $request->setStatusDone();
}

sub cliCmd {
    my $request = shift;
    return unless $request;

    my $action = $request->getParam('_action') || $request->getParam('action') || '';
    my $value  = $request->getParam('_value');
    $value     = $request->getParam('value') unless defined $value;

    my ($rec, $zone) = _resolveTargetRecZone(
        $request->client(),
        $request->getParam('rec'),
        $request->getParam('zone')
    );

    my $res = Plugins::MarantzHTTP::Plugin::dispatchControlCommand($rec, $zone, $action, $value);
    $request->addResult('ok',        $res->{ok} ? 1 : 0);
    $request->addResult('receiver',  $rec);
    $request->addResult('zone',      $zone);
    $request->addResult('command',   $res->{command})   if defined $res->{command};
    $request->addResult('transport', $res->{transport}) if defined $res->{transport};
    $request->addResult('error',     $res->{error})     if defined $res->{error};

    if ($res->{snapshot}) {
        for my $k (qw(power source surround volume volume_db mute)) {
            $request->addResult($k, $res->{snapshot}{$k}) if defined $res->{snapshot}{$k};
        }
    }

    $request->setStatusDone();
}

# --------------------------------------------------------------------------
# Native Jive / SqueezePlay / Material Skin Menu: marantzhttp menu
# --------------------------------------------------------------------------
sub jiveMenu {
    my $request = shift;
    return unless $request;

    my ($rec, $zone) = _resolveTargetRecZone(
        $request->client(),
        $request->getParam('rec'),
        $request->getParam('zone')
    );
    my $level = lc($request->getParam('level') || 'root');
    my $snap  = Plugins::MarantzHTTP::Plugin::getControlSnapshot($rec, $zone);

    my @items;
    my $addAction = sub {
        my ($text, $action, $value) = @_;
        push @items, {
            text       => $text,
            style      => 'itemNoArrow',
            nextWindow => 'refresh',
            onClick    => 'refreshMe',
            actions    => {
                do => {
                    player => 0,
                    cmd    => ['marantzhttp', 'cmd', $action, $value],
                    params => { rec => $rec, zone => $zone },
                },
            },
        };
    };

    my $addSub = sub {
        my ($text, $sub_level, $extra_params) = @_;
        push @items, {
            text    => $text,
            actions => {
                go => {
                    player => 0,
                    cmd    => ['marantzhttp', 'menu'],
                    params => {
                        menu  => 1,
                        rec   => $rec,
                        zone  => $zone,
                        level => $sub_level,
                        %{ $extra_params || {} },
                    },
                },
            },
        };
    };

    if ($level eq 'sources') {
        for my $src (@{ getSourcesForZone($rec, $zone) }) {
            my $mark = (Plugins::MarantzHTTP::Plugin::_isSourceMatch($src->{value}, $snap->{source})) ? '* ' : '';
            $addAction->("$mark$src->{short}", 'source', $src->{value});
        }
    } elsif ($level eq 'quickselects') {
        for my $qs (@{ getQuickSelectsForZone($rec, $zone) }) {
            $addAction->($qs->{name}, 'quickselect', $qs->{value});
        }
    } elsif ($level eq 'soundmodes' && $zone eq 'MV') {
        for my $sm (@{ getSoundModes() }) {
            my $clean_sm = uc($sm->{value});
            $clean_sm =~ s/^MS//;
            my $mark = ($snap->{surround} && uc($snap->{surround}) eq $clean_sm) ? '* ' : '';
            $addAction->("$mark$sm->{name}", 'soundmode', $sm->{value});
        }
    } elsif ($level eq 'roompresets' && $zone eq 'MV') {
        my $room_eq = Plugins::MarantzHTTP::Plugin::getEffectiveRoomEq($rec);
        for my $rp (@{ getRoomPresets($rec) }) {
            $addAction->($rp->{name}, 'roompreset', $rp->{value});
        }
        if ($room_eq eq 'audyssey' || $room_eq eq 'both') {
            $addAction->('Dynamic Volume: Off',    'roompreset', 'PSDYNVOL OFF');
            $addAction->('Dynamic Volume: Light',  'roompreset', 'PSDYNVOL LIT');
            $addAction->('Dynamic Volume: Medium', 'roompreset', 'PSDYNVOL MED');
            $addAction->('Dynamic Volume: Heavy',  'roompreset', 'PSDYNVOL HEV');
        }
    } elsif ($level eq 'volume') {
        $addAction->('Volume +5', 'volume', '+5');
        $addAction->('Volume +2', 'volume', '+2');
        $addAction->('Volume -2', 'volume', '-2');
        $addAction->('Volume -5', 'volume', '-5');
        for my $preset (20, 30, 40, 50, 60) {
            my $max_v = defined($snap->{max_volume}) ? $snap->{max_volume} : 98;
            next if $preset > $max_v;
            $addAction->("Volume $preset (" . Plugins::MarantzHTTP::Plugin::_formatZoneVolumeDb($preset) . ")", 'volume', "$preset");
        }
        $addAction->($snap->{mute} ? 'Unmute' : 'Mute', 'mute', 'toggle');
    } elsif ($level eq 'sleep') {
        $addAction->('Sleep Timer: Off', 'sleep', 'off');
        for my $m (15, 30, 45, 60, 90, 120) {
            $addAction->("Sleep Timer: $m min", 'sleep', "$m");
        }
        if ($zone eq 'MV') {
            $addAction->('Dimmer: Bright', 'dimmer', 'BRI');
            $addAction->('Dimmer: Dim',    'dimmer', 'DIM');
            $addAction->('Dimmer: Dark',   'dimmer', 'DAR');
            $addAction->('Dimmer: Off',    'dimmer', 'OFF');
            $addAction->('Eco Mode: Auto', 'eco',    'AUTO');
            $addAction->('Eco Mode: On',   'eco',    'ON');
            $addAction->('Eco Mode: Off',  'eco',    'OFF');
        }
    } elsif ($level eq 'zones') {
        for my $s (@{ Plugins::MarantzHTTP::Plugin::getAllControlSnapshots() }) {
            my $lbl = "Receiver $s->{receiver} - $s->{zone_label} [$s->{power}]";
            $addSub->($lbl, 'root', { rec => $s->{receiver}, zone => $s->{zone} });
        }
    } else {
        my $pwr_lbl  = ($snap->{power} eq 'ON') ? 'Power: ON (Turn Off)' : 'Power: STANDBY (Turn On)';
        my $vol_lbl  = defined($snap->{volume}) ? "$snap->{volume} ($snap->{volume_db})" : '--';
        my $mute_lbl = $snap->{mute} ? ' [Muted]' : '';
        my $src_lbl  = $snap->{source} ? Plugins::MarantzHTTP::Plugin::getCustomInputLabel($rec, $snap->{source}, $snap->{source}) : '--';

        $addAction->($pwr_lbl, 'power', 'toggle');
        $addAction->('All Zones Standby (PWSTANDBY)', 'power', 'standby_all') if $zone eq 'MV';
        $addSub->("Volume: $vol_lbl$mute_lbl", 'volume');
        $addAction->($snap->{mute} ? 'Mute: ON (Unmute)' : 'Mute: OFF (Mute)', 'mute', 'toggle');
        $addSub->("Input Source ($src_lbl)", 'sources');
        $addSub->('Smart / Quick Select', 'quickselects');
        if ($zone eq 'MV') {
            $addSub->('Sound Mode (' . ($snap->{surround} || 'Auto') . ')', 'soundmodes');
            my $req_mode = Plugins::MarantzHTTP::Plugin::getEffectiveRoomEq($rec);
            if ($req_mode ne 'none') {
                my $rp_lbl = ($req_mode eq 'dirac')
                    ? 'Dirac Live'
                    : ($req_mode eq 'audyssey' ? 'Audyssey / Night Mode' : 'Dirac / Audyssey / Night Mode');
                $addSub->($rp_lbl, 'roompresets');
            }
        }
        $addSub->('Sleep Timer / Dimmer / Eco', 'sleep');
        $addSub->("Switch Receiver / Zone (R$rec $zone)", 'zones');
    }

    my $total   = scalar(@items);
    my $raw_idx = $request->getParam('_index');
    my $index   = (defined $raw_idx && $raw_idx =~ /^\d+$/) ? int($raw_idx) : 0;
    $index      = $total if $index > $total;
    my $raw_qty = $request->getParam('_quantity');
    my $qty     = (defined $raw_qty && $raw_qty =~ /^\d+$/) ? int($raw_qty) : ($total || 50);
    my $end     = $index + $qty - 1;
    $end = $total - 1 if $end >= $total;

    $request->addResult('count', $total);
    $request->addResult('offset', $index);
    my $out_idx = 0;
    for my $i ($index .. $end) {
        next unless $items[$i];
        if ($request->can('setResultLoopHash')) {
            $request->setResultLoopHash('item_loop', $out_idx, $items[$i]);
        } else {
            for my $k (keys %{ $items[$i] }) {
                $request->addResultLoop('item_loop', $out_idx, $k, $items[$i]{$k});
            }
        }
        $out_idx++;
    }

    $request->setStatusDone();
}

1;
