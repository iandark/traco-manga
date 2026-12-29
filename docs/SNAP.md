# Snap

One of the six formats that `release.yml` builds and tests. It is not in the Snap Store.

## Decisions

| Decision | Reason |
|---|---|
| core26, Snapcraft 9.x, `gnome` extension | all stable. The `gnome-core26` platform brings GTK 4.24 and libadwaita 1.10; the project asks for 4.14 and 1.5 |
| `strict` confinement, `grade: devel` | nothing in the app needs more; `devel` prevents publishing to the stable channels while the format is validated |
| `nil` plugin, with an explicit `cargo` | the `rust` plugin requires the version of Rust to be written in the manifest; this way it comes from `release.yml`, as in `build-local.sh` |
| Version read from `Cargo.toml`, texts from AppStream | nothing is written twice |
| Ubuntu's Java 21, reduced with `jlink` | the same solution as in the Flatpak: the confinement does not see the system's Java |
| Data in `SNAP_USER_COMMON`, preferences in `SNAP_USER_DATA` | snapd copies `SNAP_USER_DATA` on every update. The server (180 MB), the database and the downloads should not be copied, nor go back in time with a `snap revert`; the preferences are small and follow the revision |
| Java's `user.home` in `SNAP_USER_COMMON` | Java ignores `$HOME`; without this, its preferences would go to `~/.java`, which the confinement denies |
| Build and tests in a virtual machine, inside a container | snapd needs systemd, AppArmor and mounts, which rootless Podman does not offer. Nothing is installed on the host. On GitHub, it is also what provides an Ubuntu for any processor ([below](#processors)) |

The Rust code is the same as in the other formats.

## Local installation

```sh
packaging/build-local.sh dist snap          # needs Podman and /dev/kvm
sudo snap install --dangerous dist/traco-v1.0.0-x86_64.snap
snap run traco-manga
```

The Snap Store signs what it distributes, and `snap` refuses a file without that signature.
`--dangerous` accepts the file anyway: it skips the verification of the origin, not the
confinement, which is still `strict` (`--devmode`, which would turn it off, is not needed). Without the
signature, checking the origin is up to the user, with `SHA256SUMS` and `SOURCE_COMMIT`. A Snap
installed this way does not update by itself: to update, install the new file in the same way.

### Content dependencies

The package includes neither GTK nor drivers. On installation, snapd downloads from the Snap Store, and keeps
up to date, the `core26` base and the Snaps `gnome-core26` (GTK, libadwaita, libarchive; about
500 MB, shared with other apps), `mesa-2604` (GPU) and `gtk-common-themes`. That is why the
first installation needs the internet, even with the local file, and fails if the Store does not
answer. `snap connections traco-manga` shows the connections.

## Confinement and permissions

Under `strict`, the app, Java and the PDF helper process only reach what the interfaces below
allow. AppArmor controls files and D-Bus; seccomp, the system calls. The release tests
confirm that the three processes are in `enforce` mode and that hidden files, other folders and other
disks are refused.

| Interface | What for | Connected on installation |
|---|---|---|
| `desktop`, `desktop-legacy`, `wayland`, `x11`, `opengl` | window, portals, accessibility, GPU (from the `gnome` extension) | yes |
| `gnome-core26`, `gpu-2604`, `gtk-3-themes`, `icon-themes`, `sound-themes` | GTK, drivers and themes (content of other Snaps) | yes |
| `home` | comics opened from the command line or the file manager | yes |
| `network` | remote server, server download, sources | yes |
| `network-bind` | the local server listens on `127.0.0.1` | yes |
| `removable-media` | the same as `home`, on other disks | no; only if the user chooses to |
| `dbus-traco` (slot) | name of the app on the session bus, which GTK registers on startup | not applicable |

The file dialog uses the portal and opens any place that the user chooses.

`removable-media` gives access to `/media`, `/run/media` and `/mnt`. Only the user connects it:

```sh
sudo snap connect traco-manga:removable-media
sudo snap disconnect traco-manga:removable-media
```

## Processors

The package runs on any x86-64 processor, without requiring AVX2 (x86-64-v3). Ubuntu 26.04 has two sets of
packages with the same names and versions: `amd64`, for all of them, and `amd64v3`. The images of the public
clouds, such as the ones of GitHub's runners, only have the second one, and their GCC also compiles for v3 by
default. A Snap built there says `amd64` and fails on an older processor: Java does not open, and the
app dies when it creates the keys of a TLS connection (C code of `ring`). Compiler options would not
solve it, because Java comes already built.

That is why the build always uses the conventional Ubuntu image, in the virtual machine, and `build-snap.sh`:

1. refuses a system with packages of another variant, before and after the build;
2. inspects every program and library in the package (`snap_cpu.py inspect`): it refuses the ones that declare that
   they need more than basic x86-64 and the ones that have newer instructions, except in `traco` and `libjsvml.so`, which
   choose them according to the processor;
3. runs the package on emulated processors (`snap_cpu.py emulate`): basic (only up to SSE2), Nehalem,
   Sandy Bridge and Haswell. On each one: Java, the window, PDF pages through the helper process, TLS keys and the
   real Suwayomi answering.

The emulation is QEMU's user mode, without snapd: it does not replace the test of the installed Snap, with the
real confinement, nor a real old computer. The Snaps `gnome-core26`, `mesa-2604` and `core26` are
Canonical's; they take part in the emulation, but an update of theirs does not go through it.

`SNAP_BUILD_INFO` records the variant, the emulated processors and Java: vendor, full version,
package and source package, and the sums of `libjvm.so`, which tell two builds of the same version apart.

## Data

| Folder | Content | On an update | On a `snap revert` |
|---|---|---|---|
| `SNAP_USER_DATA`: `~/snap/traco-manga/<revision>/`, with the shortcut `current` | `.config/traco/config.json`: preferences and the last page read of each local file | copied to the new revision | the copy of the previous revision is back |
| `SNAP_USER_COMMON`: `~/snap/traco-manga/common/` | `.local/share/traco/`: server, database, downloads, backups | the same folder, without a copy | **does not go back**: it stays as the new revision left it |

`snap remove traco-manga` first keeps a snapshot of both folders, for 31 days (`snap saved`,
`snap restore <number>`); `--purge` does not.

### `snap revert` and the progress of local files

The last page of each file opened from disk (CBZ, CBR, PDF, folders) is in `config.json`,
together with the preferences, and not on the server. That is why it follows the revision: after a
`snap revert`, it goes back to what it was when the new version was installed, and what was read since
then in those files is lost from sight. The files are not touched, and the progress of the
manga in the library, which is on the server, stays. The folder of the new revision remains on
disk for as long as snapd keeps it: to recover the progress, with the app closed, copy
`config.json` from there, which also brings the preferences.

### `snap revert` and Suwayomi's database

`snap revert` undoes the program and `config.json`, not the library: chapters read,
downloads and changes made in the new version stay. This is on purpose, but the database may have
been migrated in the meantime:

- Suwayomi migrates the database by itself on startup, and only forward; there is no way back.
- Today the risk is low. The server is in the same folder as the database, and Traçô only downloads it
  when it is missing or incomplete. After a `revert`, server and database are still together;
  it is the old version of Traçô that talks to a server that may be newer.
- The risk grows if a future version of Traçô changes the server, or if somebody puts an
  older one there. In v2.4.2373, a server that finds a newer database ignores the migrations
  it does not know and goes on **without a warning**; the result depends on what changed, from nothing to errors
  or data stored in the wrong way. This was read in Suwayomi's code, not tested.

Before updating, with the app closed, `sudo snap save traco-manga` keeps both folders together, and
`sudo snap restore <number>` brings them back. The backup in Settings also works: restored
to a new database, it does not depend on the format of the database. When a version of Traçô changes the
server, its notes should warn about this.

## Limitations

- **Without full AppArmor** (Fedora, for example, uses SELinux), snapd cannot apply
  `strict` completely: it installs and opens the app, but without some of the restrictions above, even with the
  package declared as `strict`. `snap debug confinement` answers `strict` or `partial`. Not tested: the
  validation only covers amd64, on Ubuntu 24.04 and 26.04.
- **Accessibility**: if the AT-SPI registry is not active yet when the app opens,
  AppArmor refuses the registration (`Embed`), with a GTK warning in the log, and the screen reader may
  not see the app. With the registry active, the accessibility tree works: the
  end-to-end test uses the app through it. No real screen reader was tested. If this happens, start the screen
  reader and open the app again.
- **Snap Store**: the checker (`snap-review`) warns about
  `declaration-snap-v2:slots_connection:dbus-traco:dbus`. The slot allows the app to have the name
  `io.github.iandark.Traco` on the session bus, and the Store requires a manual review of whoever
  asks for it. It does not affect the local installation. The warning is kept visible in the release tests.
- The file manager hands over paths, not permissions: outside the home folder, the
  file only opens through the dialog or with `removable-media`. Hidden files do not open this way.
- The user's `JAVA_HOME` is ignored: the Java of the package is always the one used.
- Not tested: a real GPU, full GNOME and KDE sessions, the WebView of the extensions, online sources.

## Distribution obligations

A technical survey, not legal advice. What this package adds to what the other formats already distribute:

| Component | License | What comes with the package | Corresponding source code |
|---|---|---|---|
| Java 21, Ubuntu's `openjdk-21`, reduced with `jlink` | GPL-2.0 with Classpath Exception | texts in `jre/legal` | `traco-vVERSION-snap-sources.tar`, in the same release (below) |
| Snapcraft's GPU script | GPL-3.0 | text in `usr/share/doc/snapcraft` | the script itself, readable in the package |
| Snapcraft's desktop scripts | MIT | notice in `usr/share/doc/snapcraft` | not required |

The Classpath Exception does not extend the GPL to Traçô nor to Suwayomi. GTK, libadwaita, libarchive
and Mesa are distributed by Canonical, not by this package.

The full inventory is in [`packaging/licenses`](../packaging/licenses/README.md).

### Java's source code

Whoever distributes the binary of Java is responsible for offering its source, and a link to Launchpad depends
on third parties. That is why `build-snap.sh` also makes `traco-vVERSION-snap-sources.tar`, published in the same
release, with:

1. **Ubuntu's complete source package**, in the version that `SNAP_BUILD_INFO` records: the `.dsc` and all the
   files that it lists. It comes from Ubuntu's repository, through APT, which checks the signatures.
2. **The transformation**, `java-runtime.sh`: the binary is not Ubuntu's without changes, but what `jlink`
   makes from it, without debugging symbols, manuals and headers. No code is modified. That is why
   `SNAP_BUILD_INFO` has two sums of the JVM: `java-libjvm-original`, Ubuntu's, and `java-libjvm-embedded`, the one in the package.

The Flatpak follows the same rule, with a file of its own. Before publishing, `packaging/distribution.py`
opens the packages and checks all of this, with the other obligations of
[`distribution.toml`](../packaging/licenses/distribution.toml): if something is missing, differs or is of another version, nothing is
published. To check a set by hand, on an Ubuntu with `libarchive-tools`, `squashfs-tools`, `flatpak`, `ostree` and
`patch`: `packaging/distribution.py FOLDER`.

## GitHub Actions

`release.yml` builds the four groups in parallel; the one of macOS is explained in [`macos`](../macos/README.md#release). `collect` joins the files into a single set, which
the tests and the publication use without building anything again:

```
prepare ─┬─ linux-packages ─┐
         ├─ flatpak ────────┼─ collect ── pre-release-tests ── publish ── post-release-tests
         ├─ snap ───────────┤          └─ macos-tests ───────┘ (only the push of a tag)
         └─ macos ──────────┘
```

| Stage | Rule |
|---|---|
| Build | the same `build-local.sh`, without a cache: the virtual machine with the conventional image of Ubuntu 26.04, inside the runner, and not the runner itself, which is `amd64v3` ([Processors](#processors)) |
| Record | each build records the version, the commit, the image of the runner and the sums of its files; the Snap and the Flatpak, also what they used (`SNAP_BUILD_INFO`, `FLATPAK_BUILD_INFO`), without empty, repeated or contradictory fields |
| `collect` | requires exactly the six formats, the disk image of macOS, the four files of sources and those two records, of this version and this commit, without repeated files or links; makes `SHA256SUMS`, `SOURCE_COMMIT` and `BUILD_INFO.json` |
| Tests | check the set before installing it. The Snap runs in the same virtual machines as in the local test, on Ubuntu 24.04 and 26.04, with the real confinement, and has to pass the 18 checks of `[snap] checks`, in `matrix.toml`: one that is missing, skipped or with a warning fails |
| Block | on the push of a tag, `prepare` stops everything if there is a distribution obligation without a check; `publish` opens the packages and checks each one |
| `publish` | only on the push of a tag. It checks everything again and requires the report to approve these same files in every required environment |

The manual validation (*Actions → Release → Run workflow*, on any branch) stops before
`publish`. The six formats are asked for by name: a missing Snap fails.

**Published releases** (`release-tests.yml`). What is required depends on the version, not on what the release says
it has: exactly the files of the contract, by GitHub's inventory, with the records checked against the commit of the tag
itself. One file more or less fails, and the sources are not downloaded. Without a reference sum, nothing is
installed. The same applies to the previous version, used in the upgrade test. (The rules also accept versions
up to 0.1.3, from before this repository, with five formats and only `SHA256SUMS`; and the ones up to 1.0.0, without macOS.)

**How long files are kept.** `packages-linux`, `packages-flatpak`, `packages-snap` and `packages-macos`, 3 days; `release-files`, 14.

- Up to 3 days: *Re-run failed jobs* only repeats what failed and uses the other builds again.
- After that: `collect` does not find the files and fails. *Re-run all jobs*, or a new run, makes everything again.
- If `collect` had already passed, only the tests or the publication are missing, and the 14 days apply.

**Space.** The sources add up to about 300 MB per run, kept twice in the first 3 days: some 500 MB in
`release-files` and the same in the files of each build.

**KVM.** GitHub does not guarantee nested virtualization. Without `/dev/kvm`, memory or disk, the
validation fails before the tests, and the diagnostics are kept. There is no alternative test and no
automatic retry.

**APT.** A failure in any repository stops the build. The only one that GitHub adds to the
runners, `packages.microsoft.com`, is removed first (`packaging/ci-apt-sources.sh`, which only runs there): none
of the packages that the builds install comes from it. Ubuntu's stay, with their signatures checked.

**Time** of a run, by job:

```sh
gh api "repos/{owner}/{repo}/actions/runs/<ID>/jobs?per_page=100" \
  --jq '.jobs[] | select(.conclusion != "skipped") | [.name, .conclusion, ((.completed_at | fromdate) - (.started_at | fromdate))] | @tsv'
```

**Resources of the Snap**: measured in a local build without a cache, limited to 2 processors and with the memory below:

| | |
|---|---|
| Virtual machine (`SNAP_MEMORY`) | 5120 MiB, with a peak of 2.7 GB in use (samples every 2 s, without the disk cache) |
| Container | limit of 6144 MiB, which is reached because it also counts the disk cache |
| Disk of the virtual machine | 6.3 GB; before that, there are also the images of Podman and Ubuntu |
| Download | 2.4 GB |

The build log repeats these measurements in `metric:` lines, and the summary of the run shows them, saying where each
one comes from: `guest` (inside the virtual machine), `machine` (the container that has it) and `runner`.
