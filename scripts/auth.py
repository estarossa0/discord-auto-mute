#!/usr/bin/env python3
"""One-time Discord Local RPC OAuth2 authorization helper for DiscordAutoMute."""

import getpass
import json
import os
import socket
import struct
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

CONFIG_DIR = os.path.expanduser("~/.config/discord-auto-mute")
CRED_PATH = os.path.join(CONFIG_DIR, "rpc-credentials.json")
TOKEN_PATH = os.path.join(CONFIG_DIR, "rpc-tokens.json")
REDIRECT_URI = "http://127.0.0.1"
SCOPES = ["rpc", "rpc.voice.read", "rpc.voice.write"]


def load_or_prompt_credentials() -> tuple[str, str, str]:
    if os.path.exists(CRED_PATH):
        with open(CRED_PATH, "r", encoding="utf-8") as f:
            data = json.load(f)
        cid = data.get("client_id", "").strip()
        csec = data.get("client_secret", "").strip()
        redir = data.get("redirect_uri", REDIRECT_URI).strip() or REDIRECT_URI
        if cid and csec:
            print(f"Using existing credentials from {CRED_PATH}")
            return cid, csec, redir

    print("Create a personal Discord app at https://discord.com/developers/applications")
    print(f"Under OAuth2 -> Redirects, add: {REDIRECT_URI} and click Save Changes.\n")
    cid = input("Client ID (Application ID): ").strip()
    csec = getpass.getpass("Client Secret (hidden): ").strip()
    if not cid or not csec:
        sys.exit("ERROR: Client ID and Client Secret are required.")

    os.makedirs(CONFIG_DIR, exist_ok=True)
    with open(CRED_PATH, "w", encoding="utf-8") as f:
        json.dump({"client_id": cid, "client_secret": csec, "redirect_uri": REDIRECT_URI}, f, indent=2)
    os.chmod(CRED_PATH, 0o600)
    print(f"Saved credentials (0600) to {CRED_PATH}")
    return cid, csec, REDIRECT_URI


def connect_ipc() -> tuple[socket.socket, str]:
    tmpdir = os.environ.get("TMPDIR", "/tmp")
    for i in range(10):
        path = os.path.join(tmpdir, f"discord-ipc-{i}")
        if not os.path.exists(path):
            continue
        try:
            sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            sock.settimeout(120.0)
            sock.connect(path)
            return sock, f"discord-ipc-{i}"
        except OSError:
            continue
    sys.exit("ERROR: Could not connect to any discord-ipc socket. Make sure Discord Desktop is running.")


def send_frame(sock: socket.socket, op: int, obj: dict) -> None:
    data = json.dumps(obj).encode("utf-8")
    sock.sendall(struct.pack("<II", op, len(data)) + data)


def recv_frame(sock: socket.socket) -> tuple[int, dict]:
    hdr = b""
    while len(hdr) < 8:
        chunk = sock.recv(8 - len(hdr))
        if not chunk:
            raise EOFError("Discord closed the IPC socket")
        hdr += chunk
    op, length = struct.unpack("<II", hdr)
    body = b""
    while len(body) < length:
        chunk = sock.recv(length - len(body))
        if not chunk:
            raise EOFError("Discord closed the IPC socket mid-frame")
        body += chunk
    return op, json.loads(body.decode("utf-8"))


def rpc_call(sock: socket.socket, cmd: str, args: dict) -> dict:
    nonce = str(uuid.uuid4())
    send_frame(sock, 1, {"cmd": cmd, "args": args, "nonce": nonce})
    while True:
        _, msg = recv_frame(sock)
        if msg.get("nonce") == nonce:
            return msg


def main() -> None:
    cid, csec, redir = load_or_prompt_credentials()
    sock, sock_name = connect_ipc()
    print(f"Connected to {sock_name}")

    try:
        send_frame(sock, 0, {"v": 1, "client_id": cid})
        _, ready = recv_frame(sock)
        if ready.get("evt") == "ERROR":
            sys.exit(f"Handshake error: {ready.get('data')}")

        print("Click 'Authorize' in the Discord popup window...")
        auth_resp = rpc_call(sock, "AUTHORIZE", {"client_id": cid, "scopes": SCOPES})
        if auth_resp.get("evt") == "ERROR":
            sys.exit(f"AUTHORIZE error: {auth_resp.get('data')}")
        code = auth_resp["data"]["code"]

        form = urllib.parse.urlencode(
            {
                "client_id": cid,
                "client_secret": csec,
                "grant_type": "authorization_code",
                "code": code,
                "redirect_uri": redir,
            }
        ).encode("utf-8")
        req = urllib.request.Request(
            "https://discord.com/api/oauth2/token",
            data=form,
            headers={
                "Content-Type": "application/x-www-form-urlencoded",
                "User-Agent": "DiscordAutoMute/1.0",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=15) as resp:
                tok = json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as e:
            sys.exit(f"Token exchange failed (HTTP {e.code}): {e.read().decode('utf-8', 'ignore')}")

        record = {
            "access_token": tok["access_token"],
            "refresh_token": tok["refresh_token"],
            "expires_at": int(time.time()) + int(tok.get("expires_in", 604800)),
            "scope": tok.get("scope", ""),
        }
        os.makedirs(CONFIG_DIR, exist_ok=True)
        with open(TOKEN_PATH, "w", encoding="utf-8") as f:
            json.dump(record, f, indent=2)
        os.chmod(TOKEN_PATH, 0o600)
        print(f"Saved OAuth tokens (0600) to {TOKEN_PATH} (scopes: {record['scope']})")

        login_resp = rpc_call(sock, "AUTHENTICATE", {"access_token": record["access_token"]})
        if login_resp.get("evt") == "ERROR":
            sys.exit(f"AUTHENTICATE error: {login_resp.get('data')}")

        vs_resp = rpc_call(sock, "GET_VOICE_SETTINGS", {})
        if vs_resp.get("evt") == "ERROR":
            sys.exit(f"GET_VOICE_SETTINGS error: {vs_resp.get('data')}")
        cur_mute = bool(vs_resp.get("data", {}).get("mute", False))

        write_resp = rpc_call(sock, "SET_VOICE_SETTINGS", {"mute": cur_mute})
        if write_resp.get("evt") == "ERROR":
            sys.exit(f"SET_VOICE_SETTINGS error: {write_resp.get('data')}")

        print(f"Verified Local RPC read/write OK (current mute={cur_mute}).")
    finally:
        sock.close()


if __name__ == "__main__":
    main()
