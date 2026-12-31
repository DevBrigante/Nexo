"""Serves the feeds and the disk images of rehearse-update.sh over https, on this machine only.

usage: update-server.py <folder> <port> <certificate> <certificate key>

<folder>/state.json chooses the feed that /appcast.xml gives, and how many bytes per second a disk image gets (0: no limit).
<folder>/requests.log has a line for every answer: path, status and how many bytes really went out.
"""
import http.server
import json
import pathlib
import ssl
import sys
import threading
import time

CHUNK = 64 * 1024


def make_handler(folder):
    folder = pathlib.Path(folder)
    lock = threading.Lock()

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def note(self, status, sent):
            with lock, open(folder / "requests.log", "a") as log:
                log.write("%s %d %d\n" % (self.path, status, sent))

        def do_GET(self):
            state = json.loads((folder / "state.json").read_text())
            if self.path == "/appcast.xml":
                file, kind, limit = folder / state["feed"], "application/xml", 0
            elif self.path in ("/" + name for name in state["images"]):
                file, kind, limit = folder / self.path[1:], "application/octet-stream", state["limit"]
            else:
                self.send_error(404)
                return self.note(404, 0)
            data = file.read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            sent = 0
            try:
                while sent < len(data):
                    part = data[sent:sent + CHUNK]
                    self.wfile.write(part)
                    sent += len(part)
                    if limit:
                        time.sleep(len(part) / limit)
            except OSError:
                self.close_connection = True
            self.note(200, sent)

        def log_message(self, *_):
            pass

    return Handler


def main():
    folder, port, certificate, key = sys.argv[1:]
    server = http.server.ThreadingHTTPServer(("127.0.0.1", int(port)), make_handler(folder))
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(certificate, key)
    server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
    server.serve_forever()


if __name__ == "__main__":
    main()
