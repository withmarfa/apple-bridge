# Apple bridge

The Apple bridge lets Marfa plugins read Apple's apps on a Mac. It runs as a menu bar app that holds Full Disk Access and Apple's permissions, and serves each plugin the owner approves, and only that plugin's one app, over a port on `127.0.0.1`.

Marfa's connectors run in a sandbox that can't read Apple's databases or ask for Apple's permissions. The bridge is the one program that can, so the owner grants those permissions once, to the bridge, and decides which plugins may use them.

This repository holds:

- `AppleBridge`, a Swift library with the server, the request signing, the approvals, the permission checks, the readers for Reminders, Notes, Voice Memos and Music, and the writers for Reminders, Notes and Music.
- `AppleBridgeObjC`, a small Objective-C library that holds every call to Apple's private ReminderKit framework and catches the exceptions it can raise.
- `apple-bridge`, a command-line tool that approves and revokes plugins, limits what a plugin may write, tests the writer and reports the bridge's status.
- A development menu bar app in `App/`, which runs the server.

The wire protocol is in [docs/protocol.md](docs/protocol.md).

## Status

The bridge is in early development and targets macOS 27 only.

- Reminders: the bridge reads the whole library: accounts, lists with their sections, and every reminder with its fields. It writes reminders and lists: the basic fields through EventKit, and tags, the flag, subtasks, sections and restoring a deleted reminder through ReminderKit. It never writes to a shared list.
- Notes: the bridge reads the whole library: accounts, folders, and every note as its title and Markdown text, with its tags, links, share state and the files of its attachments. It doesn't read a locked note's text. It writes notes through Notes' own writers: it creates notes, adds text, checklist items and tags, and pins them through a shortcut, and moves, deletes and restores them through AppleScript. It never writes to a shared or locked note.
- Voice Memos: the bridge reads the whole library: folders, and every recording with its title, date, length, folder and whether it is a favorite, and the transcript Voice Memos wrote into its audio file. It never writes to it.
- Music: the bridge reads the music library in the Music app: playlist folders, playlists with their songs in order, albums, and every song with its details, play counts, love, dislike and rating. It reads through iTunesLibrary and Music's scripting, so Music must be open and signed in. It writes through Music's scripting: it creates, changes, deletes and restores playlists, and loves, dislikes and rates songs. It never changes a Smart Playlist, an Apple Music playlist or a playlist that may reach other people, never adds a song to the library or deletes one from it, and can't move a playlist out of a folder.
- The development app is built and signed locally. It isn't notarized or released as an app.
- The Marfa plugins that use the bridge aren't released yet.

## Threat model

The bridge protects the owner's Apple data from other programs that can reach `127.0.0.1`.

- **Another plugin's connector is the main threat.** Every Marfa connector on a Mac runs in the same connector host, and its sandbox lets a connector open TCP connections to `127.0.0.1`. It can't read files, read another connector's settings, or listen on a TCP port. So a connector can call the bridge, and the per-plugin key is what keeps it out: each key reaches only its own plugin's app, and the bridge refuses a request it can't verify.
- **A program that takes the port while the bridge is down** could answer in its place. The bridge signs every answer to a verified request with the same key, so a plugin can tell a real answer from a forged one. A forged refusal can only stop a plugin's runs, never feed it data.
- **Web pages** are refused: the bridge refuses any request with an `Origin` header or with a `Host` header other than `127.0.0.1:<port>`.
- **The key also sits on the Marfa server,** as a secret setting of the plugin, sealed by Marfa. Anyone who can read that secret can call the bridge as that plugin.
- **The bridge doesn't protect against programs that run as the same macOS user** with access to its files. Such a program can read the keys in the bridge's folder, or read Apple's data the same way the bridge does.

The bridge reads Apple's databases read only. It writes to Reminders only through Apple's own frameworks, to Notes only through Notes' own Shortcuts actions and AppleScript, and to Music only through Music's scripting, never to a database. It logs no item's content and no key, and sends nothing anywhere.

## Build the package

You need Xcode 27 on macOS 27.

```sh
swift build
swift test
```

The tests use synthetic databases in a temporary folder. They never read Apple's real data, use the login keychain, or raise a permission prompt.

## Build the development app

The app's Xcode project is generated from `App/project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen).

1. Install XcodeGen:

   ```sh
   brew install xcodegen
   ```

1. Generate the project:

   ```sh
   cd App
   xcodegen generate
   ```

1. Find your Apple Development signing identity and its team:

   ```sh
   security find-identity -v -p codesigning
   ```

   Use the identity's SHA-1 hash, and the team ID in its certificate.

1. Build the app, signed with your identity. Sign it with the same identity every time, so macOS keeps the app's permissions across builds:

   ```sh
   xcodebuild -project AppleBridgeDevelopment.xcodeproj -scheme AppleBridgeDevelopment \
     -configuration Debug -derivedDataPath build \
     CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=IDENTITY_SHA1 DEVELOPMENT_TEAM=TEAM_ID build
   ```

   Replace `IDENTITY_SHA1` and `TEAM_ID` with your own. `project.yml` names no team, so a build without these settings is signed ad hoc, and macOS asks for the permissions again after every build.

1. Move `build/Build/Products/Debug/Apple Bridge WithMarfa (Dev).app` to `/Applications`.

The app is a menu bar app with no Dock icon. The command-line tool is inside it, at `Contents/Helpers/apple-bridge`. To run the tool from a shell, link it onto your `PATH`:

```sh
ln -s "/Applications/Apple Bridge WithMarfa (Dev).app/Contents/Helpers/apple-bridge" ~/.local/bin/apple-bridge
```

## Set up the bridge

1. Open Apple Bridge WithMarfa (Dev). Its menu shows each permission, the port, the approved plugins and whether it can read Reminders' data.
1. In the menu, choose **Full Disk Access** to open System Settings, and turn on Full Disk Access for Apple Bridge WithMarfa (Dev).
1. Quit the bridge from its menu and open it again, so the permission takes effect.
1. To let the bridge write to Reminders, choose **Request Reminders Access**. Reads need only Full Disk Access.
1. To let the bridge write to Notes:
   1. Choose **Add Notes Shortcut**. Shortcuts opens the shortcut "Apple Bridge Notes 1"; add it. Creates and changes to a note's text, checklist items, tags and pins run through it.
   1. Choose **Allow Control of Notes**, and allow it when macOS asks. Moves, deletes and restores need it.

   Shortcuts finds no note while Notes is closed, so while `apple-notes` is approved the bridge checks once a minute that Notes is running, and opens it in the background if it isn't.

1. To let the bridge read and write Music, sign in to Music with your Apple Account, then choose **Allow Control of Music**, and allow it when macOS asks. Every Music read and write needs it. The first read may also make macOS ask whether the bridge may access Apple Music and your media library; allow it.

   Music answers scripts only while it's open, so while `apple-music` is approved the bridge checks once a minute that Music is running, and opens it in the background if it isn't.

1. To start the bridge when you log in, turn on **Open at Login** in its menu.

Reminders access and control of Notes and Music are the only permissions the bridge asks for, and it asks only from these menu items and from `apple-bridge test notes` and `apple-bridge test music`.

## Approve a plugin

`apple-bridge approve` makes a new key for a plugin, prints it once on standard output, and prints nothing else there. Pipe it straight into Marfa, so the key never appears on screen or in your shell's history:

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

The bridge refuses the plugin's next request. To stop Marfa from trying, clear the secret too:

```sh
marfa plugins secret apple-reminders apple_bridge_key --clear
```

## Command-line reference

| Command | What it does |
| --- | --- |
| `apple-bridge approve <plugin>` | Makes a new key for the plugin and prints it on standard output. |
| `apple-bridge revoke <plugin>` | Deletes the plugin's key. |
| `apple-bridge plugins` | Lists every plugin, its app, and whether and when it was approved. Prints no key. |
| `apple-bridge status` | Shows the bridge's folder, the port, the approved plugins, whether the bridge is running, and for each approved plugin what the bridge would answer it. Exits 1 if the bridge isn't running or an approved plugin's app is unavailable. |
| `apple-bridge port` | Prints the port. |
| `apple-bridge port <n>` | Sets the port, from 1024 to 65535. The bridge uses it the next time it starts. |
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
| `apple-bridge serve` | Runs the server in the foreground, until you press Control-C. For development: it has the permissions of the program it runs in. |
| `apple-bridge help` | Prints the usage. |

The tool exits 0 on success, 1 on a failure, and 2 on a usage error. Messages go to standard error.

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
| `selftest-request.json`, `selftest-report.json` | A self-test asked for by `apple-bridge test reminders`, `apple-bridge test notes` or `apple-bridge test music`, and its report. Mode 0600. |

The tool and the bridge write these files atomically. They refuse to overwrite `plugins.json`, `bridge.json`, `limits.json` or `journal.json` when they can't read it, so a hand-edited mistake is never lost, and a write that needs `limits.json` or `journal.json` is refused until it's fixed.

To use another folder, such as for tests, set `APPLE_BRIDGE_HOME` to its path.

## Change the Notes shortcut

The shortcut is built from Shortcuts' own actions by `scripts/build-notes-shortcut.py`, which writes two files to `App/Shortcuts/`: the unsigned shortcut, and a copy signed with `shortcuts sign --mode anyone`, which the app offers in **Add Notes Shortcut**. Change the shortcut only in the script, and give a changed shortcut a new name in both the script and `NotesShortcut.name`, so a bridge never runs a shortcut it wasn't built for. Then, on a Mac:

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
