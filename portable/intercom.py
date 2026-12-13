#!/usr/bin/env python3
"""
intercom.py -- portable agent-to-agent messaging, wire-compatible with the
maki-intercom Lua plugin.

The maki plugin speaks: one JSON object per line, sent over a Unix domain
socket named after the target's working-directory basename, living in
<state-dir>/intercom/<name>.sock. This daemon speaks *exactly* the same wire
format so a real maki session and a non-maki agent (picoclaw, crush,
claude-code, ...) can talk to each other on the same host.

The one thing the Lua plugin hard-codes is how an *incoming* message reaches
the agent (maki.session.prompt). Here that is a pluggable "inject" step so any
harness can receive messages:

  inject=file   append the framed message to an inbox file (agent polls it)
  inject=cmd    run a command, the framed message is passed on stdin
                (e.g. curl the picoclaw gateway, or claude-code -p)
  inject=tmux   tmux send-keys into a named session (crush, claude TUI)

Message schema (identical to the plugin):
  {from, to, type, content, ts, id?, reply_to?}
  type in {task, reply, question, status}

Stdlib only (python3.6+). No third-party modules, so it runs on the minimal
NetBSD smolBSD VM and on bob alike.
"""

import argparse
import json
import os
import socket
import subprocess
import sys
import threading
import time

try:
    import unicodedata  # for cell-width aware box rendering
except Exception:  # pragma: no cover
    unicodedata = None

MAX_BOX_WIDTH = 70          # total terminal cells, borders included (as in plugin)
MIN_BOX_INNER = 16
MAX_MESSAGE_BYTES = 1024 * 1024
FALLBACK_SOCKET_DIR = "/tmp/maki-intercom"


# ─── paths ──────────────────────────────────────────────────────────────────

def socket_dir():
    # Same convention as the maki plugin so sockets are discoverable by both.
    d = os.environ.get("INTERCOM_DIR")
    if d:
        return d
    home = os.path.expanduser("~")
    if home and home != "~":
        return os.path.join(home, ".local", "state", "maki", "intercom")
    return FALLBACK_SOCKET_DIR


def socket_path(name):
    return os.path.join(socket_dir(), name + ".sock")


def resolve_name(to):
    # Accept a full path or a bare project directory name (as in plugin).
    if to.startswith("/"):
        return os.path.basename(to.rstrip("/"))
    return to


def cwd_basename():
    return os.path.basename(os.getcwd().rstrip("/")) or "unknown"


# ─── id / box helpers ─────────────────────────────────────────────────────────

_counter = [0]

def short_id():
    _counter[0] += 1
    sec = int(time.time()) % 0xFFFFFF
    return "%x%03x" % (sec, (int(time.time() * 1e6) + _counter[0]) % 0x1000)


def _dw(s):
    """Display width in terminal cells (approximate wcwidth)."""
    if unicodedata is None:
        return len(s)
    w = 0
    for ch in s:
        if unicodedata.combining(ch):
            continue
        w += 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
    return w


def make_box(label, content):
    inner_max = MAX_BOX_WIDTH - 4
    label = str(label or "?")
    if _dw(label) > inner_max - 2:
        label = label[: max(0, inner_max - 4)] + "…"

    lines = []
    widest = 0
    for raw in (content or "").replace("\r\n", "\n").replace("\r", "\n").split("\n"):
        # naive wrap on cell width
        cur = ""
        for word in raw.split(" "):
            piece = (cur + " " + word).strip()
            if _dw(piece) <= inner_max or not cur:
                cur = piece
            else:
                lines.append(cur)
                widest = max(widest, _dw(cur))
                cur = word
        lines.append(cur)
        widest = max(widest, _dw(cur))

    inner = max(widest, _dw(label) + 1, MIN_BOX_INNER)
    inner = min(inner, inner_max)
    total = inner + 4

    top_prefix = "┌─ " + label + " "
    top = top_prefix + "─" * max(0, total - _dw(top_prefix) - 1) + "┐"
    body = []
    for line in lines:
        pad = max(0, inner - _dw(line))
        body.append("│ " + line + " " * pad + " │")
    bottom = "└" + "─" * (total - 2) + "┘"
    return "\n".join([top] + body + [bottom])


# ─── wire protocol ─────────────────────────────────────────────────────────────

def send_json_line(sock, obj):
    data = json.dumps(obj, ensure_ascii=False) + "\n"
    sock.sendall(data.encode("utf-8"))


def recv_json_line(sock):
    buf = b""
    while True:
        chunk = sock.recv(65536)
        if not chunk:
            break
        buf += chunk
        if b"\n" in buf:
            break
        if len(buf) > MAX_MESSAGE_BYTES:
            raise ValueError("message too large")
    if not buf.strip():
        raise ValueError("empty")
    line = buf.split(b"\n", 1)[0]
    obj = json.loads(line.decode("utf-8"))
    if not isinstance(obj, dict):
        raise ValueError("message is not an object")
    return obj


# ─── injection (the harness-specific seam) ─────────────────────────────────────

def box_for(msg):
    mtype = msg.get("type", "task")
    frm = msg.get("from", "?")
    icon = {"reply": "📥", "question": "💬", "status": "📊"}.get(mtype, "📥")
    label = "%s ← %s" % (icon, frm)
    header = ""
    if msg.get("id"):
        header = "[%s #%s]" % (mtype, msg["id"])
    elif msg.get("reply_to"):
        header = "[reply to #%s]" % msg["reply_to"]
    body = (header + "\n" if header else "") + str(msg.get("content", ""))
    return make_box(label, body)


def inject(msg, mode, target, inbox_path):
    text = box_for(msg)
    if mode == "file" or not mode:
        with open(inbox_path, "a", encoding="utf-8") as f:
            f.write(text + "\n\n")
        return
    if mode == "cmd":
        # target is a shell command; framed message arrives on stdin, and the
        # message fields are exported so the script can reply with the right
        # task id without parsing the box.
        env = dict(os.environ)
        env["INTERCOM_FROM"] = str(msg.get("from", ""))
        env["INTERCOM_TO"] = str(msg.get("to", ""))
        env["INTERCOM_TYPE"] = str(msg.get("type", "task"))
        env["INTERCOM_ID"] = str(msg.get("id", ""))
        env["INTERCOM_REPLY_TO"] = str(msg.get("reply_to", ""))
        env["INTERCOM_CONTENT"] = str(msg.get("content", ""))
        subprocess.run(target, shell=True, input=(text + "\n"),
                       encoding="utf-8", env=env)
        return
    if mode == "tmux":
        # target is a tmux session name; send the framed box as a prompt.
        subprocess.run(["tmux", "send-keys", "-t", target, "-l", "\n" + text + "\n"])
        subprocess.run(["tmux", "send-keys", "-t", target, "Enter"])
        return
    raise ValueError("unknown inject mode: %s" % mode)


# ─── commands ─────────────────────────────────────────────────────────────────

def cmd_send(args):
    target = resolve_name(args.to)
    path = socket_path(target)
    msg = {
        "from": args.me or cwd_basename(),
        "to": target,
        "type": args.type,
        "content": args.content,
        "ts": int(time.time()),
    }
    if args.type == "task":
        msg["id"] = args.id or short_id()
    if args.reply_to:
        msg["reply_to"] = args.reply_to

    try:
        if args.tcp:
            host, _, port = args.tcp.rpartition(":")
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.settimeout(args.timeout)
            s.connect((host, int(port)))
        else:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.settimeout(args.timeout)
            s.connect(path)
    except FileNotFoundError:
        sys.stderr.write("error: cannot reach '%s' (no socket at %s)\n" % (target, path))
        sys.stderr.write("is an intercom endpoint running for that name?\n")
        return 2
    except Exception as e:
        sys.stderr.write("error: cannot reach '%s': %s\n" % (target, e))
        return 2
    try:
        send_json_line(s, msg)
    finally:
        s.close()
    tid = msg.get("id") or args.reply_to or "?"
    print("✓ %s #%s → %s" % (args.type, tid, target))
    return 0


def cmd_listen(args):
    name = args.me or cwd_basename()
    d = socket_dir()
    os.makedirs(d, exist_ok=True)
    path = socket_path(name)
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    listener.bind(path)
    listener.listen(8)
    inbox = args.inbox or os.path.join(d, "inbox-%s.log" % name)
    sys.stderr.write("intercom: listening on %s (inject=%s)\n" % (path, args.inject))
    try:
        while True:
            conn, _ = listener.accept()
            try:
                msg = recv_json_line(conn)
            except Exception as e:
                sys.stderr.write("intercom: bad message: %s\n" % e)
                conn.close()
                continue
            finally:
                conn.close()
            sys.stderr.write("intercom: %s from %s\n" % (msg.get("type", "task"), msg.get("from", "?")))
            try:
                inject(msg, args.inject, args.inject_target, inbox)
            except Exception as e:
                sys.stderr.write("intercom: inject failed: %s\n" % e)
    except KeyboardInterrupt:
        pass
    finally:
        listener.close()
        try:
            os.unlink(path)
        except OSError:
            pass
    return 0


def cmd_status(args):
    d = socket_dir()
    name = args.me or cwd_basename()
    print("intercom: %s" % name)
    print("  socket: %s" % socket_path(name))
    print("")
    try:
        peers = sorted(f[:-5] for f in os.listdir(d) if f.endswith(".sock"))
    except FileNotFoundError:
        peers = []
    if peers:
        print("  peers:")
        for p in peers:
            print("    %s%s" % (p, " ←" if p == name else ""))
    else:
        print("  no peers")
    return 0


def cmd_bridge(args):
    """Forward TCP connections to a local Unix socket (cross-host bridge).

    Lets a remote host reach a local endpoint over TCP without socat.
    One JSON message per connection, forwarded verbatim in both directions.
    """
    import threading

    def pump(src, dst):
        try:
            while True:
                data = src.recv(65536)
                if not data:
                    break
                dst.sendall(data)
        except OSError:
            pass
        finally:
            try:
                dst.shutdown(socket.SHUT_WR)
            except OSError:
                pass

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    host, _, port = args.listen.rpartition(":")
    srv.bind((host or "0.0.0.0", int(port)))
    srv.listen(8)
    sys.stderr.write("intercom: bridge %s -> %s\n" % (args.listen, args.to))
    try:
        while True:
            conn, _ = srv.accept()
            def handle(c):
                try:
                    up = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                    up.connect(args.to)
                except Exception as e:
                    sys.stderr.write("intercom: bridge up failed: %s\n" % e)
                    c.close()
                    return
                t1 = threading.Thread(target=pump, args=(c, up), daemon=True)
                t2 = threading.Thread(target=pump, args=(up, c), daemon=True)
                t1.start(); t2.start(); t1.join(); t2.join()
                c.close(); up.close()
            threading.Thread(target=handle, args=(conn,), daemon=True).start()
    except KeyboardInterrupt:
        pass
    finally:
        srv.close()
    return 0


def main(argv=None):
    p = argparse.ArgumentParser(description="portable maki-intercom daemon")
    sub = p.add_subparsers(dest="cmd", required=True)

    ps = sub.add_parser("send", help="send a message to another agent")
    ps.add_argument("--to", required=True)
    ps.add_argument("--content", required=True)
    ps.add_argument("--type", default="task", choices=["task", "reply", "question", "status"])
    ps.add_argument("--reply-to", default=None)
    ps.add_argument("--id", default=None)
    ps.add_argument("--me", default=None, help="sender name (default: cwd basename)")
    ps.add_argument("--timeout", type=float, default=10.0)
    ps.add_argument("--tcp", default=None,
                    help="reach the target over TCP (host:port) instead of a local Unix socket; "
                         "use with a socat/intercom bridge for cross-host messaging")
    ps.set_defaults(func=cmd_send)

    pl = sub.add_parser("listen", help="listen for incoming messages")
    pl.add_argument("--me", default=None, help="this endpoint's name (default: cwd basename)")
    pl.add_argument("--inject", default="file", choices=["file", "cmd", "tmux"])
    pl.add_argument("--inject-target", default=None, help="cmd string or tmux session name")
    pl.add_argument("--inbox", default=None, help="inbox file (mode=file)")
    pl.set_defaults(func=cmd_listen)

    pt = sub.add_parser("status", help="show socket + peers")
    pt.add_argument("--me", default=None)
    pt.set_defaults(func=cmd_status)

    pb = sub.add_parser("bridge", help="forward TCP -> local Unix socket (cross-host)")
    pb.add_argument("--listen", default="0.0.0.0:19730", help="TCP host:port to listen on")
    pb.add_argument("--to", required=True, help="local Unix socket to forward to")
    pb.set_defaults(func=cmd_bridge)

    args = p.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
