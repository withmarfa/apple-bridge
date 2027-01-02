# Carry the Apple bridge in a Mac app

This guide shows how to carry the Apple bridge in your own Mac app, so your app can turn the bridge on, show its status and permissions, and approve plugins. Each release also publishes the bridge as [an app of its own](../README.md#install-the-bridge), and both ways share one copy. If your app leaves installing the bridge to that, see [Look after a bridge your app doesn't carry](#look-after-a-bridge-your-app-doesnt-carry).

## How a carried bridge runs

When launchd runs a helper nested inside your app, macOS credits the helper's privacy permissions, such as Full Disk Access or access to Reminders, to your app, and its permission requests name your app. So your app carries the bridge as a signed helper app, and the package runs a copy of it from outside your app:

- Turning the bridge on installs a copy of the helper at `~/Library/Application Support/WithMarfa/Apple Bridge/Marfa Apple Bridge.app`, writes the launchd job `~/Library/LaunchAgents/so.marfa.apple-bridge.plist`, which runs the copy's executable, and starts it.
- The copy holds its own permissions, keeps running when your app quits, starts at login, and starts again after a crash. It also starts again when System Settings quits it to apply a permission, or when another app quits it, unless the person is logging out, restarting, or shutting down.
- Opening the copy, or the helper your app carries, with no arguments, as System Settings does after it quits the bridge or as a double-click in Finder does, starts the bridge when it's on and not running. It never starts a second bridge. When the bridge is off, the program prints its usage and exits.
- When the helper your app carries differs from the copy, turning the bridge on or restarting it replaces the copy: the package copies the helper beside the old copy, checks the new copy's signature, stops the bridge, swaps the new copy in with one rename, and starts the bridge again. The old copy stays until the new one reports. If the new copy doesn't start or report within 30 seconds, the package puts the old copy back and starts that. If your app quits before then, the next call to turn on, restart, or install finishes the update the same way. A copy of a newer build stays.
- When there's no copy yet, a release build of the package installs only a helper signed by the team in `BridgeProgram.teamIdentifier`, which is WithMarfa's. A debug build installs any. To carry the bridge in an app that another team signs, fork the package and set your team there.
- The package installs only a helper whose signature checks out, and never replaces a copy whose designated requirement your helper doesn't meet, such as one signed by another team, unless you ask. A failed check leaves the running copy as it was. The package checks a signature when it installs a copy, not each time launchd runs it.
- Turning the bridge off stops it and removes the launchd job. The copy stays until the person removes the bridge.
- macOS checks a permission against the app's designated requirement, not one build. A Developer ID build's requirement names the team, so a new build signed by the same team keeps the copy's permissions. An Apple Development build's requirement names the signing certificate, by its subject, so only a build signed with the same certificate keeps them. A build signed ad hoc has no such requirement, so macOS asks for every permission again after each one.

Your app and the bridge talk through files in the bridge's home: the bridge writes its status there, and `BridgeRequests` leaves requests there for it. Only one bridge runs for each person on a Mac, whichever app carries it.

## Before you begin

- Xcode 27 and macOS 27. The bridge runs on macOS 27 only.
- An Apple Development or Developer ID signing identity of the team in `BridgeProgram.teamIdentifier`. Use the same team for every build.

## Add the package

1. In Xcode, add the package `https://github.com/withmarfa/apple-bridge`, pinned to an exact version.
1. Link the library `AppleBridgeControl` to your app's target. It holds what your app needs in its own process, and no Apple data framework or server.

Don't link the library `AppleBridge` to your app. It's the bridge itself, and only the helper links it.

## Add the helper app

1. Add a macOS app target for the helper. Leave App Sandbox off.
1. Replace its sources with one file, `main.swift`:

   ```swift
   import AppleBridge

   AppleBridgeProgram.main()
   ```

1. Link the library `AppleBridge` to the helper. Xcode copies the package's resource bundle, `apple-bridge_AppleBridge.bundle`, into the helper's `Contents/Resources`; the bridge offers the Notes shortcut from it.
1. Set the helper's `Info.plist` keys:

   | Key | Value |
   | --- | --- |
   | `CFBundleExecutable` | `apple-bridge`. The package finds the helper by this name. |
   | `CFBundleIdentifier` | One that names the bridge, not your app, such as `so.marfa.apple-bridge`. macOS keeps the bridge's permissions for this identifier and your team, so every app your team signs that carries the bridge shares one copy and its permissions. Give a development build its own identifier. |
   | `CFBundleName` and `CFBundleDisplayName` | `Marfa Apple Bridge`. System Settings lists the bridge by this name. |
   | `CFBundlePackageType` | `APPL` |
   | `CFBundleShortVersionString` and `CFBundleVersion` | The version of apple-bridge you pin, such as `0.0.6`. The package compares `CFBundleVersion` to keep the newer bridge when two apps carry it. |
   | `LSMinimumSystemVersion` | `27.0` |
   | `LSUIElement` | `YES`, so the bridge shows no Dock icon. |
   | `NSRemindersFullAccessUsageDescription` | "Marfa Apple Bridge changes your reminders for the Marfa plugins you approve." |
   | `NSAppleEventsUsageDescription` | "Marfa Apple Bridge moves, deletes, and restores notes, and reads and changes playlists and songs in Music, for the Marfa plugins you approve." |
   | `NSAppleMusicUsageDescription` | "Marfa Apple Bridge reads your music library for the Marfa plugins you approve." |

1. Turn on the hardened runtime for the helper, with these entitlements:

   | Entitlement | Why |
   | --- | --- |
   | `com.apple.security.automation.apple-events` | Notes moves, deletes and restores, and every Music read and write, use Apple events. |
   | `com.apple.security.personal-information.calendars` | Reminders writes use EventKit. |

## Embed and sign the helper

1. In your app's target, add the helper as a dependency.
1. Add a Copy Files build phase with the destination **Wrapper** and the subpath `Contents/Helpers`, add the helper app to it, and select **Code Sign On Copy**.
1. Sign your app and the helper with the same identity, with the hardened runtime. For distribution, sign with Developer ID and notarize your app, which covers the helper inside it.

The package checks the helper's signature strictly, nested code included, before it installs a copy. A helper changed after it was signed is refused.

## Turn the bridge on

`BridgeProgram.carried()` finds the helper in your app's `Contents/Helpers`, and `BridgeService` runs it:

```swift
import AppleBridgeControl

let service = BridgeService()
guard let helper = BridgeProgram.carried() else { return }

switch await service.state(carrying: helper) {
case .off:
    break
case .on:
    // Updates the copy when this app carries a newer helper.
    try await service.turnOn(helper)
case .turnedOffInLoginItems:
    BridgeService.openLoginItemsSettings()
case .carriedByAnother:
    // Another app's bridge runs, or its copy has another signer. Ask the person before you take over.
    break
case .newerInstalled:
    // A newer build of the bridge runs. Leave it.
    break
}
```

- `turnOn(_:replacingAnother:replacingNewer:)` installs or updates the copy, writes the job, starts the bridge, and returns its status once it reports, or `nil` when it doesn't within 30 seconds. When a new copy doesn't start, it throws `BridgeServiceError.putBack(after:runs:)`, with the old copy back in place. It refuses while another app's bridge runs, or while your helper doesn't meet the copy's designated requirement, such as when another team signed the copy, unless `replacingAnother` is `true`. It keeps a newer build of the copy, unless `replacingNewer` is `true`. In the person's own home, it throws `BridgeServiceError.signedWithoutTeam` for a helper signed by no team, such as one signed ad hoc, unless `replacingAnother` is `true`. In a release build, it throws `BridgeServiceError.notSignedByTeam(_:)` for a first copy that the team in `BridgeProgram.teamIdentifier` didn't sign, whatever you pass.
- `install(_:)` installs or updates the copy without turning the bridge on. When the bridge is on, it starts the new copy and waits for it, as `turnOn(_:replacingAnother:replacingNewer:)` does. When the bridge is off, the old copy stays until the bridge is turned on and the new one reports.
- Call `turnOn(_:)` each time your app starts while the bridge is on, so an update of your app updates the bridge. It changes nothing when the copy is current or newer, unless an update is unfinished: then it restarts the bridge once to finish it.
- `restart(_:)` updates the copy the same way and starts the bridge again. It never replaces a newer build.
- `turnOff()` stops the bridge and keeps it from starting at login. Approvals and settings stay in the home.
- `uninstall()` also asks macOS to forget the bridge's permissions, and removes the copy and the command line's link. It returns whether it asked macOS, which it can't once the copy is gone. When it did, and System Settings still lists the bridge under Full Disk Access, the person removes it there.
- `setPort(_:)` saves the port, replacing a `bridge.json` the bridge can't read, and restarts a running bridge, so it listens there.

Don't turn the service on from a debug build. There is one bridge service for each person, so a debug build's helper would replace the copy the person uses, and if it's signed by another identity, macOS asks for every permission again. In a debug build, use a test home, `BridgeHome(folder:)`, and run the bridge with `swift run apple-bridge serve`, or a debug build of your helper, with `APPLE_BRIDGE_HOME` set to that folder. A release build of the helper ignores `APPLE_BRIDGE_HOME` and serves the person's own home. When launchd runs it with another folder, it doesn't serve, and says why in its status.

When the bridge is on, the package links `~/.local/bin/apple-bridge` to the copy, unless something else is already there, so the person can use the bridge's command line.

## Look after a bridge your app doesn't carry

When something else installs the bridge, such as Marfa's connector host, your app needs no helper. `BridgeService.installedCopy` is the copy in the bridge's home, and turning it on runs it as it is:

```swift
let service = BridgeService()
guard let copy = service.installedCopy else { return }
try await service.turnOn(copy)
```

Everything else on this page works the same way with that copy: its state, status, permissions and approvals. Your app and the bridge can be of different versions. Each leaves out what it doesn't know of the other's approvals and status, and keeps it in the approvals file.

## Show the bridge's status

`BridgeStatus.read(home:)` returns what the running bridge last wrote: its program, port, server state, permissions and approved plugins. The bridge rewrites it every 10 seconds.

- `isCurrent()` is `false` when the bridge stopped, even though its last status is still there.
- `server` is `.failed(reason:)` while the bridge runs but can't serve, such as when it can't read `bridge.json`. The bridge serves once the file can be read again; `setPort(_:)` replaces it. It's `.unknown` when a newer bridge runs in a state your version of the package doesn't know.
- `keepsStopping()` is `true` when the bridge started 5 times or more in 2 minutes.
- `permissions` are the bridge's own. Never check a permission in your own process: your app's permissions aren't the bridge's.

## Ask for a permission

The bridge asks macOS itself, so the request names the bridge and the grant goes to it:

```swift
let reply = try await BridgeRequests(home: service.home).ask(.permission(.remindersFullAccess))
if let message = reply.message {
    // Show the bridge's message.
}
```

For Full Disk Access, the bridge opens System Settings at Privacy & Security and shows its copy in Finder. The person chooses Full Disk Access there and drags the copy into the list. macOS doesn't list the bridge until then, and doesn't open the list itself (27.3.1). A bridge run by launchd starts again on its own once it sees a new Full Disk Access or Reminders grant, since a running process can't use one, or when the person chooses **Quit & Reopen** in System Settings. It checks every 10 seconds for 10 minutes after each request, then less and less often, and at least once an hour, so ask `.refresh` to have it check at once. For the Notes shortcut, the bridge opens the shortcut in Shortcuts.

The reply carries the bridge's status, checked in a new process, so it shows a grant the person has just made. Ask `.refresh` when the person comes back from System Settings, and `.selfTest(_:)` to run a self-test. `ask(_:waitingUpTo:)` throws `BridgeRequestError.notRunning` at once when no bridge is running.

## Approve a plugin

Approving makes a new key for the plugin. Store the key in Marfa, as the plugin's secret setting `apple_bridge_key`, inside the closure:

```swift
try await Approvals(home: service.home).approve(.appleReminders) { key in
    // Store `key` in Marfa.
}
```

The new key is in force only once the closure returns. If it throws, the plugin's old key keeps working. The plugin takes the bridge's port from the bridge's own settings, so store nothing else. `revoke(_:)` deletes a plugin's key.

## Run the bridge for development

`apple-bridge serve` runs the bridge in the terminal until you press Control-C. It has the permissions of the terminal app it runs in. Set `APPLE_BRIDGE_HOME` to keep its files apart from the bridge you use:

```sh
export APPLE_BRIDGE_HOME="$TMPDIR/apple-bridge-development"
swift run apple-bridge serve
```

In another terminal, set the same `APPLE_BRIDGE_HOME` and run `swift run apple-bridge status` to see what it reports.
