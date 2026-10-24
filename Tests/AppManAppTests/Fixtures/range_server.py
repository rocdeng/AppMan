import http.server
import re
import socketserver
import sys
import threading
import time

SIZE = 2 * 1024 * 1024
DATA = bytes((i * 7 + 3) % 256 for i in range(SIZE))
LOG = sys.argv[1]
DROPS = int(sys.argv[2]) if len(sys.argv) > 2 else 0
lock = threading.Lock()
drops_remaining = DROPS


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def record(self, message):
        with lock:
            with open(LOG, "a") as handle:
                handle.write(message + "\n")

    def send_headers(self, status, start, end, total):
        self.send_response(status)
        self.send_header("Content-Length", str(end - start + 1))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("ETag", '"test-v1"')
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
        self.end_headers()

    def do_HEAD(self):
        self.send_headers(200, 0, SIZE - 1, SIZE)

    def do_GET(self):
        global drops_remaining
        header = self.headers.get("Range")
        self.record(f"GET {header}")
        start, end = 0, SIZE - 1
        status = 200
        if header:
            match = re.match(r"bytes=(\d+)-(\d*)", header)
            start = int(match.group(1))
            if match.group(2):
                end = min(int(match.group(2)), SIZE - 1)
            status = 206
        self.send_headers(status, start, end, SIZE)
        body = DATA[start:end + 1]

        with lock:
            drop = drops_remaining > 0
            if drop:
                drops_remaining -= 1
        if drop:
            cut = len(body) // 2
            self.wfile.write(body[:cut])
            self.wfile.flush()
            self.record(f"DROPPED after {cut}")
            self.close_connection = True
            return

        chunk = 64 * 1024
        for offset in range(0, len(body), chunk):
            self.wfile.write(body[offset:offset + chunk])
            self.wfile.flush()
            time.sleep(0.1)


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


server = Server(("127.0.0.1", 0), Handler)
print(f"PORT {server.server_address[1]}", flush=True)
server.serve_forever()
