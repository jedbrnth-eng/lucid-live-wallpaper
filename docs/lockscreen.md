# Lock Screen (experimental, macOS 26+)

Lucid can show its wallpaper moving on the macOS Lock Screen. It is off by default: Settings → Lock Screen → "Lock Screen (experimental, macOS 26+)". The toggle is hidden on macOS 14 and 15.

This replaces the "not feasible" conclusion in [lock-screen-feasibility.md](lock-screen-feasibility.md): that page only looked at public APIs. The route below uses a private macOS interface, which is why the feature is opt-in and labelled experimental.

## How it works

macOS draws the desktop, the Lock Screen and the screen saver through one process, `WallpaperAgent`. It loads wallpaper providers as ExtensionKit extensions at the extension point `com.apple.wallpaper` (`pluginkit -mAvvv -p com.apple.wallpaper` lists Apple's: Aerials, Dynamic, Sonoma, and so on, in `/System/Library/ExtensionKit/Extensions/`). The protocol between agent and extension lives in the private framework `WallpaperExtensionKit`. Apple does not document it, but WallpaperAgent loads third-party extensions that implement it. Aerial 4, Phosphene, MirageWallpaper and MacWall all ship this way.

1. **Lucid.app embeds `Contents/Extensions/LucidWallpaper.appex`** (bundle id `com.jedbrn.lucid.wallpaper`, sandboxed, ad-hoc signed by `build.sh`). It does nothing until it is registered.
2. **The Settings toggle registers it** with `pluginkit -a <path to the .appex>` and `pluginkit -e use -i com.jedbrn.lucid.wallpaper` (user level, no admin). `lsregister` alone registers the app, not the extension. Turning the toggle off runs `pluginkit -r`, deletes the handoff folder and puts Lucid's own desktop picture back.
3. **The user picks the tile.** System Settings → Wallpaper now shows a group "Lucid (experimental)" with one tile, "Lucid wallpaper". Picking it makes the extension the system wallpaper for the desktop, Lock Screen and screen saver. macOS uses one choice for all three, so Lucid can't take over the Lock Screen alone.
4. **Handoff.** Lucid writes `~/Library/Application Support/Lucid/LockScreen/lockscreen.json` (kind, path, poster, fit) for the wallpaper on the main display and posts the Darwin notification `com.jedbrn.lucid.lockscreen.changed`. The sandboxed extension may read only Lucid's folder and Apple's Aerials folder (read-only temporary-exception entitlements, the same kind Apple's own wallpaper extensions carry). A clip imported "in place" from elsewhere gets a hard link in the handoff folder, which takes no extra disk space.
5. **Rendering.** For every surface (each display's desktop, its Lock Screen, a Settings preview) WallpaperAgent calls `acquire`; the extension makes a remote `CAContext` and replies with its id, and WallpaperAgent hosts that layer tree. `AVPlayerLayer` draws nothing inside a remote context and plain `CALayer.contents` shows black, so the extension feeds an `AVSampleBufferDisplayLayer` itself: one `AVAssetReader` passing compressed samples through (hardware decode), with the timestamps shifted by one loop length each time the file ends.
6. **One decoder at a time.** WallpaperAgent tells each surface its `presentationMode` (`default` = desktop, `locked`, `idle` = screen saver). The extension plays only while locked or idle. On the desktop Lucid's own window is on top, so the extension holds one still frame and frees its reader after 20 s. Lucid already pauses while the screen is locked. MacWall's "Play only on the Lock Screen" and MirageWallpaper's lock bridge work the same way.
7. **Lucid stops setting the desktop picture** while the toggle is on and Lucid's tile is the system wallpaper. `NSWorkspace.setDesktopImageURL` would otherwise replace the tile with a still. Lucid reads `~/Library/Application Support/com.apple.wallpaper/Store/Index.plist` to check, and never writes it.

Failure behaviour: the extension `dlopen`s `WallpaperExtensionKit` and checks for the five classes it needs. If any is missing (an older or changed macOS) it logs one line and refuses every connection, so nothing is drawn and nothing crashes. Private class layouts are bounds-checked before writing. Only Apple-signed callers are served. Log: `~/Library/Containers/com.jedbrn.lucid.wallpaper/Data/Library/Logs/LucidWallpaper.log` (512 KB, rotated once).

## What each reference does

All repositories were read at the commit listed. Only Phosphene's code was adapted; the others were studied for behaviour.

| Project | Licence (from its LICENSE file) | Commit read | What it does / what Lucid took |
|---|---|---|---|
| [Phosphene](https://github.com/kageroumado/phosphene) | MIT, © 2026 kageroumado | `9ecb15285555326b25d76d1d54ee166b3d5b153c` | Video wallpaper app + `com.apple.wallpaper` extension. **Adapted:** the XPC protocol header, the `NSXPCInterface` class allow-list, the Codable shims for the Settings tile, `WallpaperRemoteContextXPC`/`WallpaperSnapshotXPC` construction, reflection of request structs, the caller check, surface reuse across reconnects, and the sample-buffer-layer renderer approach. Its MIT notice is kept in each adapted file. Its macOS 26→27 fix (`MenuPickerItem.isDownloaded`, #29) doesn't apply because Lucid's tile has no options. |
| [Aerial](https://github.com/AerialScreensaver/Aerial) (successor of [JohnCoates/Aerial](https://github.com/JohnCoates/Aerial)) | MIT, © 2015–present Guillaume Louel and contributors (JohnCoates/Aerial: © 2015 John Coates) | `dceaceb666743e852ba5d1ff2642e80d40ffcfc2` (JohnCoates: `6b4aa82ab3d5e247a198d86c3d645fcf68c98fec`) | Aerial 4.1 moved to the same extension point. Studied: its sandbox entitlements (file-access temporary exceptions) and README. No code copied. |
| [AppexSaverMinimal](https://github.com/AerialScreensaver/AppexSaverMinimal) | MIT, © 2026 Guillaume Louel | `bac4ce89915570046846ad046cbd8da2398882d5` | Minimal `.appex` screen saver; its BACKGROUND.md explains the host/lock-screen relationship. No code copied. |
| [MirageWallpaper](https://github.com/laobamac/MirageWallpaper) | GPL-3.0 (README and source headers also say "All rights reserved"; the repo's LICENSE file is GPL-3.0) | `50f9cfc2cde069836a73b9ac51529f215f03efc8` | Same route. Studied: `pluginkit -a` + `-e use` registration, reading WallpaperAgent's Index.plist for the selection, and playing only while locked. No code copied. |
| [MacWall](https://macwall.app/docs/live-lock-screen-and-screen-saver) | Closed source | – | Behaviour only (public docs): "System Wallpaper" mode is a wallpaper extension; "Play only on the Lock Screen" rests the desktop on a still frame. Its other mode converts clips into Aerial-style videos for macOS; Lucid does not do that (it would mean writing into `idleassetsd`). |

## Risks

- **Private API.** `WallpaperExtensionKit`, `CAContext` remote contexts, the XPC class layouts and the request field names are undocumented. A macOS update can break the extension without warning (Phosphene had to patch a silent break between macOS 26 and 27). The extension fails closed, but the Lock Screen would then show nothing from Lucid until it is updated.
- **Gatekeeper.** A downloaded (quarantined) ad-hoc signed extension may be refused by ExtensionKit, or may load without any prompt. Not tested yet. Shipping this in a release needs a Developer ID signature and notarization.
- **Mac App Store: impossible** (private framework, temporary-exception entitlements).
- **Stale registration.** WallpaperAgent caches the extension's path. If a registered copy is deleted without `pluginkit -r`, new acquires fail until the agent restarts (Phosphene's README describes this). Lucid re-registers its own copy at launch when the toggle is on, and turning the toggle off removes registrations whose files are gone.
- **Memory.** Each surface that plays has its own reader and decoder: one per display while locked. On the desktop the extension decodes nothing.

## Verified, and not yet

Verified on macOS 27.0.1 (M4 Max) without selecting the tile: see the PR description for the log excerpts. **Not verified** (needs a person at the Mac): playback on the actual Lock Screen, no black frame on unlock, several displays, a downloaded (quarantined) build, and macOS 26.

### Five-minute check by hand

1. Lucid → Settings → Lock Screen → turn on "Lock Screen (experimental, macOS 26+)".
2. System Settings → Wallpaper → pick "Lucid wallpaper" under "Lucid (experimental)".
3. Press Control-Command-Q to lock. The wallpaper should move. Wait 10 s, unlock, and check for a black flash.
4. Undo: pick your previous wallpaper in System Settings → Wallpaper, then turn the toggle off.

Extension log: `~/Library/Containers/com.jedbrn.lucid.wallpaper/Data/Library/Logs/LucidWallpaper.log`. Agent log: `log show --last 5m --predicate 'process == "WallpaperAgent"'`.
