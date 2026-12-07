# Lyrion MarantzHTTP

A plugin for **Lyrion Music Server (LMS)** to control Marantz and Denon AVRs independently across two receivers and two zones per receiver via HTTP and optional bidirectional Telnet.

- Community thread: https://forums.lyrion.org/forum/user-forums/3rd-party-software/1835219-announce-marantzhttp

## Features

- **SSDP Network Auto-Discovery**: Click **Scan Network** in plugin settings to automatically discover Marantz & Denon receivers on the LAN via SSDP/UPnP, resolve their active HTTP control port (`8080` vs `80`), model, and brand, and fill in IP/port with one click.
- **Dual-Receiver & Multi-Zone Control**: Independently manage up to two AVRs (`Receiver 1` and `Receiver 2`), each with Main Zone (`MV`) and Zone 2 (`Z2`) bound by LMS player MAC address.
- **Bidirectional Volume Sync**: Dragging the LMS volume slider updates the AVR, and turning the AVR volume dial or remote updates LMS (with loop/echo suppression).
- **Bidirectional Telnet Mode (Optional, Port 23) + HTTP Fallback**: Instant AVR status/volume push updates and low-latency outbound command dispatch over a persistent TCP socket, with automatic HTTP fallback (`formiPhoneAppDirect.xml`) and adaptive HTTP polling.
- **Adaptive Polling**: Fast polling while active (`1–10s`), automatically backing off to a slower standby interval (`5–60s`, or disabled with `0`) when idle or in standby.
- **Auto Power-On, Source Switching & Startup Audio Setup**: Wakes the AVR, selects the configured input source, and optionally applies a startup Sound Mode, Dirac Live / Audyssey preset, and initial power-on volume.
- **Auto Playlist Playback**: Automatically starts a standard playlist or Dynamic Playlist (Dynamic Playlists v4.7.1 / DPLC / SQLPlayList) when the AVR powers on or switches to Lyrion, with shuffle and empty-queue guard.
- **Fail-Safe Auto-Pause & Auto-Resume**: Automatically pauses LMS playback if the AVR powers off or switches to another input (after a 15s startup grace period and debounce checks), and optionally resumes when the AVR returns to the Lyrion input.
- **Idle Auto-Standby with Safety Guards**: Powers off the idle zone (`ZMOFF` / `Z2OFF`) after a configurable inactivity timeout (`1–180 min`) only if playback is not active, the AVR is not already in standby, and the AVR is still on the Lyrion input (leaving other zones untouched).

---

## Installation

1. Open LMS **Settings > Manage Plugins** and find **MarantzHTTP** in the 3rd Party Plugins list.
2. Enable **MarantzHTTP**, click **Apply**, and restart LMS.
3. Open **Settings > Plugins > MarantzHTTP** to configure your receiver(s) and player bindings.

---

## Ports & Transport Guide (80 vs 8080 vs Telnet 23)

| Port / Mode | Used For | Typical AVR Models | Notes |
| --- | --- | --- | --- |
| **HTTP `8080`** *(default)* | Status XML polling, capability detection, & HTTP command dispatch (`/goform/`) | Newer HEOS-era Marantz & Denon AVRs (e.g., Cinema series, SRx012+, Denon Xx400H+) | Recommended starting point for modern receivers. |
| **HTTP `80`** *(legacy)* | Same `/goform/` HTTP API on older firmware | Pre-HEOS Marantz & Denon AVRs (e.g., SR6009/7009, Denon Xx000/Xx100/Xx200) | Try port `80` if "Read Modes & Capabilities" fails on `8080`. |
| **Telnet TCP `23`** *(optional)* | Persistent bidirectional socket for instant AVR push updates **and** low-latency outbound commands | Most networked Marantz & Denon AVRs with Serial-over-IP enabled | Enable **Telnet push mode** in plugin settings. Automatically falls back to HTTP if disconnected or busy. |

### Important Telnet Notes
- **Single-client limit**: Most Marantz and Denon receivers only allow **1–2 simultaneous Telnet connections** on port `23`. If Home Assistant, Crestron, or another control app is already connected via Telnet, the AVR may refuse or drop the plugin's Telnet socket—in that case the plugin automatically falls back to HTTP, or you can disable Telnet mode.
- **Standby behavior**: Set **Network Control** (or *IP Control*) to **Always On** in your AVR's network settings so the AVR remains reachable via HTTP/Telnet while in standby.

---

## Sound Modes & Dirac / Audyssey Commands

On Main Zone startup (or when switching back to the Lyrion input), the plugin can automatically apply a Sound Mode and/or Room Calibration Preset.

### Built-in Sound Modes
- `MSSTEREO` — Stereo
- `MSDIRECT` — Direct
- `MSPURE DIRECT` — Pure Direct
- `MSMCH STEREO` — Multi Ch Stereo
- `MSDOLBY DIGITAL` — Dolby Surround
- `MSDTS SURROUND` — DTS Neural:X
- `MSVIRTUAL` — Virtual

You can also click **Read Modes & Capabilities** in the settings UI to probe the active AVR sound mode.

### Dirac Live & Audyssey Presets
Select a preset from the dropdown or choose **Custom** to enter any raw AVR serial command:

| Command | Action |
| --- | --- |
| `SPPR 1` / `SPPR 2` | Speaker Preset 1 / Speaker Preset 2 |
| `PSDIRAC 1` / `PSDIRAC 2` / `PSDIRAC 3` | Activate Dirac Live filter slot 1, 2, or 3 |
| `PSDIRAC OFF` | Disable Dirac Live filter |
| `PSMULTEQ:AUDYSSEY` | Audyssey MultEQ Reference |
| `PSMULTEQ:FLAT` | Audyssey MultEQ Flat |
| `PSMULTEQ:BYP.LR` | Audyssey MultEQ Front L/R Bypass |
| `PSMULTEQ:OFF` | Disable Audyssey MultEQ |
| `PSDYNEQ ON` / `PSDYNEQ OFF` | Enable / Disable Audyssey Dynamic EQ |

*(Note: Spaces in commands such as `MSPURE DIRECT` or `PSDIRAC 1` are sent raw over Telnet and automatically URL-encoded for HTTP.)*

---

## Troubleshooting

- **Receiver unreachable / "Read Modes & Capabilities" fails**
  - Verify the AVR IP address and try port `80` instead of `8080` on older models.
  - Ensure **Network Control / IP Control** is set to **Always On** on the AVR (especially if it stops responding after entering standby).
- **Telnet status stays `reconnecting`**
  - Another automation system (e.g., Home Assistant Denon/Marantz integration) may already hold the AVR's port `23` connection, or a firewall is blocking TCP port `23`. HTTP polling and command dispatch continue automatically as fallback.
- **Auto-pause fires too soon or auto-resume doesn't trigger**
  - Auto-pause intentionally waits through a **15s startup grace period** plus **3 consecutive HTTP polls** (or a **1.5s Telnet settle check**) to avoid false triggers during input switching.
  - Auto-resume only triggers if the player was actively playing when paused by fail-safe (manual pauses by the user disarm auto-resume while on the Lyrion source).
  - Verify your **Input Source** setting matches what the AVR reports (common aliases like `CBL/SAT` ↔ `SISAT/CBL` and `NET` ↔ `HEOS` are matched automatically).
- **Idle auto-standby does not turn off the AVR**
  - By design, auto-standby aborts if the player is playing, the AVR is already in `STANDBY`, or the AVR has been switched to another input (e.g., TV or Blu-ray).
- **Viewing detailed logs**
  - In LMS go to **Settings > Advanced > Logging**, set `plugin.marantzhttp` to **INFO** or **DEBUG**, and click **Apply**.

---

## Running Unit Tests

```bash
prove -v t/
```

Or without `App::Prove`:

```bash
perl t/01_marantz_core.t
perl t/02_settings_sanitize.t
perl t/03_state_machines.t
```


Development & AI Transparency

This plugin was developed using AI-assisted coding ("vibe coding") for architecture, Perl implementation, unit tests, and documentation. All features, network protocols (HTTP/Telnet), and safety guards have been tested and verified on real Marantz/Denon hardware.
If you encounter edge cases on specific AVR models or firmware versions, feel free to open an issue or submit a pull request!
