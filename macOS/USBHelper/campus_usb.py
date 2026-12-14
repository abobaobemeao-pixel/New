#!/usr/bin/env python3
"""CampusStream USB exchange. Only a selected trusted app's VendDocuments.
No network listener, no app installation, no reading pairing secrets or private libraries.
"""
import argparse
import asyncio
import base64
import hashlib
import json
import math
import os
from pathlib import Path
import re
import struct
import subprocess
import time
import uuid
import plistlib

os.umask(0o077)
HOME = Path.home()
SUPPORT = HOME / "Library/Application Support/CampusStream"
HELPER = SUPPORT / "USBHelper"
LOCAL = SUPPORT / "CampusStreamUSB"
REMOTE = "/Documents/CampusStreamUSB"
MARKER = b"CampusStreamUSB/1\n"
LABEL = "de.lecturestream.usbsync"
MAX = 96_000_000
RAW_MAX = 64_000_000
NAME = re.compile(r"([0-9a-f]{64})-(original|annotated|progress|folder|deleted|file|rename|lecturenote|bookmark|excourse|exitem|exblob)-(pdf|goodnotes|json|bin)-([0-9a-f]{16})-([0-9a-f]{64})\.json\Z")

def atomic(path, data):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    temp = path.parent / (".partial-" + uuid.uuid4().hex)
    try:
        with temp.open("xb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(temp, path)
    finally:
        temp.unlink(missing_ok=True)

def status(message):
    atomic(HELPER / "status.txt", (message + "\n").encode())
    print(message, flush=True)

def key(name):
    m = NAME.fullmatch(name)
    if not m:
        return None
    doc, kind, ext, stamp, digest = m.groups()
    if (kind == "original" and ext != "pdf") or (kind == "annotated" and ext not in ("pdf", "goodnotes")) or (kind in ("progress", "folder", "deleted", "rename", "lecturenote", "bookmark", "excourse", "exitem") and ext != "json") or (kind in ("file", "exblob") and ext != "bin"):
        return None
    date = struct.unpack(">d", bytes.fromhex(stamp))[0]
    if not math.isfinite(date):
        return None
    return (doc, kind, ext), (date, digest)

def newest(entries):
    """entries: (folder, filename). Outbox wins equal timestamps/digests."""
    found = {}
    for folder, name in entries:
        k = key(name)
        if k is None:
            continue
        slot, revision = k
        if slot not in found or revision > found[slot][0] or (
                revision == found[slot][0] and folder == "outbox"):
            found[slot] = (revision, folder, name)
    return found

def plan(left, right):
    """Only newer files cross the cable; no deletion or replacement of an outbox."""
    pull, push = [], []
    for slot in left.keys() | right.keys():
        l, r = left.get(slot), right.get(slot)
        if l is None or (r is not None and r[0] > l[0]):
            pull.append(r)
        elif r is None or l[0] > r[0]:
            push.append(l)
    return pull, push

def verify(name, blob):
    if len(blob) > MAX or key(name) is None:
        raise ValueError("Invalid USB envelope size/name")
    body = json.loads(blob)
    v = body["version"]
    data = base64.b64decode(body["data"], validate=True)
    if (not data and v["kind"] not in ("file", "exblob")) or len(data) > RAW_MAX or hashlib.sha256(data).hexdigest() != v["digest"]:
        raise ValueError("USB checksum mismatch")
    date = float(v["date"])
    if not math.isfinite(date):
        raise ValueError("Invalid date")
    expected = f'{body["documentID"]}-{v["kind"]}-{v["ext"]}-{struct.pack(">d", date).hex()}-{v["digest"]}.json'
    if expected != name or not isinstance(body["title"], str) or not isinstance(v["device"], str):
        raise ValueError("USB metadata mismatch")
    if v["ext"] == "pdf" and b"%PDF-" not in data[:1024]:
        raise ValueError("Invalid PDF")
    if v["kind"] == "progress" and (len(blob) > 4096 or data not in (b"moodle:0", b"moodle:1", b"external:0", b"external:1")):
        raise ValueError("Invalid reading progress")
    if v["kind"] == "deleted" and (len(blob) > 4096 or data != b"deleted-personal-v1" or date != 0):
        raise ValueError("Invalid deletion marker")
    if v["kind"] == "file":
        p = body.get("placement")
        title = body["title"]
        if not isinstance(p, dict) or p.get("originalDigest") != v["digest"] or not title or title in (".", "..") or "/" in title or len(title.encode("utf-8")) > 255 or any(ord(c) < 32 or ord(c) == 127 for c in title):
            raise ValueError("Invalid imported file")
    if v["kind"] == "bookmark":
        if len(blob) > 2_000_000 or date < 0:
            raise ValueError("Bookmark envelope exceeds limits")
        b = json.loads(data)
        if not isinstance(b, dict):
            raise ValueError("Invalid bookmark")
        owner, category, item = b.get("account"), b.get("category"), b.get("itemID")
        if not isinstance(owner, str) or not re.fullmatch(r"[0-9a-f]{64}", owner) or category not in ("watch", "lecture", "course") or type(item) is not int or item <= 0 or type(b.get("active")) is not bool:
            raise ValueError("Invalid bookmark identity")
        expected_id = hashlib.sha256(f"campus-bookmark-v1|{owner}|{category}|{item}".encode()).hexdigest()
        if b.get("id") != expected_id or body["documentID"] != expected_id or type(b.get("date")) not in (int, float) or float(b["date"]) != date:
            raise ValueError("Bookmark revision mismatch")
        video, course = b.get("video"), b.get("course")
        if not b["active"]:
            if video is not None or course is not None:
                raise ValueError("Invalid bookmark removal")
        elif category == "course":
            if video is not None or not isinstance(course, dict) or course.get("id") != item or course.get("lastRecording") is not None:
                raise ValueError("Invalid course bookmark")
            streams = course.get("streams") or []
            if not isinstance(streams, list) or len(streams) > 250 or any(not isinstance(x, dict) or x.get("playlistUrl") is not None or x.get("hlsUrl") is not None for x in streams):
                raise ValueError("Invalid course recording metadata")
        else:
            if course is not None or not isinstance(video, dict) or not isinstance(video.get("lecture"), dict) or video["lecture"].get("id") != item or video["lecture"].get("playlistUrl") is not None or video["lecture"].get("hlsUrl") is not None:
                raise ValueError("Invalid lecture bookmark")
    if v["kind"] in ("excourse", "exitem", "exblob"):
        verify_external(body, v, data, date)
    if v["kind"] == "lecturenote":
        if len(blob) > 8_000_000 or date < 0:
            raise ValueError("Lecture note envelope exceeds limits")
        note = json.loads(data)
        if not isinstance(note, dict) or note.get("id") != body["documentID"] or type(note.get("date")) not in (int, float) or float(note["date"]) != date or not isinstance(note.get("text"), str) or len(note["text"].encode("utf-8")) > 1_048_576:
            raise ValueError("Invalid lecture note")
    if v["kind"] == "rename":
        if len(blob) > 8192:
            raise ValueError("Rename metadata exceeds limit")
        r = json.loads(data)
        title = r.get("name")
        if r.get("id") != body["documentID"] or float(r["date"]) != date or (title is not None and (not isinstance(title, str) or not title.strip() or len(title) > 200 or any(ord(c) < 32 or ord(c) == 127 for c in title))):
            raise ValueError("Invalid material name")
    if v["kind"] == "folder":
        if len(blob) > 8192:
            raise ValueError("Folder metadata exceeds limit")
        f = json.loads(data)
        fid = f["id"]
        course = f["courseID"]
        parent = f.get("parent")
        title = f["title"]
        if not isinstance(fid, str) or str(uuid.UUID(fid)) != fid or not re.fullmatch(r"/course/view\.php\?id=[1-9][0-9]*", course):
            raise ValueError("Invalid folder identity")
        if parent is not None and (not isinstance(parent, str) or parent == "campus-local://folder/" + fid or not re.fullmatch(r"(?:/course/section\.php\?id=[1-9][0-9]*|/course/view\.php\?id=[1-9][0-9]*&section=(?:0|[1-9][0-9]*)|/mod/folder/view\.php\?id=[1-9][0-9]*|campus-local://folder/[0-9a-f-]{36})", parent)):
            raise ValueError("Invalid folder parent")
        if not isinstance(title, str) or not title.strip() or len(title) > 480 or any(ord(c) < 32 or ord(c) == 127 for c in title):
            raise ValueError("Invalid folder title")
        if hashlib.sha256(("campus-folder-v1|" + fid).encode()).hexdigest() != body["documentID"] or float(f["date"]) != date:
            raise ValueError("Folder identity mismatch")

def clean_name(name):
    return isinstance(name, str) and name.strip() != "" and name not in (".", "..") and "/" not in name and ":" not in name \
        and len(name.encode("utf-8")) <= 255 and not any(ord(c) < 32 or ord(c) == 127 for c in name)

def verify_external(body, v, data, date):
    """External courses: course settings, items and file contents."""
    kind, doc = v["kind"], body["documentID"]
    if kind == "excourse":
        if len(data) > 8192:
            raise ValueError("Course metadata exceeds limit")
        c = json.loads(data)
        cid = c.get("id")
        if not isinstance(cid, str) or str(uuid.UUID(cid)) != cid or hashlib.sha256(("campus-excourse-v1|" + cid).encode()).hexdigest() != doc:
            raise ValueError("Invalid course identity")
        title = c.get("title")
        if not isinstance(title, str) or len(title) > 200 or any(ord(ch) < 32 or ord(ch) == 127 for ch in title):
            raise ValueError("Invalid course title")
        if any(type(c.get(k)) is not bool for k in ("sync", "large", "deleted")) or type(c.get("date")) not in (int, float) or float(c["date"]) != date:
            raise ValueError("Invalid course settings")
    elif kind == "exitem":
        if len(data) > 16384:
            raise ValueError("Item metadata exceeds limit")
        it = json.loads(data)
        course, iid, parent, digest, size = it.get("course"), it.get("id"), it.get("parent"), it.get("digest"), it.get("size")
        if not isinstance(course, str) or str(uuid.UUID(course)) != course or not isinstance(iid, str) or not re.fullmatch(r"[0-9a-f]{32}", iid):
            raise ValueError("Invalid item identity")
        if hashlib.sha256(f"campus-exitem-v1|{course}|{iid}".encode()).hexdigest() != doc:
            raise ValueError("Item identity mismatch")
        if parent is not None and (not isinstance(parent, str) or not re.fullmatch(r"[0-9a-f]{32}", parent) or parent == iid):
            raise ValueError("Invalid item parent")
        if not clean_name(it.get("name")) or type(it.get("folder")) is not bool or type(it.get("deleted")) is not bool:
            raise ValueError("Invalid item")
        if digest is not None and (not isinstance(digest, str) or not re.fullmatch(r"[0-9a-f]{64}", digest)):
            raise ValueError("Invalid item digest")
        if size is not None and (type(size) is not int or size < 0):
            raise ValueError("Invalid item size")
        if type(it.get("date")) not in (int, float) or float(it["date"]) != date:
            raise ValueError("Item revision mismatch")
    elif kind == "exblob":
        if date != 0 or body["title"] != "" or hashlib.sha256(("campus-exblob-v1|" + v["digest"]).encode()).hexdigest() != doc:
            raise ValueError("Invalid file contents envelope")

def local_entries():
    result = []
    for folder in ("outbox", "inbox"):
        directory = LOCAL / folder
        if directory.is_dir():
            result.extend((folder, p.name) for p in directory.iterdir()
                          if p.is_file() and not p.is_symlink() and key(p.name))
    return newest(result)

def local_read(folder, name):
    p = LOCAL / folder / name
    if p.is_symlink() or p.stat().st_size > MAX:
        raise ValueError("Unsafe local envelope")
    return p.read_bytes()

async def remote_entries(afc, remote):
    items = []
    for folder in ("outbox", "inbox"):
        path = f"{remote}/{folder}"
        items.extend((folder, name) for name in await afc.listdir(path) if key(name))
    return newest(items)

async def remote_read(afc, path):
    info = await afc.stat(path)
    if int(info["st_size"]) > MAX or info.get("st_ifmt") == "S_IFLNK":
        raise ValueError("Unsafe remote envelope")
    data = await afc.get_file_contents(path)
    if len(data) > MAX:
        raise ValueError("Remote file exceeds limit")
    return data

async def remote_root(afc):
    # VendDocuments commonly exposes /Documents; some versions root directly there.
    for prefix in (REMOTE, "/CampusStreamUSB"):
        try:
            if await afc.get_file_contents(prefix + "/enabled") == MARKER:
                return prefix
        except Exception:
            pass
    return None

async def prune_remote_inbox(afc, remote, name):
    slot, rev = key(name)
    for old in await afc.listdir(remote + "/inbox"):
        parsed = key(old)
        if parsed and parsed[0] == slot and parsed[1] < rev:
            try:
                await afc.rm(remote + "/inbox/" + old)
            except Exception:
                pass

def prune_local_inbox(name):
    slot, rev = key(name)
    for p in (LOCAL / "inbox").iterdir():
        parsed = key(p.name)
        if parsed and parsed[0] == slot and parsed[1] < rev and p.is_file() and not p.is_symlink():
            p.unlink(missing_ok=True)

async def exchange(config):
    from pymobiledevice3.usbmux import list_devices
    from pymobiledevice3.lockdown import create_using_usbmux
    from pymobiledevice3.services.house_arrest import HouseArrestService
    if not (LOCAL / "enabled").is_file() or (LOCAL / "enabled").read_bytes() != MARKER:
        return "USB sync disabled on Mac."
    devices = [d for d in await list_devices() if d.connection_type == "USB" and d.serial == config["serial"]]
    if not devices:
        return "Waiting for this authorized device over USB."
    # Explicit USB, selected device only, no unsolicited trust prompts.
    async with await create_using_usbmux(serial=config["serial"], connection_type="USB", autopair=False) as lockdown:
        async with await HouseArrestService.create(lockdown, config["bundle"], documents_only=True) as afc:
            remote = await remote_root(afc)
            if not remote:
                return "Enable automatic USB synchronization in CampusStream on the connected device."
            left, right = local_entries(), await remote_entries(afc, remote)
            pull, push = plan(left, right)
            received = sent = 0
            for _, folder, name in pull:
                if not (LOCAL / "enabled").exists() or await remote_root(afc) != remote:
                    return "USB sync disabled; stopped."
                blob = await remote_read(afc, f"{remote}/{folder}/{name}")
                verify(name, blob)
                atomic(LOCAL / "inbox" / name, blob)
                prune_local_inbox(name)
                received += 1
            for _, folder, name in push:
                if not (LOCAL / "enabled").exists() or await remote_root(afc) != remote:
                    return "USB sync disabled; stopped."
                blob = local_read(folder, name)
                verify(name, blob)
                temp = remote + "/inbox/.partial-" + uuid.uuid4().hex
                final = remote + "/inbox/" + name
                try:
                    await afc.set_file_contents(temp, blob)
                    # Verify actual received bytes before publishing the name.
                    copied = await remote_read(afc, temp)
                    if hashlib.sha256(copied).digest() != hashlib.sha256(blob).digest():
                        raise ValueError("USB write verification failed")
                    await afc.rename(temp, final)
                    await prune_remote_inbox(afc, remote, name)
                    sent += 1
                finally:
                    try:
                        await afc.rm(temp)
                    except Exception:
                        pass
            # A receipt is only written after an actual verified exchange pass.
            receipt = json.dumps({"timestamp": time.time(), "received": sent, "sent": received}).encode()
            temp = remote + "/.receipt-" + uuid.uuid4().hex
            try:
                await afc.set_file_contents(temp, receipt)
                try:
                    await afc.rm(remote + "/last-exchange.json")
                except Exception:
                    pass
                await afc.rename(temp, remote + "/last-exchange.json")
            finally:
                try:
                    await afc.rm(temp)
                except Exception:
                    pass
            if sent or received:
                return f"USB: {received} received, {sent} sent. Notes appear when the apps are active."
            return "Authorized device connected · exchange up to date."

def authorized_devices(config):
    # Migrate the original single-device format, retaining its explicit trust.
    entries = config.get("devices")
    if entries is None:
        entries = [config] if "serial" in config and "bundle" in config else []
    return [d for d in entries if isinstance(d, dict) and isinstance(d.get("serial"), str) and isinstance(d.get("bundle"), str)]

async def setup():
    from pymobiledevice3.usbmux import list_devices
    from pymobiledevice3.lockdown import create_using_usbmux
    from pymobiledevice3.services.house_arrest import HouseArrestService
    devices = [d for d in await list_devices() if d.connection_type == "USB"]
    if len(devices) != 1:
        raise RuntimeError("Connect exactly one intended unlocked iPhone or iPad using USB.")
    device = devices[0]
    print("Found one USB device. This setup authorizes only this device and its CampusStream app.")
    bundle = input("CampusStream bundle identifier [de.lecturestream.app]: ").strip() or "de.lecturestream.app"
    if not re.fullmatch(r"[A-Za-z0-9.-]{3,200}", bundle) or not bundle.startswith("de.lecturestream.app"):
        raise ValueError("Enter CampusStream's exact bundle ID, including any Sideloadly suffix.")
    if input("Enable automatic exchange of your study notes with this device? [y/N]: ").lower().strip() != "y":
        raise RuntimeError("Setup cancelled.")
    if not (LOCAL / "enabled").exists():
        raise RuntimeError("Enable automatic USB synchronization in CampusStream on Mac first.")
    async with await create_using_usbmux(serial=device.serial, connection_type="USB", autopair=False) as lockdown:
        async with await HouseArrestService.create(lockdown, bundle, documents_only=True) as afc:
            if not await remote_root(afc):
                raise RuntimeError("Enable USB sync on the connected device, then try again. Confirm the installed bundle ID.")
    config_path = HELPER / "config.json"
    old = json.loads(config_path.read_text()) if config_path.is_file() else {}
    entries = authorized_devices(old)
    if entries and input("Keep previously authorized devices? [Y/n]: ").strip().lower() == "n":
        entries = []
    entries = [entry for entry in entries if entry["serial"] != device.serial]
    entries.append({"serial": device.serial, "bundle": bundle})
    atomic(config_path, json.dumps({"devices": entries}).encode())
    agent = HOME / "Library/LaunchAgents" / (LABEL + ".plist")
    plist = {"Label": LABEL, "ProgramArguments": [str(HELPER / "venv/bin/python"), str(HELPER / "campus_usb.py"), "--run"],
             "RunAtLoad": True, "KeepAlive": True, "ThrottleInterval": 15,
             "ProcessType": "Background",
             "StandardOutPath": str(HELPER / "helper.log"), "StandardErrorPath": str(HELPER / "helper.log")}
    atomic(agent, plistlib.dumps(plist))
    domain = f"gui/{os.getuid()}"
    subprocess.run(["/bin/launchctl", "bootout", f"{domain}/{LABEL}"], capture_output=True)
    subprocess.run(["/bin/launchctl", "enable", f"{domain}/{LABEL}"], check=True)
    subprocess.run(["/bin/launchctl", "bootstrap", domain, str(agent)], check=True)
    print("Automatic USB sync helper enabled. You may close this window.")

async def run():
    from pymobiledevice3.usbmux import list_devices
    previous = None
    while True:
        try:
            config = json.loads((HELPER / "config.json").read_text())
            allowed = authorized_devices(config)
            connected = {d.serial for d in await list_devices() if d.connection_type == "USB"}
            targets = [d for d in allowed if d["serial"] in connected]
            if not targets:
                msg = ("Connected USB device not authorized. Run CampusStream USB setup for this iPhone or iPad."
                       if connected else "Waiting for an authorized iPhone or iPad over USB.")
            else:
                messages = []
                for i, target in enumerate(targets, 1):
                    try:
                        result = await asyncio.wait_for(exchange(target), timeout=180)
                    except Exception as e:
                        result = f"USB unavailable ({type(e).__name__}). Check trust, lock state and installed bundle ID."
                    messages.append(f"Device {i}: {result}")
                msg = " | ".join(messages)
        except Exception as e:
            msg = f"USB unavailable ({type(e).__name__}). Check helper configuration."
        if msg != previous:
            status(msg)
            previous = msg
        await asyncio.sleep(10)

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--setup", action="store_true")
    group.add_argument("--run", action="store_true")
    args = parser.parse_args()
    asyncio.run(setup() if args.setup else run())
