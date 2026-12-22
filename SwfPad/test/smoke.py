"""Starts the finished app without a window and edits two sample SWFs through it.

usage: python3 smoke.py SwfPad.app as3.swf as2.swf
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

app, as3, as2 = (Path(a).resolve() for a in sys.argv[1:4])
# Everything the app writes goes into this throwaway home folder, removed at the end.
temp = tempfile.TemporaryDirectory(prefix="swfpad-test-")
home = Path(temp.name).resolve()
mac = sys.platform == "darwin"
data = home / ("Library/Application Support/SwfPad" if mac else ".swfpad")
log = home / "Library/Logs/SwfPad.log"
log.parent.mkdir(parents=True)

# An installed FFDec leaves settings here. SwfPad must neither need nor use them, even when they are broken.
for folder in ("Library/Application Support/FFDec", ".config/FFDec", ".FFDec"):
    (home / folder).mkdir(parents=True)
    (home / folder / "config.toml").write_text("[decompilation]\nautoDeobfuscate = tru\nthis is not valid")

# Java takes the home folder from the user account, not from HOME, so it is passed separately.
# The language settings are removed because apps started from Finder have none either.
env = {k: v for k, v in os.environ.items() if k not in ("JAVA_HOME", "LANG", "LC_ALL", "LC_CTYPE")}
env.update(HOME=str(home), JAVA_TOOL_OPTIONS=f"-Duser.home={home}")
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
passed = 0


def check(ok, what):
    global passed
    if not ok:
        text = log.read_text(errors="replace") if log.is_file() else "no log file"
        raise SystemExit(f"error: test failed: {what}\n--- log ---\n{text[-4000:]}")
    passed += 1
    print("ok  ", what, flush=True)


def request(path, body=None, token=None):
    post = token is not None
    return opener.open(urllib.request.Request(base + path, data=json.dumps(body or {}).encode() if post else None,
                                              headers={"X-Token": token} if post else {}), timeout=120)


def api(cmd, **body):
    r = json.load(request("/api/" + cmd, body, instance["token"]))
    check("error" not in r, f"{cmd} answers") if "error" in r else None
    return r


subprocess.run([str(app / "Contents/MacOS/SwfPad"), "--no-window"], env=env, check=True, timeout=60)
info = data / "instance.json"
for _ in range(100):
    if info.is_file() and info.stat().st_size:
        break
    time.sleep(0.2)
check(info.is_file(), "the launcher starts the app")
instance = json.loads(info.read_text())
base = f"http://127.0.0.1:{instance['port']}"
try:
    check("/runtime/bin/java" in log.read_text(errors="replace"), "it uses the Java inside the app")
    check("Exception" not in log.read_text(errors="replace") and "SEVERE" not in log.read_text(errors="replace"),
          "it ignores the settings of an installed FFDec")
    for page in ("/", "/app.js", "/style.css", "/vs/loader.js", "/vs/editor/editor.main.js",
                 "/vs/base/browser/ui/codicons/codicon/codicon.ttf"):
        check(len(request(page).read()) > 100, "serves " + page)
    try:
        request("/api/state", {}, "wrong")
        refused = False
    except urllib.error.HTTPError as e:
        refused = e.code == 403
    check(refused, "a wrong token is refused")

    # ActionScript 3, in a folder with a space and an umlaut in its name
    folder = home / "My Gämes"
    folder.mkdir()
    shutil.copy(as3, folder / "game.swf")
    r = api("open", path=str(folder / "game.swf"))
    check(r["count"] == 195, f"opens an AS3 file ({r['count']} scripts)")
    cls = "0|tests.TestHello"
    src = api("source", id=cls)["text"]
    r = api("compile", id=cls, text=src.replace('"hello"', '"patched"'))
    check(r["ok"] and not r["problems"], "compiles ActionScript")
    r = api("compile", id=cls, text=src.replace('"hello");', '"hello" ;'))
    check(not r["ok"] and r["problems"][0]["line"] == 13, "reports a syntax error with its line")
    r = api("compile", id=cls, text=src.replace("trace(", "tracee("))
    check(r["ok"] and "tracee" in r["problems"][0]["message"], "warns about a misspelled name")
    api("undo")
    methods = api("source", id=cls)["methods"]
    run = next(m["index"] for m in methods if m["name"] == "run")
    p = api("pcode", id=cls, method=run)
    r = api("assemble", id=cls, method=run, rev=p["rev"], text=p["text"].replace('"patched"', '"from P-code"'))
    check(r["ok"] and '"from P-code"' in r["text"], "assembles P-code")
    r = api("addClass", name="game.DebugPanel")
    check(r["id"] == "0|game.DebugPanel" and r["undo"] == "new class game.DebugPanel" and r["unbuilt"], "adds a class")
    r = api("undo")
    check("0|game.DebugPanel" not in r["changed"] and r["count"] == 195, "undoes it")
    api("addClass", name="game.DebugPanel")
    r = api("build")
    built = folder / "game_mod.swf"
    check(built.is_file() and Path(r["output"]).name == built.name, "builds a new SWF")
    check((folder / "game.swf").read_bytes() == as3.read_bytes(), "leaves the original alone")
    r = api("open", path=str(built))
    check(r["count"] == 196 and "from P-code" in api("decompiled", id=cls)["text"], "the new SWF holds the changes")

    # ActionScript 1/2
    shutil.copy(as2, folder / "old.swf")
    r = api("open", path=str(folder / "old.swf"))
    check(r["count"] == 105, f"opens an AS2 file ({r['count']} scripts)")
    cls = "0|DoInitAction"
    check(api("compile", id=cls, text='trace("as2 patched");')["ok"], "compiles ActionScript 2")
    api("build")
    api("open", path=str(folder / "old_mod.swf"))
    check("as2 patched" in api("decompiled", id=cls)["text"], "the new AS2 file holds the change")
finally:
    # Only the server that this test started: its command line holds the path of the tested app.
    pids = subprocess.run(["pgrep", "-f", str(app / "Contents/Resources/swfpad.jar")], capture_output=True, text=True).stdout
    for pid in pids.split():
        subprocess.run(["kill", pid], check=False)
    time.sleep(2)  # let it finish writing before the folder goes
print(f"{passed} checks passed")
