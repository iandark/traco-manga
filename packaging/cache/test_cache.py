"""Tests of guest.sh, without network. Needs Podman, for the packages, and ostree, for the runtimes.

    python3 packaging/cache/test_cache.py
"""

import hashlib
import io
import os
import shutil
import subprocess
import tarfile
import tempfile
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
IMAGE = "docker.io/library/debian:stable"
SYSTEM = "packages/debian-13-x86_64"
ARCHIVES = "var/cache/apt/archives"


def sha256(data):
    return hashlib.sha256(data).hexdigest()


class Guest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.kept, self.new = self.root / "kept", self.root / "new"
        for path in (self.kept, self.new, self.root / "repo"):
            path.mkdir()

    def write(self, path, data):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)

    def files(self, folder):
        return {str(p.relative_to(folder)) for p in folder.rglob("*") if p.is_file()}

    def run_here(self, script, cache=True, path="/usr/bin:/bin", **environment):
        return subprocess.run(["sh", "-euc", f". {HERE}/guest.sh; {script}"], cwd=self.root, capture_output=True, text=True,
                              env={"PATH": path, **environment, "CACHE_DIR": str(self.kept) if cache else "", "CACHE_NEW": str(self.new)})

    def run_in_container(self, script, cache=True, image=IMAGE, volumes=()):
        done = subprocess.run(
            ["podman", "run", "--rm", "--network", "none", "--security-opt", "label=disable",
             "--volume", f"{HERE}/guest.sh:/guest.sh:ro", "--volume", f"{self.kept}:/cache:ro", "--volume", f"{self.new}:/new",
             "--volume", f"{self.root}/repo:/repo:ro", *(f"--volume={volume}" for volume in volumes),
             "--env", f"CACHE_DIR={'/cache' if cache else ''}", "--env", "CACHE_NEW=/new",
             image, "sh", "-euc", f". /guest.sh; {script}"], capture_output=True, text=True, timeout=120)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return done.stdout


class Downloads(Guest):
    def test_only_an_intact_file_is_reused(self):
        good = sha256(b"good")
        for content, code in ((b"good", 0), (b"goof", 1), (b"", 1), (None, 1)):
            with self.subTest(content):
                path = self.kept / "downloads" / good / "file"
                path.unlink(missing_ok=True)
                if content is not None:
                    self.write(path, content)
                self.assertEqual(self.run_here(f"cache_get {good} file && cat file").returncode, code)

    def test_only_a_complete_file_is_kept(self):
        self.write(self.root / "file", b"good")
        self.assertEqual(self.run_here(f"cache_put {sha256(b'other')} file").returncode, 0)
        self.assertEqual(self.files(self.new), set())
        self.run_here(f"cache_put {sha256(b'good')} file")
        self.assertEqual(self.files(self.new), {f"downloads/{sha256(b'good')}/file"})

    def test_a_damaged_one_is_replaced(self):
        self.write(self.kept / "downloads" / sha256(b"good") / "file", b"bad!")
        self.write(self.root / "file", b"good")
        self.run_here(f"cache_put {sha256(b'good')} file")
        self.assertEqual(self.files(self.new), {f"downloads/{sha256(b'good')}/file"})

    def test_crates_follow_the_lock_file(self):
        """Another version, or another content for the same version, is another file."""
        self.write(self.root / "Cargo.lock", (
            '[[package]]\nname = "own"\nversion = "1.0.0"\n\n'
            f'[[package]]\nname = "a"\nversion = "1.0.0"\nsource = "x"\nchecksum = "{sha256(b"a1")}"\n\n'
            f'[[package]]\nname = "a"\nversion = "2.0.0"\nsource = "x"\nchecksum = "{sha256(b"a2")}"\n').encode())
        self.write(self.kept / "downloads" / sha256(b"a1") / "a-1.0.0.crate", b"a1")
        self.write(self.kept / "downloads" / sha256(b"old a2") / "a-2.0.0.crate", b"old a2")
        self.run_here("cache_restore_crates Cargo.lock cargo; cache_restore_crates Cargo.lock builder by-sum")
        self.assertEqual(self.files(self.root / "cargo"), {"a-1.0.0.crate"})
        self.assertEqual(self.files(self.root / "builder"), {f"{sha256(b'a1')}/a-1.0.0.crate"})
        self.write(self.root / "cargo" / "a-2.0.0.crate", b"a2")
        self.run_here("cache_save_crates Cargo.lock cargo")
        self.assertEqual(self.files(self.new), {f"downloads/{sha256(b'a2')}/a-2.0.0.crate"})

    def test_without_cache_nothing_happens(self):
        self.write(self.root / "file", b"good")
        self.write(self.kept / "downloads" / sha256(b"good") / "file", b"good")
        self.assertEqual(self.run_here(f"cache_get {sha256(b'good')} other", cache=False).returncode, 1)
        done = self.run_here(f"cache_put {sha256(b'good')} file; cache_restore_indexes; cache_save_packages; cache_restore_snaps; "
                             "cache_save_snaps; cache_use_flatpak nowhere; cache_restore_rust 1.0.0", cache=False)
        self.assertEqual((done.returncode, self.files(self.new)), (0, set()), done.stderr)


# APT with only the repositories in /repo, which are folders with a list of packages.
APT = ("rm -rf /etc/apt/sources.list* /var/lib/apt/lists/*; mkdir -p /etc/apt/sources.list.d; "
       "for r in /repo/*; do echo \"deb [trusted=yes] copy:$r ./\"; done > /etc/apt/sources.list; ")


class Packages(Guest):
    def package(self, name, content, sum_of=None):
        self.write(self.kept / SYSTEM / ARCHIVES / name, content)
        self.write(self.kept / SYSTEM / "sums" / name, f"{sha256(sum_of or content)}  ./{name}\n".encode())

    def repository(self, name, **packages):
        """A repository with these packages, each one with its version and content."""
        text = "".join(f"Package: {package}\nVersion: {version}\nArchitecture: amd64\nFilename: ./{package}.deb\n"
                       f"Size: {len(content)}\nSHA256: {sha256(content)}\nDescription: a\n SHA256: not this\n\n"
                       for package, (version, content) in packages.items())
        self.write(self.root / "repo" / name / "Packages", text.encode())

    def indexes(self):
        """The only file of indexes, among the new ones."""
        found = list((self.new / SYSTEM).glob("indexes-*"))
        self.assertEqual(len(found), 1, self.files(self.new))
        return found[0]

    def keep_new(self):
        shutil.copytree(self.new, self.kept, dirs_exist_ok=True)
        shutil.rmtree(self.new / "packages")

    def test_restores_only_what_the_indexes_list_and_is_intact(self):
        self.repository("a", good=("1", b"good"), epoch=("1:2", b"epoch"), damaged=("1", b"good"), other=("1", b"this one"),
                        ambiguous=("1", b"in a"), same=("1", b"same"), unlisted=("1", b"x"))
        self.repository("b", ambiguous=("1", b"in b"), same=("1", b"same"))
        self.package("good_1_amd64.deb", b"good")
        self.package("epoch_1%3a2_amd64.deb", b"epoch")
        self.package("same_1_amd64.deb", b"same")
        self.package("damaged_1_amd64.deb", b"bad!", sum_of=b"good")
        self.package("other_1_amd64.deb", b"that one")   # same name, version and size, from another repository
        self.package("ambiguous_1_amd64.deb", b"in a")
        self.package("good_0_amd64.deb", b"older")
        self.write(self.kept / SYSTEM / ARCHIVES / "unlisted_1_amd64.deb", b"x")   # interrupted before its sum
        for other in ("debian-12-x86_64", "debian-13-aarch64", "ubuntu-24.04-x86_64"):
            self.write(self.kept / "packages" / other / ARCHIVES / "unlisted_1_amd64.deb", b"x")
            self.write(self.kept / "packages" / other / "sums/unlisted_1_amd64.deb", f"{sha256(b'x')}  ./unlisted_1_amd64.deb\n".encode())
        found = self.run_in_container(APT + f"cache_update > /dev/null; cd /{ARCHIVES}; grep . *.deb").split()
        self.assertEqual(found, ["epoch_1%3a2_amd64.deb:epoch", "good_1_amd64.deb:good", "same_1_amd64.deb:same"])

    def test_pacman(self):
        system = self.kept / "packages/arch-rolling-x86_64"
        folder = "var/cache/pacman/pkg"
        entries = {}
        for name, listed, there in (("good-1:2-1-any.pkg.tar.zst", b"good", b"good"), ("other-1-1-any.pkg.tar.zst", b"this one", b"that one"),
                                    ("old-1-1-any.pkg.tar.zst", None, b"old")):
            for file, content in ((name, there), (name + ".sig", b"signature")):
                self.write(system / folder / file, content)
                self.write(system / "sums" / file, f"{sha256(content)}  ./{file}\n".encode())
            if listed:
                entries[name.split("-")[0] + "-1/desc"] = f"%FILENAME%\n{name}\n\n%NAME%\n{name.split('-')[0]}\n\n%VERSION%\n1-1\n\n%SHA256SUM%\n{sha256(listed)}\n\n"
        with tarfile.open(self.root / "repo" / "core.db", "w:gz") as tar:
            for name, text in entries.items():
                entry = tarfile.TarInfo(name)
                entry.size = len(text)
                tar.addfile(entry, io.BytesIO(text.encode()))
        found = self.run_in_container("printf '[options]\\nSigLevel = Never\\nArchitecture = auto\\n[core]\\nServer = file:///repo\\n' > /etc/pacman.conf; "
                                      f"cache_update > /dev/null; ls /{folder}; cache_save_packages", image="docker.io/library/archlinux:latest").split()
        self.assertEqual(found, ["good-1:2-1-any.pkg.tar.zst", "good-1:2-1-any.pkg.tar.zst.sig"])
        self.assertEqual({name.split("-")[0] for name in os.listdir(self.new / "packages/arch-rolling-x86_64")}, {"indexes", "sums", "var"})

    def replaced_while_in_use(self, system, folder, build, configure, install, image):
        """Two packages that differ only in the content: the one of this repository must be installed."""
        made = self.run_in_container(build, image=image, volumes=[f"{self.root}:/made"])
        own, other = self.root / "own", self.root / "other"
        names = sorted(p.name for p in own.iterdir())
        self.assertEqual((names, len(names)), (sorted(p.name for p in other.iterdir()), 1), made)
        name = names[0]
        contents = [(path / name).read_bytes() for path in (own, other)]
        self.assertEqual(len(contents[0]), len(contents[1]))
        self.assertNotEqual(*contents)
        published = self.root / "published"
        for root, content in ((self.kept, contents[0]), (published, contents[1])):
            self.write(root / system / folder / name, content)
            self.write(root / system / "sums" / name, f"{sha256(content)}  ./{name}\n".encode())
        # What another run does, as a command, and one that does it when the script calls another command.
        self.write(self.root / "publish", b"""#!/bin/sh
[ ! -e /tmp/published ] || exit 0
: > /tmp/published
cd /published && find . -type f | while read -r f; do /usr/bin/cp "$f" "/shared/$f.part" && /usr/bin/mv "/shared/$f.part" "/shared/$f"; done
""")
        kept = self.kept / system / folder / name
        for moment, command in (("before the copy", "cp"), ("before the check", "sha256sum"), ("before the installation", None)):
            with self.subTest(moment):
                self.write(kept, contents[0])
                self.write(self.kept / system / "sums" / name, f"{sha256(contents[0])}  ./{name}\n".encode())
                hook = "" if command is None else (
                    f"mkdir -p /usr/local/bin; printf '#!/bin/sh\\ncase \"$*\" in *{'pkg.kept*|*archives.kept' if command == 'cp' else 'wanted'}*) "
                    f"sh /publish ;; esac\\nexec /usr/bin/{command} \"$@\"\\n' > /usr/local/bin/{command}; chmod +x /usr/local/bin/{command}; ")
                said = self.run_in_container(
                    configure + hook + f"cache_update > /dev/null; ls /{folder}; [ -e /tmp/published ] && echo during || sh /publish; "
                    f"{install} > /dev/null; cat /usr/share/x", image=image,
                    volumes=[f"{self.kept}:/shared", f"{published}:/published:ro", f"{self.root}/publish:/publish:ro", f"{own}:/own:ro"]).split()
                self.assertEqual(kept.read_bytes(), contents[1])   # it was replaced
                self.assertEqual(said[-1], "own", said)
                self.assertEqual("during" in said, command is not None)
                self.assertEqual(name in said, command != "cp")   # the other one was left out, and downloaded

    def test_apt_installs_what_was_checked(self):
        build = ("for w in own other; do mkdir -p /b/$w/DEBIAN /b/$w/usr/share /made/$w; printf '%-5s\\n' $w > /b/$w/usr/share/x; "
                 "printf 'Package: x\\nVersion: 1\\nArchitecture: amd64\\nMaintainer: t\\nDescription: t\\n' > /b/$w/DEBIAN/control; "
                 "SOURCE_DATE_EPOCH=1 dpkg-deb -Znone --build /b/$w /made/$w/x_1_amd64.deb; done")
        configure = ("mkdir -p /r && cp /own/x_1_amd64.deb /r/ && { dpkg-deb --field /r/x_1_amd64.deb; echo 'Filename: ./x_1_amd64.deb'; "
                     "echo \"Size: $(stat -c %s /r/x_1_amd64.deb)\"; echo \"SHA256: $(sha256sum /r/x_1_amd64.deb | cut -d' ' -f1)\"; } > /r/Packages; "
                     "rm -rf /etc/apt/sources.list* /var/lib/apt/lists/*; mkdir -p /etc/apt/sources.list.d; "
                     "echo 'deb [trusted=yes] copy:/r ./' > /etc/apt/sources.list; ")
        self.replaced_while_in_use(SYSTEM, ARCHIVES, build, configure, "apt-get install -y x", IMAGE)

    def test_pacman_installs_what_was_checked(self):
        build = ("for w in own other; do mkdir -p /b/$w/usr/share /made/$w; printf '%-5s\\n' $w > /b/$w/usr/share/x; "
                 "printf 'pkgname = x\\npkgbase = x\\npkgver = 1-1\\npkgdesc = t\\nsize = 6\\narch = any\\n' > /b/$w/.PKGINFO; "
                 "tar -C /b/$w -cf /made/$w/x-1-1-any.pkg.tar .PKGINFO usr; done")
        configure = ("mkdir -p /r && cp /own/x-1-1-any.pkg.tar /r/ && repo-add -q /r/core.db.tar.gz /r/x-1-1-any.pkg.tar > /dev/null 2>&1; "
                     "printf '[options]\\nSigLevel = Never\\nArchitecture = auto\\n[core]\\nServer = file:///r\\n' > /etc/pacman.conf; ")
        self.replaced_while_in_use("packages/arch-rolling-x86_64", "var/cache/pacman/pkg", build, configure,
                                   "pacman -S --noconfirm x", "docker.io/library/archlinux:latest")

    def test_saves_only_what_is_new_and_complete(self):
        self.repository("a", known=("1", b"known"), damaged=("1", b"good"))
        self.package("known_1_amd64.deb", b"known")
        self.package("damaged_1_amd64.deb", b"bad!", sum_of=b"good")
        self.run_in_container(APT + f"cache_update; cd /{ARCHIVES}; mkdir -p partial; printf half > partial/half_1_amd64.deb; "
                              "printf new > new_1%3a2_amd64.deb; printf good > damaged_1_amd64.deb; : > lock; cache_save_packages")
        self.assertEqual(self.files(self.new / SYSTEM) - {self.indexes().name}, {f"{folder}/{name}_amd64.deb" for folder in (ARCHIVES, "sums")
                                                       for name in ("new_1%3a2", "damaged_1")})
        self.assertEqual((self.new / SYSTEM / "sums/new_1%3a2_amd64.deb").read_text(), f"{sha256(b'new')}  ./new_1%3a2_amd64.deb\n")

    def test_indexes_are_kept_together_and_only_if_they_changed(self):
        self.repository("a", x=("1", b"x"))
        update = APT + "echo old > /var/lib/apt/lists/of_the_image; cache_update; "
        self.run_in_container(update + "echo half > /var/lib/apt/lists/partial/x; cache_save_packages")
        with tarfile.open(self.indexes()) as tar:
            names = tar.getnames()
            self.assertEqual(names[0], ".sums")
            self.assertTrue([name for name in names if "_Packages" in name], names)
            self.assertFalse([name for name in names if "partial" in name])
        self.keep_new()
        self.run_in_container(update + "[ -f /run/cache-state/restored ]; ! ls /var/lib/apt/lists/of_the_image 2> /dev/null; cache_save_packages")
        self.assertEqual(self.files(self.new), set())
        self.repository("a", x=("2", b"x2"))
        self.run_in_container(update + "cache_save_packages")
        self.indexes()

    def test_damaged_indexes_are_replaced(self):
        self.repository("a", x=("1", b"x"))
        self.repository("b", z=("1", b"z"))   # two files, to repeat one instead of another
        self.run_in_container(APT + "cache_update; cache_save_packages")
        name = self.indexes().name
        good = self.indexes().read_bytes()
        self.keep_new()

        def tar_with(change, listed=lambda sums: sums):
            """The same files, after `change` receives their list, and all with valid sums, unless `listed`
            changes their lines."""
            with tarfile.open(fileobj=io.BytesIO(good)) as tar:
                entries = [(m, tar.extractfile(m).read()) for m in tar.getmembers()][1:]
            entries = change(entries)
            out = io.BytesIO()
            with tarfile.open(fileobj=out, mode="w") as tar:
                sums = "".join(listed([f"{sha256(data)}  {m.name}\n" for m, data in entries])).encode()
                head = tarfile.TarInfo(".sums")
                for m, data in [(head, sums), *entries]:
                    m.size = len(data) if m.isfile() else 0
                    tar.addfile(m, io.BytesIO(data) if m.isfile() else None)
            return out.getvalue()

        def link(entries):
            entry = tarfile.TarInfo("./link")
            entry.type, entry.linkname = tarfile.SYMTYPE, "/etc"
            return [*entries, (entry, b"")]

        def without_sum():
            out = io.BytesIO(good)
            with tarfile.open(fileobj=out, mode="a") as tar:
                entry = tarfile.TarInfo("./extra")
                entry.size = 1
                tar.addfile(entry, io.BytesIO(b"x"))
            return out.getvalue()

        def same(entries):
            return entries

        def renamed(name):
            """The first file once more, with a name that leads to the same place."""
            def change(entries):
                entry = tarfile.TarInfo(name(entries[0][0].name))
                return [*entries, (entry, entries[0][1])]
            return change

        changed = good.replace(b"Package: x", b"Package: y")
        self.assertNotEqual(changed, good)
        for what, content in (("empty", b""), ("half of it", good[:1000]), ("not a tar", b"x" * 20000), ("changed inside", changed),
                              ("a file without a sum", without_sum()), ("a link", tar_with(link)),
                              ("a path outside", tar_with(lambda e: [*e, (tarfile.TarInfo("../../../../outside"), b"x")])),
                              ("an absolute path", tar_with(lambda e: [*e, (tarfile.TarInfo("/outside"), b"x")])),
                              # The sums that there are, here, all match: only the names tell.
                              ("a sum repeated instead of another", tar_with(same, lambda s: [s[0], *s[:-1]])),
                              ("the same, written in another way", tar_with(same, lambda s: [s[0].replace("  ./", "  "), *s[:-1]])),
                              ("a repeated sum", tar_with(same, lambda s: [s[0], *s])),
                              ("a sum without a file", tar_with(same, lambda s: [*s, f"{sha256(b'x')}  ./missing\n"])),
                              ("a file without a sum, and a sum without a file",
                               tar_with(same, lambda s: [*s[:-1], f"{sha256(b'x')}  ./missing\n"])),
                              ("a repeated file", tar_with(renamed(lambda n: n))),
                              ("a repeated file, written in another way", tar_with(renamed(lambda n: n.removeprefix("./")))),
                              ("a path that is not simple", tar_with(renamed(lambda n: "./x/./" + n.removeprefix("./")))),
                              ("no sums", tar_with(same, lambda s: [])),
                              ("a line that is not a sum", tar_with(same, lambda s: [*s, "x\n"]))):
            with self.subTest(what):
                (self.kept / SYSTEM / name).write_bytes(content)
                self.run_in_container(APT + "cache_update 2>&1 | grep 'is damaged'; [ ! -e /outside ]; [ ! -e /run/cache-state/restored ]; "
                                      "ls /var/lib/apt/lists/*_Packages*; [ ! -e /var/lib/apt/lists.kept ]; cache_save_packages")
                self.assertEqual(self.indexes().name, name)   # a good one again
                shutil.rmtree(self.new / "packages")
        (self.kept / SYSTEM / name).write_bytes(tar_with(lambda entries: entries))   # the test itself makes good ones
        self.run_in_container(APT + "cache_update; [ -e /run/cache-state/restored ]")

    def test_incomplete_update_is_a_failure_and_keeps_nothing(self):
        self.repository("a", x=("1", b"x"))
        self.run_in_container(APT + "echo 'deb [trusted=yes] copy:/missing ./' >> /etc/apt/sources.list; "
                              "code=0; cache_update || code=$?; [ $code != 0 ]; cache_save_packages")
        self.assertEqual(self.files(self.new), set())

    def test_other_repositories_have_other_indexes(self):
        """And another mirror of the same ones does not."""
        script = (
            "a=/etc/apt/sources.list.d; mkdir -p $a; rm -f /etc/apt/sources.list $a/*; "
            "say() { echo \"$1 $(cache_sources)\"; }; "
            "ubuntu() { printf '# comment\\nURIs: %s\\nSuites: noble\\n\\nURIs: %s\\nSuites: noble-security\\n' $1 $2 > $a/ubuntu.sources; }; "
            "ubuntu http://archive.ubuntu.com/ubuntu/ http://security.ubuntu.com/ubuntu/; say official; "
            "export UBUNTU_MIRROR=http://10.0.0.1/ubuntu; use_ubuntu_mirror; grep -q 10.0.0.1 $a/ubuntu.sources; say mirror; "
            "echo 'deb http://ppa.example/ubuntu noble main' > $a/ppa.list; say ppa; "
            "echo 'deb http://ppa.example/other noble main' > $a/ppa.list; say other; "
            "rm $a/*; mkdir -p /etc/yum.repos.d; printf '[x]\\nname=X\\nbaseurl=http://x\\n' > /etc/yum.repos.d/x.repo; say dnf; "
            "printf '[x]\\nname=Y\\nbaseurl=http://x\\nkeeppackages=1\\n' > /etc/yum.repos.d/x.repo; say renamed; "
            "printf '[x]\\nname=X\\nbaseurl=http://y\\n' > /etc/yum.repos.d/x.repo; say changed")
        found = dict(line.split() for line in self.run_in_container(script).splitlines())
        self.assertEqual((found["official"], found["dnf"]), (found["mirror"], found["renamed"]))
        self.assertEqual(len(set(found.values())), 5, found)

    def test_the_build_updates_the_indexes_once(self):
        """The script that build-local.sh runs in the container, up to its first installation."""
        script = (HERE.parent / "build-local.sh").read_text().split("<<'CONTAINER'\n")[1].split("\nCONTAINER\n")[0]
        self.write(self.root / "work" / "build.sh", script.encode())
        with tarfile.open(self.root / "work" / "source.tar", "w") as tar:
            tar.add(HERE.parent, "packaging")
        self.repository("a", x=("1", b"x"))
        # The real apt-get, except that the first installation ends the script.
        shim = ("mkdir -p /usr/local/bin; printf '#!/bin/sh\\ncase \"$1\" in update|install) echo \"$*\" | cut -c1-25 >> /new/calls ;; esac\\n"
                "[ \"$1\" != install ] || exit 42\\nexec /usr/bin/apt-get \"$@\"\\n' > /usr/local/bin/apt-get; chmod +x /usr/local/bin/apt-get; ")
        broken = "echo 'deb [trusted=yes] copy:/missing ./' >> /etc/apt/sources.list; "
        run = "code=0; env KIND={} sh /work/build.sh > /dev/null 2>&1 || code=$?; echo $code"
        for cache in (True, False):
            for kind in ("linux", "flatpak"):
                for change, code, calls in (("", "42", ["update --error-on=any", "install --yes build-essen"]),
                                            (broken, None, ["update --error-on=any"])):
                    with self.subTest(cache=cache, kind=kind, broken=bool(change)):
                        (self.new / "calls").unlink(missing_ok=True)
                        said = self.run_in_container(APT + change + shim + run.format(kind), cache=cache,
                                                     volumes=[f"{self.root}/work:/work:ro"]).strip()
                        self.assertEqual((self.new / "calls").read_text().splitlines(), calls)
                        self.assertTrue(said == code if code else said not in ("0", "42"), said)
        # By itself, as in the workflow, it is the one that updates.
        tool = "sh /packaging/install-build-deps.sh"
        for arguments, change, code, calls in (("linux", "", "42", ["update --error-on=any", "install --yes build-essen"]),
                                               ("linux", broken, "100", ["update --error-on=any"]),
                                               ("linux --no-update", "", "42", ["install --yes build-essen"]),
                                               ("linux --other", "", "2", [])):
            with self.subTest(arguments, broken=bool(change)):
                (self.new / "calls").write_text("")
                said = self.run_in_container(APT + change + shim + f"code=0; {tool} {arguments} > /dev/null 2>&1 || code=$?; echo $code",
                                             cache=False, volumes=[f"{HERE.parent}:/packaging:ro"]).strip()
                self.assertEqual((said, (self.new / "calls").read_text().splitlines()), (code, calls))

    def test_the_container_cannot_change_the_cache(self):
        self.package("good_1_amd64.deb", b"good")
        self.run_in_container("! rm -rf /cache/packages 2> /dev/null; ! touch /cache/x 2> /dev/null")
        self.assertEqual(self.files(self.kept), {f"{SYSTEM}/{ARCHIVES}/good_1_amd64.deb", f"{SYSTEM}/sums/good_1_amd64.deb"})


@unittest.skipUnless(shutil.which("ostree"), "needs ostree")
class Runtimes(Guest):
    """The check of the kept runtimes, with the real ostree and a stand-in for Flatpak."""

    def setUp(self):
        super().setUp()
        self.flathub, self.repo = self.root / "flathub", self.kept / "flatpak" / "repo"
        self.checked = self.kept / "flatpak" / "checked"
        self.ostree("init", "--mode=archive", repo=self.flathub)
        for name in ("a", "b"):
            self.write(self.root / name / "file", f"runtime {name}\n".encode())
            self.ostree("commit", "--canonical-permissions", "-b", f"runtime/{name}/x86_64/1", str(self.root / name), repo=self.flathub)
        self.write(self.root / "bin" / "flatpak", f"""#!/bin/sh
echo "$*" >> {self.root}/calls
case "$*" in
    remote-add*) [ -d "$FLATPAK_USER_DIR/repo" ] || {{ mkdir -p "$FLATPAK_USER_DIR"
        ostree init --repo="$FLATPAK_USER_DIR/repo" --mode=bare-user-only
        ostree remote add --repo="$FLATPAK_USER_DIR/repo" --no-gpg-verify flathub file://{self.flathub}; }} ;;
    install*) for ref; do :; done; [ ! -e {self.root}/offline ] && ostree pull --repo="$FLATPAK_USER_DIR/repo" flathub "$ref" ;;
esac
""".encode())
        self.write(self.root / "bin" / "ostree", f"""#!/bin/sh
[ "$1" != fsck ] || echo "fsck$(for a; do [ "$a" != --delete ] || echo " --delete"; done)" >> {self.root}/calls
[ "$1" != fsck ] || [ ! -e {self.root}/fsck ] || . {self.root}/fsck   # what it does instead
[ "$1" != fsck ] || [ ! -e {self.root}/broken ] || {{ echo "error: opening repo: Input/output error" >&2; exit 1; }}
exec {shutil.which("ostree")} "$@"
""".encode())
        for name in ("flatpak", "ostree"):
            (self.root / "bin" / name).chmod(0o755)

    def ostree(self, *args, repo=None):
        return subprocess.run([shutil.which("ostree"), args[0], f"--repo={repo or self.repo}", *args[1:]], capture_output=True, text=True)

    def fetch(self, *refs):
        calls = self.root / "calls"
        calls.unlink(missing_ok=True)
        done = self.run_here(f"cache_fetch_flatpak {' '.join(refs)}", path=f"{self.root}/bin:/usr/bin:/bin", CACHE_FLATPAK=str(self.repo.parent))
        self.calls = calls.read_text().splitlines()
        return done.returncode, sum(c.startswith("fsck") for c in self.calls), done.stderr

    def used(self):
        """Whether an installation would take the runtimes from there."""
        config = self.root / "installation" / "repo" / "config"
        self.write(config, b"[core]\nmode=x\n")
        self.assertEqual(self.run_here(f"cache_use_flatpak {self.root}/installation").returncode, 0)
        return f"parent={self.repo}" in config.read_text()

    def expire(self):
        os.utime(self.checked, (0, 0))

    def damage(self, runtime, action):
        listed = self.ostree("ls", "-C", f"flathub:runtime/{runtime}/x86_64/1", "/file").stdout.split()
        path = self.repo / "objects" / listed[4][:2] / f"{listed[4][2:]}.file"
        path.unlink()
        if action != "remove":
            path.write_text("damaged")

    def whole(self):
        return self.ostree("fsck", "--all").returncode == 0 and not list((self.repo / "state").glob("*.commitpartial"))

    def test_once_a_day(self):
        self.assertFalse(self.checked.exists())
        self.assertEqual(self.fetch("a/x86_64/1")[:2], (0, 1))
        self.assertTrue(self.checked.read_text() and self.used())
        self.assertEqual(self.fetch("a/x86_64/1", "b/x86_64/1")[:2], (0, 0))
        self.expire()
        self.assertFalse(self.used())
        self.assertEqual(self.fetch("a/x86_64/1")[:2], (0, 1))
        self.assertTrue(self.used())

    def test_damage_is_repaired_and_checked_again(self):
        """Also in a runtime that this run does not ask for."""
        for runtime, action in (("a", "remove"), ("a", "change"), ("b", "change")):
            with self.subTest(runtime=runtime, action=action):
                self.fetch("a/x86_64/1", "b/x86_64/1")
                self.damage(runtime, action)
                self.assertFalse(self.whole())
                self.expire()
                code, checks, said = self.fetch("a/x86_64/1")
                self.assertEqual((code, checks), (0, 3), said)   # found, removed and, at the end, whole
                self.assertTrue(self.whole() and self.checked.read_text() and self.used())

    def test_damage_without_network_is_not_used_and_is_repaired_later(self):
        self.fetch("a/x86_64/1")
        self.damage("a", "change")
        self.expire()
        (self.root / "offline").touch()
        self.assertEqual(self.fetch("a/x86_64/1")[0], 1)
        self.assertFalse(self.checked.exists() or self.used())
        (self.root / "offline").unlink()
        self.assertEqual(self.fetch("a/x86_64/1")[0], 0)
        self.assertTrue(self.whole() and self.used())

    def test_a_check_that_cannot_run_is_not_a_success_nor_damage(self):
        self.fetch("a/x86_64/1")
        self.expire()
        (self.root / "broken").touch()
        code, checks, said = self.fetch("a/x86_64/1")
        self.assertEqual((code, checks), (1, 1))   # nothing was removed
        self.assertIn("could not check", said)
        self.assertFalse(self.checked.exists() or self.used())

    def test_only_known_damage_is_deleted(self):
        """The check fails in several ways, and the repository, which is intact, must stay as it is."""
        self.fetch("a/x86_64/1")
        objects = lambda: {p for p in (self.repo / "objects").rglob("*") if p.is_file()}   # noqa: E731
        before = objects()
        damage = "fsck content object x: Corrupted file object; checksum expected='a' actual='b'"
        for what, script in (
                ("no message", "exit 1"), ("an empty line", "echo; exit 1"), ("only progress", "echo 'fsck objects (1/5) 20%'; exit 1"),
                ("an unknown message", "echo 'error: something new' >&2; exit 1"),
                ("only the conclusion", "echo 'error: Repository corruption encountered' >&2; exit 1"),
                ("only what was not checked", "echo '2 partial commits not verified'; exit 1"),
                # As said by OSTree 2026.6.
                ("a file it cannot open", "echo 'In commits x: fsck content object y: Opening content object y: openat: Permission denied' >&2; "
                                          "echo 'error: Repository corruption encountered' >&2; exit 1"),
                ("a disk error", "echo 'error: fsck content object x: read: Input/output error' >&2; exit 1"),
                ("damage and a disk error", f"echo \"{damage}\" >&2; echo 'error: read: Input/output error' >&2; exit 1"),
                ("terminated", "kill -TERM $$"), ("killed", "kill -KILL $$"), ("interrupted", "kill -INT $$"),
                ("interrupted after some damage", f"echo \"{damage}\" >&2; kill -KILL $$"),
                ("another code", f"echo \"{damage}\" >&2; exit 127")):
            with self.subTest(what):
                (self.root / "fsck").unlink(missing_ok=True)
                self.assertEqual(self.fetch("a/x86_64/1")[0], 0)
                self.expire()
                (self.root / "fsck").write_text(script)
                code, _, said = self.fetch("a/x86_64/1")
                self.assertEqual((code, [c for c in self.calls if c.startswith(("fsck", "install"))]), (1, ["fsck"]), said)
                self.assertIn("could not check", said)
                self.assertFalse(self.checked.exists() or self.used())
                self.assertEqual(objects(), before)

    def test_a_file_that_cannot_be_read_is_not_damage(self):
        """With the real message."""
        if os.getuid() == 0:
            self.skipTest("root reads everything")
        self.fetch("a/x86_64/1")
        self.expire()
        path = next((self.repo / "objects").rglob("*.file"))
        path.chmod(0)
        code, checks, said = self.fetch("a/x86_64/1")
        self.assertEqual((code, checks, path.exists()), (1, 1, True), said)
        self.assertFalse(self.checked.exists() or self.used())
        path.chmod(0o644)
        self.assertEqual(self.fetch("a/x86_64/1")[:2], (0, 1))
        self.assertTrue(self.whole() and self.used())

    def test_a_repair_that_was_interrupted_is_done_later(self):
        """OSTree then no longer names what is missing: it only says that there was damage."""
        self.fetch("a/x86_64/1")
        self.damage("a", "remove")
        self.assertIn("Object missing", self.ostree("fsck", "--all").stderr)
        said = self.ostree("fsck", "--all").stderr
        self.assertNotIn("Object missing", said)
        self.assertIn("from fsck-detected corruption", said)
        self.expire()
        self.assertEqual(self.fetch("a/x86_64/1")[:2], (0, 3))
        self.assertTrue(self.whole() and self.used())

    def test_the_last_check_must_succeed(self):
        """Damage is found and replaced, but the check after that cannot run."""
        self.fetch("a/x86_64/1")
        self.damage("a", "change")
        self.expire()
        (self.root / "fsck").write_text(f"[ $(grep -c fsck {self.root}/calls) -lt 3 ] || exit 1")
        self.assertEqual(self.fetch("a/x86_64/1")[:2], (1, 3))
        self.assertFalse(self.checked.exists() or self.used())

    def test_the_two_limits_of_the_mark(self):
        """After 24 hours it is checked again; up to 48, who installs still accepts it."""
        self.fetch("a/x86_64/1")
        for hours, checks, used in ((23, 0, True), (25, 1, True), (47, 1, True), (49, 1, False)):
            with self.subTest(hours):
                then = time.time() - hours * 3600
                os.utime(self.checked, (then, then))
                self.assertEqual(self.used(), used)
                self.assertEqual(self.fetch("a/x86_64/1")[:2], (0, checks))

    def test_a_mark_of_an_older_version_does_not_count(self):
        """It was made even if the check failed, and was empty."""
        self.fetch("a/x86_64/1")
        self.checked.write_text("")
        self.assertFalse(self.used())
        self.assertEqual(self.fetch("a/x86_64/1")[:2], (0, 1))


if __name__ == "__main__":
    unittest.main()
