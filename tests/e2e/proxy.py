"""Stands between Traçô and the server, to refuse or hold back chosen requests: what a slow
or failing server does, at the moment a scenario needs it."""

import json
import threading
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOLD_LIMIT = 60  # a request held is let go after this, whatever the scenario does


class Rule:
    def __init__(self, matches, times, fail, hold):
        self.matches, self.times, self.fail = matches, times, fail
        self.arrived = threading.Event()
        self.released = threading.Event()
        if not hold:
            self.released.set()

    def release(self):
        self.released.set()


class Proxy:
    """`url` answers as `server`; the rules added apply to the next requests, in order."""

    def __init__(self, server):
        self.server = server
        self.rules = []
        self.received = []  # every request, in order, as soon as it arrives
        self.answered = []  # GraphQL requests answered, in order
        self.lock = threading.Lock()
        self.http = ThreadingHTTPServer(("127.0.0.1", 0), self._handler())
        self.http.daemon_threads = True
        self.url = f"http://127.0.0.1:{self.http.server_port}"
        threading.Thread(target=self.http.serve_forever, daemon=True).start()

    def rule(self, matches, times=1, fail=False, hold=False):
        """The next `times` requests for which `matches(query, variables)` fail, or are held:
        the server answers them at once, and the app gets that answer when released. A GET,
        as of a page's image, has "GET /path" as its query."""
        rule = Rule(matches, times, fail, hold)
        with self.lock:
            self.rules.append(rule)
        return rule

    def count(self, text):
        """Requests answered so far whose query has `text`."""
        with self.lock:
            return sum(text in query for query in self.answered)

    def close(self):
        for rule in self.rules:
            rule.release()
        self.http.shutdown()
        self.http.server_close()

    def _take(self, query, variables):
        with self.lock:
            for rule in self.rules:
                if rule.times and rule.matches(query, variables):
                    rule.times -= 1
                    return rule
        return None

    def _forward(self, method, path, body, headers):
        kept = {k: v for k, v in headers.items() if k.lower() in ("content-type", "accept")}
        request = urllib.request.Request(self.server + path, body, kept, method=method)
        try:
            with urllib.request.urlopen(request, timeout=60) as answer:
                return answer.status, answer.headers.get("Content-Type"), answer.read()
        except urllib.error.HTTPError as e:
            return e.code, e.headers.get("Content-Type"), e.read()

    def _handler(proxy):
        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                self.answer("GET " + self.path, {}, "GET", None)

            def do_POST(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                try:
                    request = json.loads(body)
                    query, variables = request["query"], request.get("variables") or {}
                except (ValueError, KeyError, TypeError):  # an upload
                    query, variables = "", {}
                self.answer(query, variables, "POST", body)

            def answer(self, query, variables, method, body):
                with proxy.lock:
                    proxy.received.append(query)
                rule = proxy._take(query, variables)
                if rule and rule.fail:
                    answer = 200, "application/json", b'{"errors":[{"message":"refused by the test"}]}'
                else:
                    answer = proxy._forward(method, self.path, body, self.headers)
                if rule:
                    rule.arrived.set()
                    rule.released.wait(HOLD_LIMIT)
                with proxy.lock:
                    proxy.answered.append(query)
                self.reply(*answer)

            def reply(self, status, kind, body):
                self.send_response(status)
                self.send_header("Content-Type", kind or "application/octet-stream")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        return Handler
