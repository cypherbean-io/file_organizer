# File Organizer

An interactive, offline tool for reviewing and organizing the files in a
directory. For each file it shows detailed information, then lets you
open/view it, rename it, copy or move it to another directory, move it to the
Trash, or delete it for good.

There are two interfaces over the same core: a terminal one that walks the
files one at a time, and a **graphical one** that runs in your browser.

Written in pure Ruby (3.0+) with **zero gem dependencies** — everything,
including the photo (EXIF) and audio (ID3, FLAC, Vorbis, …) metadata parsers
and the web server behind the graphical interface, uses only the standard
library. The program never touches the network.

New to it? The [User Guide](docs/USER_GUIDE.md) covers installation and
walks through both interfaces step by step.

## Usage

```sh
ruby bin/file_organizer [options] [DIRECTORY]        # terminal
ruby bin/file_organizer --gui [options] [DIRECTORY]  # browser
```

In the terminal you are prompted for a directory if `DIRECTORY` is omitted;
the graphical interface starts in the current directory and lets you change
folders from the page.

| Option | Description |
| --- | --- |
| `-m`, `--mode MODE` | `general` (default), `photo`, or `audio` |
| `--read-only` | Inspect only: rename, copy, move, delete (to the Trash or for good) and open are all disabled |
| `--dry-run` | Prompt as usual, but report what each action *would* do and change nothing |
| `-g`, `--gui` | Open the graphical interface in your browser |
| `-p`, `--port PORT` | GUI port (default: an unused port chosen by the OS) |
| `--[no-]browser` | GUI: launch the browser automatically (default: yes) |
| `-h`, `--help` | Show help |
| `--version` | Show version |

### Modes

- **general** — cycles through every file of any type and shows general
  file information.
- **photo** — cycles through image files only (detected by content, not
  extension) and additionally shows photo metadata: dimensions, megapixels,
  color format, and EXIF data (camera make/model, timestamps, exposure,
  aperture, ISO, focal length, orientation, and GPS location when present).
  Supports JPEG, PNG, GIF, BMP, TIFF, WebP, SVG, and HEIC (detection only).
- **audio** — cycles through audio files only and additionally shows audio
  metadata: codec, duration, bitrate, sample rate, channels, bit depth, and
  tags (title, artist, album, year, genre, track, embedded artwork).
  Supports MP3 (ID3v1/v2.2/v2.3/v2.4), WAV, FLAC, Ogg Vorbis, Opus, M4A,
  and AIFF.

### Per-file actions

| Key | Action | Confirmation |
| --- | --- | --- |
| `o` | Open with the system default application | typed `yes` if the extension disagrees with the content |
| `v` | Preview in the terminal (text-based files) | — |
| `r` | Rename (same directory) | `y/N`, defaulting to no |
| `c` | Copy to another directory, creating it if needed | `y/N`; typed `yes` to overwrite |
| `m` | Move to another directory, creating it if needed | `y/N`; typed `yes` to overwrite |
| `d` | Move to the Trash (Recycle Bin on Windows) | `y/N`, defaulting to no |
| `p` | Delete permanently | typed `yes` |
| `h` | Show SHA-256 checksum | — |
| `n` / Enter | Next file | — |
| `q` | Quit | — |

A destination that is not a full path (`/…`, `~/…`, or `C:\…` on Windows) is
taken from the directory being reviewed: `Taxes` is a folder inside it,
wherever the program was started from. The last six destinations are offered again until the program
stops: by number in the terminal, as buttons in the page. They are kept in
memory only, and a picked one is confirmed like any other.

Each key is matched in full: `d` and `delete` do the same, but a word that
merely starts with an action letter (`done`, `move it later`) is rejected as
unrecognized rather than being run.

## Graphical interface

`--gui` starts a small web server on the loopback interface and opens the
page in your browser. The terminal prints the address, which carries a
one-time key for the session:

```
── File Organizer 1.0.0 — graphical interface ──────────────────────────
  Folder:                /home/you/Downloads
  Address:               http://127.0.0.1:53017/?t=…
```

Press Ctrl-C in the terminal, or use Quit in the page, to stop.

The page shows the whole folder at once:

- **Browse** — the file list with a type icon, detected type and size for
  every entry; filter by name, filter by category (Images, Audio, Video,
  Documents, Archives, Executables, Text, Data, Links…), and sort by name,
  size, modification time or type.
- **Preview** — images are shown (click to zoom), audio and video get a
  player, text-based files get a numbered preview. Anything else shows why
  it has no preview.
- **Inspect** — the same file information the terminal shows, plus the photo
  or audio metadata for images and audio, and SHA-256 on request.
- **Act** — open, rename, copy, move, move to the Trash and delete, with the same rules and
  confirmations as the terminal interface.
- **Select several files** — tick their boxes, in the list or in the gallery,
  to copy or move them to one folder, or to move them to the Trash, together.
  Shift-click takes a range, and “Select all shown” (`a`) follows the filter
  and the category. Files whose name is already taken there are skipped and
  named, never overwritten, and so are files that have no Trash.
- **Find duplicates** — lists the files of the folder that have the same
  content, whatever they are called, in groups. “Select extra copies” (`a`)
  selects all but the oldest of each group, to be moved out of the way
  together. Only files that share their size with another are read, and it can
  be stopped at any time and taken up again.
- **Gallery view** — thumbnails of the whole folder, which makes sorting
  through a directory of images much quicker.
- **Navigate** — the path is a row of breadcrumbs; “Open folder…” takes a
  path and offers the parent and subfolders as one-click choices.
- **Keyboard** — `↑`/`↓` or `j`/`k` to move, `o` `r` `c` `m` `d` `h` for the
  actions, `x` to select the file and `a` every file shown, `/` to filter, `g` for gallery, `R` to reload, `T` for the theme,
  `?` for the list. Dark and light themes follow the system and can be
  toggled.

The page lists at most 5,000 entries of a folder — once there are more, it
says so, and which 5,000 follows the order the filesystem returns them in
(the terminal has no such cap). A file's content, and its checksum, are
examined once and remembered until the file changes, so refreshing a large
folder stays quick. After a rename, move or delete the page updates that one
entry; changes made by other programs appear when you reload (`R`) or open a
folder.

Images are sent to the browser at full size — there is no image processing
in the standard library to make thumbnails with — so a folder of very large
photos takes a moment to fill the gallery.

## Information displayed for every file

Name, location, content-detected type, extension (with a warning when it
does not match the detected content), size, permissions, owner/group,
created/modified/accessed times, hidden/executable/symlink status.

## Safeguards against accidental changes

- **Nothing is modified without being confirmed first.** Renaming, copying
  and moving, to the Trash too, take a `y/N` answer that defaults to *no* —
  Enter, a stray word, or end-of-input all decline. Deleting for good and
  overwriting take the full word `yes` and nothing else.
- **Deleting means the Trash, and the Trash never means deleting.** `d` moves
  a file to the Trash of the system, from where it can be taken out again. If
  there is none for it — on most network folders and some USB sticks, or
  because the file is too big for the Recycle Bin — the file stays where it is
  and the program says so. Deleting it for good is then offered as a question
  of its own, which takes the word `yes`. A file only counts as moved once it
  is gone from its folder.
- **Menu keys are matched in full.** Typing anything that is not exactly an
  action key is refused, so a word that happens to begin with `d`, `m` or
  `r` cannot start a delete, a move or a rename.
- **`--read-only`** disables rename, copy, move, the Trash, delete *and* open (handing
  a file to another application is a way to have it modified), leaving
  inspection, preview and checksums. Nothing in the directory can change.
- **`--dry-run`** prompts exactly as a real session does and reports the
  operation it would have performed, without touching the filesystem.
- **Nothing is overwritten silently.** An existing file at the destination
  has to be confirmed by name; an existing *symbolic link* or *directory* at
  that name is refused outright rather than confirmed.
- **Several files at once are several single ones.** The GUI sends each
  selected file as a request of its own, so every one of them passes the same
  checks as if it had been moved, copied or put into the Trash alone. The files
  are listed before it starts. It never sends the confirmation to overwrite or
  to delete for good with them: a file whose name is taken, or that has no
  Trash, stays where it is and is named afterwards. Agreeing to new folders
  holds until the first file is there; if they are missing again after that,
  you are asked again. Opening, renaming, checksums and deleting for good are
  refused while files are selected, so that none of them can apply to a file
  you did not mean.
- **Duplicates are only pointed out.** Files count as duplicates when their
  SHA-256 checksums are the same, never by name, date or size alone. Looking
  for them changes no file, and works in read-only mode. Which file of a group
  to keep is only a suggestion: the oldest, and of the same age the one with
  the shortest name. In the list of duplicates, the key and the button that
  select every file leave that one out. When a file was selected while another
  copy was not, the program looks for that other copy right before it moves the
  file, to a folder or to the Trash, and compares the two byte by byte: should
  the copy be gone, changed or on its way elsewhere itself by then, the file is
  not moved and the batch ends. If the file has to wait after that, because
  another tab is moving one to the Trash, the size and the dates of both are
  looked at once more when it is its turn. The page also unselects such files on every
  reload and every search, and says which. Selecting every copy by hand remains
  possible. What the page shows in between goes by the size and the dates of
  the files; a program that writes to a file without either changing goes
  unnoticed there until the next search, but not when a file is moved. Every
  search reads the files anew, unless it goes on from one that was stopped.
  Links, empty files and further names of the same file (hard links) are left
  out, as removing them would free nothing.
- **Renames cannot clobber.** The new name is staked out with `link(2)`,
  which fails if the name is taken, before the old one is dropped — so a
  file that appears between the check and the rename is not destroyed. A
  case-only rename on a case-insensitive filesystem is recognized as a
  rename rather than reported as a collision.
- **Folders are only created when agreed to.** A destination that does not
  exist is reported first, and every folder that would have to be created for
  it is named in the `y/N` question, so a mistyped path does not become a tree
  of folders. The answer covers those folders and no others: if more of them
  are missing by then — a disk was unmounted, say — nothing is created. If the
  copy or move then fails or is interrupted, the folders created for it are
  removed again — with `rmdir(2)`, which only ever removes an empty one.
- **A failed rename or move is undone.** If the old name cannot be dropped —
  in a folder you may not remove files from, say — the new one is taken
  back, so the file is not left with two names. If even that fails, or if a
  move to another disk has made its copy but cannot remove the original, the
  message says that both are there. Such a move writes the copy through to
  the disk — and any folder created for it — before the original is removed,
  so a power cut cannot take both.
- **Details are read again before they are relied on.** The terminal
  interface looks at a file afresh when it comes up and before every action,
  so one that was replaced meanwhile — by a symbolic link, say — is treated
  as what it is now, and one that is gone is skipped.
- **System and home directories take an explicit `yes`** before their
  contents are offered up for renaming or deletion — under any drive letter
  on Windows, and however the name is capitalized.
- **Existing subdirectories are never touched** — only regular files and
  symlinks in the directory itself are listed. Nothing in a subdirectory
  changes unless you name it as the destination of a copy or move.

## Security design

- **Fully offline** — no network code exists anywhere in the program.
- **Content-based type detection** — file types are identified by magic
  bytes, and a warning is shown when the extension disagrees (a common
  disguise for malicious files).
- **No shell interpolation** — opening a file uses an argument vector
  (`system("open", path)`), so file names containing shell metacharacters
  cannot inject commands. On Windows, where `cmd.exe` re-parses its command
  line, a path containing characters it treats as syntax is refused rather
  than quoted and hoped for.
- **The Trash is the system's own** — on Linux it is written to directly,
  by the [rules the desktops share](https://specifications.freedesktop.org/trash/latest/):
  a file only ever gets renamed into a Trash on its own disk, never copied,
  and on other disks than your own a Trash that is a link or belongs to some
  other user is not used. macOS and Windows are asked through a program
  that comes with them (`osascript`, `powershell.exe`), started by its full
  path so that nothing else of that name is run. The file's path is handed
  over on standard input, as data; the command is always the same.
- **Windows is not trusted to recycle** — it deletes a file for good, without a
  word, when the Recycle Bin cannot take it, and deletes the oldest ones in
  there when it holds too much. So the program looks beforehand how much the
  Recycle Bin of the disk holds and how much it may, as set by you or laid down
  by an administrator. A file only goes if there is known to be room for it, and
  only one at a time, whichever tab it comes from. What another program puts in
  there within the same few seconds can go unnoticed; then Windows may still
  delete the oldest ones. Windows is made to say, too, whether the file would be
  recycled, and stopped if not. And since it says so of files that it then
  deletes, the file has a second name in its folder (`.file_organizer-….keep`, a
  hard link) until it has been seen in the Recycle Bin; if Windows deleted it,
  it gets its old name back. (Some disks, such as exFAT ones, know no second
  names. There, only the look beforehand protects the file.) The second name is
  only touched once PowerShell has reported to be done with this very file. That
  holds when the program is stopped in the middle, too: PowerShell is stopped
  first, and unless it is certain to have ended the second name stays. Starting
  PowerShell takes far longer than moving a file, so it then waits for more
  files. It is ended after half a minute without any, when the settings of the
  Recycle Bin change, and when the program ends.
- **No file is mistaken for its neighbour** — Windows drops a dot or a space at
  the end of a name, so that whatever is asked for a file called `notes.txt.`
  would happen to `notes.txt`. Such a file is not listed there, and it is not
  renamed, copied, moved or deleted.
- **Terminal escape protection** — file names, metadata tags, text
  previews, and system error messages (which quote the path) are sanitized
  before display. Control characters (including ESC),
  Unicode format characters (including the bidirectional overrides that turn
  `invoice<RLO>gnp.exe` into an innocent-looking `invoice.png`), and the
  Unicode line and paragraph separators are all replaced with visible
  escapes.
- **Path traversal protection** — new names for renames must be a single
  path component (no `/`, `\`, `..`, or control characters); destination
  directories are expanded and validated before use, and a new folder has to
  have a name that would be allowed for a file.
- **Executables and launchers are never opened** — the open action is
  disabled for executable content, for files with the executable bit set,
  and for extensions the desktop treats as "run this" (`.desktop`, `.lnk`,
  `.exe`, `.vbs`, …) whatever their bytes look like. Scripts (`.py`, `.sh`,
  …) are among them on every system, because whether opening one shows it or
  runs it differs from one to the next. Opening a file whose
  extension disagrees with its content takes an explicit `yes`, because the
  system picks the application from the extension.
- **Symlinks are never followed.** They are inspected with `lstat`, clearly
  labeled, and deleting one removes only the link. The one link that is
  followed is one you name yourself as (part of) a destination folder; one that
  leads nowhere is refused, and so is one that turns up where a new folder was
  to go. Every read is made with
  `O_NOFOLLOW`, and every write is either an `O_NOFOLLOW` open or a
  `rename(2)` — so a link cannot redirect a read or a write to a file
  outside the directory in play. Windows has no `O_NOFOLLOW`: there, a file
  that was opened for reading is compared with the entry at its path, and
  refused before anything is read if that entry is a link or another file.
- **Bounded, defensive parsing** — the metadata parsers read only capped
  header/metadata segments (never whole files), bounds-check every offset,
  and treat corrupt data as "no metadata" rather than crashing. The work is
  capped per file as well as per read: at most 1,000 segments, chunks or
  blocks are looked at, the hunt for markers in a corrupt file has one
  budget, and each EXIF directory and tag is decoded once — so a small
  crafted file cannot keep the program busy. File content is never
  evaluated or executed.

## Tests

```sh
ruby tests/all.rb
```

Uses minitest from the standard library; no gems to install. The suite
covers display sanitizing, every confirmation path, the refusal to write
through a symlink, menu parsing, type detection, and the metadata parsers'
behaviour on truncated and pathological files. GitHub runs it on Linux, macOS
and Windows for every pull request, together with `tests/system/`: checks that
change settings or mount disks, and so refuse to run anywhere else.

On macOS and Windows the suite uses the real Trash. It takes out again what it
put there.

### The graphical interface

The GUI is a page served to your own browser, so it comes with its own set
of rules:

- **Loopback only** — the server binds `127.0.0.1`. It is not reachable from
  the network, and there is still no outbound network code anywhere.
- **A one-time key** — every page and API request must carry the key printed
  in the terminal, so another program on the machine cannot drive the
  interface. It is new on every run and lives only in memory. The browser is
  never handed the address on its command line, which every user on the
  machine can read: it is handed a private page that redirects to it.
- **Host and Origin checks** — requests must name our own loopback address
  (which defeats DNS rebinding), and anything the browser labels as
  cross-origin or cross-site, reads included, is refused even if it has the
  key. The one exception is the page itself, which the browser reaches from
  the launch page; it holds no information about your files.
- **A page that can load nothing** — the Content-Security-Policy allows no
  script, style, image, font or connection other than the ones this program
  serves; the page cannot be framed and cannot submit a form anywhere.
- **Files addressed by opaque id, never by path** — an id decodes to a
  single file name inside the folder being reviewed, so a crafted request
  cannot reach anywhere else. An id also names the folder it was handed out
  for: once another tab has moved the program to a different folder, a page
  still showing the old one cannot act on a same-named file in the new one.
  (Ids also let names that are not valid UTF-8 survive the round trip.)
- **Only media is ever served to the page** — image, audio and video bytes,
  for formats detected by content and streamed in bounded ranges. SVG and
  PDF are deliberately not rendered in the page, so nothing that could carry
  script is ever handed to the browser as a document; text files go through
  the same sanitized preview the terminal uses.
- **Names and metadata are inserted as text, never as markup** — a file
  cannot inject anything into the page, just as it cannot inject terminal
  escape sequences into the terminal.
- **The same confirmations** — deleting for good, overwriting, opening a file
  whose extension disagrees with its content, and switching to a system or home
  folder each require typing `yes`, exactly as in the terminal, and creating
  a folder or moving a file to the Trash takes a click in a dialog that starts
  on Cancel. No request to move a file to the Trash can delete it. The server
  checks it too: a request without it is refused, whatever the page does.
- **The same modes** — `--read-only` and `--dry-run` work with `--gui`. In
  read-only mode the server refuses every request that would rename, copy,
  move, trash, delete or open a file, whatever the page sends; in a dry run each
  action reports what it would have done and changes nothing.
- **The same file operations** — the GUI calls the very `Operations` the
  terminal does, so it inherits every rule above: no write through a
  symlink, no silent overwrite, no launching of executables or launchers.
- **Bounded requests** — request lines, headers, bodies and connection
  lifetimes are all capped, and a single event loop hands sockets to workers
  only when a request is actually arriving on them.
- **Launchers are not waited for** — the browser, and any application a file
  is opened with, is started in a process group of its own and given two
  seconds to report a failure. One that is still running by then counts as
  opened: it neither holds up the page nor is stopped by Ctrl-C in the
  terminal.

## Project layout

```
bin/file_organizer                     Executable entry point
lib/file_organizer.rb                  Loader
lib/file_organizer/cli.rb              Interactive loop, option parsing
lib/file_organizer/console.rb          Safe terminal I/O
lib/file_organizer/safe_file.rb        Reads that never follow a symlink
lib/file_organizer/type_detector.rb    Magic-byte type detection
lib/file_organizer/file_info.rb        Filesystem metadata
lib/file_organizer/directory.rb        Listing and validating directories
lib/file_organizer/viewer.rb           Open / preview
lib/file_organizer/operations.rb       Validated rename / copy / move / trash / delete
lib/file_organizer/trash.rb            Moving a file to the Trash of the system
lib/file_organizer/trash/freedesktop.rb      Linux: the Trash that desktops share
lib/file_organizer/trash/mac.rb              macOS: through osascript
lib/file_organizer/trash/windows.rb          Windows: through PowerShell and windows.ps1
lib/file_organizer/trash/system_program.rb   Asking a program of the system
lib/file_organizer/trash/lasting_program.rb  Asking one that stays for more questions
lib/file_organizer/trash/standby.rb          Keeping such a program for a while
lib/file_organizer/recent_folders.rb   The last copy and move destinations
lib/file_organizer/actions.rb          The prompts and confirmations around them
lib/file_organizer/metadata/binary.rb        Bounds-checked binary readers
lib/file_organizer/metadata/exif_parser.rb   Pure-Ruby TIFF/EXIF parser
lib/file_organizer/metadata/photo.rb         Image metadata
lib/file_organizer/metadata/audio.rb         Audio metadata
lib/file_organizer/gui.rb              GUI entry point, opaque file ids
lib/file_organizer/gui/server.rb       Loopback HTTP server (event loop)
lib/file_organizer/gui/connection.rb   Bounded HTTP request parsing
lib/file_organizer/gui/request.rb      One parsed request
lib/file_organizer/gui/response.rb     One response (in-memory or streamed)
lib/file_organizer/gui/app.rb          Routing, guards, request handling
lib/file_organizer/gui/session.rb      Which folder is being reviewed, and how
lib/file_organizer/gui/presenter.rb    Files and metadata as plain data
lib/file_organizer/gui/web/            The page: index.html, app.css, app.js
tests/                                 Test suite (ruby tests/all.rb)
```

Both interfaces share the core: `Operations` performs every filesystem
change, `Directory` lists folders, `FileInfo` and `TypeDetector` describe
files, `Metadata::*` parses them. The GUI adds a server and a page; it does
not add a second implementation of anything that touches your files.
