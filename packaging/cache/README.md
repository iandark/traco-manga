# Reusing downloads

Building and testing the six formats downloads several GB, almost always the same ones.
With `BUILD_TEST_ROOT`, a folder of your choice, they are kept there and reused:

```sh
export BUILD_TEST_ROOT=~/build-test      # optional; without it, everything is downloaded
packaging/build-local.sh
packaging/release-test/release_test.py run --artifacts dist
```

`--no-cache`, in both, ignores the folder without deleting it. The GitHub workflows do not use it.

## What is kept

Nothing in `shared/` is particular to Traçô: other projects can use the same folder.

| In `BUILD_TEST_ROOT` | What | Who checks it |
|---|---|---|
| `shared/packages/SYSTEM/` | packages and indexes of APT, DNF, Zypper and Pacman, by distribution, version and architecture; `sums/` has the SHA-256 of those of APT and Pacman | the package manager checks the signature of the indexes; DNF and Zypper compare each package with them; for APT and Pacman, which do not cope with a damaged one, we do: see below |
| `shared/flatpak/` | an OSTree repository with the GNOME runtimes and SDKs | OSTree, by the content; `ostree fsck` when the last one is more than 24 hours old, see below |
| `shared/snaps/` | snaps, such as `core24` and the GNOME platform | the SHA3-384 in the name, and then snapd, with the store's signature |
| `shared/downloads/SHA256/` | crates, Rust toolchain, Java modules, files of the AppImage | the SHA-256, every time |
| `projects/REPOSITORY/releases/` | the previous release, for the upgrade tests | the SHA-256 that GitHub gives |
| `workspaces/` | temporary folders of what is running | |

## What is not

- **Nothing installed or compiled.** Each build and each test starts from the same clean image as
  before; it only finds some files already downloaded. If a package does not declare a dependency,
  the test still fails: a file in the package manager's cache is not an installed package.
- **Indexes are asked for again** every time, and downloaded only if they changed. If any
  repository cannot be updated, the environment stops there (`apt-get update --error-on=any`),
  instead of going on with an old list of versions, and nothing of it is kept.
- **Suwayomi-Server**, because the `server` check tests its download by the app.
- Small files without a published sum: `rustup-init`, the index of crates.io, `fpm`,
  the generator of the Flatpak's crates.

Podman's images and the `traco-vm-images` volume, with Ubuntu's cloud images, persist by
themselves: they are used with or without `BUILD_TEST_ROOT`, and with `--no-cache` too.

## How

`guest.sh` has the functions that run in the containers and in the virtual machine. They see
`shared/` read-only, as `/cache`, and leave what they downloaded in another folder. The host then
moves each file to its place, with `rename`, so a file there is always complete. It does so only
after a container that ended well and a copy without errors. Several builds and tests, of any
project, can run at the same time.

**Indexes.** Those of a system are one file, `indexes-ID.tar`, to never mix those of two moments.
`ID` comes from the configured repositories: a project with others has its own file. A mirror does not
count, neither `UBUNTU_MIRROR` nor Pacman's list, since its indexes are the same, with the same
signatures. The file has the sum of everything in it. It is extracted to a temporary folder and
checked before it replaces the indexes of the image; if it is damaged, has anything but
files inside the folder, or their names are not, one by one, those in its list of sums, it is ignored, the package manager downloads everything, and the
new one takes its place.

**Packages.** All the configurations of a system share them. After the update, APT and Pacman only
receive a package if the updated indexes list that name with that same SHA-256: one from another
repository, with the same name, version and size, stays out. What is checked is a private copy in the
environment, and that copy is what they install: another run may replace the kept file in the meantime.
The copies take, in each environment, the space of the kept packages that its indexes list.
DNF and Zypper also receive copies, and check them themselves.

Only `shared/flatpak` is written directly, by `cache_fetch_flatpak`, one container at a time: OSTree
is made for that, and resumes an interrupted download. The app is then installed with this
repository as the *parent* of a new one: Flatpak still asks Flathub for the current version and
takes from here the objects it already has.

OSTree does not check those objects again when it takes them from there. That is why `ostree fsck`
reads the whole repository, once for all the environments. `shared/flatpak/checked` has the date of the
last check *that succeeded*, and two limits apply to it:

- after **24 hours**, the next run that prepares the runtimes checks everything again;
- up to **48 hours**, an environment accepts it and uses the repository, so that a run that began with a
  valid check does not lose it halfway. Only the age counts, not when the run began.

So an object damaged after a check could be used for up to 48 hours. Nor does the check see the objects that
no runtime refers to, or everything of a runtime whose download was interrupted.

Only if `ostree fsck` ends and names damaged or missing objects, and nothing else, are they removed and
downloaded, and everything is checked again. An interruption, a failure without a message or with an unknown one,
or an error of the disk is not taken for damage, and nothing is removed. Then, or if the objects cannot be
replaced, `checked` stays absent and nobody uses the repository: each environment downloads what it needs,
until a later check succeeds. If none does, delete `shared/flatpak`, as below.

Whoever uses the folder holds a shared `flock` on `shared/`; whoever cleans it must get an exclusive
one. Without anything running, any folder can be deleted: it will only be downloaded again.

```sh
flock --exclusive --nonblock "$BUILD_TEST_ROOT/shared" rm -r "$BUILD_TEST_ROOT/shared/flatpak"
```

`UBUNTU_MIRROR=http://HOST/ubuntu` uses a nearer mirror in Ubuntu's containers and machines, with the
same signatures.

```sh
python3 packaging/cache/test_cache.py        # tests, with Podman and without network
```
