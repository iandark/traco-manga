#!/usr/bin/env python3
"""End-to-end tests: XCUITest operates the app as a person would, with a real Suwayomi-Server.

usage: e2e.py [--only TEST ...] [--output DIR]

Needs `prepare.sh`. While it runs, it uses the mouse and the keyboard of this session. The app under test has
an identifier of its own (dev.pages.traco-manga.Traco.E2E), and so its own container and preferences: the library
and the settings of the installed one are not touched. The server, its data and the files opened are of the run.
"""
import argparse
import json
import os
import platform
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parent / "packaging/release-test"), str(HERE.parent / "tests/e2e")]
import proxy  # noqa: E402  The one of the Linux tests.
import release_test as samples  # noqa: E402

IDENTIFIER = "dev.pages.traco-manga.Traco.E2E"
SERVER_START = 120
# Manga → chapters, each with its number of pages.
MANGA = {"Alpha": [1, 20, 5], "Beta": [3], "Delta": [2]}
# In the local source, and not in the library.
OUTSIDE = "Delta"
COLORS = [(220, 40, 40), (40, 160, 60), (40, 80, 220), (220, 180, 30), (160, 40, 200)]


def png(number, width=300, height=450):
    return samples.write_png(width, height, bytes(COLORS[number % len(COLORS)]) * (width * height))


def write_files(folder):
    samples.write_sample(folder / "sample.cbz")
    (folder / "simple.pdf").write_bytes(samples.write_pdf([samples.pdf_page("vector"), samples.pdf_page("after-errors")]))
    (folder / "broken.pdf").write_bytes(b"%PDF-1.7\nnot a document")
    images = folder / "images"
    images.mkdir()
    for number in (1, 2, 10):
        (images / f"{number}.png").write_bytes(png(number))


def write_manga(folder):
    for title, chapters in MANGA.items():
        for number, pages in enumerate(chapters, 1):
            chapter = folder / title / f"Chapter {number}"
            chapter.mkdir(parents=True)
            for page in range(pages):
                (chapter / f"{page + 1:03}.png").write_bytes(png(number + page))


class Server:
    def __init__(self, folder, log):
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        self.url = f"http://127.0.0.1:{port}"
        arch = "arm64" if platform.machine() == "arm64" else "x86_64"
        # The one of the app only runs inside its sandbox: the same, signed without that.
        java = folder / "java"
        shutil.copytree(HERE / ".build/java" / arch, java, symlinks=True)
        subprocess.run(["codesign", "--force", "--sign", "-", java / "bin/java"], check=True, capture_output=True)
        jar = next((HERE / ".build/corpus/server").glob("*.jar"))
        settings = {"rootDir": folder / "data", "ip": "127.0.0.1", "port": port, "webUIEnabled": "false",
                    "initialOpenInBrowserEnabled": "false", "systemTrayEnabled": "false", "kcefEnabled": "false"}
        write_manga(folder / "data/local")
        self.log = log
        self.command = [java / "bin/java", "-XX:+UseSerialGC", "-Xmx512m",
                        *(f"-Dsuwayomi.tachidesk.config.server.{k}={v}" for k, v in settings.items()), "-jar", jar]
        self.process = None

    def query(self, query, **variables):
        body = json.dumps({"query": query, "variables": variables}).encode()
        request = urllib.request.Request(self.url + "/api/graphql", body, {"Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=60) as response:
            answer = json.load(response)
        if answer.get("errors"):
            raise RuntimeError(answer["errors"])
        return answer["data"]

    def start(self):
        """Tried again as the app does: v2.4.2373 may use its settings before it reads them, and then never answers."""
        for _ in range(3):
            with open(self.log, "w") as log:
                self.process = subprocess.Popen(self.command, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
            end = time.monotonic() + SERVER_START
            while self.process.poll() is None and time.monotonic() < end and "ServerSetup -- unhandled" not in self.log.read_text(errors="replace"):
                try:
                    self.query("{ aboutServer { version } }")
                    return
                except (OSError, ValueError, RuntimeError):
                    time.sleep(0.3)
            self.stop()
        raise RuntimeError(f"Suwayomi-Server did not start: see {self.log}")

    def prepare(self):
        self.start()
        found = self.query('mutation { fetchSourceManga(input: {source: "0", type: POPULAR, page: 1}) { mangas { id title } } }')
        for manga in found["fetchSourceManga"]["mangas"]:
            chapters = self.query("mutation($id: Int!) { fetchChapters(input: {mangaId: $id}) { chapters { id } } }", id=manga["id"])
            for chapter in chapters["fetchChapters"]["chapters"]:
                # Until the server has counted the pages, it keeps no position but the first.
                self.query("mutation($id: Int!) { fetchChapterPages(input: {chapterId: $id}) { pages } }", id=chapter["id"])
            if manga["title"] != OUTSIDE:
                self.query("mutation($id: Int!) { updateManga(input: {id: $id, patch: {inLibrary: true}}) { manga { id } } }", id=manga["id"])

    def stop(self):
        if self.process and self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(20)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()


class Control:
    """What the tests ask of the proxy, by HTTP: they run inside Xcode, in Swift.

    POST /rule {"text", "times", "fail", "hold"}: the next requests with this text in the query or in the
    variables fail, or are held. POST /release: lets the held ones go, and forgets every rule.
    GET /received: how many requests the app made."""

    def __init__(self, between):
        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def reply(self, answer):
                body = json.dumps(answer).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                self.reply(len(between.received))

            def do_POST(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                if self.path == "/rule":
                    asked = json.loads(body)
                    between.rule(lambda query, variables: asked["text"] in query + json.dumps(variables),
                                 times=asked["times"], fail=asked["fail"], hold=asked["hold"])
                else:
                    for rule in between.rules:
                        rule.release()
                        rule.times = 0
                self.reply(True)

        self.http = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.http.daemon_threads = True
        self.url = f"http://127.0.0.1:{self.http.server_port}"
        threading.Thread(target=self.http.serve_forever, daemon=True).start()


def xcodebuild(action, output, only=(), env=None):
    command = ["xcodebuild", "-project", HERE / "Traco.xcodeproj", "-scheme", "TracoE2E", "-destination", f"platform=macOS,arch={platform.machine()}",
               "-derivedDataPath", HERE / ".build/e2e", f"APP_IDENTIFIER={IDENTIFIER}", *(f"-only-testing:TracoE2E/{name}" for name in only), action]
    if action != "build-for-testing":
        command += ["-resultBundlePath", output / "result.xcresult", "-test-timeouts-enabled", "YES",
                    "-default-test-execution-time-allowance", "180", "-maximum-test-execution-time-allowance", "180"]
    with open(output / f"{action}.log", "w") as log:
        process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env={**os.environ, **(env or {})})
        try:
            for line in process.stdout:
                log.write(line)
                log.flush()
                if ("Test Case" in line and "started" not in line) or "error:" in line or "Executed" in line:
                    print(line.rstrip(), flush=True)
            return process.wait()
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--only", nargs="*", default=[], help="tests to run, as ReaderE2E or ReaderE2E/testProgress")
    parser.add_argument("--output", type=Path, default=HERE / ".build/e2e-results", help="where the logs and the result go")
    parser.add_argument("--serve", action="store_true", help="prepare everything, print the addresses and wait")
    args = parser.parse_args()
    if not (HERE / ".build/corpus/server").is_dir():
        parser.error("run prepare.sh first")
    output = args.output.resolve() / time.strftime("%Y%m%d-%H%M%S")
    output.mkdir(parents=True)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))

    if not args.serve and xcodebuild("build-for-testing", output):
        sys.exit(f"the build failed: see {output}")
    # Resolved: the app remembers the files by their real path.
    folder = Path(tempfile.mkdtemp(prefix="traco-e2e-")).resolve()
    server = between = None
    try:
        files = folder / "files"
        files.mkdir()
        write_files(files)
        server = Server(folder, output / "server.log")
        server.prepare()
        between = proxy.Proxy(server.url)
        names = {"SERVER": server.url, "PROXY": between.url, "CONTROL": Control(between).url, "FILES": str(files)}
        if args.serve:
            print(json.dumps(names), flush=True)
            signal.pause()
        # xcodebuild gives these to the tests, without the prefix.
        status = xcodebuild("test-without-building", output, args.only, {f"TEST_RUNNER_E2E_{k}": v for k, v in names.items()})
        print(f"results in {output}")
        sys.exit(status)
    except KeyboardInterrupt:
        sys.exit(130)
    finally:
        if between:
            between.close()
        if server:
            server.stop()
        shutil.rmtree(folder, ignore_errors=True)


if __name__ == "__main__":
    main()
