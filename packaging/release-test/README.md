# Release tests

Tests the files of a release, before and after it is published: installs
each one in a clean container of each distribution (a virtual machine, for the Snap),
opens the app, reads a comic and uninstalls. Nothing is installed on the host, and the release is never changed.

| File | Contents |
|---|---|
| `matrix.toml` | distributions, images, formats, packages and limits |
| `release_test.py` | command: downloads, starts the containers, writes the reports |
| `guest.sh` | the checks, which run inside each container |
| `../vm/` | the virtual machine for the Snap, itself in a container |
| `test_release_test.py` | tests of the command itself; the machine has its own, `../vm/test_vm.py` |

## Running locally

Needs Python 3.11+, rootless Podman (or Docker) and, to download releases, an
authenticated `gh`. The Snap also needs `/dev/kvm`.

```sh
cd packaging/release-test

./release_test.py run                                    # latest stable release, whole matrix
./release_test.py run --release v1.0.0                   # a specific release
./release_test.py run --artifacts ../../dist             # files from packaging/build-local.sh
./release_test.py run --distro pre-release               # only what is required before publishing
./release_test.py run --format deb,appimage --distro debian,ubuntu
./release_test.py run --distro lint                      # only the linters
./release_test.py run --jobs 4 --timeout 3600 --output ~/traco-results

./release_test.py list                                   # show the matrix
./release_test.py preflight --format snap                # can this computer run the virtual machines?
python3 -m unittest                                      # test the tool
```

Containers and virtual machines have separate queues. How many of each run at a time
depends on the processors and on the free memory when it starts, leaving part of it to
the system. The machines come first, up to one for each four processors, and the containers get
what is left: at most one for each 2 GiB of the computer and one for each two processors.
Where a machine and a container do not fit together, the machines wait for the containers to
end. A machine that does not fit even alone is refused before anything starts, with the
numbers; the containers alone run on any computer. `--jobs` (containers) and `--vm-jobs`
(machines) choose it by hand; with both, they run together whatever the memory. Of the
containers in which the app downloads its server, only one runs at a time, to have more
of the network. The first line of the output says how many may run.

The report has these limits and, apart, how many were really seen running together. It also has
what the environments received and, when `BUILD_TEST_ROOT` is used, what was received before them to
prepare the Flatpak runtimes. Both are the bytes of the network of each container or machine, protocols
included, so they are for comparing runs, not exact sizes. They do not include the images of the
containers and of the machines, what an environment that was killed received, nor what this computer
downloads by itself: the release, the previous one and, in the container of a machine, its image.

When little is cached, everything downloads at once and a slow network may not be enough:
the server has 300 s to download and start, and Pacman gives up on a mirror that stalls.
The number that is chosen does not consider the network: a smaller `--jobs` leaves more
of it to each one, without a guarantee. No limit is extended,
and nothing is tried again: with what was already downloaded, run those environments again.

The whole matrix downloads several GB: images, packages, snaps and the GNOME runtimes.
With `BUILD_TEST_ROOT`, all but the images are kept there and reused, and the runtimes are
downloaded once for all the Flatpak tests; `--no-cache` ignores that folder. See
[`../cache`](../cache/README.md), also for what is still downloaded. The images stay in
Podman's storage in any case; `podman image prune -a` removes every image without a
container, including those of other projects.

Exit code: `0` nothing failed, `1` some check failed or could not run, `2` wrong
usage, `130` interrupted.

## Results

Each run writes to a new folder, `release-test-results/<date>-<time>` at the root of
the repository (ignored by Git), or to the one in `--output`, which must be empty and is
reserved until the end: another run with the same one is refused. It has `report.md`,
`report.json`, `junit.xml` and `logs/`, with the complete output of each
environment and screenshots of the app.

| Result | Meaning | Fails the run |
|---|---|---|
| pass | checked and correct | no |
| warn | worth a look: linter findings, app warnings | no |
| fail | the artifact has a problem | yes |
| error | could not be tested: network, timeout, test tools | yes |
| skip | not tested, with the reason; never counts as passed | no |
| n/a | the format does not apply to the distribution | no |

Each problem in `report.md` also shows its origin: *application* (it opened wrong),
*packaging* (files, dependencies, installation), *test environment* (network,
container, test tools: nothing was learned about the release) or *linter*. A cell that
passed but has skipped checks says how many were not tested.

If the copy of the results from a container fails, only what matches the sums made inside it
is used. With all of it there, the result counts, and the cell says that the downloads were not kept; with
anything missing, it is an error.

In JUnit, which has no warnings, `warn` is a passing test with a `WARNING:` output.

## What is checked

| Check | What it does |
|---|---|
| checksum, github-digest | `SHA256SUMS` and the digest GitHub recorded |
| metadata | name, version and architecture (type only, for AppImage; ref, for Flatpak) |
| install | the README's method, with only the mandatory dependencies; `dpkg --verify`, `rpm -V` |
| permissions | owner, no setuid, no world-writable or unreadable files, no executable icons or shortcuts |
| libraries | every library, symbol and version resolves, before any test tool is installed; the AppImage bundles none of the libraries forbidden in `packaging/licenses/appimage-libraries.tsv` |
| java | Java 21+ runs |
| desktop | valid shortcut, existing command, icons with the right size, AppStream metadata of this version |
| launch | the window is drawn, Java is started, `Ctrl+Q` exits with code 0 and leaves no Java behind |
| open-file | a CBZ opens and its page appears on the screen, without Java; closing it starts Java; opened again over the running server, it stays there when the server fails; its second page, a TIFF, appears with Page Down; a RAR (`.cbr`) opens |
| open-pdf | a damaged PDF shows an error and leaves the app open; then, with Page Down, each page of an eight-page PDF: vector, CMYK JPEG, JPEG 2000, CCITT scan, a 200-inch page, two malicious pages that must fail alone, and one after them; the app's own memory stays under 1 GiB |
| runtime-log | panics and loader errors fail; so do the app's GLib warnings and criticals, found by the name of its process whatever the format, except the ones the containers cause (no D-Bus machine ID, no desktop portal), which are warnings |
| confinement | Snap only: strict, exactly the interfaces in `matrix.toml` connected, the app, Java and the PDF helper under AppArmor and seccomp, hidden files, other folders and disks refused, disks readable once `removable-media` is connected. The log lists everything the confinement refused |
| wayland | Snap only: the comic page appears on a Wayland compositor (Sway, headless), without X11; the pixels decide, and the screenshot must also be in the report |
| server | only in the formats listed in `server`, in `matrix.toml`: the app downloads the real Suwayomi-Server, opens its main screen, the server lists a local manga, and stops with the app |
| upgrade | installs the previous release, upgrades it and checks that the program changed, the user's files did not, and the app opens with the saved theme. While no release has a Snap, the older one is made from the tested file, with another version. Skipped, with the reason, where the previous release does not have the format or does not install; `--no-upgrade` skips it everywhere, the made one included |
| uninstall, residue | the README's method; nothing left except the user's preferences and data |

The linters are advisory, since they apply the rules of each distribution's
official repository: Lintian, rpmlint, flatpak-builder-lint, snap-review and, for the tarball's
installer and metadata, ShellCheck and appstreamcli. appimagelint was evaluated and left out: its current version
(June 2026) fails on Ubuntu releases it does not know, uses outdated compatibility
data and takes many minutes; the `libraries` check covers the same ground on the
real distributions.

Each environment also reports the processors, memory and disk that it saw from inside ("Seen from
inside"). In a container, the memory is the one of the whole computer.

### Findings left as they are

- **No manual page** (Lintian, rpmlint): the app has no command line options to document.
- **Maintainer without an email, changelog not in Debian's format** (Lintian): both need
  a public contact address, which the project has not defined. The changelog itself is
  in `/usr/share/doc/traco/CHANGELOG.md`.
- **X11 without IPC, X11 together with Wayland** (flatpak-builder-lint): the app draws
  correctly on X11 without shared memory, as `launch` shows, so it does not ask for the
  permission. X11 stays next to Wayland because the server's WebView needs it.
- **Newer GNOME runtime** (flatpak-builder-lint): GNOME 50 is still maintained. Change it
  when it stops being, or when the app needs something from the next one.
- **App ID's URL not reachable, no screenshots** (flatpak-builder-lint): the repository
  is private.

- **Slot for the name on the session bus** (snap-review): GTK needs it to start the app. The
  Snap Store would ask for a manual review; the Snap is not published there.

### What counts as approved

- A file is installed only after its sum matched one that came from elsewhere: the `SHA256SUMS` next to
  it, or GitHub's digest. Without any, it fails. For local files, `sha256sum FILE > SHA256SUMS` in their
  folder says that they are the ones meant.
- The Snap must pass the 18 checks in `[snap] checks` of `matrix.toml`, in each Ubuntu. Any other result, or
  one that is missing, fails. `--no-upgrade` leaves out only `upgrade`, and that report does not serve to publish.
- In the other formats, `skip` is accepted: FUSE and Flatpak's sandbox, which a container does not
  have, and upgrades from old packages that do not install by a defect of their own.
- `merge` refuses reports of different commits or releases, two results for the same environment, and
  a report whose totals do not follow from its checks. Different attempts of one run are fine.

## Changing the matrix

Only `matrix.toml` changes. For a new version, change `image`. For a new
distribution, add a section:

```toml
[distros.ubuntu-interim]
name = "Ubuntu (interim)"
image = "docker.io/library/ubuntu:rolling"
family = "apt"                 # apt, dnf, zypper or pacman
formats = ["deb", "tarball"]
```

The Snap is tested in the distributions with `vm`, the Ubuntu release of the machine. It is
in `[optional]` because versions up to 0.1.3, from before this repository, do not have it, and testing them does not fail.
A later release needs the six formats and its records, whatever its files mention (`LAST_OF_FIVE`, in
`../release_files.py`). For local files, it is required as soon as anything says that it should be there: `--format snap`, the
`SHA256SUMS`, GitHub's digests or, in `merge`, any of the reports. A format that is required
and has no file is a `present` failure, in `run` and in `merge`, which also requires every
format that is not optional.

A distribution with another package manager also needs its commands in `pkg_*`, in
`guest.sh`. Ubuntu and Mint are pinned to a version and need a manual update at
each LTS; the others follow the current stable version. Mint's images appear before
the release itself: only update after its name is in
<http://packages.linuxmint.com/dists/>. The report records the version and the
digest of the image used.

## GitHub Actions

`.github/workflows/release-tests.yml` runs this same command, with one job per
distribution, and joins the reports in the job summary and in an artifact, also when
tests fail. It has read-only permission and cannot change a release. It starts:

| When | What it tests | If it fails |
|---|---|---|
| `release.yml`, before publishing | the built files, on Ubuntu 24.04 and 26.04, Mint and Fedora | nothing is published |
| `release.yml`, after publishing | the published files, whole matrix | the run fails; the release stays as it is |
| a person publishes a release | the published files, whole matrix | the run fails |
| by hand, in *Actions → Release tests* | the chosen release, formats and distributions | the run fails |

`release.yml` calls the tests directly because GitHub ignores the events of releases
published with `GITHUB_TOKEN`. For the same reason, nothing runs twice, and the tests
always use the tag of the run that published it.

To validate without publishing, start *Actions → Release* by hand from any branch: it builds,
joins the files, runs the pre-release tests, and stops there. `distros` adds environments, and cannot
leave out the required ones.

Before the tests, `preflight` says what the runner has and fails if the Snap was asked for by name and its
virtual machine cannot start: no KVM, not enough memory or disk, or no way to know where the container
engine keeps its files. GitHub does not guarantee KVM.
There is no other way to test the Snap, and nothing is tried again: the job fails, and nothing is
published. What was found is in `diagnostics/`, next to the results. The machine gets the two
processors of the runner, instead of four.

The built files come from one artifact, `release-files`, and `../release_files.py` checks them before
any is installed. It is kept for 14 days, the results for 30 and the final report for 90.

Actions are pinned to commits, and the files the packaging scripts download are
checked against a SHA-256. Not pinned, so as to receive security updates: apt
packages, the GNOME runtime, Java 21 in the Flatpak, and the test images, whose
digests are in the report.

## Isolation

Each test has its own container, removed at the end, also after a failure, timeout
or `Ctrl+C`. It receives only read-only files (the artifact, the previous release's,
the scripts, the test comic and earlier downloads), and no credentials, home folder or proxy variables. The app runs
as a regular user. For Flatpak, which creates its own sandbox, the container runs
without the seccomp filter and with `/proc` unmasked; use rootless Podman.

snapd needs systemd, AppArmor and mounts, which a rootless container does not have. The Snap
runs in a virtual machine that starts from Ubuntu's official cloud image, checked against its
SHA-256, inside a container that only receives `/dev/kvm` and the same read-only files. The
image stays in the Podman volume `traco-vm-images`; `podman volume rm traco-vm-images` deletes it.

## Limitations

A container shares the host's kernel and has no desktop session. These are not
tested, and every report says so:

- **FUSE**: the AppImage runs with `--appimage-extract-and-run` (the `fuse` check
  is always skipped);
- **the Snap's portals**, for the same lack of a desktop; its confinement is tested;
- **Flatpak portals and confinement** (`sandbox`, always skipped): the test file is
  read with `--filesystem`, not through the document portal;
- **Wayland and GPU**: the app runs on X11 (Xvfb), with software rendering; the Snap also
  runs on Wayland;
- **menus, file associations and accent color** of GNOME, KDE and others: only the
  files are checked;
- **extensions and online sources**. Most tests use a stand-in for Suwayomi-Server, to
  not depend on the network; `server` uses the real one, but only with a local manga.

With Podman, the files of a container are written without forcing them to the disk (OverlayFS's
`volatile`), and the disk of the virtual machine ignores it too (`cache=unsafe`): both are
thrown away at the end. Preferences and data that survive closing and upgrading the app are
tested; what would survive a power cut is not. A future test of physical durability, of recovery
after a power cut or of whether `fsync` works must use storage with the normal semantics, without
these options.

`Extension org.freedesktop.Platform.GL.default has invalid merge-dirs` was seen once on Debian, with
Flatpak 1.16.6-1~deb13u4, when opening the app. What is known, and what is not:

- **Reproduced without Traçô**: `flatpak run --command=true` on the GNOME runtime, in a Debian container, never
  failed in 300 runs, and failed in 282 of 300 while another process renamed files in an unrelated folder.
  The association with concurrent renames is strong.
- **Probable cause, not confirmed**: Flatpak opens that folder with `openat2` and `RESOLVE_BENEATH`, for which
  the kernel can return `EAGAIN` if there are renames meanwhile. That was seen in a separate experiment, but the
  error code of the original failure was not recorded.
- **These tests may contribute**: package managers, OSTree and the cache rename files, and all the containers
  share the kernel. Less concurrency (`--jobs 1`, nothing else running) may make it rarer, but does not
  guarantee that it does not happen: a virtual machine or another program can also rename files.

The cell fails, as it should, and nothing is tried again.

Linux Mint's official image identifies itself as the Ubuntu it is based on; it
covers Mint's library versions, not its desktop.

The items above need a virtual machine (QEMU/KVM) with a desktop or a manual test.
piuparts is not used: it needs a chroot with privileges that rootless containers do
not have, and `uninstall` and `residue` cover its main purpose in every format.
Only x86_64, the published architecture.
