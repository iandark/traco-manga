# Traçô: features and how each one is validated

What the app does, section by section, and how each feature is checked. The user's guide is the
[README](../README.md).

## How to read the "Validation" column

- **U:** automated test in Rust (`cargo test`), with the name of the module or of the test.
  It includes the tests that talk to a fake server that answers like the pinned Suwayomi.
- **E2E sNN:** scenario of the end-to-end test through the interface ([`linux/tests/e2e`](../linux/tests/e2e/README.md)).
  It opens the app in a virtual X display, operates the widgets by name, as Selenium does with a
  page, and checks what was stored in the real Suwayomi-Server.
- **P:** release tests of the packages ([`packaging/release-test`](../packaging/release-test/README.md)).
- **Inspection:** reviewed in the code, without an automated test.
- **Not exercised:** depends on the network, accounts or third-party services that the tests
  do not use.

This is about the Linux app. What the ones for [macOS](../macos/README.md) and [Windows](../windows/README.md) do
differently, and how they are tested, is in their own documents.

## 1. Startup and server

| Feature | Behavior | Validation |
|---|---|---|
| Managed server | On the first run, it downloads the tested Suwayomi-Server from GitHub (`linux/src/server.rs`), checks its size and SHA-256 and starts it only on `127.0.0.1:4567`, without WebUI, tray icon or browser. A jar cut short is downloaded again; an existing one is kept | U (`server`: size and digest, jar cut short, Java version), P (clean start of Suwayomi) |
| Start on demand | Opening a local file starts neither the server nor Java, and downloads nothing. The server starts once, on the first screen that needs it (at once when the app opens without a file), and stays until the app quits. Its scheduled tasks do not run before that | E2E s30 to s34, P (open-file) |
| Server already running | If the port already answers, that server is used and is not stopped on exit | E2E (all but s30 to s33 use an external server); that it goes on after the exit: E2E s34 |
| Remote server | `TRACO_SERVER=https://host`. `http://` only for the same computer, or with `TRACO_ALLOW_HTTP=1` | U (`server`), E2E (all but s30 to s33 use `TRACO_SERVER`) |
| Failure to start | "Could not start the server" screen, with the reason and the "Try again" button; local files still open | E2E s19, s33 |
| CEF without X11 | Without `DISPLAY`, the WebView of the extensions is turned off, because CEF would bring the server down | Inspection |
| Language | English, Portuguese and Spanish, from the system's language or `LANGUAGE`. `cargo test` fails if a translation is missing | U (`i18n`), E2E s19 (Portuguese) |
| Quit | `Ctrl+Q` closes the app, sends what is left of the progress (up to 5 s) and stops the server that it started | E2E s18 and P (`Ctrl+Q exits cleanly`): exit with code 0; E2E s31 and s32: its own server stops, also while starting; pending progress: Inspection |

## 2. Library

| Feature | Behavior | Validation |
|---|---|---|
| Cover grid | One card per manga, with the title and the number of unread chapters | E2E s01 |
| Tabs by category | "All", each category and "Uncategorized", with a count | E2E s04 (the tab appears); count: Inspection |
| Search | `Ctrl+F` or `/` filters by title | E2E s03 |
| Update | `F5`: looks for new chapters in every source; the progress appears in Updates | Inspection (s11 uses the button in Updates, not the key nor this screen) |
| Open a file | Open button (`Ctrl+O`, or `Ctrl+Shift+O` for a folder) | E2E s14, s15 |

## 3. Manga details

| Feature | Behavior | Validation |
|---|---|---|
| Cover, title, status and source | Shown at the top. The description has "Show more" and "Show less" | Inspection |
| Start or continue | "Start reading", or "Continue · Chapter N" after some reading | Inspection (the E2E test opens the chapters from the list) |
| Library | "Add to library" and "In library" (remove). When adding, it offers the choice of categories, if there are any | Inspection |
| Categories of the manga | Dialog with one checkbox per category | E2E s04 |
| Chapter list | Count and unread; "Unread only" filter; newest or oldest first | E2E s05 |
| Mark as read or unread | Button in the row; "Mark previous as read" in the context menu | E2E s05 (button); U (`progress`, queue and manual mark) |
| Download | Menu: next, next 5 or 10, all unread; "Delete download" in the context menu | E2E s12 (request and notice); the download itself is not exercised (see the limitations) |
| Refresh from the source and open in the browser | `F5` refreshes the chapters. "Open in browser" opens the page at the source | Inspection |
| Tracking | Dialog with the connected services; link the title, set status, chapters and score | E2E s16 (dialog without an account); linking not exercised |

## 4. Reader

| Feature | Behavior | Validation |
|---|---|---|
| Single page and double page | In double page, the cover and the wide pages stand alone. Right-to-left or left-to-right direction in the HUD | U (`reader`, layout of pairs up to 7 pages), E2E s07 (change of mode) |
| Webtoon | Continuous scroll. Only the pages near the screen are kept at full resolution. Only scrolling changes the current page: an image that arrives with another height, a new width or a change of mode keep the page | E2E s07 (change of mode), s20 (`Home` and `End`), s22 (the strip built again), s23 (chapter that fits on the screen), s24 (different heights, width and position slider), s25 (pending manual mark), s28 and s29 (new width near the end and late last image, without finishing by mistake); memory: Inspection |
| Mode by manga | Chosen from the genres (manhwa, manhua and webtoon scroll) and remembered for each manga | Inspection |
| Fit | `Z`: page, width, height or original size | E2E s07 |
| Navigation | Arrows, `H` `L` `A` `D`, `Space` `PgDn` `PgUp` `Backspace`, `Home` `End`, clicks on the sides | E2E s06, s07, s20 and s21 (Space, Backspace, Home, End, `]`, `[`); other keys: Inspection |
| Next and previous chapter | `]` `N` and `[` `P`, and by going past the end or the beginning | E2E s06, s07 (`]` and `[`), s21 (past the beginning); past the end: Inspection |
| Fullscreen and HUD | `F`, `F11` or double click; `Tab` or a click in the center shows the HUD | E2E s07 (F does not break the reader; see the limitations) |
| Progress | Stored on the server while reading. The last page finishes the chapter, also one of a single page. Opening, by itself, stores nothing, with two exceptions: an unread chapter whose last image already appears when it opens is finished, and a position that was still to be sent is sent again. A chapter already read opens on page 1 and keeps its position. Moving on resumes the next chapter where it stopped | U (`reader`, `progress`, fake server), E2E s06, s20 to s25, s28, s29 |
| Progress without a server | A position that was not confirmed is reported on closing ("Could not save the reading progress") and sent again on reopening; a manual mark takes precedence | U (`progress`, `reader`), E2E s08 |
| Trackers | Progress sent to the linked services after the server confirms it | U (`progress`); real services not exercised |

## 5. Local files

| Feature | Behavior | Validation |
|---|---|---|
| CBZ, CBR, CB7, CBT, ZIP, RAR, 7z and TAR | Read by libarchive, which detects the format from the content; images in a temporary folder that is deleted on closing | U (`book`), E2E s14, P (open-file) |
| Image formats | PNG, JPEG, WebP, TIFF and others that GdkPixbuf and glycin read | E2E s14 (PNG and TIFF), P (open-file-tiff) |
| PDF | Each page is rendered by hayro in a helper process with about 1 GiB and 20 s per page. A page over the limit shows an error and the reader goes on | U (`pdf`), E2E s15, P (open-pdf: CMYK, JPEG 2000, CCITT, decompression bombs) |
| Damaged PDF | Error message, without bringing the app down | E2E s15 (message, and another file opens afterwards), P (open-damaged-pdf) |
| Image folder and single image | Natural order of the names (2 before 10); an image opens its folder, starting from it | U (`book`), E2E s15 (order of the pages of the folder) |
| Remembered page | Last page of each file, in `~/.config/traco/config.json` | E2E s14, s19 |
| Without a server | A local file opens without starting the server, while it starts or when it is unavailable | E2E s19, s30, s31, s33, P (open-file-no-server); a file that arrives while another closes: E2E s35 |
| Command line and "Open with" | `traco file.cbz`; in the Flatpak, `--file-forwarding` | E2E s19, P |

## 6. Updates, history and downloads

| Feature | Behavior | Validation |
|---|---|---|
| Updates | New chapters grouped by day. The initial batch (fetched up to 5 min after the manga entered the library) does not count | E2E s11 (chapter fetched after the 5 min) |
| Check | The button or `F5` starts the library update and follows it to the end. A request accepted while another is followed is itself followed to the end, with its own count of failures | U (`updates`: full sequence of queries), E2E s11 (button; new chapter found), s27 (request accepted during the fifth failure); `F5` key: Inspection |
| History | Last chapter opened of each manga; a click goes on reading; the cover opens the manga | E2E s09 (the entry opens the reader); the page resumed and the click on the cover: Inspection |
| Remove from and clear the history | Only hides the entry; the progress stays on the server | E2E s09 (remove) |
| Download queue | Live progress, pause and resume, remove from the queue and clear | E2E s02 and s12 (screen); a queue in progress is not exercised |

## 7. Browse (online sources)

| Feature | Behavior | Validation |
|---|---|---|
| Sources | Installed sources by language; popular, latest and search, with infinite scroll | U (`api`: error messages of the sources, 18+ classification); E2E s17 (without sources) |
| Global search | Every source of the chosen languages, in parallel; 18+ filter and sorting | U (`search`: sorting, hidden 18+ sources not queried) |
| Extensions | Install, update and remove, with filters by name, language and 18+ | E2E s17 (the tab opens); the rest: Inspection |
| Repositories | Add and remove the index (`index.min.json` or `index.pb`) | Inspection |
| Icons of 18+ sources | Only requested when the group appears | Inspection |

Nothing in this section is exercised with real sources: it would depend on the network and on third-party sites.

## 8. Settings

| Feature | Behavior | Validation |
|---|---|---|
| Appearance | Light or dark style and color theme | Inspection |
| Update filters | Skip manga with unread chapters, not started or completed; automatic interval; covers and details. Stored on the server | U (`settings`), E2E s10 (manga with unread chapters); the other options: Inspection |
| Automatic downloads and CBZ | Download new chapters; save as CBZ. A change that is refused goes back to the server's value, even with another edit in between | U (`settings`: queue of changes and recovery), E2E s26 |
| Tracking | AniList, MyAnimeList, Kitsu, Shikimori, Bangumi and MangaUpdates. OAuth login in the browser, which returns through a temporary local port | U (`tracking`: only accepts the return of the current attempt; canceling ends the wait); real login not exercised |
| Backup | Creates a `.tachibk` (library, categories, progress, history and tracking) and restores backups of Mihon, Tachiyomi or Suwayomi, merging them | U (`api`, `settings`), E2E s13 (progress and library go back to the state of the backup) |
| Restore in an unknown state | Asks for confirmation while a previous restore has not finished or was not confirmed | U (`settings`) |
| About | Version, server version, data folder and version notes | U (`changelog`: notes of the current version, metainfo) |

## 9. Categories

| Feature | Behavior | Validation |
|---|---|---|
| Manage | Create, rename, reorder and delete. Deleting does not remove the manga from the library | E2E s04 (create and delete); rename and reorder: Inspection |
| Assign | From the manga's dialog | E2E s04 |

## 10. Packages

The deb, rpm, AppImage, Flatpak and tarball packages are installed, opened, upgraded and
removed on Ubuntu 26.04 and 24.04, Debian, Mint, Fedora, openSUSE and Arch by the release tests,
and the Snap on both releases of Ubuntu, with checks of integrity, leftovers and linters (P).

## Limitations of the validation

- Online sources, extensions, repositories, global search with results, real downloads and
  trackers depend on the network and on accounts: they are not exercised.
- The end-to-end test runs on X11 (Xvfb) without a window manager: fullscreen is not
  granted, and Wayland is not covered.
- The download that the test asks for is of a chapter of the local source, which Suwayomi accepts and
  discards (the chapter is already on disk).
- Late or refused answers of the server are only exercised in the interface in scenarios s25, s26,
  s27 and s29; the other orders are tested in Rust.
- Items marked "Inspection" have no automated test.
