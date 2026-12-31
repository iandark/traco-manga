#!/usr/bin/env python3
"""Tests the Linux artifacts, published or about to be, in disposable containers.

Runs the same way locally and in GitHub Actions; see README.md. Needs only
Python 3.11+, Podman (or Docker) and, to download releases, the GitHub CLI.
"""

import argparse
import fcntl
import fnmatch
import functools
import hashlib
import json
import os
import platform
import re
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time
import tomllib
import uuid
import zipfile
import zlib
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from pathlib import Path
from typing import NamedTuple
from xml.etree import ElementTree

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import release_files  # noqa: E402  the rules that the files and the reports of a release must follow
from release_files import verdict  # noqa: E402

RESULTS = HERE.parents[1] / "release-test-results"  # ignored by Git
LINT = "lint"  # pseudo-distribution that runs the format-specific linters
ARCH = "x86_64"  # the only one the project publishes
MARKS = {"pass": "✅", "fail": "❌", "error": "💥", "warn": "⚠️", "skip": "⏭️", "n/a": "—"}
BLOCKING = ("fail", "error")

# Checks guest.sh must report, in order. One that is missing never goes unnoticed.
COMMON = ["environment", "metadata", "install", "permissions", "libraries", "java", "tools",
          "desktop", "launch", "open-file", "open-pdf", "runtime-log", "uninstall", "residue", "upgrade"]
EXTRA = {"appimage": ["fuse"], "flatpak": ["sandbox"]}   # the ones of the Snap are in matrix.toml
# Where to look when one of these fails; the others point to the packaging.
APPLICATION = ("launch", "open-file", "open-pdf", "runtime-log", "server")

# In every report, so that a green one is not read as covering these.
NOT_COVERED = """\
A container shares the host's kernel and has no desktop session; the virtual machine of
the Snap has its own kernel, but no desktop either. These were **not tested** and need a
virtual machine with a desktop, or a manual test:

- mounting the AppImage with FUSE;
- Flatpak's and Snap's portals (file chooser, document access), and Flatpak's sandbox
  confinement (the Snap's is tested);
- Wayland (the app ran on X11, in Xvfb; only the Snap also ran on Wayland) and GPU rendering;
- menus, file associations and the system accent color in GNOME, KDE and others;
- extensions and online sources. The `server` check, where present, only covers the
  real Suwayomi-Server starting, answering and listing a local manga."""


class UsageError(Exception):
    """Invalid arguments, configuration or prerequisites."""


# --- Configuration and selection ---------------------------------------------


def load_config(path):
    with open(path, "rb") as file:
        config = tomllib.load(file)
    for key, distro in config["distros"].items():
        if distro["family"] not in config["families"]:
            raise UsageError(f"{key}: unknown family {distro['family']!r}")
        if unknown := set(distro["formats"]) - set(config["formats"]):
            raise UsageError(f"{key}: unknown formats {sorted(unknown)}")
    return config


def split_list(values, valid, what):
    """Accepts repeated and comma-separated values; empty or "all" selects everything."""
    chosen = [item.strip() for value in values or [] for item in value.split(",") if item.strip()]
    if not chosen or "all" in chosen:
        return list(valid)
    if unknown := [item for item in chosen if item not in valid]:
        raise UsageError(f"Unknown {what}: {', '.join(unknown)}. Valid: {', '.join(valid)}")
    return [item for item in valid if item in chosen]


def supports(config, distro, fmt):
    return fmt in (config["lint"] if distro == LINT else config["distros"][distro]["formats"])


def select(config, args):
    formats = split_list(args.format, list(config["formats"]), "format")
    names = [name for value in args.distro or [] for name in value.split(",")]
    names = [member for name in names for member in config["groups"].get(name.strip(), [name])]
    distros = split_list(names, [*config["distros"], LINT], "distribution")
    distros = [d for d in distros if any(supports(config, d, f) for f in formats)]
    if not distros:
        raise UsageError("No selected distribution supports the selected formats")
    return formats, distros


def expected_formats(config, args, formats, found):
    """The selected formats without the optional ones that are neither asked for by name nor
    in `found`: the formats of the files, of the SHA256SUMS, of GitHub's digests or, when
    merging, of the reports. For files that are not a new release: that one, see `published`, must
    have every format, whatever is found."""
    asked = {item.strip() for value in args.format or [] for item in value.split(",")}
    return [f for f in formats if f not in config["optional"]["formats"] or f in asked or f in found]


def published(release):
    """The version, if this names a release that has to follow packaging/release_files.py, or None. A tag
    begins with "v"; reports of local files, which may be only some of the formats, have the version."""
    return release[1:] if release.startswith("v") and release_files.has_all_formats(release) else None


def format_of(config, name):
    for fmt, patterns in config["formats"].items():
        if any(fnmatch.fnmatchcase(name, pattern) for pattern in patterns):
            return fmt
    return None


# --- Artifacts ---------------------------------------------------------------


def gh(*args):
    if not shutil.which("gh"):
        raise UsageError("Downloading a release needs the GitHub CLI (gh)")
    done = subprocess.run(["gh", *args], capture_output=True, text=True, timeout=900)
    if done.returncode:
        raise UsageError(f"gh {args[0]} {args[1]} failed: {done.stderr.strip()}")
    return done.stdout


def download_release(config, repo, tag, formats, dest, kept=None):
    """Downloads the published files. Without a tag, uses the latest stable release. The ones in
    `kept` with the digest GitHub recorded are not downloaded again."""
    if tag and not re.fullmatch(r"[A-Za-z0-9][\w.+-]*", tag):
        raise UsageError(f"Invalid release tag: {tag!r}")
    # Without a tag, gh ignores drafts and pre-releases.
    info = json.loads(gh("release", "view", *([tag] if tag else []), "--repo", repo,
                         "--json", "tagName,url,assets"))
    if tag and info["tagName"] != tag:
        raise UsageError(f"Asked for {tag}, but GitHub answered with {info['tagName']!r}")
    if version := published(info["tagName"]):   # only what a release has to have: see contract_problem
        packages = release_files.artifacts(version)
        wanted = {release_files.sums_name(version), *release_files.RECORDS, *(packages[fmt] for fmt in formats)}
        names = [a["name"] for a in info["assets"] if a["name"] in wanted]
    else:
        names = [a["name"] for a in info["assets"]
                 if a["name"].endswith("SHA256SUMS") or format_of(config, a["name"]) in formats]
    digests = {a["name"]: a["digest"] for a in info["assets"] if a.get("digest")}
    kept = kept and kept / info["tagName"]
    reused = [n for n in names if kept and n in digests and (kept / n).is_file()
              and digests[n] == f"sha256:{sha256(kept / n)}"]
    for name in reused:
        shutil.copyfile(kept / name, dest / name)
    if missing := [n for n in names if n not in reused]:
        patterns = [arg for name in missing for arg in ("--pattern", name)]
        gh("release", "download", info["tagName"], "--repo", repo, "--dir", str(dest), *patterns)
        if kept:
            kept.mkdir(parents=True, exist_ok=True)
            for name in missing:
                part = kept / f"{name}.{uuid.uuid4().hex}.part"
                shutil.copyfile(dest / name, part)
                part.replace(kept / name)
    return info["tagName"], info["url"], digests


def contract_problem(config, repo, tag, folder, formats):
    """Why the files of a new release do not follow the contract, or "". They are compared with what the
    release itself says, and that with the commit that GitHub has for its tag: not with this checkout.
    Also the ones that were not downloaded have to be there, by their names, and nothing else.
    A release from before the contract only has its sums, which inspect_artifacts requires."""
    if not (version := published(tag)):
        return ""
    names = release_files.artifacts(version)
    assets = [a["name"] for a in json.loads(gh("release", "view", tag, "--repo", repo, "--json", "assets"))["assets"]]
    wanted = {*release_files.published(version), release_files.sums_name(version)}
    if sorted(assets) != sorted(wanted):
        repeated = {name for name in assets if assets.count(name) > 1}
        return (f"The files of {tag}: missing: {', '.join(sorted(wanted - set(assets))) or 'none'}; "
                f"unexpected: {', '.join(sorted(set(assets) - wanted | repeated)) or 'none'}")
    try:
        commit = json.loads(gh("api", f"repos/{repo}/commits/{tag}"))["sha"]
        release_files.check_metadata(folder, version, commit, [names[fmt] for fmt in formats])
    except release_files.Problem as exc:
        return str(exc)
    return ""


def find_previous(repo, version):
    """Tag of the newest stable release older than this version, or None."""
    def number(tag):
        return tuple(int(n) for n in tag.removeprefix("v").split("."))
    releases = json.loads(gh("release", "list", "--repo", repo, "--exclude-drafts", "--exclude-pre-releases",
                             "--limit", "100", "--json", "tagName"))
    tags = [r["tagName"] for r in releases if re.fullmatch(r"v\d+\.\d+\.\d+", r["tagName"])]
    return max((t for t in tags if number(t) < number(version)), key=number, default=None)


def download_previous(config, repo, version, formats, dest, kept=None):
    """Files of the release that users would be upgrading from, by format."""
    tag = find_previous(repo, version)
    if not tag:
        return {}
    _, _, digests = download_release(config, repo, tag, formats, dest, kept)
    # The same rules as for the release that is tested: these are installed too.
    problem = contract_problem(config, repo, tag, dest, formats)
    artifacts = [a for a in inspect_artifacts(config, dest, formats, digests) if a["sha256"]]
    if problem or not all(runnable(a) for a in artifacts):
        raise UsageError(f"The files of {tag} do not match their checksums: "
                         + (problem or "; ".join(c["message"] for a in artifacts for c in a["checks"] if c["status"] != "pass")))
    return {a["format"]: dest / a["name"] for a in artifacts}


def sha256(path):
    with open(path, "rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def result(name, status, message="", seconds=0.0):
    return {"name": name, "status": status, "message": message, "seconds": round(seconds, 3)}


def read_sums(folder):
    """The checksum of each file listed in the SHA256SUMS of the folder, there or not."""
    sums = {}
    for path in folder.glob("*SHA256SUMS"):
        for line in path.read_text().splitlines():
            checksum, _, name = line.partition(" ")
            sums[name.strip().lstrip("*")] = checksum.lower()
    return sums


def missing_artifact(fmt, message):
    """Stands for a format that should have a file and does not, so that every report shows it."""
    return {"name": f"(no {fmt} artifact)", "format": fmt, "sha256": None, "size": 0,
            "checks": [result("present", "fail", message)]}


def inspect_artifacts(config, folder, formats, digests):
    """Lists the artifacts and checks their integrity, without opening them. The sum of a file only
    proves something against one that came from elsewhere: without any, the file fails."""
    sums = read_sums(folder)
    artifacts = []
    for path in sorted(p for p in folder.iterdir() if p.is_file()):
        fmt = format_of(config, path.name)
        if fmt not in formats:
            continue
        began = time.monotonic()
        actual = sha256(path)
        if not sums and path.name in digests:
            check = result("checksum", "skip", "No SHA256SUMS file next to the artifacts; see the digest")
        elif not sums:
            check = result("checksum", "fail", "No SHA256SUMS file next to the artifacts, nor any other reference")
        elif path.name not in sums:
            check = result("checksum", "fail", "Not listed in SHA256SUMS")
        elif sums[path.name] != actual:
            check = result("checksum", "fail", f"SHA256SUMS says {sums[path.name]}")
        else:
            check = result("checksum", "pass", "Matches SHA256SUMS", time.monotonic() - began)
        checks = [check]
        if path.name in digests:
            same = digests[path.name] == f"sha256:{actual}"
            checks.append(result("github-digest", "pass" if same else "fail",
                                 "Matches the digest GitHub recorded" if same else f"GitHub says {digests[path.name]}"))
        artifacts.append({"name": path.name, "format": fmt, "sha256": actual,
                          "size": path.stat().st_size, "checks": checks})
    for fmt in formats:
        if not any(a["format"] == fmt for a in artifacts):
            listed = [name for name in sums if format_of(config, name) == fmt]
            artifacts.append(missing_artifact(fmt, f"Listed in SHA256SUMS, but not there: {', '.join(listed)}" if listed
                                              else "The release does not have this format"))
    return artifacts


def find_version(tag, artifacts):
    for text in [tag or "", *(a["name"] for a in artifacts)]:
        if match := re.search(r"\d+\.\d+\.\d+", text):
            return match.group()
    raise UsageError("Could not infer the version; use --version")


# --- Cache -------------------------------------------------------------------


class Cache:
    """What packaging/cache/README.md describes: downloads kept in $BUILD_TEST_ROOT between runs, for
    any project. The environments read it and leave what is new for `keep`; they never write there."""

    def __init__(self, root, project):
        self.shared = root / "shared"
        self.releases = root / "projects" / project / "releases"
        self.workspaces = root / "workspaces"   # in the same file system, for `keep` to be atomic
        for folder in (self.shared, self.workspaces):
            folder.mkdir(parents=True, exist_ok=True)
        # Whoever cleans it needs this lock for itself. The system releases it when this ends.
        self.lock = os.open(self.shared, os.O_RDONLY)
        fcntl.flock(self.lock, fcntl.LOCK_SH)

    def close(self):
        os.close(self.lock)

    def mounts(self, release=None):
        """Everything or, for a virtual machine, which gets a copy, only what it can use."""
        if not release:
            return [(self.shared, "/cache")]
        wanted = [*self.shared.glob(f"packages/ubuntu-{release}-{ARCH}"), *self.shared.glob("snaps")]
        return [(path, f"/cache/{path.relative_to(self.shared)}") for path in wanted]

    def keep(self, folder):
        """Moves the downloads in, one by one, each in a single step."""
        for path in sorted(folder.rglob("*")):
            name = path.relative_to(folder)
            if (path.is_symlink() or not path.is_file() or path.suffix == ".part"
                    or name.parts[0] not in ("packages", "snaps", "downloads")):
                continue
            path.chmod(0o644)
            (self.shared / name).parent.mkdir(parents=True, exist_ok=True)
            path.replace(self.shared / name)


def flatpak_runtimes(paths):
    """The runtimes that Flatpak bundles declare, in the metadata at their beginning."""
    found = set()
    for path in paths:
        with open(path, "rb") as file:
            found.update(re.findall(rb"^runtime=([\w.]+/x86_64/[\w.]+)$", file.read(1 << 20), re.MULTILINE))
    return sorted(ref.decode() for ref in found)


def fetch_runtimes(config, engine, cache, bundles, output, timeout):
    """Downloads once what every Flatpak environment needs. If it fails, each one downloads it.
    Returns the bytes received, or None if unknown."""
    (cache.shared / "flatpak").mkdir(exist_ok=True)
    options = container_options(config, engine, "flatpak", {"CACHE_DIR": "/cache", "CACHE_NEW": "/out/cache"},
                                [(HERE.parent / "cache", "/tools"), *cache.mounts()])
    options += ["--volume", f"{cache.shared / 'flatpak'}:/flatpak"]
    name = None
    try:
        image = config["lint"]["deb"]["image"]
        engine.pull(image)
        name, code = engine.run(image, options, ["/tools/fetch-flatpak.sh", *flatpak_runtimes(bundles)],
                                output / "logs" / "flatpak-runtimes.log", timeout)
        if code != 0:
            log(f"Could not prepare the Flatpak runtimes (see logs/flatpak-runtimes.log): code {code}")
        with tempfile.TemporaryDirectory(dir=cache.workspaces) as scratch:
            scratch = Path(scratch)
            if problem := engine.copy(name, "/out/.", scratch):
                log(f"Could not copy the downloads of the Flatpak runtimes, so none is kept: {problem}")
                return None
            if code == 0:
                cache.keep(scratch / "cache")
            return read_number(scratch / "received")
    except (OSError, RuntimeError, subprocess.SubprocessError) as exc:
        log(f"Could not prepare the Flatpak runtimes: {exc}")
    finally:
        if name:
            engine.remove(name)
    return None


# --- Containers --------------------------------------------------------------


class Limits(NamedTuple):
    """How many containers and virtual machines may run at the same time; zero without any to run.
    If not together, the machines wait for the containers to end."""
    jobs: int
    vm_jobs: int
    together: bool


def concurrency(config, containers, machines, processors, available, total, jobs=None, vm_jobs=None):
    """The limits, from the processors and the memory in MiB, leaving part of it to the system. A
    machine takes its memory for itself. The containers may be one for each 2 GiB of the computer,
    since the memory is also the cache of the disk, and one for each two processors, if they fit in
    what is free besides the machines. `jobs` and `vm_jobs` are the person's choice."""
    reserve = max(2048, total // 8)
    usable = available - reserve
    machine, expected = config["vm"]["memory"] + 1024, config["limits"]["expected"]
    if machines and not vm_jobs and machine > min(available, total - reserve):
        raise UsageError(f"A virtual machine needs {machine} MiB of memory; this computer has {total}, {available} of them "
                         f"free, and {reserve} are for the system. Free some, leave out {', '.join(config['vm']['formats'])} "
                         "with --format, or use --vm-jobs 1 to try anyway")
    asked = jobs and vm_jobs
    if machines:
        vm_jobs = vm_jobs or max(1, min(machines, usable // 2 // machine, processors // config["vm"]["cpus"]))
    else:
        vm_jobs = 0
    together = bool(asked) or usable - vm_jobs * machine >= expected
    left = usable - vm_jobs * machine if together else usable
    if containers:
        jobs = jobs or max(1, min(containers, processors // 2, round(total / 2048), left // expected))
    else:
        jobs = 0
    return Limits(jobs, vm_jobs, together or not (jobs and vm_jobs))


def most_together(spans):
    """The largest number of (beginning, end) that overlap."""
    now = most = 0
    for _, change in sorted([(end, -1) for _, end in spans] + [(begin, 1) for begin, _ in spans]):
        now += change
        most = max(most, now)
    return most


def memory():
    """Available and total, in MiB."""
    values = dict(line.split(":") for line in Path("/proc/meminfo").read_text().splitlines())
    return tuple(int(values[key].split()[0]) // 1024 for key in ("MemAvailable", "MemTotal"))


class Engine:
    """Podman or Docker. Remembers its containers, to remove them in any outcome."""

    def __init__(self, name):
        candidates = ["podman", "docker"] if name == "auto" else [name]
        self.name = next((c for c in candidates if shutil.which(c)), None)
        if not self.name:
            raise UsageError(f"Container engine not found: {' or '.join(candidates)}")
        self.active = set()
        self.stopping = False
        self.lock = threading.Lock()
        self.image_locks = {}
        self.images = {}
        self.storage = self.volatile_storage() if self.name == "podman" else []

    def volatile_storage(self):
        """Options for the files of a container to not be forced to the disk one by one: each one
        is removed at the end, and installing packages is several times faster on a slow disk.
        They only apply to the command that receives them, and replace all those of the person."""
        try:
            store = json.loads(self.call("info", "--format", "{{json .Store}}").stdout)
            options = dict(store["graphOptions"] or {})
            if store["graphDriverName"] != "overlay" or store["graphStatus"]["Supports volatile"] != "true":
                return []
        except (ValueError, KeyError, subprocess.SubprocessError):
            return []
        if not all(isinstance(value, str) for value in options.values()):
            return []
        options["overlay.mountopt"] = ",".join(filter(None, [options.get("overlay.mountopt"), "volatile"]))
        return [f"--storage-opt={name}={value}" for name, value in options.items()]

    def call(self, *args, timeout=120):
        return subprocess.run([self.name, *args], capture_output=True, text=True, timeout=timeout)

    def copy(self, name, source, target):
        """From a stopped container. Returns what went wrong, or "": then, what is in the target may be
        incomplete. Mounting it without these options forces the whole disk to be written."""
        try:
            done = subprocess.run([self.name, *self.storage, "cp", f"{name}:{source}", str(target)], capture_output=True,
                                  text=True, timeout=600)
        except subprocess.TimeoutExpired:
            return "timed out"
        return (done.stderr.strip() or f"code {done.returncode}") if done.returncode else ""

    def pull(self, image):
        """Updates the image once per run and returns its digest."""
        with self.lock:
            lock = self.image_locks.setdefault(image, threading.Lock())
        with lock:
            if image not in self.images:
                try:
                    pulled = self.call("pull", "--quiet", image, timeout=1800)
                    problem = pulled.stderr.strip() if pulled.returncode else ""
                except subprocess.TimeoutExpired:
                    problem = "timed out"
                inspected = self.call("image", "inspect", "--format", "{{index .RepoDigests 0}}", image)
                if inspected.returncode:
                    raise RuntimeError(f"Could not download {image}: {problem}")
                if problem:
                    log(f"Using the local copy of {image}; the download failed: {problem}")
                self.images[image] = inspected.stdout.strip()
            return self.images[image]

    def run(self, image, options, command, log_path, timeout):
        """Runs a container to the end, keeping it for copy_out. None means timeout."""
        name = f"release-test-{uuid.uuid4().hex[:12]}"
        with self.lock:
            if self.stopping:
                raise RuntimeError("Interrupted")
            self.active.add(name)
        with open(log_path, "wb") as output:
            process = subprocess.Popen([self.name, *self.storage, "run", "--name", name, *options, image, *command],
                                       stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT)
            try:
                return name, process.wait(timeout)
            except subprocess.TimeoutExpired:
                self.call("kill", name)
                process.wait(60)
                return name, None

    def remove(self, *names):
        # Without the 10 s that Podman gives each one to finish; Docker gives none.
        now = ["--time", "0"] if self.name == "podman" else []
        done = self.call("rm", "--force", *now, "--volumes", *names)
        if done.returncode:
            log(f"Could not remove container {' '.join(names)}: {done.stderr.strip()}")
        with self.lock:
            self.active.difference_update(names)

    def stop_all(self):
        with self.lock:
            self.stopping = True
            names = list(self.active)
        if names:
            self.remove(*names)


def storage_folder(engine):
    """Where the engine keeps its images, volumes and containers, or why that is not known: (folder, problem)."""
    try:
        done = engine.call("info", "--format", "{{.Store.GraphRoot}}" if engine.name == "podman" else "{{.DockerRootDir}}")
    except (OSError, subprocess.SubprocessError) as exc:
        return None, f"{engine.name} info failed: {exc}"
    said = done.stdout.strip()
    if done.returncode:
        return None, f"{engine.name} info ended with code {done.returncode}: {done.stderr.strip()[:300] or 'it said nothing'}"
    if not said.startswith("/") or not Path(said).is_dir():
        return None, f"{engine.name} info does not give an existing folder: {said!r}"
    return Path(said), ""


def in_vm(config, fmt):
    return fmt in config["vm"]["formats"]


def kvm_problem(device="/dev/kvm"):
    """Why a virtual machine cannot start here, or "". Creates an empty one: a device that is there may
    still refuse, above all in a computer that is itself a virtual machine."""
    get_api_version, create_vm = 0xAE00, 0xAE01   # linux/kvm.h
    try:
        kvm = os.open(device, os.O_RDWR | os.O_CLOEXEC)
    except OSError as exc:
        return f"{device}: {exc.strerror}"
    try:
        if (version := fcntl.ioctl(kvm, get_api_version, 0)) != 12:
            return f"{device}: unknown version {version}"
        os.close(fcntl.ioctl(kvm, create_vm, 0))
    except OSError as exc:
        return f"{device} does not create machines: {exc.strerror}"
    finally:
        os.close(kvm)
    return ""


def vm_image(engine):
    """Builds the container image with QEMU; vm.sh downloads the system of the machine."""
    script = HERE.parent / "vm" / "build-image.sh"
    with engine.lock:
        built = subprocess.run([str(script), engine.name], capture_output=True, text=True, timeout=1800)
    if built.returncode:
        raise RuntimeError(f"Could not build the image of the virtual machine: {built.stderr.strip()}")
    return built.stdout.strip()


def vm_options(config, engine, release, environment, mounts):
    """A container with a virtual machine: vm.sh copies the files into it and passes the
    variables on. Without /dev/kvm the container does not start, which is an error of the
    environment, not of the artifact."""
    limits = config["vm"]
    # The container also holds QEMU itself.
    options = ["--device", "/dev/kvm", "--memory", f"{limits['memory'] + 1024}m", "--pids-limit", "2048",
               "--security-opt", "no-new-privileges", "--label", "release-test", "--volume", "traco-vm-images:/images"]
    for source, target in mounts:
        options += ["--volume", f"{source}:{target}:ro"]
    copied = sorted({"/" + target.split("/")[1] for _, target in mounts})
    processors = min(limits["cpus"], os.cpu_count())   # more than there are would only make it slower
    environment = {**environment, "VM_RELEASE": release, "VM_CPUS": str(processors),
                   "VM_MEMORY": str(limits["memory"]), "VM_COPY": " ".join(copied), "VM_ENV": " ".join(environment),
                   "VM_TIMEOUT": "0"}  # --timeout already covers the whole container
    for key, value in environment.items():
        options += ["--env", f"{key}={value}"]
    if engine.name == "podman":
        options += ["--http-proxy=false", "--security-opt", "label=disable"]
    return options


def container_options(config, engine, fmt, environment, mounts):
    options = ["--platform", "linux/amd64", "--entrypoint", "/bin/sh", "--user", "0",
               "--memory", config["limits"]["memory"], "--pids-limit", "2048",
               "--security-opt", "no-new-privileges", "--label", "release-test"]
    for source, target in mounts:
        options += ["--volume", f"{source}:{target}:ro"]
    for key, value in environment.items():
        options += ["--env", f"{key}={value}"]
    podman = engine.name == "podman"
    if podman:
        # Proxy variables may carry credentials, and Podman forwards them by default.
        options += ["--http-proxy=false", "--security-opt", "label=disable"]
    if fmt == "flatpak":
        # Flatpak creates its own sandbox (bubblewrap) inside the container, which
        # the default seccomp filter and the masked /proc prevent.
        options += ["--security-opt", "seccomp=unconfined",
                    "--security-opt", "unmask=ALL" if podman else "systempaths=unconfined"]
        if not podman:
            options += ["--security-opt", "apparmor=unconfined"]
    return options


def tests_server(config, distro, fmt):
    return distro != LINT and fmt in config["distros"][distro].get("server", [])


def expected_checks(config, distro, fmt):
    if distro == LINT:
        return ["lint"]
    if fmt == "snap":
        return config["snap"]["checks"]
    return COMMON + EXTRA.get(fmt, []) + (["server"] if tests_server(config, distro, fmt) else [])


def origin(check):
    """Tells a problem of the release from one of the test itself."""
    if check["status"] == "error":
        return "test environment"
    if check["name"] == "lint":
        return "linter"
    return "application" if check["name"] in APPLICATION else "packaging"


def parse_results(text, expected, problem):
    """Reads guest.sh's results and accounts for every expected check."""
    checks = []
    for line in text.splitlines():
        name, status, millis, message = (line.split("\t", 3) + [""] * 4)[:4]
        if status not in MARKS or not millis.isdigit():
            problem = problem or f"Unreadable result: {line!r}"
            continue
        checks.append(result(name, status, message, int(millis) / 1000))
    names = [c["name"] for c in checks]
    missing = [name for name in expected if name not in names]
    if repeated := {name for name in names if names.count(name) > 1}:
        problem = problem or f"Reported more than once: {', '.join(sorted(repeated))}"
        # One of each, the worst: a repeated name must not hide a failure.
        checks = [next(c for c in checks if c["name"] == name and c["status"] == verdict([k for k in checks if k["name"] == name]))
                  for name in dict.fromkeys(names)]
    if problem:
        checks.append(result("container", "error", problem))
    elif missing and not any(c["status"] in BLOCKING for c in checks):
        checks.append(result("container", "error", "The test ended early without saying why"))
    checks += [result(name, "skip", "Not run: an earlier check failed") for name in missing]
    return checks


def require_all(config, distro, fmt, checks, upgrade):
    """The Snap has to pass every check of matrix.toml, the only format of which that is asked. In the
    others, a check that a container cannot do, or an old package that does not install, is skipped.
    Without `upgrade`, whoever ran it left that check out; the report still does not serve to publish."""
    if fmt != "snap" or distro == LINT or any(c["status"] in BLOCKING for c in checks):
        return []
    required = [name for name in config["snap"]["checks"] if upgrade or name != "upgrade"]
    problem = release_files.unapproved([c for c in checks if upgrade or c["name"] != "upgrade"], required)
    return [result("required", "fail", f"Not every required check passed: {problem}")] if problem else []


def runnable(artifact):
    """A file is installed only if it exists and passed its integrity checks, at least one of them."""
    statuses = [c["status"] for c in artifact["checks"]]
    return bool(artifact["sha256"]) and "pass" in statuses and not set(statuses) & set(BLOCKING)


def read_number(path):
    text = path.read_text().strip() if path.is_file() else ""
    return int(text) if text.isdigit() else None


def keep_intact(folder):
    """After a copy that failed: deletes the results that do not match the sums guest.sh left with
    them. Returns whether all of them are there; without the whole list, none can be trusted."""
    path = folder / "results.sums"
    lines = path.read_text(errors="replace").splitlines() if path.is_file() else []
    sums = dict(reversed(line.split("  ", 1)) for line in lines if "  " in line) if lines[-1:] == ["complete"] else {}
    for file in [p for p in folder.iterdir() if p.is_file()]:
        if file.is_symlink() or sums.get(file.name) != sha256(file):
            file.unlink()
    return "results.tsv" in sums and all((folder / name).is_file() for name in sums)


def run_cell(config, engine, distro, artifact, folder, previous, sample, version, output, timeout, cache=None):
    """Tests one artifact in one environment. Never raises: problems become results."""
    fmt = artifact["format"]
    spec = config["lint"][fmt] if distro == LINT else config["distros"][distro]
    family = config["families"].get(spec["family"], {})
    cell_id = f"{distro}-{fmt}-{artifact['sha256'][:8]}"
    logs = output / "logs"
    log_path = logs / f"{cell_id}.log"
    cell = {"distro": distro, "distro_name": spec.get("name", "Linters"), "os": "",
            "image": f"Ubuntu {spec['vm']} virtual machine" if in_vm(config, fmt) else spec["image"],
            "format": fmt, "artifact": artifact["name"], "sha256": artifact["sha256"], "arch": ARCH,
            "log": f"logs/{cell_id}.log", "screenshots": [], "received": 0, "collection": "", "computer": ""}
    app = config["app"]
    environment = {
        "RT_FAMILY": spec["family"],
        "RT_BASE": " ".join(family.get("base", [])),
        "RT_PREREQUISITES": " ".join(spec["packages"] if distro == LINT else family.get(fmt, [])),
        "RT_TOOLS": " ".join(family.get("tools", [])),
        "RT_APP_ID": app["id"], "RT_BINARY": app["binary"], "RT_PACKAGE": app["package"],
        "RT_WINDOW_TITLE": app["window_title"], "RT_MIN_JAVA": str(app["min_java"]), "RT_VERSION": version,
        "RT_SERVER": "1" if tests_server(config, distro, fmt) else "",
        "RT_FORBIDDEN_LIBRARIES": " ".join(forbidden_libraries()),
        "RT_PDF_PAGES": " ".join(f"{name}={expected}" for name, expected in PDF_PAGES),
        "RT_TIFF_COLOR": TIFF_PAGE_COLOR, "RT_RAR_COLOR": RAR_PAGE_COLOR,
        "RT_SNAP_NAME": config["snap"]["name"],
        "RT_SNAP_PLUGS": " ".join(sorted(config["snap"]["plugs"])),
        "UBUNTU_MIRROR": os.environ.get("UBUNTU_MIRROR", ""),
    }
    target = f"/artifact/{artifact['name']}"
    mounts = [(HERE / "guest.sh", "/guest.sh"), (HERE.parent / "cache" / "guest.sh", "/cache.sh"),
              (folder / artifact["name"], target), (sample, "/work/sample.cbz"),
              (sample.with_suffix(".cbr"), "/work/sample.cbr"), (sample.with_suffix(".pdf"), "/work/sample.pdf"),
              (sample.with_name("damaged.pdf"), "/work/damaged.pdf")]
    # Tells "not requested" (None) from "no previous release has this format".
    environment["RT_UPGRADE"] = "" if previous is None else "1"
    if distro != LINT and previous and fmt in previous:
        environment["RT_PREVIOUS"] = f"/previous/{previous[fmt].name}"
        mounts.append((previous[fmt], environment["RT_PREVIOUS"]))
    began = time.monotonic()
    text, problem, name = "", "", None
    try:
        image = vm_image(engine) if in_vm(config, fmt) else engine.pull(spec["image"])
        if not in_vm(config, fmt):
            cell["image"] = image
        if cache:
            environment["CACHE_DIR"] = "/cache"
            mounts += cache.mounts(spec["vm"] if in_vm(config, fmt) else None)
        # Only the test itself counts; the first download of an image may be slow.
        began = time.monotonic()
        command = ["/guest.sh", LINT if distro == LINT else "test", fmt, target]
        if in_vm(config, fmt):
            options = vm_options(config, engine, spec["vm"], environment, mounts)
            command = ["sh", *command]
        else:
            options = container_options(config, engine, fmt, environment, mounts)
            image = spec["image"]
        name, code = engine.run(image, options, command, log_path, timeout)
        if code is None:
            problem = f"Timed out after {timeout} s"
        elif code:
            problem = f"The container ended with code {code}"
        with tempfile.TemporaryDirectory(dir=cache and cache.workspaces) as scratch:
            copied = Path(scratch)
            if lost := engine.copy(name, "/out/.", copied):
                whole = keep_intact(copied)
                cell["collection"] = (f"The copy from the container failed ({lost}). "
                                      + ("The results are whole; the downloads were not kept" if whole
                                         else "Only what matches its sum was used; the downloads were not kept"))
                log(f"{cell_id}: {cell['collection']}")
                if not whole:
                    problem = problem or f"Could not copy all the results: {lost}"
            if (copied / "results.tsv").is_file():
                text = (copied / "results.tsv").read_text(errors="replace")
            if (copied / "os-release").is_file():
                cell["os"] = os_version((copied / "os-release").read_text(errors="replace"))
            if (copied / "vm-image").is_file():
                cell["image"] = (copied / "vm-image").read_text(errors="replace").strip()
            cell["received"] = read_number(copied / "received") or 0
            if (copied / "computer").is_file():
                cell["computer"] = (copied / "computer").read_text(errors="replace").strip()
            # One that was stopped, or a machine that did not send everything, may have left half a file.
            if cache and not lost and code == 0 and (copied / "cache").is_dir():
                cache.keep(copied / "cache")
            for picture in sorted(copied.glob("*.png")):
                shutil.copyfile(picture, logs / f"{cell_id}-{picture.name}")
                cell["screenshots"].append(f"logs/{cell_id}-{picture.name}")
            for dump in sorted(copied.glob("*.xwd")):
                image = logs / f"{cell_id}-{dump.stem}.png"
                image.write_bytes(xwd_to_png(dump.read_bytes()))
                cell["screenshots"].append(f"logs/{image.name}")
    except (OSError, RuntimeError, ValueError, struct.error, subprocess.SubprocessError) as exc:
        problem = problem or str(exc)
    finally:
        if name:
            engine.remove(name)
    cell["checks"] = parse_results(text, expected_checks(config, distro, fmt), problem)
    cell["checks"] += require_all(config, distro, fmt, cell["checks"], previous is not None)
    cell["status"] = verdict(cell["checks"])
    ended = time.monotonic()
    cell["seconds"], cell["span"] = round(ended - began, 1), [began, ended]
    return cell


def os_version(text):
    values = dict(line.split("=", 1) for line in text.splitlines() if "=" in line)
    return values.get("PRETTY_NAME", "").strip('"')


# --- Images ------------------------------------------------------------------


def write_png(width, height, rgb):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    rows = b"".join(b"\0" + rgb[y * width * 3:(y + 1) * width * 3] for y in range(height))
    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")


def xwd_to_png(data):
    """Converts Xvfb's framebuffer (XWD, 32 bits per pixel, BGRX) to PNG."""
    width, height = struct.unpack_from(">II", data, 16)
    pixels = data[len(data) - width * height * 4:]
    if len(pixels) != width * height * 4:
        raise ValueError("Truncated screenshot")
    rgb = bytearray(width * height * 3)
    for target, source in enumerate((2, 1, 0)):
        rgb[target::3] = pixels[source::4]
    return write_png(width, height, bytes(rgb))


def forbidden_libraries():
    """Libraries the AppImage must not bundle, from the review in packaging/licenses."""
    review = HERE.parents[1] / "packaging" / "licenses" / "appimage-libraries.tsv"
    rows = (line.split("\t") for line in review.read_text().splitlines() if line and not line.startswith("#"))
    return sorted(row[0] for row in rows if len(row) > 1 and row[1] == "forbidden")


FIXTURES = HERE / "fixtures"
# Pages of the sample PDF, in order, and what guest.sh expects: the color on the screen,
# or "!" and the reason the app logs for a page that must fail alone (linux/src/pdf.rs,
# Error::kind) without taking the app down. Each solid color comes from a different kind
# of content, so that a page that does not decode shows a different screen.
PDF_PAGES = [
    ("vector", "ff00ff"),
    ("cmyk-jpeg", "ed1d24"),          # CMYK JPEG; color after hayro's CMYK to RGB conversion
    ("jpeg2000", "0000ff"),
    ("ccitt-scan", "00ff00"),         # 1-bit CCITT G4 mask, as in scanned documents
    ("huge-page", "00ffff"),          # 200 x 200 inches, drawn scaled down
    ("flate-bomb", "!too-large"),     # 2 GiB of zeros in a 2 MB stream
    ("jpeg2000-bomb", "!too-large"),  # 97-byte codestream that claims 100000 x 100000 pixels
    ("after-errors", "ffff00"),       # the reader keeps working after the failures
]
TIFF_PAGE_COLOR = "ff8000"
RAR_PAGE_COLOR = "0080ff"


def write_sample(path):
    """The files guest.sh opens: a comic with a magenta PNG page and an orange TIFF page; a
    real RAR (.cbr) with a blue page;
    the PDF described in PDF_PAGES next to it; and a damaged PDF."""
    with zipfile.ZipFile(path, "w") as comic:
        comic.writestr("1.png", write_png(600, 900, b"\xff\x00\xff" * (600 * 900)))
        comic.writestr("2.tif", write_tiff(600, 900, bytes.fromhex(TIFF_PAGE_COLOR) * (600 * 900)))
    rar = path.with_suffix(".cbr")
    rar.write_bytes(write_rar("1.png", write_png(600, 900, bytes.fromhex(RAR_PAGE_COLOR) * (600 * 900))))
    pdf = path.with_suffix(".pdf")
    pdf.write_bytes(write_pdf([pdf_page(kind) for kind, _ in PDF_PAGES]))
    damaged = path.with_name("damaged.pdf")
    damaged.write_bytes(write_pdf([pdf_page("vector")])[:200] + b"\x00garbage" * 50)
    for file in (path, rar, pdf, damaged):
        file.chmod(0o644)


def write_rar(name, data):
    """A RAR 4 archive with one file, stored: no free program makes RARs."""
    def block(kind, flags, fields=b"", content=b""):
        header = struct.pack("<BHH", kind, flags, 7 + len(fields)) + fields
        return struct.pack("<H", zlib.crc32(header) & 0xffff) + header + content
    encoded = name.encode()
    file = struct.pack("<IIBIIBBHI", len(data), len(data), 3, zlib.crc32(data), 0x5a210000, 20, 0x30,
                       len(encoded), 0o100644) + encoded
    return (b"Rar!\x1a\x07\0" + block(0x73, 0, bytes(6)) + block(0x74, 0x8000, file, data) + block(0x7b, 0x4000))


def write_tiff(width, height, rgb):
    """Uncompressed RGB TIFF, little-endian, one strip."""
    count = 9
    bits_offset = 8 + 2 + 12 * count + 4   # BitsPerSample's three values, after the directory
    data_offset = bits_offset + 6
    tags = [(256, 4, 1, width), (257, 4, 1, height), (258, 3, 3, bits_offset), (259, 3, 1, 1),
            (262, 3, 1, 2), (273, 4, 1, data_offset), (277, 3, 1, 3), (278, 4, 1, height), (279, 4, 1, len(rgb))]
    out = bytearray(b"II*\0" + struct.pack("<IH", 8, count))
    for tag, kind, number, value in tags:
        inline = struct.pack("<HH", value, 0) if kind == 3 and number == 1 else struct.pack("<I", value)
        out += struct.pack("<HHI", tag, kind, number) + inline
    out += struct.pack("<I", 0) + struct.pack("<HHH", 8, 8, 8)
    return bytes(out) + rgb


def pdf_page(kind):
    """(content stream, resources, MediaBox, objects) of one page of the sample PDF. Every page
    covers its MediaBox with one color."""
    box = (600, 900)
    image = None
    if kind == "vector":
        content = b"1 0 1 rg 0 0 600 900 re f"
    elif kind == "after-errors":
        content = b"1 1 0 rg 0 0 600 900 re f"
    elif kind == "huge-page":
        box = (14400, 14400)
        content = b"0 1 1 rg 0 0 14400 14400 re f"
    elif kind == "ccitt-scan":
        content = b"0 1 0 rg q 600 0 0 900 0 0 cm /Im0 Do Q"
        image = (b"/Width 64 /Height 64 /ImageMask true /Filter /CCITTFaxDecode "
                 b"/DecodeParms << /K -1 /Columns 64 /Rows 64 >> /Decode [1 0]",
                 (FIXTURES / "black-64x64.g4").read_bytes())
    elif kind == "cmyk-jpeg":
        content = b"q 600 0 0 900 0 0 cm /Im0 Do Q"
        image = (b"/Width 64 /Height 64 /ColorSpace /DeviceCMYK /BitsPerComponent 8 /Decode [1 0 1 0 1 0 1 0] /Filter /DCTDecode",
                 (FIXTURES / "cmyk.jpg").read_bytes())
    elif kind == "jpeg2000":
        content = b"q 600 0 0 900 0 0 cm /Im0 Do Q"
        image = (b"/Width 64 /Height 64 /Filter /JPXDecode", (FIXTURES / "blue.jp2").read_bytes())
    elif kind == "flate-bomb":
        content = b"q 600 0 0 900 0 0 cm /Im0 Do Q"
        side = 26755  # 26755^2 x 3 bytes: 2 GiB once decoded
        image = (b"/Width %d /Height %d /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode" % (side, side),
                 compressed_zeros(2048 << 20))
    elif kind == "jpeg2000-bomb":
        content = b"q 600 0 0 900 0 0 cm /Im0 Do Q"
        codestream = bytes.fromhex(
            "ff4fff5100290000000186a0000186a00000000000000000000186a0000186a00000000000000000000107"
            "0101ff52000c00000001000004040001ff5c00044040ff90000a0000000000000001ff9300000000000000"
            "000000000000000000ffd9")
        image = (b"/Width 10 /Height 10 /ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /JPXDecode", codestream)
    else:
        raise ValueError(kind)
    return content, box, image


@functools.cache
def compressed_zeros(size):
    packer = zlib.compressobj(9)
    zeros = bytes(1 << 20)
    return b"".join(packer.compress(zeros) for _ in range(size >> 20)) + packer.flush()


def write_pdf(pages):
    """A PDF with the given pages; offsets and the cross-reference table are computed."""
    objects = [b"<< /Type /Catalog /Pages 2 0 R >>", None]
    kids = []
    for content, (width, height), image in pages:
        page = len(objects) + 1
        kids.append(b"%d 0 R" % page)
        resources = b"<< /XObject << /Im0 %d 0 R >> >>" % (page + 2) if image else b"<< >>"
        objects.append(b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 %d %d] /Resources %s /Contents %d 0 R >>"
                       % (width, height, resources, page + 1))
        objects.append(b"<< /Length %d >>\nstream\n%s\nendstream" % (len(content), content))
        if image:
            info, data = image
            objects.append(b"<< /Type /XObject /Subtype /Image %s /Length %d >>\nstream\n" % (info, len(data))
                           + data + b"\nendstream")
    objects[1] = b"<< /Type /Pages /Kids [%s] /Count %d >>" % (b" ".join(kids), len(kids))
    out, offsets = bytearray(b"%PDF-1.5\n"), []
    for number, body in enumerate(objects, 1):
        offsets.append(len(out))
        out += b"%d 0 obj\n%s\nendobj\n" % (number, body)
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objects) + 1)
    out += b"".join(b"%010d 00000 n \n" % offset for offset in offsets)
    out += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objects) + 1, xref)
    return bytes(out)


# --- Reports -----------------------------------------------------------------


def account_for_missing(config, report):
    """Adds the cells that should exist and do not: those of a job that died, and those never started
    because their file failed its integrity checks."""
    done = {(c["distro"], c["artifact"]) for c in report["cells"]}
    for distro in report["distros"]:
        for artifact in report["artifacts"]:
            fmt = artifact["format"]
            if not artifact["sha256"] or not supports(config, distro, fmt) or (distro, artifact["name"]) in done:
                continue
            if runnable(artifact):
                check = result("container", "error", "No result: the environment did not finish")
            else:
                check = result("integrity", "skip", "Not run: the file failed its integrity checks")
            name = "Linters" if distro == LINT else config["distros"][distro]["name"]
            report["cells"].append({
                "distro": distro, "distro_name": name, "os": "", "image": "", "format": fmt,
                "artifact": artifact["name"], "sha256": artifact["sha256"], "arch": ARCH, "log": "",
                "screenshots": [], "seconds": 0, "status": check["status"], "checks": [check]})


def finish(config, report):
    account_for_missing(config, report)
    order = [(d, f) for d in report["distros"] for f in report["formats"]]
    report["cells"].sort(key=lambda c: (order.index((c["distro"], c["format"])), c["artifact"]))
    for artifact in report["artifacts"]:
        artifact["status"] = verdict(artifact["checks"])
    units = report["artifacts"] + report["cells"]
    report["summary"] = {s: sum(u["status"] == s for u in units) for s in ("pass", "warn", "fail", "error", "skip")}
    # Nothing tested is not success.
    failed = not report["cells"] or any(u["status"] in BLOCKING for u in units)
    report["status"] = "fail" if failed else "pass"


def merge_artifacts(artifacts):
    """One entry per file. Each check keeps its worst result in any report, so the outcome does not
    depend on the order in which the reports are read."""
    rank = {status: i for i, status in enumerate(("error", "fail", "warn", "pass", "skip"))}
    merged = {}
    for artifact in artifacts:
        known = merged.setdefault(artifact["name"], {**artifact, "checks": []})
        checks = {c["name"]: c for c in known["checks"]}
        for check in artifact["checks"]:
            kept = checks.get(check["name"])
            if kept is None or rank[check["status"]] < rank[kept["status"]]:
                checks[check["name"]] = check
        if known["sha256"] != artifact["sha256"]:
            checks["same-file"] = result("same-file", "fail", "The file changed between jobs")
        known["checks"] = list(checks.values())
    return list(merged.values())


def merge(config, reports, formats, distros):
    if not reports:
        raise UsageError("No report.json found")
    for key in ("release", "commit"):
        if len(found := {r.get(key, "") for r in reports}) > 1:
            raise UsageError(f"The reports are not of the same {key}: {', '.join(sorted(repr(f) for f in found))}")
    # From different attempts of the same run, yes; twice the same environment, no: one would hide the other.
    pairs = [(c["distro"], c["format"], c["artifact"]) for r in reports for c in r["cells"]]
    if repeated := sorted({f"{pair[1]} on {pair[0]}" for pair in pairs if pairs.count(pair) > 1}):
        raise UsageError(f"More than one result for: {', '.join(repeated)}")
    artifacts = merge_artifacts(a for r in reports for a in r["artifacts"] if a["format"] in formats)
    artifacts += [missing_artifact(f, "No report has an artifact of this format")
                  for f in formats if not any(a["format"] == f for a in artifacts)]
    merged = {**reports[0], "formats": formats, "distros": distros, "artifacts": artifacts,
              "cells": [c for r in reports for c in r["cells"] if c["distro"] in distros and c["format"] in formats],
              "started": min(r["started"] for r in reports), "seconds": max(r["seconds"] for r in reports)}
    if len(reports) > 1:   # each one had its own computer
        for key in ("jobs", "vm_jobs", "together", "observed", "prepared"):
            merged.pop(key, None)
    finish(config, merged)
    return merged


def cell_text(text):
    """Escapes text from logs, which comes from the tested artifacts."""
    text = re.sub(r"[\x00-\x1f]", " ", text)
    text = text.replace("&", "&amp;").replace("<", "&lt;").replace("|", "\\|").replace("`", "'")
    return text if len(text) <= 400 else text[:400] + "…"


def usage(report):
    """Lines about how much ran at the same time and was downloaded."""
    if "jobs" not in report:
        return []
    lines = [f"- Limit at the same time: {report['jobs']} containers, {report['vm_jobs']} virtual machines"
             + ("" if report.get("together", True) else ", one kind after the other for lack of memory")]
    if "observed" in report:
        lines.append(f"- Most seen at the same time: {report['observed']['containers']} containers, "
                     f"{report['observed']['machines']} virtual machines")
    lines.append(f"- Received by the environments: {sum(c.get('received', 0) for c in report['cells']) / 1e6:.0f} MB, "
                 f"{'reusing what earlier runs left' if report['cache'] else 'without reusing earlier runs'}")
    if "prepared" in report:
        lines.append("- Received before them, to prepare the Flatpak runtimes: "
                     + ("unknown" if report["prepared"] is None else f"{report['prepared'] / 1e6:.0f} MB"))
    return [*lines, "- Not counted: images, the previous release and what this computer downloaded by itself"]


def to_markdown(config, report):
    lines = [f"# Release tests: {report['release']}", "",
             f"**{'❌ Failed' if report['status'] == 'fail' else '✅ Passed'}** · "
             + " · ".join(f"{MARKS[s]} {n} {s}" for s, n in report["summary"].items() if n), "",
             f"- Source: {report['source']}",
             *([f"- Commit: {cell_text(report['commit'])}"] if report.get("commit") else []),
             f"- Started: {report['started']}",
             f"- Duration: {report['seconds']:.0f} s", f"- Architecture: {ARCH}",
             f"- Engine: {report['engine']}",
             *usage(report), "",
             "## Matrix", "", "| Distribution | " + " | ".join(report["formats"]) + " |",
             "|---" * (len(report["formats"]) + 1) + "|"]
    for distro in report["distros"]:
        cells = [c for c in report["cells"] if c["distro"] == distro]
        name = "Linters (advisory)" if distro == LINT else config["distros"][distro]["name"]
        versions = sorted({c["os"] for c in cells if c["os"]}) if distro != LINT else []
        row = [name + (f" ({', '.join(versions)})" if versions else "")]
        for fmt in report["formats"]:
            found = [c for c in cells if c["format"] == fmt]
            if found:
                skipped = sum(k["status"] == "skip" for c in found for k in c["checks"])
                row.append(" ".join(f"{MARKS[c['status']]} {c['status']}" for c in found)
                           + (f", {skipped} not tested" if skipped else ""))
            else:
                row.append("— n/a" if not supports(config, distro, fmt) else "⏭️ no artifact")
        lines.append("| " + " | ".join(cell_text(v) for v in row) + " |")
    lines += ["", "n/a: the format does not apply to the distribution. Skipped checks and n/a do not count as passed.", "",
              "## Artifacts", "", "| Artifact | SHA-256 | Integrity |", "|---|---|---|"]
    for artifact in report["artifacts"]:
        checks = "; ".join(f"{MARKS[c['status']]} {c['name']}: {c['message']}" for c in artifact["checks"])
        lines.append(f"| {cell_text(artifact['name'])} | {artifact['sha256'] or '—'} | {cell_text(checks)} |")

    checked = [(a["name"], a["format"], k) for a in report["artifacts"] for k in a["checks"]]
    checked += [(c["distro_name"], c["format"], k) for c in report["cells"] for k in c["checks"]]
    problems = [p for p in checked if p[2]["status"] in (*BLOCKING, "warn")]
    lines += ["", "## Problems", ""]
    if problems:
        lines += ["| | Origin | Distribution or artifact | Format | Check | Details |", "|---|---|---|---|---|---|"]
        for where, fmt, check in sorted(problems, key=lambda p: p[2]["status"] == "warn"):
            lines.append(f"| {MARKS[check['status']]} | {origin(check)} | {cell_text(where)} | {fmt} | {check['name']} "
                         f"| {cell_text(check['message'])} |")
    else:
        lines.append("None.")

    lines += ["", "## Not covered", "", NOT_COVERED, "", "## Details"]
    for cell in report["cells"]:
        lines += ["", f"<details><summary>{MARKS[cell['status']]} {cell['distro_name']} · {cell['format']} · "
                  f"{cell['seconds']:.0f} s</summary>", "",
                  f"- Artifact: {cell_text(cell['artifact'])}", f"- SHA-256: {cell['sha256']}",
                  f"- System: {cell_text(cell['os'] or 'unknown')} ({cell['arch']})", f"- Image: {cell['image']}",
                  f"- Log: {cell['log'] or 'none'}",
                  f"- Received: {cell.get('received', 0) / 1e6:.0f} MB",
                  *([f"- Seen from inside: {cell_text(cell['computer'])}"] if cell.get("computer") else []),
                  *([f"- Collection: {cell_text(cell['collection'])}"] if cell.get("collection") else []),
                  *(f"- Screenshot: {s}" for s in cell["screenshots"]), "",
                  "| Check | Result | Time | Details |", "|---|---|---|---|"]
        lines += [f"| {c['name']} | {MARKS[c['status']]} {c['status']} | {c['seconds']:.1f} s | {cell_text(c['message'])} |"
                  for c in cell["checks"]]
        lines += ["", "</details>"]
    return "\n".join(lines) + "\n"


def to_junit(report, output):
    root = ElementTree.Element("testsuites", name=f"release-test {report['release']}")
    units = [(f"artifact.{a['format']}", a["name"], a["checks"], "") for a in report["artifacts"]]
    units += [(f"{c['distro']}.{c['format']}", c["artifact"], c["checks"], c["log"]) for c in report["cells"]]
    for name, artifact, checks, log_name in units:
        count = {s: sum(c["status"] == s for c in checks) for s in MARKS}
        suite = ElementTree.SubElement(
            root, "testsuite", name=name, tests=str(len(checks)), failures=str(count["fail"]),
            errors=str(count["error"]), skipped=str(count["skip"]), time=f"{sum(c['seconds'] for c in checks):.3f}")
        for check in checks:
            case = ElementTree.SubElement(suite, "testcase", classname=f"{name}.{artifact}", name=check["name"],
                                          time=f"{check['seconds']:.3f}")
            message = re.sub(r"[^\t\n\r\x20-\ud7ff\ue000-\ufffd]", "?", check["message"])
            tag = {"fail": "failure", "error": "error", "skip": "skipped"}.get(check["status"])
            if tag:
                ElementTree.SubElement(case, tag, message=message)
            elif message:
                prefix = "WARNING: " if check["status"] == "warn" else ""
                ElementTree.SubElement(case, "system-out").text = prefix + message
        if log_name and (output / log_name).is_file():
            ElementTree.SubElement(suite, "system-out").text = f"Full log: {log_name}"
    ElementTree.indent(root)
    return ElementTree.tostring(root, encoding="unicode", xml_declaration=True)


def write_reports(config, report, output):
    output.mkdir(parents=True, exist_ok=True)
    (output / "report.json").write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
    (output / "report.md").write_text(to_markdown(config, report))
    (output / "junit.xml").write_text(to_junit(report, output))


# --- Commands ----------------------------------------------------------------


def log(message):
    print(message, file=sys.stderr, flush=True)


def reserve(output, empty=True):
    """Creates the folder and locks it for this process, before anything is written there. The lock is
    on the folder itself and leaves no file; the system releases it when this ends."""
    output.mkdir(parents=True, exist_ok=True)
    lock = os.open(output, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if empty and any(output.iterdir()):
            # Old logs and screenshots mixed with new results would mislead.
            raise UsageError(f"{output} is not empty; remove it or choose another --output")
    except BlockingIOError:
        os.close(lock)
        raise UsageError(f"{output} is in use by another run; choose another --output") from None
    except UsageError:
        os.close(lock)
        raise
    return lock


def new_folder(parent):
    """A name that no other run has, even if it began in the same second."""
    name = time.strftime("%Y%m%d-%H%M%S")
    for suffix in ("", *(f"-{n}" for n in range(2, 100))):
        try:
            (parent / (name + suffix)).mkdir(parents=True)
            return parent / (name + suffix)
        except FileExistsError:
            continue
    raise UsageError(f"Could not create a folder in {parent}")


def command_list(config, args):
    formats, distros = select(config, args)
    if args.json:
        print(json.dumps(distros))
        return 0
    for distro in distros:
        spec = {"name": "Linters", "image": "(one per format)"} if distro == LINT else config["distros"][distro]
        applicable = [f for f in formats if supports(config, distro, f)]
        print(f"{distro:12} {spec['name']:22} {', '.join(applicable):36} {spec['image']}")
    return 0


def command_preflight(config, args):
    """Says what this computer has and, before anything is downloaded, whether the virtual machines
    asked for can run. An optional format that was not asked for by name requires nothing."""
    formats, distros = select(config, args)
    formats = expected_formats(config, args, formats, ())
    machines = [(d, f) for d in distros for f in formats if in_vm(config, f) and supports(config, d, f)]
    engine = Engine(args.engine)
    folder, unknown = storage_folder(engine)
    disk = shutil.disk_usage(folder).free >> 20 if folder else 0
    available, total = memory()
    kvm = kvm_problem()
    vendor = Path("/sys/class/dmi/id/sys_vendor")
    lines = [f"Computer: {vendor.read_text().strip() if vendor.is_file() else 'unknown'}, Linux {platform.release()}",
             f"Processors: {os.cpu_count()}", f"Memory: {available} MiB available of {total}",
             f"Disk for {engine.name}: " + (f"{disk} MiB free in {folder}" if folder else f"unknown; {unknown}"), f"KVM: {kvm or 'creates machines'}",
             f"Virtual machines asked for: {', '.join(f'{f} on {d}' for d, f in machines) or 'none'}"]
    problems = []
    if machines:
        problems += [kvm] if kvm else []
        try:
            concurrency(config, 0, 1, os.cpu_count(), available, total)
        except UsageError as exc:
            problems.append(str(exc))
        if unknown:   # the free space of another disk would say nothing
            problems.append(f"Could not tell where {engine.name} keeps its files: {unknown}")
        elif disk < config["vm"]["disk"]:
            problems.append(f"A virtual machine needs {config['vm']['disk']} MiB of disk; there are {disk}")
    lines += [f"PROBLEM: {problem}" for problem in problems]
    print("\n".join(lines), flush=True)
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text("\n".join(lines) + "\n")
    return 1 if problems else 0


def command_run(config, args):
    formats, distros = select(config, args)
    if platform.machine() != ARCH:
        raise UsageError(f"The artifacts are for {ARCH}; this machine is {platform.machine()}")
    timeout = args.timeout or config["limits"]["timeout"]
    if any(n is not None and n < 1 for n in (args.jobs, args.vm_jobs, args.timeout)):
        raise UsageError("--jobs, --vm-jobs and --timeout must be positive")
    engine = Engine(args.engine)
    output = (args.output or new_folder(RESULTS)).resolve()
    reserved = reserve(output)
    try:
        return run_matrix(config, args, engine, formats, distros, output, timeout)
    finally:
        os.close(reserved)
        if not args.output and not any(output.iterdir()):   # it stopped before the first environment
            output.rmdir()


def run_matrix(config, args, engine, formats, distros, output, timeout):
    started, began = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), time.monotonic()
    root = os.environ.get("BUILD_TEST_ROOT")
    cache = Cache(Path(root).resolve(), config["app"]["repo"].split("/")[1]) if root and args.cache else None
    with tempfile.TemporaryDirectory(prefix="release-test-", dir=cache and cache.workspaces) as scratch:
        scratch = Path(scratch)
        if args.artifacts:
            folder, tag, source, digests = args.artifacts.resolve(), None, "local files", {}
            if not folder.is_dir():
                raise UsageError(f"Not a folder: {folder}")
        else:
            folder = scratch / "artifacts"
            folder.mkdir()
            tag, source, digests = download_release(config, args.repo or config["app"]["repo"],
                                                    args.release, formats, folder)
        if not (tag and published(tag)):
            names = [*digests, *read_sums(folder), *(p.name for p in folder.iterdir())]
            formats = expected_formats(config, args, formats, {format_of(config, name) for name in names})
        artifacts = inspect_artifacts(config, folder, formats, digests)
        if tag:
            problem = contract_problem(config, args.repo or config["app"]["repo"], tag, folder, formats)
            for artifact in artifacts if published(tag) else ():   # with a problem, none is installed
                artifact["checks"].append(result("release-contract", "fail" if problem else "pass",
                                                 problem or "The release has all the records, and they match"))
        version = args.version or find_version(tag, artifacts)
        commit_file = folder / "SOURCE_COMMIT"  # written by build-local.sh
        source_commit = commit_file.read_text().strip() if commit_file.is_file() else ""
        previous = None
        if args.upgrade:
            (scratch / "previous").mkdir()
            previous = download_previous(config, args.repo or config["app"]["repo"], version, formats,
                                         scratch / "previous", cache and cache.releases)
        sample = scratch / "sample.cbz"
        write_sample(sample)

        cells = []
        # By format, so that environments of the same distribution, which share packages, rarely
        # start together.
        work = [(d, a) for a in artifacts for d in distros if runnable(a) and supports(config, d, a["format"])]
        machines = [w for w in work if in_vm(config, w[1]["format"])]
        containers = [w for w in work if w not in machines]
        jobs, vm_jobs, together = concurrency(config, len(containers), len(machines), os.cpu_count(), *memory(),
                                              args.jobs, args.vm_jobs)
        log(f"Testing {tag or version} ({source}) with {engine.name}: up to {jobs} containers and {vm_jobs} virtual "
            f"machines at a time{'' if together else ', first the containers, for lack of memory for both'}, "
            f"{f'cache in {root}' if cache else 'without cache'}")
        (output / "logs").mkdir()
        for artifact in artifacts:
            if artifact["sha256"] and not runnable(artifact):
                log(f"Not testing {artifact['name']}: it failed its integrity checks")
        # The containers in which the app downloads its server run one at a time: it has 300 s, and
        # together they would split the network. They take one of the places.
        servers = [w for w in containers if "server" in expected_checks(config, w[0], w[1]["format"])]
        alone = bool(servers) and jobs > 1
        with (ThreadPoolExecutor(max(1, jobs - alone)) as pool, ThreadPoolExecutor(1) as server_pool,
              ThreadPoolExecutor(max(1, vm_jobs)) as vm_pool):
            def start(chosen):
                return [(vm_pool if (d, a) in machines else server_pool if alone and (d, a) in servers else pool).submit(
                    run_cell, config, engine, d, a, folder, previous, sample, version, output, timeout, cache)
                    for d, a in chosen]
            bundles = [folder / a["name"] for d, a in work if a["format"] == "flatpak" and d != LINT]
            waiting, fetch = [], None   # for the runtimes, which only need to be downloaded once
            if cache and bundles:
                waiting = [w for w in work if w[1]["format"] == "flatpak"]
                if previous and "flatpak" in previous:
                    bundles.append(previous["flatpak"])
                fetch = pool.submit(fetch_runtimes, config, engine, cache, bundles, output, timeout)
            later = [] if together else machines
            pending = {*start([w for w in work if w not in waiting and w not in later]), *([fetch] if fetch else [])}
            try:
                while pending:
                    done, pending = wait(pending, return_when=FIRST_COMPLETED)
                    if fetch in done:
                        done.remove(fetch)
                        pending.update(start(waiting))
                    if not pending:
                        pending.update(start(later))
                        later = []
                    for cell in (future.result() for future in done):
                        cells.append(cell)
                        log(f"[{len(cells)}/{len(work)}] {MARKS[cell['status']]} {cell['distro']} {cell['format']} "
                            f"({cell['seconds']:.0f} s)")
                        for check in cell["checks"]:
                            if check["status"] in BLOCKING:
                                log(f"    {check['name']}: {check['message'][:300]}")
            except BaseException:
                for each in (pool, server_pool, vm_pool):
                    each.shutdown(wait=False, cancel_futures=True)
                engine.stop_all()
                raise

    spans = {kind: [c.pop("span") for c in cells if in_vm(config, c["format"]) == kind] for kind in (False, True)}
    report = {"release": tag or version, "source": source, "commit": source_commit, "started": started,
              "seconds": round(time.monotonic() - began, 1), "engine": engine.name,
              "jobs": jobs, "vm_jobs": vm_jobs, "together": together, "cache": bool(cache),
              "observed": {"containers": most_together(spans[False]), "machines": most_together(spans[True])},
              **({"prepared": fetch.result()} if fetch else {}),
              "formats": formats, "distros": distros, "artifacts": artifacts, "cells": cells}
    finish(config, report)
    write_reports(config, report, output)
    if cache:
        cache.close()
    log(f"{report['status'].upper()}: {output}/report.md")
    return 1 if report["status"] == "fail" else 0


def command_merge(config, args):
    formats, distros = select(config, args)
    paths = sorted(args.folder.rglob("report.json"))
    reports = [release_files.read_json(p) for p in paths]
    for path, report in zip(paths, reports):
        release_files.check_report(path, report)
    # Never by file name: the entry of a missing artifact has none.
    if not any(published(r["release"]) for r in reports):
        formats = expected_formats(config, args, formats, {f for r in reports for f in r["formats"]}
                                   | {a["format"] for r in reports for a in r["artifacts"]})
    report = merge(config, reports, formats, distros)
    reserved = reserve(args.output, empty=False)
    try:
        for path in paths:
            if (path.parent / "logs").is_dir():  # uploading artifacts drops empty folders
                shutil.copytree(path.parent / "logs", args.output / "logs", dirs_exist_ok=True)
        write_reports(config, report, args.output)
    finally:
        os.close(reserved)
    log(f"{report['status'].upper()}: {args.output}/report.md")
    return 1 if report["status"] == "fail" else 0


def parse_args(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--config", type=Path, default=HERE / "matrix.toml", help="matrix file")
    selection = argparse.ArgumentParser(add_help=False)
    selection.add_argument("--format", action="append", metavar="LIST", help="formats, separated by commas (default: all)")
    selection.add_argument("--distro", action="append", metavar="LIST",
                           help=f"distributions, separated by commas; {LINT!r} runs the linters (default: all)")
    commands = parser.add_subparsers(dest="command", required=True)

    run = commands.add_parser("run", parents=[selection], help="test a release or local files")
    source = run.add_mutually_exclusive_group()
    source.add_argument("--release", metavar="TAG", help="release to download (default: the latest stable one)")
    source.add_argument("--artifacts", type=Path, metavar="FOLDER", help="test the files in a local folder")
    run.add_argument("--repo", metavar="OWNER/REPO", help="where to download from (default: the one in the matrix file)")
    run.add_argument("--version", help="expected version (default: from the tag or the file names)")
    run.add_argument("--no-upgrade", dest="upgrade", action="store_false",
                     help="do not test the upgrade from the previous release")
    run.add_argument("--jobs", type=int, metavar="N",
                     help="containers at the same time (default: from the free memory and the processors)")
    run.add_argument("--vm-jobs", type=int, metavar="N", help="virtual machines at the same time, besides them")
    run.add_argument("--no-cache", dest="cache", action="store_false",
                     help="ignore BUILD_TEST_ROOT: download everything, except the images of the engine")
    run.add_argument("--timeout", type=int, metavar="SECONDS", help="limit for each environment")
    run.add_argument("--engine", choices=["auto", "podman", "docker"], default="auto")
    run.add_argument("--output", type=Path, metavar="FOLDER",
                     help=f"where to write the reports (default: a new folder in {RESULTS})")
    run.set_defaults(function=command_run)

    show = commands.add_parser("list", parents=[selection], help="show the matrix")
    show.add_argument("--json", action="store_true", help="only the distribution ids, for GitHub Actions")
    show.set_defaults(function=command_list)

    before = commands.add_parser("preflight", parents=[selection], help="check that this computer can run the virtual machines")
    before.add_argument("--engine", choices=["auto", "podman", "docker"], default="auto")
    before.add_argument("--output", type=Path, metavar="FILE", help="also write there what was found")
    before.set_defaults(function=command_preflight)

    join = commands.add_parser("merge", parents=[selection], help="join the reports of several runs")
    join.add_argument("folder", type=Path)
    join.add_argument("--output", type=Path, default=Path("release-test-report"))
    join.set_defaults(function=command_merge)
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    # Cancelling in GitHub Actions sends SIGTERM; clean up as with Ctrl+C.
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    try:
        return args.function(load_config(args.config), args)
    except (UsageError, release_files.Problem) as exc:
        log(f"Error: {exc}")
        return 2
    except KeyboardInterrupt:
        log("Interrupted; containers removed")
        return 130


if __name__ == "__main__":
    sys.exit(main())
