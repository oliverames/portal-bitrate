<p align="center">
  <img src="docs/images/icon.png" width="96" height="96" alt="Portal Boost">
</p>

<h1 align="center">Portal Boost</h1>

<p align="center">
  <strong>Sharper PlayStation Portal streams, set from your Mac's menu bar.</strong>
</p>

<p align="center">
  <code>up to 200 Mbps</code> &bull;
  <code>PS5-confirmed</code> &bull;
  <code>out of the path while you play</code> &bull;
  <code>signed and notarized</code>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-27%2B-f5a542?style=flat-square" alt="macOS 27 or later">
  <img src="https://img.shields.io/badge/Apple_silicon-native-f5a542?style=flat-square" alt="Apple silicon">
  <a href="https://github.com/oliverames/portal-bitrate/releases/latest"><img src="https://img.shields.io/badge/Download-latest_release-f5a542?style=flat-square&logo=github&logoColor=white" alt="Download the latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPL--3.0-f5a542?style=flat-square" alt="GPL-3.0 license"></a>
</p>

<p align="center">
  <a href="#why-this-exists">Why</a> &bull;
  <a href="#how-it-works">How it works</a> &bull;
  <a href="#what-you-need">Requirements</a> &bull;
  <a href="#setup">Setup guide</a> &bull;
  <a href="#the-menu">The menu</a> &bull;
  <a href="#safety">Safety</a> &bull;
  <a href="#license">License</a>
</p>

---

Portal Boost is a Mac menu bar app that asks your PS5 to stream to your PlayStation Portal at a higher bitrate. Pick a bitrate from 35 to 200 Mbps, connect the Portal the way you always do, and the PS5 tells you what target it accepted. After that first handshake the app gets out of the way, so your buttons and video go straight between the PS5 and the Portal.

## Why this exists

The PlayStation Portal picks its own Remote Play bitrate, and there's no setting on the Portal or the PS5 to raise it, even when both are on a fast home network that could carry far more. On a big screen that ceiling is easy to live with. On the Portal's eight-inch display, up close, you see every bit of compression in dark scenes and fast motion.

The bitrate is decided in the first few packets of every session, when the Portal tells the PS5 what it wants. Portal Boost edits that request on a Mac that sits on the same network, then confirms the PS5 agreed. I wanted that to be something you set once and forget, rather than a script you babysit, so it runs as a proper background service with a menu you can glance at.

On my own setup, the PS5 confirmed a 97.1 Mbps target on the 100 Mbps profile, and 95.2 Mbps on the first connection after switching to this app. Your numbers depend on your network, and the menu shows you the real one every time.

## How it works

1. Most of the time the relay does nothing but listen for the Portal starting a connection.
2. When the Portal searches for your PS5, the relay briefly routes the two devices through your Mac and edits the Portal's startup request to ask for the bitrate you picked.
3. The relay then reads the PS5's own reports of the target it's streaming at. Once the PS5 states it three times, the menu shows "PS5 confirmed a 95 Mbps target", or warns you if the PS5 ignored the boost.
4. Within seconds the relay hands both devices their real addresses back, and the stream runs directly between the PS5 and the Portal for the rest of the session. Your Mac adds no delay to gameplay.

If a session ever starts without the boost, the relay steps out at once and the menu tells you, so you can reconnect and try again.

## What you need

| | Requirement |
|---|---|
| **Mac** | Apple silicon, macOS 27 or later, on the same home network as the PS5 |
| **Mac's connection** | Ethernet works best, built in or through a USB or Thunderbolt adapter. Wi-Fi works too, and Portal Boost uses it whenever no cable reaches the PS5. |
| **PS5** | Connected to your router by Ethernet, with Remote Play turned on |
| **PlayStation Portal** | Already paired with the PS5 and on the same home network. If your router lets you pick a 5 GHz channel, use a non-DFS one such as 149: the Portal can't join DFS channels and quietly falls back to 2.4 GHz. |

The Mac has to be awake whenever the Portal connects, so a Mac mini or a laptop that lives plugged in near the router is the easiest fit. **Keep this Mac awake** in Settings > General (off by default) stops idle sleep while the boost is on. The relay only works for the moment of connecting, so it doesn't matter what else the Mac is doing.

## Setup

### 1. Install and approve

Download the DMG from the [latest release](https://github.com/oliverames/portal-bitrate/releases/latest), then drag **Portal Boost** to your Applications folder and open it. A game controller appears in the menu bar, and a short note explains the background relay. Click **Continue**, and macOS shows a notification about a new background item.

Approve **Portal Boost** in System Settings > General > Login Items & Extensions. If you miss the notification, Portal Boost opens that page for you after a few seconds. You approve it once, and you never type a password for it again. Settings > General then shows the relay as **Approved**. If you clicked **Not Now**, choose **Approve Relay in System Settings…** from the menu whenever you're ready.

### 2. Let it find your PS5 and Portal

Settings opens by itself the first time, and Portal Boost starts looking for your devices on its own. Turn on your PS5, or leave it in rest mode, and it shows up within a few seconds: Portal Boost asks the network for PlayStation consoles the same way the Remote Play app does. Then start a connection on your Portal. When it searches for the PS5, Portal Boost recognizes it and saves both devices. The menu shows how far it has got, for example "Found PS5-123. Start a connection on your Portal to finish setup."

Portal Boost knows your devices by their **hardware addresses** (MAC addresses), which never change, and finds their current IP addresses by itself every time. You don't need to reserve anything in your router, and a router restart that hands out new addresses doesn't stop the boost.

It only adopts devices it can be sure of. If more than one PS5 answers, it waits for you to click **Detect** in Settings and pick yours. Phones and Macs running the Remote Play app search for consoles too, so Portal Boost only adopts a searching device on its own when its hardware address shows it was made by Sony, and waits for the Portal. You can always type the addresses in yourself: the PS5's hardware address is under Settings > Network > Connection Status > View Connection Status, listed for **LAN cable**, and the Portal's is in your router's list of connected devices.

**Preferred wired connection** only matters if your Mac has more than one cable plugged in. Portal Boost always uses a wired connection that reaches your PS5 before Wi-Fi.

### 3. Pick a bitrate and play

Choose **65 Mbps (recommended)** from the menu. The boost stays off until you pick one, so nothing changes on your network before you've set things up. Then connect your Portal the way you always do. Within a few seconds of connecting, the menu shows the target the PS5 accepted, for example "PS5 confirmed a 63 Mbps target". If your Portal sits close to the router on a quiet network, try 100 Mbps.

That's the whole setup. From here on you just play, and the boost applies to every new connection. Updates install from the menu, and the relay updates with the app. There's nothing else to install: no Python, no command-line tools and no downloaded packages.

### If the boost doesn't apply

- **The menu says the PS5 ignored the boost.** If you were on 200 Mbps, which is experimental, switch to 100 or 65 Mbps and reconnect.
- **The picture stutters or breaks up.** The Portal's Wi-Fi may not keep up with the bitrate you picked. Try 55 Mbps, or 45 or 35 on a busy network, and reconnect.
- **The PS5 confirms the boost but the picture is still soft.** Check that the Portal is on 5 GHz. On a DFS channel such as 100 it can only join 2.4 GHz, which caps the stream whatever the PS5 targets. Setting the router's 5 GHz channel to 149 fixed this for another Portal owner.
- **You get a "Boost not applied" notification.** That connection started without the edit, so it's running at the Portal's normal bitrate. Disconnect and connect again.
- **The menu says it's looking for your PS5.** No connection on this Mac reached it. Make sure the PS5 is on or in rest mode with Remote Play turned on, and that the Mac is on the same home network. Portal Boost keeps looking every 15 seconds.
- **The menu shows "Approve Relay in System Settings…".** The relay isn't approved yet. Choose that item, then turn on Portal Boost in System Settings > General > Login Items & Extensions.

### Ethernet, Wi-Fi and moving between them

Portal Boost uses whatever connection reaches your PS5, a cable first. If the cable comes out, it carries on over Wi-Fi and the menu reads "Boost on: 65 Mbps over Wi-Fi". When a cable that reaches the PS5 comes back, the relay moves to it between connections, within about 30 seconds. The relay is only in the path for the first few seconds of each session, so Wi-Fi mostly doesn't matter. On Wi-Fi it reads the PS5's first target report instead of three, because during those seconds the stream crosses the Mac's Wi-Fi twice. Some mesh systems answer for their wireless clients or keep them apart, which stops the relay from stepping into the path; if that happens, the menu shows a missed boost and your session runs at the normal bitrate.

**Private Wi-Fi addresses.** The relay redirects the PS5 and the Portal to your Mac's own hardware address, so on Wi-Fi it uses the private address your Mac is actually using on that network, not the built-in one. If Private Wi-Fi Address is set to Rotating, macOS can change it while the relay is running. The relay checks every five seconds while it's out of the path and restarts on the new address, so the next connection is boosted as usual. A connection that starts in the few seconds after a change can miss the boost, because the redirect would name an address your Mac no longer has, and the menu shows it as a missed boost. Your connection still works either way: when the relay steps out it gives each device the other's real address, never the Mac's. For your home network, Fixed avoids the gap entirely.

## The menu

| Item | What it does |
|---|---|
| **Status** | The first line says what the relay is doing, such as "Boost on: 65 Mbps", with what the PS5 confirmed and when the last boost was underneath. Warnings, such as a missed boost, get their own line. Choosing any of them opens Settings. |
| **Off / 35 / 45 / 55 / 65 / 100 / 200 Mbps** | Under **Bitrate**: sets the bitrate the Portal asks for. 65 Mbps is the recommended setting and the default. 100 Mbps suits a Portal with a strong 5 GHz signal, the lower settings suit a Portal on busy Wi-Fi, and 200 Mbps is experimental. Changes apply to the next connection without a restart. |
| **Approve Relay in System Settings…** | Shown until the relay is approved in Login Items. |
| **Settings…** (⌘,) | The device addresses and the wired adapter, plus **General**: Open at login, Confirm the PS5's target (on by default: waits for the PS5 to state its target before stepping out, and shows it in the menu), **Keep this Mac awake** (off by default: stops idle sleep while the boost is on, so the Portal is boosted whenever it connects; the display still sleeps, and closing the lid or choosing Sleep still sleeps the Mac), the relay's approval, and **Uninstall Portal Boost…**, which stops the relay, hands both devices their real addresses back and moves the app to the Trash. |
| **Check for Updates…** | Looks for a signed update now. Portal Boost also checks once a day on its own. |

Notifications, such as a missed boost, open Settings when you click them. Portal Boost asks to send them the first time it has something to say.

You can also set the bitrate from Shortcuts, a script or another Mac over SSH by opening a `portalboost://` link, for example `open portalboost://bitrate/65` or `open portalboost://bitrate/off`. Links that start with `portalbitrate://`, from before the rename, still work.

## Safety

Portal Boost changes how two devices find each other on your network for a few seconds, so it's built to always put things back the way they were.

- The repairs only ever give each device the other's real address, never your Mac's, so nothing the Mac does or loses, including a changed Wi-Fi address, can leave the PS5 and the Portal pointing at it.
- Every start and every exit re-sends the real addresses to both devices, and sends them again a second later, after the devices will accept the change. If the relay ever crashes, macOS restarts it and the new relay repairs both devices before doing anything else.
- A watchdog restarts a relay that stops responding for 30 seconds, with the same repair.
- If a connection goes away, the relay steps out, repairs both devices and moves to another connection that reaches the PS5.
- It finds each device by its hardware address and uses the address the PS5 itself just answered from (or, if the PS5 is silent, the last one it confirmed), stops if another device takes that address, refuses to run if your Mac is forwarding traffic, and checks that both devices are on the connection's network before it does anything.
- The relay only accepts commands from the signed Portal Boost app, run by an administrator, and it never runs a shell.

Portal Boost isn't affiliated with Sony. PlayStation, PS5 and PlayStation Portal are trademarks of Sony Interactive Entertainment.

## License

Portal Boost is free and open source under the [GNU General Public License v3.0](LICENSE). It has no account and no license key, and the only thing it asks the internet for is its own signed update feed.

The protocol work builds on [atameric/ps5-portal-high-bitrate](https://github.com/atameric/ps5-portal-high-bitrate), used under the MIT license, with findings from [better-portal](https://github.com/wchwawa/better-portal) and [portal-boost](https://github.com/Talgold3/portal-boost). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Engineering notes are in [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

---

<p align="center">
  <a href="https://www.buymeacoffee.com/oliverames">
    <img src="https://img.shields.io/badge/Buy_Me_a_Coffee-support-f5a542?style=for-the-badge&logo=buy-me-a-coffee&logoColor=white" alt="Buy Me a Coffee">
  </a>
</p>

<p align="center">
  <sub>
    Built by <a href="https://ames.consulting">Oliver Ames</a> in Vermont
    &bull; <a href="https://github.com/oliverames">GitHub</a>
    &bull; <a href="https://linkedin.com/in/oliverames">LinkedIn</a>
    &bull; <a href="https://bsky.app/profile/oliverames.bsky.social">Bluesky</a>
  </sub>
</p>
