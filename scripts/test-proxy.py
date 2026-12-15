"""Exercise the actual Swift HTTP and WebSocket transports without DNS, Keychain or a Dashboard."""
import base64
import hashlib
import json
import os
from pathlib import Path
import socketserver
import struct
import subprocess
import threading
import socket


class Fixture(socketserver.StreamRequestHandler):
    def handle(self):
        self.connection.settimeout(8)
        first = self.rfile.read(1)
        if not first:
            return
        if first == b"\x05":
            protocol = "socks5"
            self.rfile.read(self.rfile.read(1)[0])
            self.wfile.write(b"\x05\x00")
            assert self.rfile.read(4) == b"\x05\x01\x00\x03"
            host = self.rfile.read(self.rfile.read(1)[0])
            assert host == b"dashboard.invalid"
            self.rfile.read(2)
            self.wfile.write(b"\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x50")
        else:
            protocol = "http"
            assert (first + self.rfile.readline()).startswith(b"CONNECT dashboard.invalid:")
            self.headers()
            self.wfile.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
        line = self.rfile.readline()
        if not line:
            return
        path = line.split()[1].split(b"?")[0].decode()
        headers = self.headers()
        self.server.seen.add((protocol, path))
        if self.server.redirect:
            self.wfile.write(f"HTTP/1.1 302 Found\r\nLocation: {self.server.redirect}\r\nContent-Length: 0\r\n\r\n".encode())
            return
        if path == "/api/ws":
            key = headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
            accept = base64.b64encode(hashlib.sha1(key.encode()).digest())
            self.wfile.write(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n"
                             b"Connection: Upgrade\r\nSec-WebSocket-Accept: " + accept + b"\r\n\r\n")
            self.websocket()
            return
        if path != "/api/status":
            assert headers.get("authorization") == "Bearer fixture"
        if path == "/api/plugins/hermes-push/subscriptions":
            assert line.startswith(b"POST ")
            registration = json.loads(self.rfile.read(int(headers["content-length"])))
            assert registration["endpoint"] == "https://dashboard.invalid/topic"
            assert registration["p256dh"] and registration["auth"]
        body = json.dumps({
            "/api/plugins/hermes-push/subscriptions": {},
            "/topic/json": {"event": "open"},
            "/api/status": {"version": "fixture", "auth_required": True},
            "/api/auth/ws-ticket": {"ticket": "fixture-ticket"},
            "/api/sessions": {"sessions": [{"id": "test", "title": "test"}]},
            "/api/sessions/search": {"results": []},
            "/api/sessions/test/messages": {"messages": [{"id": 1, "role": "assistant", "content": "ok\nMEDIA:/tmp/a.png"}]},
            "/api/files/download": "image",
        }[path]).encode()
        self.wfile.write(f"HTTP/1.1 200 OK\r\nContent-Length: {len(body)}\r\nConnection: close\r\n\r\n".encode() + body)

    def headers(self):
        result = {}
        while line := self.rfile.readline().strip():
            name, value = line.decode().split(":", 1)
            result[name.lower()] = value.strip()
        return result

    def frame(self, **fields):
        payload = json.dumps(dict(jsonrpc="2.0", **fields), separators=(",", ":")).encode()
        size = len(payload)
        prefix = bytes([size]) if size < 126 else b"\x7e" + struct.pack("!H", size)
        self.wfile.write(b"\x81" + prefix + payload)

    def websocket(self):
        self.frame(method="event", params={"type": "gateway.ready", "payload": {"session_authority": True}})
        while head := self.rfile.read(2):
            if head[0] & 15 == 8:
                return
            length = head[1] & 127
            if length == 126:
                length = struct.unpack("!H", self.rfile.read(2))[0]
            mask = self.rfile.read(4)
            data = bytes(v ^ mask[i % 4] for i, v in enumerate(self.rfile.read(length)))
            request = json.loads(data)
            if request["method"] == "session.resume":
                assert request["params"] == {"session_id": "test", "omit_messages": True}
                self.server.seen.add((self.server.protocol, "resume"))
            self.frame(id=request["id"], result={"session_id": "live"})


def run(server, protocol, port, address="http://dashboard.invalid"):
    server.protocol = protocol
    env = dict(os.environ, HERMES_SERVER=address, HERMES_ROUTE=f"{protocol}://127.0.0.1:{port}")
    return subprocess.run([Path(__file__).resolve().parents[1] / "Core/.build/debug/hermes-live"],
                          env=env, input=b'{"accessToken":"fixture","refreshToken":"","expiresAt":0,"provider":"","userID":"test"}',
                          timeout=25, capture_output=True)


if __name__ == "__main__":
    with socketserver.ThreadingTCPServer(("127.0.0.1", 0), Fixture) as proxy:
        proxy.seen = set()
        proxy.redirect = None
        threading.Thread(target=proxy.serve_forever, daemon=True).start()
        for mode in ["http", "socks5"]:
            check = run(proxy, mode, proxy.server_address[1])
            assert check.returncode == 0, (check.stdout, check.stderr)
            for path in ["/api/status", "/api/auth/ws-ticket", "/api/ws", "/api/files/download", "resume"]:
                assert (mode, path) in proxy.seen, (mode, path, proxy.seen)
            subprocess.run(["swift", "test", "--package-path", "Core", "--skip-build", "--filter", "proxyPushFixture"],
                           cwd=Path(__file__).resolve().parents[1], check=True, timeout=30,
                           env=dict(os.environ, HERMES_TEST_PROXY=f"{mode}://127.0.0.1:{proxy.server_address[1]}"))
            for path in ["/api/plugins/hermes-push/subscriptions", "/topic/json"]:
                assert (mode, path) in proxy.seen, (mode, path, proxy.seen)
            print(mode, "HTTP, files, ticket, WebSocket, resume, push registration and stream passed")
            with socket.socket() as blocked, socket.socket() as target:
                blocked.bind(("127.0.0.1", 0))
                target.bind(("127.0.0.1", 0))
                target.listen()
                target.settimeout(0.1)
                local = f"http://127.0.0.1:{target.getsockname()[1]}"
                failed = run(proxy, mode, blocked.getsockname()[1], local)
                assert failed.returncode == 1 and b"FAIL status" in failed.stdout
                assert run(proxy, mode, blocked.getsockname()[1]).returncode == 1
                proxy.redirect = local
                assert run(proxy, mode, proxy.server_address[1]).returncode == 1
                proxy.redirect = None
                try:
                    target.accept()
                    raise AssertionError("The client bypassed the closed proxy")
                except socket.timeout:
                    print(mode, "no direct connection on failure")
        proxy.shutdown()
