#!/usr/bin/env python3
# Pretend SIM phone for tests: same wire format as the iPhone 5 bridge. Commands on tcp 47600, one line each.
import json, math, os, socket, struct, subprocess, sys, threading, time, uuid, wave
TOKEN = 0x1234ABCD; NUMBER = "+15550100"
out = open("fake.log", "w", buffering=1)
def log(*a): print("%.2f" % time.time(), *a, file=out)
S = dict(link=None, call=None, state=None, muted=False, got=[], voice=0, hellos=0, peak=0, samples=0, bad=0, first=None, gapmax=0.0, last=None)
def machine():
    last = time.time()
    while True:
        time.sleep(.02); now = time.time()
        if now - last > .1 and S["first"]: S.setdefault("stalls", []).append([round(now - S["first"], 2), round(now - last, 2)])
        last = now
threading.Thread(target=machine, daemon=True).start()
pcm = bytearray(); lock = threading.Lock()
def send(p):
    c = S["link"]
    if not c: log("no link for", p["type"]); return
    d = json.dumps(p).encode(); log("->", p["type"], p.get("body", ""))
    with lock: c.sendall(struct.pack(">I", len(d)) + d)
def endpoint(): send(dict(type="audio_endpoint", id=str(uuid.uuid4()).upper(), body="127.0.0.1:47496:%08x" % TOKEN))
def calls():
    if S["state"] == "ringing": send(dict(type="incoming_call", id=S["call"], callerNumber=NUMBER, callerName=""))
    if S["state"] == "active": send(dict(type="call_active", id=S["call"], callerNumber=NUMBER))
def handle(p, c):
    t, i, b = p.get("type"), p.get("id"), p.get("body")
    if t != "relay_check": S["got"].append(t + (":" + b if t == "call_action" else "")); log("<-", t, b if t != "wifi_hello" else "(key)")
    if t == "wifi_hello":
        S["link"] = c; send(dict(type="hello", sender="iPhone 5", body="sim_bridge_v3")); calls(); endpoint()
    elif t == "relay_check": send(dict(type="relay_checked", id=i))
    elif t == "call_action":
        if b == "answer" and S["state"] == "ringing": S["state"] = "active"; time.sleep(.4); calls(); endpoint()
        elif b in ("hangup", "decline"): S["state"] = None; send(dict(type="call_ended", id=i))
        elif b in ("mute", "unmute"): S["muted"] = b == "mute"
    elif t == "sms_reply":
        S["text"] = b; send(dict(type="sms_status", id=i, body="Sending from SIM phone…")); time.sleep(1); send(dict(type="sms_status", id=i, body="Sent"))
    elif t == "dial":
        S["call"] = str(uuid.uuid4()).upper(); S["dialed"] = p.get("callerNumber"); send(dict(type="call_status", id=i, body="Calling…"))
        send(dict(type="call_dialing", id=S["call"], callerNumber=p.get("callerNumber"), body=i)); time.sleep(3)
        S["state"] = "active"; send(dict(type="call_active", id=S["call"], callerNumber=p.get("callerNumber"))); endpoint()
def client(c):
    buf = b""
    try:
        while True:
            d = c.recv(65536)
            if not d: break
            buf += d
            while len(buf) >= 4:
                n = struct.unpack(">I", buf[:4])[0]
                if len(buf) < n + 4: break
                p = json.loads(buf[4:n+4]); buf = buf[n+4:]
                threading.Thread(target=handle, args=(p, c), daemon=True).start() if p.get("type") in ("call_action", "sms_reply", "dial") else handle(p, c)
    except Exception as e: log("client", repr(e))
    if S["link"] is c: S["link"] = None
    log("link closed")
def server():
    s = socket.create_server(("0.0.0.0", 47497), reuse_port=False)
    while True: c, a = s.accept(); log("connection", a[0]); threading.Thread(target=client, args=(c,), daemon=True).start()
u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.bind(("0.0.0.0", 47496)); peer = [None]
def udp_in():
    while True:
        d, a = u.recvfrom(9000)
        if len(d) < 12 or d[:3] != b"ARC": S["bad"] += 1; continue
        tok, rate = struct.unpack("<II", d[4:12])
        if tok != TOKEN: S["bad"] += 1; continue
        peer[0] = a
        if d[3:4] == b"0": S["hellos"] += 1; u.sendto(b"ARC1\0K\0\0" + struct.pack("<I", 16000) + bytes(128), a)
        elif d[3:4] == b"2":
            now = time.time(); n = (len(d) - 12) // 2; v = struct.unpack("<%dh" % n, d[12:12+2*n])
            if S["last"]: S["gapmax"] = max(S["gapmax"], now - S["last"]); (now - S["last"] > .15) and S.setdefault("gaps", []).append([round(now - S["first"], 2), round(now - S["last"], 2)])
            S["first"] = S["first"] or now; S["last"] = now; S["voice"] += 1; S["samples"] += n; S["rate"] = rate
            S["peak"] = max(S["peak"], max(map(abs, v))); pcm.extend(d[12:12+2*n])
def udp_out():
    seq = 0; ph = 0; nxt = time.time()
    while True:
        nxt += .02; time.sleep(max(0, nxt - time.time()))
        if S["state"] != "active" or not peer[0]: continue
        seq = seq % 65535 + 1
        v = [int(9000 * math.sin(2 * math.pi * 440 * (ph + k) / 16000)) for k in range(320)]; ph += 320
        u.sendto(b"ARC1" + bytes([200]) + b"P" + struct.pack("<HI", seq, 16000) + struct.pack("<320h", *v), peer[0])
def command(line):
    w, _, rest = line.partition(" ")
    if w == "ring":
        S.update(call=str(uuid.uuid4()).upper(), state="ringing", voice=0, samples=0, peak=0, gapmax=0.0, gaps=[], stalls=[], first=None, last=None, got=[]); pcm.clear(); calls()
    elif w == "end": S["state"] = None; send(dict(type="call_ended", id=S["call"]))
    elif w == "sms": send(dict(type="sms", id=str(uuid.uuid4()).upper(), sender=NUMBER, body=rest))
    elif w == "drop":
        c = S["link"]; c and c.shutdown(socket.SHUT_RDWR)
    elif w == "wav":
        with wave.open(rest, "wb") as f: f.setnchannels(1); f.setsampwidth(2); f.setframerate(16000); f.writeframes(bytes(pcm))
    r = {k: v for k, v in S.items() if k != "link"}; r["linked"] = S["link"] is not None
    if S["first"] and S["last"] > S["first"]: r["per_second"] = round(S["samples"] / (S["last"] - S["first"]))
    log("command", line, json.dumps(r)); return json.dumps(r)
threading.Thread(target=server, daemon=True).start(); threading.Thread(target=udp_in, daemon=True).start(); threading.Thread(target=udp_out, daemon=True).start()
if "--no-bonjour" not in sys.argv: subprocess.Popen(["dns-sd", "-R", "ArcRing SIM", "_arcring._tcp", "local", "47497"], stdout=out, stderr=out)
s = socket.create_server(("127.0.0.1", 47600)); print("ready", flush=True)
while True:
    c, _ = s.accept(); line = c.recv(4096).decode().strip()
    try: c.sendall(command(line).encode())
    except Exception as e: log("command failed", line, repr(e))
    c.close()
