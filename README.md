# Lyrion MarantzHTTP

A hardware integration plugin for **Lyrion Music Server (LMS)** to control Marantz and Denon AVRs independently across two receivers and multiple zones via HTTP and optional bidirectional Telnet.

- **Community Discussion & Support Thread**: https://forums.lyrion.org/forum/user-forums/3rd-party-software/1835219-announce-marantzhttp
- **Latest Release**: v2.6.2

---

## Key Features

### 1. Dedicated Backup & Restore Tab
- **One-Click JSON Export**: Export all plugin settings across both receivers, zones, player bindings, custom source renames, hidden inputs, volume limits, and startup presets to a portable JSON file.
- **Browser Download & Clipboard Copy**: Download `marantzhttp-backup.json` or copy the JSON payload directly to your clipboard.
- **Validated & Safe Restore**: Upload a backup file or paste JSON to instantly restore settings. Validates plugin identity (`MarantzHTTP`), sanitizes IP addresses, ports, and delays, clamps volume limits, skips unwhitelisted keys, and applies changes immediately to live memory and disk without restarting LMS.
- **Live DOM Synchronization**: Restoring settings updates all visible form fields, dropdowns, and checkboxes on the settings page in real time.

### 2. Dual-Receiver & Multi-Zone Management
- Independently configure and control up to two AVRs (`Receiver 1` and `Receiver 2`), each with independent **Main Zone (`MV`)** and **Zone 2 (`Z2`)** player bindings mapped to LMS player MAC addresses.
- Multi-receiver tabbed settings interface with 1-click activation/deactivation for the secondary receiver.

### 3. Smart Select (Marantz) & Quick Select (Denon) Presets
- Automatically recall a **Smart Select (1–4)** or **Quick Select (1–5)** preset when turning on an LMS player or starting playback.
- Automatically restores input, volume, sound mode, and calibration profile in a single native hardware command.
- Intelligent brand filtering hides incompatible presets (e.g. hides Quick Select options when a Marantz receiver is detected).

### 4. Per-Zone Maximum Volume Safety Ceiling & Decibel Display
- Configure a maximum volume ceiling (`0–98`, `-80 dB` to `+18 dB`) per zone to protect speakers and ears from accidental volume slider jumps in LMS controller apps (Material Skin, iPeng, Squeezer).
- Real-time decibel conversion display for power-on volume and safety limits.

### 5. Configurable Startup Command Delay
- Adjustable startup delay (`0.0–15.0s`, default `1.2s`) between waking the receiver and sending input/volume/preset commands.
- Eliminates clipped audio and dropped commands during AVR power relay and HDMI handshake cycles.

### 6. SSDP Network Auto-Discovery
- Click **Scan Network** in plugin settings to discover Marantz and Denon receivers across the local network via SSDP/UPnP and subnet scanning.
- Automatically detects model name, active control port (`8080` vs `80`), and brand, with a 1-click **Use** button to populate configuration.

### 7. Custom Input Renaming & Auto-Fetch
- Customize input labels (e.g. `CBL/SAT=Lyrion; TV=OLED TV; GAME=PS5`).
- Click **Fetch from Receiver** to query the AVR via `AppCommand.xml` (or `MainZoneXml.xml` / Telnet `SSFUN` fallback) and automatically import the custom input names configured in the receiver's setup menu.
- **Hidden / Deleted Source Filtering**: Automatically detects deleted or disabled inputs on the AVR and hides them from control dropdowns.

### 8. Bidirectional Volume & Mute Synchronization
- Adjusting volume or mute in LMS updates the AVR.
- Adjusting volume on the AVR front panel or remote instantly updates LMS with echo/loopback suppression.

### 9. Bidirectional Telnet Mode (Port 23) + HTTP Fallback
- Optional persistent TCP socket for instant push updates and low-latency command dispatch.
- Graceful degradation: automatically falls back to HTTP (`formiPhoneAppDirect.xml`) if port 23 is busy (e.g. held by Home Assistant) or unreachable.

### 10. Startup Audio Configuration (Sound Modes & Dirac / Audyssey)
- Automatically apply a dedicated Sound Mode (Stereo, Direct, Pure Direct, Multi Ch Stereo, Dolby Surround, etc.) on power-on.
- Automatically recall Dirac Live filter slots (Slot 1–3) or Audyssey profiles (Speaker Preset 1/2, Reference, Flat, L/R Bypass, Dynamic EQ) upon startup.

### 11. Automated Playback & Fail-Safe Media Guards
- **Auto Playlist Playback**: Automatically starts standard playlists or Dynamic Playlists (Dynamic Playlists v4.7.1, DPLC, SQLPlayList) on power-on with shuffle and empty-queue guard.
- **Fail-Safe Auto-Pause / Auto-Resume**: Automatically pauses LMS playback when the receiver enters standby or switches to another input (with a 15-second grace period and debounce protection), and automatically resumes when returning to Lyrion.
- **Idle Auto-Standby**: Shuts down the idle zone (`ZMOFF` / `Z2OFF`) after a configurable inactivity timeout (`1–180 min`) without disturbing other active zones or external sources.

### 12. Dedicated Web & Player Control Menu
- Accessible via the **Open Receiver Bedieningsmenu** button or URL `plugins/MarantzHTTP/control.html`.
- Responsive web remote interface with volume sliders, mute toggles, input selection, sound modes, Dirac/Audyssey switching, sleep timer, dimmer, and Eco mode.
- Integrated with LMS CLI, JSON-RPC, and Jive Extras menu on SqueezePlay, iPeng, and hardware players.

### 13. Multi-Language Localization
- Complete translations in English, Dutch (Nederlands), German (Deutsch), French (Français), Spanish (Español), and Italian (Italiano).

---

## Installation

1. Open LMS **Settings > Manage Plugins** and find **MarantzHTTP** in the 3rd Party Plugins list.
2. Enable **MarantzHTTP**, click **Apply**, and restart LMS.
3. Open **Settings > Plugins > MarantzHTTP** to configure your receiver(s) and player bindings.

---

## Transport & Ports Guide (80 vs 8080 vs Telnet 23)

| Port / Mode | Used For | Typical AVR Models | Notes |
| --- | --- | --- | --- |
| **HTTP `8080`** *(default)* | XML status polling, capability detection, & HTTP command dispatch (`/goform/`) | Modern HEOS-era Marantz & Denon AVRs (Cinema series, SRx012+, Denon Xx400H+) | Recommended for modern receivers. |
| **HTTP `80`** *(legacy)* | Same `/goform/` HTTP API on earlier hardware | Pre-HEOS Marantz & Denon AVRs (e.g. SR6009/7009, Denon Xx000/Xx100/Xx200) | Use port `80` if port `8080` returns connection refused. |
| **Telnet TCP `23`** *(optional)* | Bidirectional TCP push updates and low-latency commands | Most networked Marantz & Denon AVRs | Enable in settings. Falls back to HTTP automatically if the single socket is in use. |

> **Tip:** Set **Network Control** (or *IP Control*) to **Always On** in your AVR's network setup menu so the unit remains controllable while in standby.

---

## Sound Modes & Calibration Presets Reference

### Built-in Sound Modes
- `MSSTEREO` — Stereo (with bass management/subwoofer)
- `MSDIRECT` — Direct (pure signal path)
- `MSPURE DIRECT` — Pure Direct (maximum audio fidelity, display off)
- `MSMCH STEREO` — Multi Channel / All Channel Stereo
- `MSDOLBY DIGITAL` — Dolby Surround
- `MSDTS SURROUND` — DTS Neural:X
- `MSVIRTUAL` — Virtual Surround

### Dirac Live & Audyssey Room Calibration Presets
| Command | Action |
| --- | --- |
| `SPPR 1` / `SPPR 2` | Speaker Preset 1 / Speaker Preset 2 |
| `PSDIRAC 1` / `PSDIRAC 2` / `PSDIRAC 3` | Activate Dirac Live filter slot 1, 2, or 3 |
| `PSDIRAC OFF` | Disable Dirac Live filter |
| `PSMULTEQ:AUDYSSEY` | Audyssey MultEQ Reference curve |
| `PSMULTEQ:FLAT` | Audyssey MultEQ Flat curve |
| `PSMULTEQ:BYP.LR` | Audyssey MultEQ with Front L/R Bypass |
| `PSMULTEQ:OFF` | Disable Audyssey MultEQ |
| `PSDYNEQ ON` / `PSDYNEQ OFF` | Enable / Disable Audyssey Dynamic EQ |

*(Spaces in commands are preserved raw over Telnet and automatically percent-encoded for HTTP).*

---

## Backup & Restore JSON Format

Backup files generated by the plugin follow this schema:

```json
{
  "success": 1,
  "plugin": "MarantzHTTP",
  "version": "2.6.2",
  "exported_at": "2026-12-08T14:00:00Z",
  "pref_count": 46,
  "prefs": {
    "ip": "192.168.1.93",
    "port": "8080",
    "sync_volume": 1,
    "max_volume_z1": "80",
    "power_volume_z1": "40",
    "startup_delay_z1": "1.2",
    "quick_select_z1": "MSSMART1",
    "custom_names": "CBL/SAT=Lyrion; TV=OLED TV; GAME=PS5"
  }
}
```

---

## Running Unit Tests

Run the complete test suite:

```bash
prove -v t/
```

Or run test files individually using standard Perl:

```bash
perl -I MarantzHTTP t/01_marantz_core.t
perl -I MarantzHTTP t/02_settings_sanitize.t
perl -I MarantzHTTP t/03_state_machines.t
perl -I MarantzHTTP t/04_control.t
perl -I MarantzHTTP t/05_stability_leaks.t
perl -I MarantzHTTP t/06_backup_restore.t
```

---

## Development & AI Transparency

This plugin is developed with AI-assisted engineering for architectural consistency, robust Perl state-machine design, comprehensive unit testing, and documentation. All network protocols (HTTP XML/Direct and Telnet), volume sync routines, and safety guards are verified against real Marantz and Denon AVR hardware.
Pull requests and feedback in the [Lyrion community forum](https://forums.lyrion.org/forum/user-forums/3rd-party-software/1835219-announce-marantzhttp) are always welcome!
