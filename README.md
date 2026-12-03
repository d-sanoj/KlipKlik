<div align="center">

<img src="Resources/AppIcon.png" width="120" alt="KlipKlik" />

# KlipKlik

**A fast, keyboard-first clipboard manager that lives in the macOS menu bar.**

[![Platform](https://img.shields.io/badge/platform-macOS%2014%2B-black)](#install)
[![Swift](https://img.shields.io/badge/Swift-6.0-orange)](https://swift.org)
[![License](https://img.shields.io/badge/license-MIT-blue)](#license)

</div>

---

No Dock icon, no ⌘Tab entry. Double-tap ⌘ and a popup opens wherever your
pointer is — type to search, ↩ to paste.

## Features

- **Clipboard history** — text, rich text, links, colours, images, and files, with search and pinning.
- **Keyboard-first** — double-tap ⌘ to open, arrows to move, ↩ to paste, ⌘ 1…9 to grab the *n*th item.
- **Drag shelves** — pick up any file and the notch opens into a Copy / Move tray; park files there, select them like Finder, then drag them back out.
- **Strip formatting** — paste as plain text, with a one-off override while choosing.
- **Colour picker** — sample any pixel on screen, get `#RRGGBB` on the clipboard.
- **Screen text grab** — drag a box over anything readable and copy the *text*, indentation and blank lines intact.
- **Scrolling screenshots** — one tall picture of a whole web page, chat or document, copied or saved.
- **Clean links** — tracking parameters stripped from copied links, with a one-click restore.
- **⌘ X in Finder** — Windows-style cut and move for files; ⌘ V a copied picture into a folder to save it as a PNG.
- **Ports** — every program listening on a port, with the project, file, command and git branch behind it. [More below](#ports).
- **Homebrew** — outdated packages at a glance, updated from the menu bar.
- **Menu bar clock** — the time in any zone in the world, with its country's flag.
- **Ignored apps** — per-app opt-out; password managers are skipped automatically.
- **Pinned items persist** — kept encrypted on disk until you clear them; everything else is wiped on quit.
- **Light on memory** — items move to encrypted files five minutes after being copied, so a day of screenshots doesn't sit in RAM.

## Install

### Download

Grab the `.dmg` from the [latest release](https://github.com/d-sanoj/KlipKlik/releases/latest),
open it, and drag KlipKlik to Applications.

KlipKlik is ad-hoc signed rather than notarised, so macOS quarantines it on
download and refuses to launch it — usually claiming the app *"is damaged and
can't be opened"*. It is not damaged; that is Gatekeeper reacting to the absent
Developer ID. Clear the quarantine flag once:

```bash
xattr -dr com.apple.quarantine /Applications/KlipKlik.app
```

Then open it normally. It appears in the menu bar, not the Dock — a welcome
window on first launch says so, and offers the two permissions up front.

### Build from source

Requires macOS 14+ and the Xcode Command Line Tools — Xcode itself is not needed.

```bash
git clone https://github.com/d-sanoj/KlipKlik.git
cd KlipKlik
./Scripts/build_app.sh release
```

The result is `build/KlipKlik.app`. A locally built app is not quarantined, so
it launches without the `xattr` step.

### Uninstall

**Settings ▸ History & Data ▸ Uninstall KlipKlik…** revokes both permissions, removes
the login item, and deletes every stored setting, then offers to move the app to
the Trash. Dragging the app to the Trash on its own leaves the privacy grants
behind, and macOS matches those by bundle identifier — so a later reinstall
inherits them.

### Tinkering

| | |
| --- | --- |
| `./Scripts/build_app.sh` | Debug build, faster to compile |
| `./Scripts/make_dmg.sh` | Package a disk image |
| `./Scripts/make_icon.sh` | Rebuild the icon after editing `Resources/AppIcon.png` |
| `./Scripts/make_signing_cert.sh` | Once per Mac: a local signing certificate, so permissions survive rebuilds |
| `./Scripts/test.sh` | Run the unit tests |
| `KLIPKLIK_ICON_RADIUS=0.12` | Tighter icon corners (default `0.18`) |
| `KLIPKLIK_SIGN_IDENTITY="…"` | Sign with a real identity so permissions survive rebuilds |
| `KLIPKLIK_DEBUG=1` | Log every clipboard capture to stderr |

Ad-hoc signatures change on every rebuild, and macOS ties Accessibility and
Screen Recording to the signature — so those grants lapse each time you build
unless you set a signing identity.

## Drag shelves

Start dragging any file and the camera notch itself expands into a black tray,
split **Copy** on the left and **Move** on the right. Let go and it becomes a
shelf — a floating window that stays above everything and follows you across
spaces. Fill it from anywhere — Finder, a web page, Mail — then drag the
contents back out where you actually want them.

The target is the notch every time, not wherever the pointer happened to be. A
fixed target can be learned, and it sits against the top of the screen, so
you can throw the pointer at it rather than aim. On a Mac with no notch — an
external display, a Mac mini — the same tray appears in the same place, centred
under the menu bar.

**Copy** (left) parks a reference. The original stays on disk, always. Shelving
a 4 GB video costs a string and no extra bytes.

**Move** (right) also parks a reference — Finder is not asked to delete
anything on the way in. The cut completes only when you drag that file *out* of
the Move shelf. Closing the shelf, emptying it, or clicking × leaves the
original where it was.

Only content with no file behind it — an image dragged out of a browser, a text
selection, a promised file from Photos or Mail — is written to disk, because
there is nothing else to point at. A dragged link becomes a `.webloc`, as it
would on the Desktop.

The shelf sizes itself to the files: one row for 1–4, two for 5–8, three for
9 or more, then it scrolls. Hovering shows the action buttons without resizing
the window. Removing the last file closes the shelf.

| | |
| --- | --- |
| Drop on Copy (left half) | New Copy shelf, opening out of the notch |
| Drop on Move (right half) | New Move shelf; originals stay until dragged out |
| `⌥ ⌘ S` | New empty Copy shelf |
| Click a file | Select it |
| ⌘-click / Shift-click | Toggle / range, as in Finder |
| Drag across files or empty space | Paint-select / rubber-band |
| Click empty space, or `esc` | Deselect |
| `⌘ A` | Select all files on that shelf |
| Drag selected files out | They leave together |
| Click × on a file | Remove it from the shelf (does not trash the original) |
| Double-click | Open |
| Right-click | Open With, Reveal, Copy, Copy Path, Remove |
| Double-click the title | Rename |
| Hover the shelf | Actions fade in — move to the front Finder window, copy, Quick Look, reveal, zip, share |

**Move to the front Finder window** is the ⌘X trick from cut-and-move: the files
go on the pasteboard and Finder is sent ⌥⌘V, so Finder's own conflict handling,
progress sheet, and undo do the work. It is the one part of the shelf that needs
Accessibility. Everything else — including the drop target appearing on a drag —
needs no permission at all.

Shelves are **not** kept after quitting unless you turn that on in
**Settings ▸ Shelf**. The reason is in the next section.

## Ports

**Menu bar ▸ Ports** and **Settings ▸ Ports** list every program of yours that
is listening for connections. You see what is behind each port, not just a
process name:

| | |
| --- | --- |
| **Project** | Found by walking up from the file being run to its `package.json`, `pyproject.toml`, `Cargo.toml`, `go.mod`, `Gemfile`… and named the way that file names it |
| **File** | The script or module actually running — `app/main.py` for `uvicorn app.main:app`, `src/index.js` for `nodemon src/index.js`, `manage.py runserver` for Django |
| **Framework** | Uvicorn, Gunicorn, Flask, Django, Streamlit, Vite, Next.js, Angular, Rails, Spring Boot, PostgreSQL, Redis, Ollama and many more |
| **Git branch** | Read from `.git/HEAD`, worktrees included |
| **Command** | The full command line, copyable, and the working folder |
| **Environment** | The Python virtualenv or conda env in use, and `NODE_ENV` / `RAILS_ENV` / Django settings |
| **Started from** | The app and shell it was launched in — *iTerm2 › zsh › npm* — and when |
| **Docker** | For ports Docker, OrbStack or Colima forward: the container, its image, and the Compose project folder |
| **Usage** | Memory and CPU time, workers sharing the socket, and whether it is reachable from the network or only this Mac |

From a row you can open it in the browser, reveal or open the project (Finder,
Terminal or your editor), copy the command, or stop it. Gunicorn and Uvicorn
workers are folded into their parent, so stopping the server stops them too.

To stop several at once, tick them in the menu bar list and choose **Stop N
Ports…**, or select them in Settings (⌘-click, ⇧-click) and press ⌘⌫. Each port
is stopped the way that keeps it stopped:

- a `brew services` job (Ollama, PostgreSQL, Redis…) with `brew services stop`, since
  launchd would restart it the moment it is killed;
- another background job of yours with `launchctl bootout`;
- a server an app runs, by quitting that app;
- anything else with a normal quit, then Force Quit if it does not exit.

A second later the ports are checked again, and any that something started
again is reported, not shown as stopped.

Sockets are read straight from the kernel through `libproc` rather than by
running `lsof`, so a scan takes about a millisecond and the page keeps itself
current every few seconds while it is open. Only the environment variables
listed above are ever read; the rest of a process's environment, where API keys
live, is skipped.

## Storage and privacy

Clipboard content is held in memory for five minutes after being copied, then
written to an **AES-GCM encrypted** file and dropped from RAM — an image can be
several megabytes, and holding every one resident is what this avoids. Metadata
stays in memory, so the list still renders and searches without touching disk.

Two tiers, with deliberately different lifetimes:

| | Where | Lifetime |
| --- | --- | --- |
| **Pinned** | `Application Support/KlipKlik` | Until you clear them — survives quit and reboot |
| **Everything else** | `Caches/KlipKlik` | Deleted on quit and at the daily purge |

The key is a `0600` file, deliberately not the Keychain: the Keychain gates
access on the code signature, and an ad-hoc signature changes with every build,
so macOS would fall back to asking for your login password — once per access.
Both directories are excluded from Time Machine and Spotlight, and uninstalling
shreds the key, which makes anything missed permanently unreadable.

Honestly scoped: this makes the blobs useless in a backup, in a copied folder,
or to anything grepping the disk for readable text. It does not protect against
a process already running as your user, which can read the key as easily as the
app can. Only a signed build with a real Keychain entitlement would.

Shelves are the one exception to the encryption rule, and it is worth being
plain about why. A shelf's *structure* — names, tints, positions, and the paths
of referenced files — is sealed like everything else. Its **staged bytes are
not**: dragging an item off a shelf hands another application a real `file://`
URL, and a sealed blob is not a file any other app can open. Decrypting to a
temporary file at drag time would put the same plaintext on the same disk a
moment later and buy nothing.

So staged content is as private as the folder it sits in, which is why shelves
do not survive quitting by default, and why anything dragged in from Finder is
referenced rather than copied — the case that would stage bytes is the
uncommon one.

**Settings ▸ History & Data** shows all four figures — memory, cache, archive, and
bytes staged for shelves — and clears each independently.

## Shortcuts

| | |
| --- | --- |
| `⌘ ⌘` | Open / close the popup |
| `⇧ ⌘ C` | Same, without needing Accessibility |
| `↑` `↓` | Move through history |
| `↩` | Paste the selected item |
| `⌥ ⇧ ↩` | Invert "Strip Format" for one paste |
| `⌘ 1…9` | Paste the *n*th item |
| `⌥ P` | Pin / unpin |
| `⌥ S` | Put the selected item's files on a shelf |
| `⌥ ⌘ S` | New shelf |
| `⇧ ⌥ ⌘ S` | In Finder: put the selected files on a shelf |
| `⌘ A` | Select all files on the focused shelf |
| `⌘ ⌫` | Delete item |
| `⌥ ⌘ ⌫` | Clear history (keeps pinned) |
| `⌘ ,` | Settings |
| `esc` | Close popup, or deselect on a shelf |

## Permissions

| Feature | Needs |
| --- | --- |
| History, search, pinning, the popup | — |
| `⇧ ⌘ C` | — |
| Double-tap ⌘, auto-paste, ⌘ X cut-and-move | Accessibility |
| Shelf "Move to Front Finder Window" | Accessibility |
| Pasting a picture into Finder as a file | Accessibility |
| Shelves, the drop target, drag in and out | — |
| Screen text grab, scrolling screenshots | Screen Recording |
| Ports, Homebrew | — |

Grant them in **System Settings ▸ Privacy & Security**.

**Settings ▸ Shortcuts** shows both permissions with a live status dot, and gives
each one its own **Open Settings…** and **Reset permission** button.

> **Note**
> Without a Developer ID certificate the app is ad-hoc signed, and macOS ties
> permissions to the code signature — which changes on every rebuild, silently
> invalidating the grant. The entry in System Settings still looks enabled but
> no longer matches, and toggling it off and on will not fix it; only a reset
> will. Run `./Scripts/make_signing_cert.sh` once to create a local signing
> certificate — `build_app.sh` then signs every build with it, so grants
> survive rebuilds — or set `KLIPKLIK_SIGN_IDENTITY` to a real signing
> identity. Screen Recording additionally needs a relaunch to take effect.
>
> Every build is signed with the hardened runtime and
> `Resources/KlipKlik.entitlements`, as notarization requires. The one
> entitlement lets KlipKlik send Apple Events to Finder.

## Development

```
Sources/KlipKlik/
  AppDelegate.swift    Menu bar item, clock, status menu
  Core/                Clipboard monitor, history, capture tools, settings
  Core/Shelf/          Drag detection, shelf model, storage, file actions
  Core/Ports/          Socket scan, process inspection, project and Docker lookup
  Core/Extras/         Finder keys, link cleaning, scrolling capture, Homebrew
  UI/                  Popup, preferences, theme
  UI/Shelf/            Shelf windows, drop target, tiles, drag source
  UI/Tools/            Ports and Homebrew pages
  Models/              Clipboard item capture and classification
Scripts/
  build_app.sh         Compile and assemble the .app
  make_icon.sh         Resources/AppIcon.png -> AppIcon.icns
```

Built with SwiftPM and SwiftUI over a non-activating `NSPanel`, rendered on
macOS 26 Liquid Glass with a graceful fallback to `NSVisualEffectView`.

Contributions welcome — open an issue or a pull request.

## License

[MIT](LICENSE) © Sanoj Doddapaneni
