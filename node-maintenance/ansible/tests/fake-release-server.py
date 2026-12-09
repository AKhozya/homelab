"""Fake GitHub release host for test-get-url-retry.sh.

/asset.bin and /sums.txt redirect to /signed/<name>, as github.com redirects to a signed
release-assets link. The handler ignores the query string when it chooses a response. The first
FAIL requests to the signed TARGET path get GitHub's "618 jwt:expired". The log holds one line
per request: the time, the method and the full request path.

Usage: python3 -I fake-release-server.py <fail count> <sums|asset> <request log> <port file>
"""

import hashlib
import http.server
import sys
import time

FAIL = int(sys.argv[1])
TARGET = {"sums": "/signed/sums.txt", "asset": "/signed/asset.bin"}[sys.argv[2]]
LOG = sys.argv[3]
PORT_FILE = sys.argv[4]

BODY = b"fake release asset\n"
SUMS = hashlib.sha256(BODY).hexdigest().encode() + b"  asset.bin\n"
target_hits = 0


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    # get_url sends HEAD for the asset in check mode.
    def do_HEAD(self):
        self.answer(send_body=False)

    def do_GET(self):
        self.answer(send_body=True)

    def answer(self, send_body):
        global target_hits
        with open(LOG, "a") as log:
            log.write(f"{time.time():.3f} {self.command} {self.path}\n")
        path = self.path.split("?")[0]
        if path in ("/asset.bin", "/sums.txt"):
            self.send_response(302)
            self.send_header("Location", "/signed" + path)
            self.end_headers()
            return
        if path in ("/signed/asset.bin", "/signed/sums.txt"):
            if path == TARGET:
                target_hits += 1
            if path == TARGET and target_hits <= FAIL:
                body, status, reason = b"jwt:expired", 618, "jwt:expired"
            else:
                body = SUMS if path.endswith("sums.txt") else BODY
                status, reason = 200, None
            self.send_response(status, reason)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if send_body:
                self.wfile.write(body)
            return
        self.send_response(404)
        self.end_headers()


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(PORT_FILE, "w") as port_file:
    port_file.write(str(server.server_address[1]))
server.serve_forever()
