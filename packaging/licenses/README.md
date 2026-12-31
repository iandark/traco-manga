# Licenses of what Traçô distributes

Survey of December 2026, from `linux/Cargo.lock` (cargo-about), the copyright files of the
bundled Ubuntu packages and the sources of each component. It is a technical survey,
not legal advice.

## Traçô's own license

Apache-2.0, in [`LICENSE`](../../LICENSE), with the attribution that whoever redistributes Traçô has to
keep in [`NOTICE`](../../NOTICE). Both go in every package, next to `copyright`.

## What each format contains

| Component | License | DEB, RPM, tarball | AppImage | Flatpak | Snap |
|---|---|---|---|---|---|
| Rust crates, hayro (PDF) included (see [Rust crates](#rust-crates)) | MIT, Apache-2.0, ISC, BSD-3-Clause, Zlib, Unicode-3.0, MPL-2.0, CDLA-Permissive-2.0 | in the program | in the program | in the program | in the program |
| Data embedded by hayro: Foxit fonts, Adobe CMaps, CGATS ICC profile | BSD-3-Clause, BSD-3-Clause, CC0-1.0 | in the program | in the program | in the program | in the program |
| Rust standard library | MIT OR Apache-2.0 | in the program | in the program | in the program | in the program |
| GTK, GLib, Pango, libadwaita, librsvg | LGPL-2.1-or-later (some parts LGPL-2.0) | uses the system's | included | in the GNOME runtime, from Flathub | in the gnome-core26 Snap, from the Snap Store |
| libarchive | BSD-2-Clause and similar | uses the system's | included | in the GNOME runtime | in the gnome-core26 Snap, from the Snap Store |
| libtiff | libtiff (BSD-like) | uses the system's | included, 4.7.2 built from source without JBIG | in the GNOME runtime | in the gnome-core26 Snap, from the Snap Store |
| about 100 other libraries | permissive or LGPL; GPL only with a linking exception (GCC's libatomic). Reviewed one by one in `appimage-libraries.tsv` | uses the system's | included | in the GNOME runtime, which has LZO (through GTK's cairo script interpreter) | in the gnome-core26 Snap, from the Snap Store |
| Java 21 (OpenJDK) | GPL-2.0 with Classpath Exception | uses the system's | uses the system's | included | included, Ubuntu's build |
| Suwayomi-Server | MPL-2.0 | downloaded by the user's copy of the app, as a separate program; not distributed here | same | same | same |
| Launcher scripts that snapcraft adds: desktop, GPU | MIT, GPL-3.0 | no | no | no | included |

The app for macOS has crates of its own (hayro and what it uses, in `macos/PDFCore`), libarchive (BSD-2-Clause) and
liblzma (0BSD) in the program, and Eclipse Temurin's Java 21. Their notices are in `Contents/Resources/Licenses/third-party.txt`,
which `macos/notices.sh` makes, and in the `legal` folder of Java. GTK and the other libraries of Linux are not in it.

### Rust crates

The list is `third-party.txt`, which every package carries and each build generates; no
number is kept here, because it changes with `Cargo.lock`. The unit is the pair of name and
version. To count the pairs, Traçô itself included:

```sh
grep -E '^  [A-Za-z0-9_-]+ [0-9]+[.][0-9]+[.][0-9]' third-party.txt | sort -u | wc -l
```

A pair appears once under each license text that applies to it, so there are more lines than
pairs. There are fewer pairs than in `Cargo.lock`, which also has what is not compiled into
the program: `about.toml` leaves out build and development dependencies and other platforms.
The pairs should be the ones of
`cargo tree --locked --edges normal --target x86_64-unknown-linux-gnu --prefix none`. In
December 2026, both had the same 169.

## Obligations and how they are met

| License | Obligation | Where |
|---|---|---|
| MIT, ISC, BSD, Zlib, Unicode, Apache-2.0, CDLA, CC0 | keep the copyright and license texts | `third-party.txt`, generated from `linux/Cargo.lock` at each build; the data embedded by hayro is appended by `third-party-notices.sh`, which stops if its license file disappears |
| MPL-2.0 (`option-ext`) | say where the source of that crate is | `third-party.txt` points to crates.io |
| LGPL (AppImage) | license text, source code, possibility of replacing the library, and terms that allow modifying the combined program for one's own use and reverse engineering to debug it | `usr/share/doc` and `usr/share/common-licenses`; the file of sources (below), which `library-sources.txt` names; the libraries are separate files and the AppImage can be extracted. Traçô's own license, Apache-2.0, allows the last point |
| GPL with Classpath Exception (Java in the Flatpak and the Snap) | license text and source of the JDK; does not extend to programs that only run on it | `jre/legal`; the file of sources of each one (below) |
| MIT, GPL-3.0 (snapcraft's launcher scripts) | license texts, source | `usr/share/doc/snapcraft`; the scripts are their own source. They only start the app: nothing of theirs is linked into it |
| GPL with GCC Runtime Library Exception (libatomic, AppImage) | none for the program that uses it | `usr/share/doc/libatomic1` |

The build fails if a crate brings a license that is not in `about.toml`, and if the
AppImage bundles a library not reviewed in `appimage-libraries.tsv` or marked forbidden
there (LZO, JBIG-KIT, Poppler: GPL without a linking exception).

### The source code published with each release

A link to a third party does not depend on us, and a license text is not the source. So each build also
makes, with [`sources.py`](../sources.py), a file with the source code of what it included. They are published in the same
release as the packages, which GPL-2.0 (section 3) and LGPL-2.1 (section 4) accept as distributing the
source: the same access, in the same place. Plain `.tar`, with a `README.txt` that explains the content:

| File | Content |
|---|---|
| `traco-vVERSION-flatpak-sources.tar`, `traco-vVERSION-snap-sources.tar` | Ubuntu's source package `openjdk-21`, whole, in the version of the Java of that package, and `java-runtime.sh`, which reduced it |
| `traco-vVERSION-macos-sources.tar` | The source of Eclipse Temurin, whole, in the version of the Java of the app, as Adoptium publishes it, and the scripts that reduced and signed it. `macos/check_release.py` checks it, not `distribution.toml` |
| `traco-vVERSION-appimage-sources.tar` | GTK, with our change, and libadwaita; the source packages of Ubuntu's LGPL libraries; the parts of the AppImage's runtime; `build-appimage.sh`; `libraries.tsv`, with every library in the AppImage, its sum and its source |

The version is never written by hand: it comes from the package that the build installed. The source
comes from Ubuntu's own repository, through APT, which checks its signatures. If it is not there, or
does not match, the build fails. What only asks for a notice (MIT, BSD and similar) stays out, except in the runtime.

| Obligation (`distribution.toml`) | What meets it | Asked by the license | By choice |
|---|---|---|---|
| `java-source` | the source package and `java-runtime.sh`. The Flatpak uses Ubuntu's Java also in Actions: Temurin's `.deb` is made of binaries, and has no source package | complete source and the scripts that control the build (GPL-2.0, 3) | the sum of the distributed JVM in `*_BUILD_INFO`, next to the one of the original |
| `appimage-gtk-changes` | [`gtk-4.16.13.patch`](gtk-4.16.13.patch), which the build applies, with its reason and date also inside the changed file; it is in the AppImage, next to GTK's license | notice with the date of the change; complete source (LGPL-2.1, 2 and 4) | the copy inside the AppImage |
| `appimage-library-sources` | the source of each library marked `source` in `appimage-libraries.tsv` | source of the LGPL libraries (LGPL-2.1, 4 and 6; LGPL-3.0, 4) | `libraries.tsv` |
| `appimage-runtime` | [`appimage-runtime.tsv`](appimage-runtime.tsv): notices in `usr/share/doc/appimage-runtime/copyright`, sources in the file | libfuse's source, and what is needed to link the runtime again with a changed one (LGPL-2.1, 6); the notices of the others (MIT, BSD, Zlib) | the sources of musl, zstd, zlib and mimalloc |
| `crate-attribution` | `clarify`, in `about.toml`, points to the real file of each crate, with its sum | copyright notice (BSD-3-Clause) | |
| `installed-notices` | `install-release.sh` and the Flatpak install `LICENSE`, `NOTICE`, `copyright` and `third-party.txt` | the notices accompany the copies | the installed copy, and not only the one in the tarball |

[`distribution.py`](../distribution.py) checks all of it, before publishing, in the files of the release: it opens the
six packages and compares what is in them with the sources, by content. It trusts the build for two things
that the files alone do not show: that a library really is of the package that `libraries.tsv` says
(`appimage-libraries.sh` compares Build IDs), and that a `.dsc` is Ubuntu's (APT checks it). Without a check, or with one
that fails in any way, nothing is published; no field, option or variable goes around it. Builds and
tests, local or by hand in Actions, do not depend on it. The block covers the workflow, not a release
created by hand on GitHub.

To add an obligation: an entry in `distribution.toml`, a check in `CHECKS`, in `distribution.py`, and its
files in the contract of `release_files.py`. When GTK or the runtime change, the build or a test stops until
the patch and `appimage-runtime.tsv` are of the new version.

Some questions are not in the list because no file answers them, and need a legal opinion: the GPL
libraries that the system's or the runtime's GTK loads (below), and whether these
materials are enough.

## What the system or the runtime provides

DEB, RPM and the tarball use the libraries of the system, which the user's distribution
distributes; the Flatpak uses the GNOME runtime, which Flathub distributes
independently of Traçô, and the Snap uses the core26, gnome-core26, mesa-2604 and
gtk-common-themes Snaps, which Canonical distributes in the Snap Store. Those libraries are not part of what Traçô distributes. That
alone does not settle that every combination is compatible: the GNOME runtime's GTK
loads LZO (GPL-2.0-or-later) into Traçô's process. Whether the "system library" reading
applies to a Flatpak runtime is a legal question, still open.

## Open points

- The source of the only MPL-2.0 crate, `option-ext`, is offered through a link to crates.io, which the
  license accepts (3.2) while the link works.
- The sources stay as long as the release does: deleting the files of sources and keeping the packages
  would undo it.
- In the AppImage, Cyrus SASL (brought in by libcurl, through OpenLDAP, for libadwaita's
  AppStream support) has a license with an attribution clause.
