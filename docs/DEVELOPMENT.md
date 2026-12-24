# Portal Boost: development notes

## How it behaves

- It waits outside the path. When the Portal broadcasts its console search, the relay steps
  into the path, edits the startup request, and steps out again.
- Confirmation, on by default: the PS5's replies come through the Mac for up to 15 seconds,
  until the PS5 states its target three times. The menu shows the confirmed target, or warns
  that the PS5 ignored the boost. Video is direct except during those seconds.
- A stream that starts without an edit makes the relay step out at once and warn in the menu.
- Each search keeps the relay in the path up to 120 seconds longer, but never more than 5 minutes from the
  first search without an edit (`StepOut.Timing.searchingLimit`); after that, searches are ignored for 15 s so
  health checks and update restarts get their turn.
- Repeats of the edited request can lengthen that session's time in the path by at most 15 seconds
  (`repeatedEditsFor`), and not at all once the PS5's target is known. However often searches and edited requests
  alternate, and however often the relay steps out and back in, about 10 minutes after it first stepped in
  (`pathLimit`) it stays out for 15 s. The 10 minutes start again only once it has been out that long.
- What packets can cause is limited in `RelayEngine.Timing`, well above a normal startup: status updates
  (`promptPublishes`, and `pathPublishes` for entering or leaving the path), changes of the Portal's address
  (`addressChanges`) and log lines (`packetLogLines`).
- Before the Mac sleeps the relay steps out and stops (repairing both devices; macOS waits for it), and after
  wake it finds the devices again (`RelayController.prepareForSleep` and `wake`, from IOKit power messages).
- "Keep this Mac awake" (Settings, General; `RelaySettings.keepAwake`, off by default) makes the relay hold a
  PreventUserIdleSystemSleep assertion while the boost is on. Only idle sleep is held off: the display still sleeps,
  and closing the lid or choosing Sleep still sleeps the Mac, after the relay steps out.
- Every start and every exit re-sends the real addresses to both devices, so a crash cannot
  leave video pointed at the Mac. Linux ignores a changed address for about a second after it
  learns one (its ARP locktime), so a start repairs again at 1.2 and 1.5 seconds, and a stop or
  failure within two seconds of a redirect does the same. Both keep forwarding until then, and the relay
  neither exits, lets the Mac sleep nor starts another engine before the last repair is out.
- An engine is idle, running, stopping or stopped, and every ending goes through `RelayEngine.leave` and `finish`.
  `RelayController.engineLeft` then acts on the settings as they are at that moment: off, or start again. While the
  Mac sleeps nothing starts; `wake` does it.
- IPv4 forwarding must be off and both devices must be on the connection's network; the relay
  checks both while it waits and stops if either changes.

## Layout

- `Packages/PortalCore`: the wire protocol port and timing (`PortalCore`), and the relay
  engine with its transports (`PortalEngine`). `swift test` runs the golden tests, which
  check the port against the Python implementation byte for byte, and the scenario tests.
- `PortalBitrate/`: the menu bar app.
- `PortalBitrateRelay/`: the background relay and its launchd plist.
- `PortalBitrate.xcodeproj`: generated from `project.yml` with `xcodegen generate`; commit both.
- `Scripts/build.sh`: archive, sign, notarize, staple.
- `Scripts/golden/generate_golden.py`: writes the golden fixtures from the Python code.

## Settings

Every value is a setting, editable in the menu and the Settings window. A fresh install starts
from `RelaySettings.defaults` in `Packages/PortalCore/Sources/PortalCore/DefaultSettings.swift`:
65 Mbps, confirmation on, and no devices. With no devices the relay reports `needsSetup`, waits
without retrying, and the app opens Settings once. Save sends only the devices and the preferred connection; Off, the
bitrate and the switches stay as the relay has them (`RelayStatus.settings(withDevicesFrom:)`). Saved
settings always win, and on a switch-over from the Python service its settings are imported
instead, so a Mac that ran the old service needs nothing typed.

## Building

```bash
xcodegen generate
./Scripts/build.sh            # Release, Developer ID, notarized, stapled
./Scripts/build.sh --adhoc    # local testing only; the relay refuses an ad hoc app
```

The build needs the Ames Consulting App Store Connect key in 1Password (Development vault).
The result is `build/Portal Boost.app`.

## Security

The relay runs as root and is started by launchd after the user approves it once. It accepts
XPC calls only from the Developer ID Portal Boost app (checked by code requirement) and
only from administrators, and it applies only validated settings.
It never runs a shell. The old service's lock file keeps the two relays from ever meeting; a lock older than the
process whose number it holds was left by a relay that died, and is replaced.

## Differences from upstream

- **Late repairs.** Upstream's macOS relay repaired both devices within 0.2 seconds and quit.
  [wchwawa/better-portal](https://github.com/wchwawa/better-portal) traced a black screen to
  that: a Linux peer still inside its ARP locktime ignores the repair
  ([write-up](https://github.com/wchwawa/better-portal/blob/main/docs/macos-restoration-tests.md)).
  Portal Boost's step-out repairs at 1 and 3 seconds, start, stop and failure repair late,
  and a stop forwards until then.
- **Settings-field size.** Upstream edits the startup request only when its settings field is
  exactly 2296 bytes. [Talgold3/portal-boost](https://github.com/Talgold3/portal-boost) found the
  size moves with network values that come after the bitrate, so the edit accepts 2280 to 2312
  (`StartupEdit.fieldSizes`). The relay logs the size of every edited request and of a startup
  request it refused, so a different layout shows up in `relay.log`.
- **Lower profiles.** 35, 45 and 55 Mbps change only the leading digit of `25000`, as
  portal-boost does. For those profiles the PS5's target counts as accepted halfway between
  stock (25 Mbps) and the profile, since 40 Mbps would be out of reach.

Neither this project nor upstream is affiliated with Sony. The wire logic is ported from
[atameric/ps5-portal-high-bitrate](https://github.com/atameric/ps5-portal-high-bitrate)
(commit `4430daa`, MIT); see `THIRD_PARTY_NOTICES.md`.

## Finding the devices

The PS5 and Portal are identified by hardware address; their IP addresses are optional hints in `RelaySettings` that the relay keeps current (`RelayController.remember`); one that no device on the connection could have is ignored, and a saved one that can't be right is dropped (`withoutUnusableAddresses`). On every start, `prepare` ranks this Mac's connections with `NetworkEnvironment.candidates`: wired with IPv4 (the preferred `adapterMAC` first), then Wi-Fi, and a cable always comes before Wi-Fi. `NetworkLocator.locate` asks each in turn with the Remote Play discovery broadcast (`Discovery.queryFrame`, which any PS5 answers) and ARP who-has to the hints and the connection's whole network (a /24 around the Mac on networks over 1024 hosts), listening 1.5 s. The first connection where the PS5 answers is used. If it answers nowhere, the last confirmed PS5 address is used on a connection that reaches it; otherwise the relay waits and looks again every 15 s.

The Portal's IP address is learned from its search (`RelayEngine.learnPortal`), which the capture matches by hardware address alone; the learned address must be on the connection's network, not this Mac's or the PS5's, and outside a session. The capture reopens for it (`reopenMain`). Until it is known it is 0.0.0.0, and nothing that names it is sent. If another device answers for the PS5's address, the engine fails, the controller forgets that address and finds the PS5 again; if another device answers for the Portal's old address, it is forgotten. If nothing answers for the PS5's address any more (a new lease), the controller finds the PS5 again (`ps5StoppedAnswering`): after three address checks in a row miss once the PS5 had answered one, or after one miss following a Portal search that stepped out with no session, which is what every connection looks like once the PS5 has moved. A Portal that searches from a new address while the relay is in the path, before any edit, makes it step out, learn the address and step back in. When the Portal doesn't answer at start, its saved address is used for the start's repairs to the Portal only, so a relay that crashed in the path still puts the Portal back on the direct path.

Between sessions the controller asks a better connection for the PS5 in the background and moves only once it answers; it compares the current connection's live hardware and IP address every 5 s (`addressWatchEvery`), so a rotated private Wi-Fi address or a new lease restarts the relay on the new one. Restarts advance the generation, so a second restart request or a stale watcher can't start a second engine. On Wi-Fi the engine confirms from one PS5 report.

A fresh install sets itself up (`RelayController.setUpAutomatically`): while `needsSetup`, it runs back-to-back 10 s `detect` rounds and adopts a PS5 only when exactly one console of type PS5 has answered, and a Portal only when exactly one device searching has a Sony Interactive Entertainment prefix (`MACAddress.isSonyInteractive`, 45 prefixes from Wireshark's manufacturer database, which carries IEEE registry data) and a maker-assigned address. Discovery queries from another Portal Boost relay come from UDP port 9303 and are never searchers. It saves them with the boost off; the menu's bitrate choice turns it on. A device not seen for 2 minutes is forgotten (`forgetDevicesAfter`), and at most 32 of each kind are kept (`Detection.limit`). Saving any devices ends `needsSetup`, even with the boost off.

Detect (`detect` over XPC) runs `NetworkLocator.detect` on every connection for up to 60 s: consoles that answer discovery, and any device that broadcasts a Remote Play search, neither of them this Mac. If several PS5s answer, Settings fills in the first and names another.

## URL scheme

`portalboost://bitrate/<35|45|55|65|100|200|off>` (or the older `portalbitrate://`) sets the boost through the same path as the menu. Over SSH: `ssh <mac> open portalboost://bitrate/65`.

## Updates

Sparkle 2 checks `https://oliverames.github.io/portal-bitrate/appcast.xml` once a day and from **Check for Updates…**. The feed must be signed (`SURequireSignedFeed`) and each update is verified before extraction. The EdDSA key is the login keychain account "Portal Bitrate Sparkle EdDSA", backed up as the 1Password document "Portal Bitrate Sparkle EdDSA Private Key"; its public half is `SUPublicEDKey` in `project.yml`.

To release: bump the build (`CURRENT_PROJECT_VERSION` and `CFBundleVersion` in `project.yml`, and `CFBundleVersion` in both Info.plists), `xcodegen generate`, commit and push, `./Scripts/build.sh`, then `SPARKLE_BIN=… NOTES="…" ./Scripts/release.sh`. It makes the notarized DMG, publishes it as a release of this repo, regenerates the signed `docs/appcast.xml` and pushes it. GitHub Pages serves `docs/`.

Builds up to 48 read their feed from the archived `oliverames/portal-bitrate-releases` repo. Its last feed offers build 49, which reads this repo's feed, so keep that repo and its Pages site.

`build.sh` signs only a clean checkout and records its commit in the app (`PortalBoostCommit`); `release.sh` stops if that isn't the commit it is about to tag, so build again after any later commit.

After an update the relay restarts itself once the app at the path it was launched from is another build (`InstalledApp`, checked every 10 s), and an installed app that is newer than the relay asks for it right away. The relay refuses that while its own build is still the installed one, so a second copy of the app can't keep restarting it.

`build.sh` re-signs Sparkle's Installer, Downloader, Autoupdate and Updater with Developer ID and a timestamp, inside out; without that, notarization rejects the app.

## The rename to Portal Boost

The app was called Portal Bitrate until build 44. Only what a person sees changed: the app and DMG names, menu, alerts, Settings and the README. These keep the old name on purpose, because changing them would break existing installs or updates: the bundle IDs `com.oliverames.PortalBitrate` and `.relay`, the relay's launchd label and plist, `/Library/Logs/PortalBitrate` and `/Library/Application Support/PortalBitrate`, the Sparkle EdDSA keychain account, this repo's name and feed URL, and the Xcode target names. Sparkle keeps the file name of the copy it updates, so a Mac that installed `Portal Bitrate.app` keeps that name; the app's install check looks for any bundle in `/Applications`.
