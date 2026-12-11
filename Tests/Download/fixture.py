"""Local HTTP range fixture. python3 fixture.py --self-test or python3 fixture.py."""
import argparse
import concurrent.futures
import hashlib
import http.client
import re
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PAYLOAD = bytes(range(251)) * 20000
TAG = '"feather-fixture-v1"'


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_HEAD(self):
        self.respond(False)

    def do_GET(self):
        self.respond(True)

    def respond(self, body):
        path = self.path.strip("/")
        if path in {"retry", "transient"} and not body:
            with self.server.lock:
                self.server.failed = False
        if path == "cross":
            self.send_response(307)
            self.send_header("Location", f"http://localhost:{self.server.server_port}/clean")
            self.end_headers()
            return
        if path in {"clean", "headers"}:
            private = ("Authorization", "Cookie", "X-Private", "Referer")
            leaked = any(self.headers.get(k) for k in private)
            if ((path == "clean" and leaked) or
                (path == "headers" and not all(self.headers.get(k) for k in private)) or
                self.headers.get("User-Agent") != "FeatherFixture"):
                self.send_error(400, "Unexpected forwarded headers")
                return
        if path in {"302", "307"}:
            self.send_response(int(path))
            self.send_header("Location", "/good")
            self.end_headers()
            return
        span = self.headers.get("Range", "")
        partial = bool(span and path != "ignore")
        start, end = 0, len(PAYLOAD) - 1
        if partial:
            match = re.fullmatch(r"bytes=(\d+)-(\d+)", span)
            if not match:
                self.send_error(416)
                return
            start, end = map(int, match.groups())
        probe = start == end == 0
        changed = path == "changed" and partial and not probe
        if path == "transient" and partial and not probe:
            with self.server.lock:
                if not self.server.failed:
                    self.server.failed = True
                    self.send_error(503)
                    return
        self.send_response(206 if partial else 200)
        self.send_header("Accept-Ranges", "bytes")
        if path == "modified":
            self.send_header("Last-Modified", "Wed, 21 Oct 2015 07:28:00 GMT")
        elif path != "novalidator":
            self.send_header("ETag", '"changed"' if changed else TAG)
        if partial:
            advertised = start + int(path == "wrong" and not probe)
            self.send_header("Content-Range", f"bytes {advertised}-{end}/" + ("*" if path == "unknown" else str(len(PAYLOAD))))
        self.send_header("Content-Length", str(end - start + 1))
        self.end_headers()
        if not body:
            return
        if path == "retry" and partial and not probe:
            with self.server.lock:
                if not self.server.failed:
                    self.server.failed = True
                    end = min(end, start + 99999)
        try:
            for pos in range(start, end + 1, 16384):
                self.wfile.write(PAYLOAD[pos:min(end + 1, pos + 16384)])
                if path == "slow":
                    time.sleep(0.004)
        except (BrokenPipeError, ConnectionResetError):
            pass


def request(port, path, span=None, method="GET"):
    con = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        headers = {} if span is None else {"Range": "bytes=%d-%d" % span, "If-Range": TAG}
        con.request(method, "/" + path, headers=headers)
        response = con.getresponse()
        return response.status, dict(response.getheaders()), response.read()
    finally:
        con.close()


def test(port):
    assert request(port, "good", method="HEAD")[1]["Content-Length"] == str(len(PAYLOAD))
    assert request(port, "good", (0, 0))[2] == PAYLOAD[:1]
    spans = [(len(PAYLOAD)*i//8, len(PAYLOAD)*(i+1)//8-1) for i in range(8)]
    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        pieces = list(pool.map(lambda s: request(port, "good", s), spans))
    for (status, headers, _), (start, end) in zip(pieces, spans):
        assert status == 206 and headers["Content-Range"] == f"bytes {start}-{end}/{len(PAYLOAD)}"
    assert hashlib.sha256(b"".join(p[2] for p in pieces)).digest() == hashlib.sha256(PAYLOAD).digest()
    assert request(port, "ignore", (0, 0))[0] == 200
    assert request(port, "wrong", (1, 2))[1]["Content-Range"].startswith("bytes 2-2/")
    assert request(port, "changed", (1, 2))[1]["ETag"] != TAG
    for code in (302, 307):
        status, headers, _ = request(port, str(code))
        assert status == code and request(port, headers["Location"].strip("/"), (0, 0))[0] == 206
    try:
        request(port, "retry", spans[0])
    except http.client.IncompleteRead as error:
        saved = error.partial
    else:
        raise AssertionError("expected truncated connection")
    assert saved + request(port, "retry", (len(saved), spans[0][1]))[2] == PAYLOAD[:spans[0][1]+1]
    print("PASS HTTP fixture: HEAD, probe, eight ranges + SHA256, 200, wrong range, changed ETag, retry and redirects")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    with ThreadingHTTPServer(("127.0.0.1", 0 if args.self_test else 8765), Handler) as server:
        server.failed = False
        server.lock = threading.Lock()
        if args.self_test:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            test(server.server_port)
            server.shutdown()
        else:
            server.serve_forever()
