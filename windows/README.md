# Traçô for Windows

Native app in C# with WinUI 3, in development, with the functions of the Linux app: local files, and the library,
sources, extensions, updates, downloads, trackers and backup of a Suwayomi server. For Windows 10 22H2 and Windows 11,
x64 and ARM64. Tested on Windows 11 x64 and, only by the automated tests on GitHub, on Windows 11 ARM64. It is not in the releases yet.

## Building

Needs Visual Studio 2026 with "Desktop development with C++" (and the ARM64 tools, for that processor), the .NET SDK of
`global.json`, Rust, PowerShell 7 and Python 3.11 or later.

```powershell
.\prepare.ps1                                    # static libraries, Java and test files, in .build\; again when they change
cd Decoder; cargo build --release --locked --target x86_64-pc-windows-msvc; cd ..
dotnet test --project Traco.Tests -p:Platform=x64
```

After that, `Traco\Traco.csproj` also opens and runs in Visual Studio. Cargo has to run in the folder `Decoder`, where its
settings are. For ARM64: `.\prepare.ps1 arm64`, `rustup target add aarch64-pc-windows-msvc`, and `-p:Platform=arm64`.

## Parts

| Folder | What it has |
| --- | --- |
| `Traco` | The app: the window, the sections and the settings |
| `Traco/Look` | The look of the Linux app: the colors of the themes, and the headers, rows, cards and dialogs that the screens are made of |
| `Traco/Reading` | The reader. `Reader.cs` has the page, the images and the keys; `PageCanvas.cs` shows them with the compositor of Windows |
| `Traco/Decoding` | Starts the decoder without permissions and talks to it |
| `Traco/Server` | The Suwayomi server: its files, its process, its API, the queue that saves the progress, its settings and the backup |
| `Traco/Browsing` | The library, the details of a manga, the updates, the history, the sources, the search, the downloads and the trackers |
| `Decoder` | The only process that opens files from outside, in Rust: archives (libarchive), images and PDF (hayro, as in the Linux app) |
| `Traco.Tests` | Tests of what needs no window. `make_corpus.py` writes the files that they open, from those of `packaging/release-test` |
| `Traco.E2E` | Tests in the interface |

The rules come from the Linux app: `linux/src/book.rs`, `linux/src/pdf.rs`, `linux/src/reader.rs`, `linux/src/progress.rs`, `linux/src/api.rs`,
`linux/src/server.rs`, `linux/src/search.rs`, `linux/src/source.rs`, `linux/src/updates.rs`, `linux/src/settings.rs`, `linux/src/tracking.rs`, `linux/src/theme.rs` (the
colors) and `linux/src/style.css` (the look). A change in one must be made in the other.

The texts are in `Traco/Strings`, in English, Portuguese and Spanish. In the other languages, the app is in English.

## End-to-end tests

```powershell
.\release.ps1 -Output ..\dist
.\check_release.ps1 -Folder ..\dist             # leaves the app in .build\layout
dotnet test --project Traco.E2E -p:Platform=x64
```

They operate the published app as a person would, through UI Automation, against a real Suwayomi-Server with sample manga.
Each test has a new data folder (`TRACO_DATA`), so the library and the preferences of the installed app are not touched.
A failure leaves a photo of the window in the results. `TRACO_PROGRAM` names another `Traco.exe`.

They take the keyboard while they run, for less than a minute: do not use the computer meanwhile. Not covered: real
extensions, downloads from the internet, and the login in trackers. What the server refuses or answers late is
tested in `Traco.Tests`, with a server that only pretends.

## Release

`release.ps1` makes an MSIX package for each processor, with its notices, and the source code of the Java inside them, which
its license asks for. `check_release.ps1` checks them. The version is the one of `linux/Cargo.toml`, also in `Traco.csproj` and
`Package.appxmanifest`: with a difference, both stop. `windows.yml` does all this for each pull request that changes
the app, on both processors, and publishes nothing.

Without `-Certificate` the packages are not signed, and Windows does not install them. To try one in this computer, with
the developer mode on: `Add-AppxPackage -Register .build\layout\AppxManifest.xml`.

## Performance

`measure.ps1` measures a published app: time to the window and to the first page, memory, processor use while still, and
late frames. What was done for it:

- **Native AOT**: no JIT, and most of the runtime left out.
- **The pages are surfaces of the compositor**, decoded in the size of the screen, and only the ones near it are kept.
- **A local file starts only the app and the decoder**: no Java, no server and no request.
- **Nothing runs while nothing changes**: a screen asks the server only while it is shown.

Measured on 2026-12-30 on Windows 11 x64: window in 0.15 s, first page of a CBZ in 0.26 s, no processor use while still,
143 MB in the reader and 189 MB after all the sections were opened, adding the app and the decoder.

## The server

The app starts it when it opens without a file, as on Linux, and otherwise when the reader is closed. The first start
downloads Suwayomi-Server (183 MB), which must have the size and the SHA-256 of `ServerFiles.cs`, the same as in
`linux/src/server.rs`.

What differs from Linux:

- **Java comes with the app**, made by `prepare.ps1`; no other one is used. For ARM64 it is 21.0.12.1, the last stable one for Windows.
- **The server asks for a password**, new at each start, because any program of the computer can reach a local port.
- **Windows ends Java when the app ends**, also when it crashes or is killed: it is in a job of the app.
- **Another server can be used**, in the settings, with the password in the Credential Locker. It needs HTTPS, except in
  this computer.

## The decoder

`TracoDecoder.exe` runs in an AppContainer whose only capability is to read the installed packages, such as this one: no
network, and no files of the user. The app hands it each file already open, and gets pixels back. A job limits its
memory to 1 GiB, does not let it start programs, and ends it with the app. When a page stops it, only that page fails.
