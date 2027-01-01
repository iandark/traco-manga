# Changelog

All notable changes to Traçô are documented in this file. It is embedded in the app and shown
when clicking the version, in Settings → About. When preparing a release, rename the
"Unreleased" section to the new version.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- Linux: the source code of the app is now in the `linux` folder. To install it from source, run `linux/install.sh` instead of `./install.sh`. Nothing changes in the packages.

### Fixed

- macOS: the included server is no longer started twice when the app opens in a section that needs it, which could show that it had stopped.
- macOS: the password of a server is no longer kept in the settings, and sent, when the address or the user is changed to another one.
- macOS: a password that the Keychain refuses, or takes long to give, no longer deletes the one that was saved.
- macOS: a restore is no longer followed in another server when the server is changed meanwhile, nor confused with a later one.
- macOS: a slow tracker no longer delays saving the reading progress.
- macOS: pages already loaded no longer look stretched when changing to the webtoon mode.
- macOS: two fast clicks on "Add to library", or refreshing and downloading at the same time, no longer show the opposite of what the server has.
- macOS: chapters marked as read, or downloads deleted, while the manga is refreshed no longer go back to how they were.
- macOS: what is removed from the history no longer comes back when the list was loading.
- macOS: an image larger than 64 MB is refused before it is all downloaded, and not asked for again.

## [1.1.0] - 2026-12-30

### Added

- Windows: native app for Windows 10 and 11, made with WinUI 3, with the functions and the look of the Linux one: local files, and the library, sources, extensions, updates, history, downloads, trackers and backup. Java comes with it. It is not among the downloads yet: for now, it has to be built from its source.

### Changed

- macOS: the app now looks like the Linux one, still in SwiftUI and AppKit: sidebar with the settings in it, headers, covers with the title over them, lists in boxes, and reader bars over the page that hide by themselves.
- macOS: the themes color the whole window, dialogs included, and are changed at once in Settings → Appearance. The style starts as dark, as in Linux, until another one is chosen.
- macOS: covers are kept at the size in which they are shown, which takes about half the memory.

### Fixed

- macOS: opening a file from the Finder no longer starts Suwayomi-Server when the last section used was one that needs it. As on Linux, it starts only when the reader is closed.

## [1.0.0] - 2026-12-29

Initial public release of Traçô, a native manga reader for Linux, made with GTK 4 and libadwaita, and for macOS, made with SwiftUI and AppKit.

### Added

- Library with a cover grid, categories, search and the number of unread chapters.
- Manga details with description, genres and chapter list, which can be filtered, sorted, marked as read and downloaded.
- Reader with single page, double page (right to left or left to right) and webtoon modes, remembered for each manga.
- Page fit as in YACReader and MComix: page, width, height or original size (Z key).
- Reading progress saved as you read. A position that the server has not confirmed is kept and sent again when the chapter is reopened.
- Updates grouped by day, reading history and a download queue that can be paused and resumed.
- Extensions, through Suwayomi-Server, which Traçô downloads, checks, starts and stops by itself. A remote server also works, with `TRACO_SERVER`.
- Browse sources by language, with popular, latest and search, and manage extensions and their repositories.
- Global search in all sources at once, with sorting, an 18+ filter and the reason for each source that fails.
- CBZ, CBR, CB7, CBT, ZIP, RAR, 7z, TAR, PDF, image folders and single images, opened from the app, the file manager or the command line, without starting the server. Traçô remembers the page of each file.
- PDFs are rendered in a separate process, limited in memory and time: a malicious or broken file shows an error on its page instead of closing the app. PDFs that need a password do not open.
- Create backups, and restore the ones of Mihon, Tachiyomi and Suwayomi, merging them with the library.
- Tracking with AniList, MyAnimeList, Kitsu, Shikimori, Bangumi and MangaUpdates.
- English, Portuguese and Spanish, following the system language.
- Light and dark styles, and the color themes Catppuccin, Gruvbox, Nord, Tokyo Night and Dracula.
- Keyboard shortcuts for navigation and reading.
- Disk image for macOS 15 or later on Apple silicon, with Java.
- Flatpak, AppImage, Snap, `.deb`, `.rpm` and tarball for Linux x86_64. The Flatpak and the Snap include Java; the others need Java 21 or later.
