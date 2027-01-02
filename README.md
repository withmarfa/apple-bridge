# Apple bridge

The Apple bridge lets Marfa plugins read and change Apple's apps on a Mac. It's a program that holds Full Disk Access and Apple's permissions, and serves each plugin the owner approves, and only that plugin's one app, over a port on `127.0.0.1`.

Marfa's connectors run in a sandbox that can't read Apple's databases or ask for Apple's permissions. The bridge is the one program that can, so the owner grants those permissions once, to the bridge, and decides which plugins may use them.

This repository holds:

- `Marfa Apple Bridge.app`, the bridge as each release publishes it, signed and notarized.
- `AppleBridgeControl`, a Swift library for an app that looks after the bridge: it installs the bridge, turns it on and off, reads its status, asks it for permissions, and approves and revokes plugins.
- `AppleBridge`, a Swift library that is the bridge itself: the server, the request signing, the permission checks, the readers for Reminders, Notes, Voice Memos and Music, and the writers for Reminders, Notes and Music. `AppleBridgeProgram.main()` runs it.
- `AppleBridgeObjC`, a small Objective-C library that holds every call to Apple's private ReminderKit framework and catches the exceptions it can raise.
- `apple-bridge`, the bridge's command-line tool, which runs the bridge, approves and revokes plugins, limits what a plugin may write, tests the writers and reports the bridge's status.

There is one copy of the bridge for each person on a Mac, whatever installed it, and that copy holds its own permissions. An app can also carry the bridge, as [Carry the Apple bridge in a Mac app](docs/carrying-the-bridge.md) explains. The wire protocol is in [docs/protocol.md](docs/protocol.md), and what another program can run and read is in [docs/command-line.md](docs/command-line.md).

## Status

The bridge is in early development and targets macOS 27 only.

- Reminders: the bridge reads the whole library: accounts, lists with their sections, and every reminder with its fields. It writes reminders and lists: the basic fields through EventKit, and tags, the flag, subtasks, sections and restoring a deleted reminder through ReminderKit. It never writes to a shared list.
- Notes: the bridge reads the whole library: accounts, folders, and every note as its title and Markdown text, with its tags, links, share state and the files of its attachments. It doesn't read a locked note's text. It writes notes through Notes' own writers: it creates notes, adds text, checklist items and tags, and pins them through a shortcut, and moves, deletes and restores them through AppleScript. It never writes to a shared or locked note.
- Voice Memos: the bridge reads the whole library: folders, and every recording with its title, date, length, folder and whether it is a favorite, and the transcript Voice Memos wrote into its audio file. It never writes to it.
- Music: the bridge reads the music library in the Music app: playlist folders, playlists with their songs in order, albums, and every song with its details, play counts, love, dislike and rating. It reads through iTunesLibrary and Music's scripting, so Music must be open and signed in. It writes through Music's scripting: it creates, changes, deletes and restores playlists, and loves, dislikes and rates songs. It never changes a Smart Playlist, an Apple Music playlist or a playlist that may reach other people, never adds a song to the library or deletes one from it, and can't move a playlist out of a folder.
- Four Marfa plugins use the bridge: [Apple Reminders](https://docs.marfa.so/catalog/connectors/apple-reminders), [Apple Notes](https://docs.marfa.so/catalog/connectors/apple-notes), [Apple Voice Memos](https://docs.marfa.so/catalog/connectors/apple-voice-memos) and [Apple Music](https://docs.marfa.so/catalog/connectors/apple-music).

## Threat model

The bridge protects the owner's Apple data from other programs that can reach `127.0.0.1`.

- **Another plugin's connector is the main threat.** Every Marfa connector on a Mac runs in the same connector host, and the host's sandbox lets every connector reach the bridge's port on `127.0.0.1`. The sandbox keeps a connector from your files, the bridge's folder included, from another connector's settings, and from listening on a TCP port. So a connector can call the bridge, and the per-plugin key is what keeps it out: each key reaches only its own plugin's app, and the bridge refuses a request it can't verify.
- **The bridge's files are safe from connectors only while the host's sandbox is on.** On a Mac where the sandbox can't start, the host runs connectors without it, and Marfa shows the owner a warning. Then only Node's permission model keeps a connector from the bridge's folder, and it guards against a faulty connector, not a hostile one: a hostile connector could read the keys and every other file in the folder.
- **A program that takes the port while the bridge is down** could answer in its place. The bridge signs every answer to a verified request with the same key, so a plugin can tell a real answer from a forged one. A forged refusal can only stop a plugin's runs, never feed it data.
- **Web pages** are refused: the bridge refuses any request with an `Origin` header or with a `Host` header other than `127.0.0.1:<port>`.
- **The key also sits on the Marfa server,** as a secret setting of the plugin, sealed by Marfa. Anyone who can read that secret can call the bridge as that plugin.
- **Any program that runs as you can use the permissions you gave the bridge.** Once the bridge holds Full Disk Access and Apple's permissions, and the programs you use don't, the bridge's keys and its copy are what such a program would reach for:
  - It can read a plugin's key from `plugins.json`, or approve a plugin itself, and call the bridge as that plugin.
  - It can start the bridge's copy, which then serves your bridge's folder with the bridge's permissions, and still needs a key from that folder. A release build of the bridge's helper ignores `APPLE_BRIDGE_HOME`, so it never serves another folder with its permissions.
  - It can ask the running bridge for a permission, by leaving a request in `requests/`, and macOS then asks you in the bridge's name. Allow a request only when you asked for it yourself, from an app that looks after the bridge or with `apple-bridge allow`.
  - With Full Disk Access of its own, it can read Apple's data the same way the bridge does.

The bridge reads Apple's databases read only. It writes to Reminders only through Apple's own frameworks, to Notes only through Notes' own Shortcuts actions and AppleScript, and to Music only through Music's scripting, never to a database. Apart from a self-test you start, it opens an app's data only while a plugin for that app is approved, and drops what it read from memory when you take the approval back. A change that has started by then is finished first. See [What an approval opens](docs/protocol.md#what-an-approval-opens). It logs no item's content and no key, and sends nothing anywhere.

## Install the bridge

You need a Mac with Apple silicon and macOS 27.

A version of Marfa's connector host that looks after the bridge installs it for you: it downloads the release, checks who built and signed it, and runs the same command as the following steps. An app that carries the bridge installs it when you turn the bridge on there.

To install the bridge yourself:

1. From the [latest release](https://github.com/withmarfa/apple-bridge/releases/latest), download `marfa-apple-bridge-<version>.zip`, and open it to get `Marfa Apple Bridge.app`.
1. Optional: to check that this repository's release workflow built the file, run the following command, with the version you downloaded:

   ```sh
   gh attestation verify ~/Downloads/marfa-apple-bridge-<version>.zip --repo withmarfa/apple-bridge
   ```

1. Install the copy that runs as a service:

   ```sh
   ~/Downloads/Marfa\ Apple\ Bridge.app/Contents/MacOS/apple-bridge install
   ```

   It puts the copy in `~/Library/Application Support/WithMarfa/Apple Bridge`, and doesn't turn the bridge on. The first time, it accepts only an app that WithMarfa signed.
1. Turn the bridge on:

   ```sh
   ~/Library/Application\ Support/WithMarfa/Apple\ Bridge/Marfa\ Apple\ Bridge.app/Contents/MacOS/apple-bridge service on
   ```

   The bridge runs, and starts at login. The command also links `~/.local/bin/apple-bridge` to the copy, unless something else is already there.

You can then delete the app you downloaded.

## Update the bridge

What installed the bridge also updates it. To update it yourself, download the new release and run its `install` command again, as in [Install the bridge](#install-the-bridge).

- The bridge keeps its permissions, approvals and settings.
- If the bridge is on, it restarts as the new version. If the new version doesn't start, the command puts the previous one back and says so.
- If the bridge is off, it stays off.
- If a newer version is already installed, it stays.

## Run the bridge

The service runs for each person on the Mac who turns it on, but the port belongs to the Mac. With two people logged in, the second person's bridge finds the port in use and doesn't serve, and its status says so. To run a bridge for each, set another port for one of them with `apple-bridge port`. Their plugins find it in the bridge's settings.

For development, run the bridge in a terminal. It has the permissions of the terminal app, and keeps its files in `APPLE_BRIDGE_HOME`, apart from the bridge you use:

```sh
export APPLE_BRIDGE_HOME="$TMPDIR/apple-bridge-development"
swift run apple-bridge serve
```

## Set up the bridge

An app that looks after the bridge walks you through its permissions. From the command line, `apple-bridge allow` asks the running bridge for each one, so the permission goes to the bridge and not to your terminal:

1. Run `apple-bridge allow full-disk-access`. System Settings opens at Privacy & Security, and Finder shows the bridge. Choose **Full Disk Access**, and drag Marfa Apple Bridge into the list, or turn it on if it's in the list already. A bridge that runs as a service checks for the grant every 10 seconds for 10 minutes after you ask, then less often, and at least once an hour, and starts again on its own once it sees it. To use the grant at once, run `apple-bridge service restart`. Stop and start a bridge you run with `apple-bridge serve`.
1. To let the bridge write to Reminders, run `apple-bridge allow reminders`, and allow it when macOS asks. Reads need only Full Disk Access.
1. To let the bridge write to Notes:
   1. Run `apple-bridge allow notes-shortcut`. Shortcuts opens the shortcut "Apple Bridge Notes 1"; add it. Creates and changes to a note's text, checklist items, tags and pins run through it.
   1. Run `apple-bridge allow notes`, and allow it when macOS asks. Moves, deletes and restores need it.

   Shortcuts finds no note while Notes is closed, so while `apple-notes` is approved and has used the bridge in the last 24 hours, the bridge checks once a minute that Notes is running, and opens it in the background if it isn't.

1. To let the bridge read and write Music, sign in to Music with your Apple Account, then run `apple-bridge allow music`, and allow it when macOS asks. Every Music read and write needs it. Run `apple-bridge allow media-library` too, and allow it, so the bridge can read your media library; otherwise macOS may ask at the bridge's first Music read.

   Music answers scripts only while it's open, so while `apple-music` is approved and has used the bridge in the last 24 hours, the bridge checks once a minute that Music is running, and opens it in the background if it isn't.

The bridge asks for control of Notes or Music on its own only in `apple-bridge test notes` and `apple-bridge test music`.

## Approve a plugin

An app that looks after the bridge approves a plugin from the plugin's page. From the command line, `apple-bridge approve` makes a new key for a plugin, prints it once on standard output, and prints nothing else there. Pipe it straight into Marfa, so the key never appears on screen or in your shell's history:

```sh
apple-bridge approve apple-reminders | marfa plugins secret apple-reminders apple_bridge_key
```

The bridge accepts the key at once, with no restart. Approving a plugin again replaces its key, and the old key stops working.

The plugins the bridge can approve, and the one app each may reach:

| Plugin | App |
| --- | --- |
| `apple-reminders` | Reminders |
| `apple-notes` | Notes |
| `apple-voice-memos` | Voice Memos |
| `apple-music` | Music |

## Revoke a plugin

```sh
apple-bridge revoke apple-reminders
```

The bridge refuses the plugin's next request, stops reading the app, and drops what it read of the app from memory. A change that has already started is finished, so you aren't left with half of it; one that is still waiting its turn isn't made. To stop Marfa from trying, clear the secret too:

```sh
marfa plugins secret apple-reminders apple_bridge_key --clear
```

## Remove the bridge

Deleting the app you downloaded, or an app that carries the bridge, leaves the bridge running from its own copy. To remove the bridge:

1. Run the copy's `uninstall` command by its full path:

   ```sh
   ~/Library/Application\ Support/WithMarfa/Apple\ Bridge/Marfa\ Apple\ Bridge.app/Contents/MacOS/apple-bridge uninstall
   ```

   It stops the bridge and keeps it from starting at login, asks macOS to forget the permissions it gave the bridge, and removes the copy and the `~/.local/bin/apple-bridge` link.

   To stop the bridge without the command line, open System Settings > General > Login Items, and turn off Marfa Apple Bridge under Background App Activity. The copy stays until you run `uninstall`.
1. Open System Settings > Privacy & Security > Full Disk Access. If it still lists Marfa Apple Bridge, remove it there.
1. To remove the approvals and their keys, delete the folder `~/Library/Application Support/WithMarfa/Apple Bridge`. Then clear each plugin's key in Marfa:

   ```sh
   marfa plugins secret apple-reminders apple_bridge_key --clear
   ```

## Command-line reference

| Command | What it does |
| --- | --- |
| `apple-bridge approve <plugin>` | Makes a new key for the plugin and prints it on standard output. |
| `apple-bridge revoke <plugin>` | Deletes the plugin's key. |
| `apple-bridge plugins` | Lists every plugin, its app, and whether and when it was approved. Prints no key. |
| `apple-bridge status` | Shows the bridge's folder, the service, the port, the bridge's permissions, the approved plugins, whether the bridge is running, and for each approved plugin what the bridge would answer it. Exits 1 if the bridge isn't running or an approved plugin's app is unavailable. |
| `apple-bridge status --json` | Prints where the bridge stands as JSON, for a program, as [docs/command-line.md](docs/command-line.md#status) describes. |
| `apple-bridge port` | Prints the port. |
| `apple-bridge port <n>` | Sets the port, from 1024 to 65535, and restarts a bridge that runs as a service. A bridge run with `apple-bridge serve` uses it the next time it starts. |
| `apple-bridge allow <permission>` | Asks the running bridge for a permission: `full-disk-access`, `reminders`, `notes-shortcut`, `notes`, `music` or `media-library`. Prints where the permission stands, and exits 1 if the bridge isn't running or couldn't ask. |
| `apple-bridge limit apple-reminders --lists <id>...` | Lets the plugin write only these lists. A list the plugin creates joins them. |
| `apple-bridge limit apple-reminders --clear` | Lets the plugin write every list that isn't shared. |
| `apple-bridge limit apple-reminders` | Prints the lists the plugin may write. |
| `apple-bridge limit apple-notes --folders <id>...` | Lets the plugin write only these folders. |
| `apple-bridge limit apple-notes --clear` | Lets the plugin write every folder that isn't shared. |
| `apple-bridge limit apple-notes` | Prints the folders the plugin may write. |
| `apple-bridge limit apple-music --playlists <id>...` | Lets the plugin write only these playlists. A playlist the plugin creates or restores joins them. |
| `apple-bridge limit apple-music --clear` | Lets the plugin write every playlist that isn't read only. |
| `apple-bridge limit apple-music` | Prints the playlists the plugin may write. |
| `apple-bridge accept music` | Serves the Music library at the size the bridge's next read finds, after songs were removed on purpose. Until then, a library with far fewer songs than the largest the bridge has read is unavailable for reads and writes, with the reason `music_library_shrank`. |
| `apple-bridge test reminders` | Asks the running bridge to test every Reminders write in two lists of its own, named "Apple Bridge self-test", which it deletes after. Prints each check, and exits 1 if one fails. Their reminders stay in Recently Deleted until Reminders removes them. |
| `apple-bridge test notes` | Asks the running bridge to test every Notes write in two folders of its own, whose names start with "Apple Bridge self-test", which it deletes after. Prints each check, and exits 1 if one fails. Their notes stay in Recently Deleted until Notes removes them. |
| `apple-bridge test music` | Asks the running bridge to test every Music write on a folder and playlists of its own, whose names start with "Apple Bridge self-test", which it deletes after. It also changes one song's rating and sets it back. Prints each check, and exits 1 if one fails. |
| `apple-bridge install` | Installs or updates the bridge's copy from the app it runs from, without turning the bridge on. |
| `apple-bridge service on` | Runs the bridge from its own copy as a service that starts at login. Only the bridge's app runs as a service. Exits 1 if the bridge doesn't report within 30 seconds. Add `--replace` to take over from another app's bridge, or to replace a newer build of the bridge with this one. |
| `apple-bridge service off` | Stops the service and keeps it from starting at login. The copy stays. |
| `apple-bridge service restart` | Starts the service again. |
| `apple-bridge uninstall` | Turns the service off, asks macOS to forget the bridge's permissions, and removes the bridge's copy and the `~/.local/bin/apple-bridge` link to it. Approvals and settings stay. |
| `apple-bridge serve` | Runs the bridge in the terminal, until you press Control-C. It has the permissions of the terminal app. |
| `apple-bridge help` | Prints the usage. |

The tool exits 0 on success, 1 on a failure, and 2 on a usage error. The commands that install the bridge and turn it on or off have [more exit codes](docs/command-line.md#exit-codes). Messages go to standard error.

## Files

The bridge keeps its files in `~/Library/Application Support/WithMarfa/Apple Bridge/`, a folder only you can open (mode 0700):

| File | What it holds |
| --- | --- |
| `plugins.json` | Each approved plugin, its key and when it was approved. Mode 0600. |
| `bridge.json` | The port. Mode 0600. |
| `limits.json` | The lists, folders or playlists each plugin may write, when the owner set a limit. Mode 0600. |
| `journal.json` | The identifier given to each of the newest 1,000 creates, by the caller's request identifier, and when its save returned, so a create sent again isn't made twice. No title or other content. Mode 0600. |
| `notes-shortcut.json` | The name of each Notes shortcut a write has shown through. Mode 0600. |
| `music-journal.json` | A playlist change the bridge started and hasn't finished, so it can finish it after a restart. It holds the change itself, including a new name or description, the playlist's name, description, folder and songs before it, and how many tries at finishing it failed. Mode 0600. |
| `music-deleted.json` | A copy of each playlist the bridge deleted in the last 30 days, with its name, description, folder and songs, so a restore can make it again, and the playlist a restore made from it. Mode 0600. |
| `music-baseline.json` | The most songs the Music library has held at a bridge read, and the most of those iCloud Music Library held, so a library that shrank isn't served or written. No names. Mode 0600. |
| `status.json` | What the running bridge says of itself: its process, program, port, server state, permissions and approved plugins, and when it last started. The bridge rewrites it every 10 seconds, and removes it when it stops. Mode 0600. |
| `requests/`, `replies/` | Requests from the tool or an app that looks after the bridge, such as for a permission or a self-test, and the bridge's replies. Each is removed once read. A request no bridge took within 2 minutes, and a reply no one read within 15 minutes, is removed. |
| `Marfa Apple Bridge.app` | The copy of the bridge that runs as a service. |

The tool and the bridge write these files atomically. In `plugins.json`, `limits.json` and `bridge.json`, they keep a plugin or a field that a newer version wrote. They refuse to overwrite `plugins.json`, `limits.json` or `journal.json` when they can't read it, so a hand-edited mistake is never lost, and a write that needs `limits.json` or `journal.json` is refused until it's fixed. A bridge that runs as a service and can't read `bridge.json` doesn't serve, and says why in its status; setting the port replaces the file, and the bridge then serves.

To use another folder, such as for tests, set `APPLE_BRIDGE_HOME` to its path. A release build of the bridge ignores it and always uses `~/Library/Application Support/WithMarfa/Apple Bridge/`, so only a debug build, such as `swift run apple-bridge`, uses another folder. When launchd runs a release build with another folder, the bridge doesn't serve, and says why in its status.

## Build the package

You need Xcode 27 on macOS 27.

```sh
swift build
swift test
```

The tests use synthetic databases in a temporary folder. They never read Apple's real data, use the login keychain or launchd, or raise a permission prompt.

To build the app, give a version, a signing identity or `-` to sign it ad hoc, and a folder:

```sh
scripts/build-app.sh 0.0.8 - .build/app
```

A release build refuses to install an app signed ad hoc as the first copy on a Mac. To release your own fork, set `BridgeProgram.teamIdentifier`, in `Sources/AppleBridgeControl/BridgeProgram.swift`, to your team's identifier, and sign with your team's Developer ID.

## Change the Notes shortcut

The shortcut is built from Shortcuts' own actions by `scripts/build-notes-shortcut.py`, which writes two files to `Sources/AppleBridge/Resources/Shortcuts/`: the unsigned shortcut, and a copy signed with `shortcuts sign --mode anyone`, which the bridge opens in Shortcuts when it's asked for the `notes-shortcut` permission. Change the shortcut only in the script, and give a changed shortcut a new name in both the script and `BridgePermission.notesShortcutName`, so a bridge never runs a shortcut it wasn't built for. Then, on a Mac:

```sh
python3 scripts/build-notes-shortcut.py
```

The script refuses an action that Shortcuts doesn't offer to every shortcut. Commit both files. CI runs `python3 scripts/build-notes-shortcut.py --check`, which fails when the unsigned file isn't what the script builds.

The signed copy's certificate expires on January 4, 2028. Run the script again to sign a new copy before then.

## Check the readers against your own data

Four tests check the readers against the real data on your Mac: two read the Reminders lists and the whole Reminders library, one reads the whole Voice Memos library, with its audio files' headers, and one reads the whole Music library, its pages and its revision, and prints how long each took. They read the data read only and print counts only, never a name or a title. They're skipped unless you ask for them, and never run in CI. The terminal that runs them needs Full Disk Access, and for Music, Music open and permission to control it.

```sh
APPLE_BRIDGE_REAL_STORE=1 swift test --filter RealStoreTests
```

To compare the counts with what Reminders shows, set `APPLE_BRIDGE_REAL_STORE_EXPECT` to the counts you expect, such as `lists=6,groups=3,smart=13,reminders=120`.

## License

[Apache License 2.0](LICENSE)
