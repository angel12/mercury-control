"""Opt-in Desktop continuity experiment. Run with the matching Hermes checkout's Python."""
import json
import os
import select
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import urllib.request
import uuid

from scripts.desktop_rig import cdp, procs, seed


tree = Path.cwd()
desktop = tree / "apps/desktop"
python = sys.executable

marker = uuid.uuid4().hex
port, vite, debug = procs.allocate_ports(3, set())
origin = f"http://127.0.0.1:{vite}"
children = []


def launch(args, cwd, env):
    children.append(subprocess.Popen(args, env=env, cwd=cwd, start_new_session=True,
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))


def wait_for(check):
    for _ in range(65):
        if any(p.poll() is not None for p in children):
            raise RuntimeError("Fixture exited")
        if result := check():
            return result
        time.sleep(.3)
    raise TimeoutError(check.__name__)


def page():
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{debug}/json/list", timeout=2) as r:
            return next((p["webSocketDebuggerUrl"] for p in json.load(r)
                         if p["url"].startswith(origin + "/")), None)
    except OSError:
        return None


def sdk(leg, expression):
    return leg.eval("(async()=>{const {host}=await import('/src/sdk/index.ts');return " + expression + "})()")


def run(root):
    dirs = seed.home_dirs(root)
    repo = Path(__file__).resolve().parents[1]
    plugin = dirs["hermes_home"] / "desktop-plugins/mercury"
    plugin.mkdir(parents=True)
    (plugin / "plugin.js").write_bytes((repo / "helpers/hermes-desktop/plugin.js").read_bytes())
    subprocess.run(["swiftc", "-swift-version", "6", repo / "Sources/MercuryControl/HermesDesktop.swift",
                    repo / "scripts/HermesFixture.swift", "-o", root / "fixture"], check=True)
    seed.seed_home(dirs, port)
    seed.link_install_record(dirs["hermes_home"], tree)
    seed.seed_app_user_data(root / "ud", [], (1440, 900))
    env = seed.isolated_env(dirs, Path.home() / ".hermes/tools")
    env.update(HERMES_DISABLE_LAZY_INSTALLS="1", PATH=os.environ["PATH"], TMPDIR=str(root),
               HERMES_DESKTOP_SKIP_PROTOCOL_REGISTRATION="1",
               HERMES_DESKTOP_USER_DATA_DIR=str(root / "ud"),
               HERMES_DESKTOP_IGNORE_EXISTING="1", HERMES_DESKTOP_APP_NAME="Mercury-"+marker,
               HERMES_DESKTOP_HERMES_ROOT=str(tree), HERMES_DESKTOP_PYTHON=python,
               HERMES_DESKTOP_DEV_SERVER=origin, HERMES_DESKTOP_CDP_PORT=str(debug))
    provider = root / "provider.py"
    source = (tree / "scripts/desktop_rig/fake_provider.py").read_text()
    provider.write_text(source.replace('"content": "done"', '"content": "reply-" + str(msgs[-1].get("content", ""))'))
    launch([python, provider, str(port), root / "counts"], root, env)
    launch(["node", "node_modules/vite/bin/vite.js", "--host", "127.0.0.1",
            "--port", str(vite), "--strictPort"], desktop, env)
    time.sleep(2)
    app = root / "app"
    app.mkdir()
    (app / "product-identity.cjs").symlink_to(desktop / "product-identity.cjs")
    (app / "package.json").write_bytes((desktop / "package.json").read_bytes())
    (app / "node_modules").symlink_to(desktop / "node_modules")
    subprocess.run(["node", "scripts/bundle-electron-main.mjs", "--dev", "--out", app / "dist"],
                   env=env, cwd=desktop, check=True, capture_output=True)
    launch(["node_modules/electron/dist/Electron.app/Contents/MacOS/Electron", app,
            f"--user-data-dir={root / 'ud'}"], desktop, env)
    leg = cdp.Leg("mercury", wait_for(page), root, (1440, 900))
    try:
        leg.wait_for("document.body?.innerText.includes('Make it yours') || "
                     "document.body?.innerText.includes('Hermes couldn’t load')", timeout=70)
        if leg.eval("document.body?.innerText.includes('Hermes couldn’t load')"):
            leg.cdp("Page.reload")
            leg.wait_for("document.body?.innerText.includes('Make it yours')", timeout=75)
        leg.dismiss_first_run()
        verify(leg, root)
    finally:
        leg.close()


def verify(leg, root):
    snapshot = """({
        owner: host.state.focusedSessionOwner.get(),
        stored: host.state.focusedStoredSessionId.get(),
        runtime: host.state.focusedSessionId.get(),
        busy: host.state.busy.get()
    })"""

    def focus():
        return sdk(leg, snapshot)

    def reply(prompt):
        return ("[...document.querySelectorAll('[data-role=assistant]')].some("
                f"node => node.checkVisibility() && node.innerText.includes({json.dumps('reply-' + prompt)}))")

    def draft():
        state = focus()
        return state["owner"] == owner and not any(
            state[key] for key in ("stored", "runtime", "busy")
        )

    owner = {"connectionId": "local", "profile": "default"}
    wait_for(draft)
    initial = None
    for turn in ("first", "second"):
        prompt = turn + "-" + marker
        expected = initial or dict(owner=owner, stored=None, runtime=None, busy=False)
        # Revalidate and submit in one synchronous renderer task.
        accepted = sdk(leg, f"""(() => {{
            const now = {snapshot}, expected = {json.dumps(expected)}
            return now.owner?.connectionId === expected.owner.connectionId &&
                now.owner?.profile === expected.owner.profile &&
                now.stored === expected.stored && now.runtime === expected.runtime &&
                now.busy === false && host.composer.submit(now.runtime ?? "new", {json.dumps(prompt)})
        }})()""")
        if not accepted:
            raise RuntimeError("Desktop focus changed, busy or submission declined")
        leg.wait_for(reply(prompt), what="assistant reply")
        wait_for(lambda: not focus()["busy"])
        state = focus()
        if state["owner"] != owner or not state["stored"] or not state["runtime"]:
            raise RuntimeError("Missing Desktop identity")
        if turn == "first":
            initial = state
        elif state != initial:
            raise RuntimeError("Follow-up changed identity")
        print(turn, "reply visible")
    fixture = subprocess.Popen([root / "fixture"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               text=True, start_new_session=True)
    children.append(fixture)
    code = fixture.stdout.readline().strip()
    if not code:
        raise RuntimeError("Could not start Mercury pairing")
    leg.click("Mercury")
    leg.eval(f"""(() => {{
        const input = document.querySelector('dialog[open] input[type=password]')
        input.value = {json.dumps(code)}
    }})()""")
    leg.click("Pair")
    leg.wait_text("Connected to Mercury", timeout=12)
    leg.click("Enable reviewed sends")
    def share_research():
        leg.eval("""(() => {
            const input = document.querySelector('dialog[open] input[placeholder="Spoken name"]')
            Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(input, 'Research')
            input.dispatchEvent(new Event('input', {bubbles:true}))
        })()""")
        leg.click("Share current chat")
        leg.wait_text("Shared for this connection")
    share_research()
    leg.click("Close")
    print("Desktop plugin paired and shared a chat")
    if not sdk(leg, f"host.composer.submit({json.dumps(initial['runtime'])}, 'third-{marker}')"):
        raise RuntimeError("No third turn")
    leg.wait_text("reply-third-" + marker)
    wait_for(lambda: not focus()["busy"])
    fixture.stdin.write("decline\n")
    fixture.stdin.flush()
    leg.wait_text("Send follow-up", timeout=8)
    leg.click("Decline")
    leg.wait_for("!document.querySelector('dialog[open]')")
    fixture.stdin.write("send\n")
    fixture.stdin.flush()
    leg.wait_text("Send follow-up", timeout=8)
    leg.click("Send follow-up")
    leg.wait_text("reply-reviewed")
    wait_for(lambda: not focus()["busy"])
    fixture.stdin.write("read\n")
    fixture.stdin.flush()
    if not select.select([fixture.stdout], [], [], 5)[0] or fixture.stdout.readline() != "playback-ready\n":
        raise RuntimeError("Wrong or missing playback content")
    print("Reviewed reply reached the playback boundary")
    sdk(leg, "host.newChat()")
    wait_for(draft)
    both = [reply(turn + "-" + marker) for turn in ("first", "second")]
    leg.wait_for("!(" + " || ".join(both) + ")", what="empty draft")
    leg.wait_text("Fake Model")
    wait_for(lambda: sdk(leg, "!host.state.awaitingResponse.get() && !host.state.busy.get()"))
    fixture.stdin.write("start\n")
    fixture.stdin.flush()
    leg.wait_text("Start new Hermes task", timeout=8)
    leg.click("Start task")
    leg.wait_for(reply("new-task"), what="new task reply")
    wait_for(lambda: not focus()["busy"])
    created = focus()
    if created["owner"] != owner or not created["stored"] or created["stored"] == initial["stored"]:
        raise RuntimeError("Task did not create a separate chat")
    print("Confirmed task created a distinct Desktop chat")
    # Stand in for a manual selection in this isolated single-owner fixture.
    # The production plugin must never open an unqualified stored ID.
    sdk(leg, f"host.openSession({json.dumps(initial['stored'])}, {{awaitHydration:true, expectHistory:true}})")
    wait_for(lambda: focus()["stored"] == initial["stored"] and bool(focus()["runtime"]))
    leg.wait_for(" && ".join(both), what="both assistant replies")
    leg.wait_for(reply("reviewed"), what="reviewed follow-up retained")
    if leg.eval(reply("declined")) or leg.eval(reply("new-task")):
        raise RuntimeError("Unexpected turn in original chat")
    reopened = focus()
    if reopened["owner"] != owner or reopened["stored"] != initial["stored"]:
        raise RuntimeError("Reopened another conversation")
    leg.click("Mercury")
    leg.wait_for("document.querySelector('dialog[open] input[placeholder=\"Spoken name\"]') !== null")
    if reopened["runtime"] != initial["runtime"]:
        leg.wait_text("Session changed. Share this chat again.")
        share_research()
        print("Re-shared after runtime change")
    else:
        leg.wait_text("Remove", timeout=3)
        print("Same runtime retained its share")
    leg.click("Close")
    fixture.stdin.write("open\n")
    fixture.stdin.flush()
    leg.wait_for("document.activeElement?.isContentEditable === true", what="primary composer focus")
    leg.click("Mercury")
    leg.wait_text("Requested focus for Research", timeout=12)
    leg.click("Remove")
    if not select.select([fixture.stdout], [], [], 5)[0] or fixture.stdout.readline() != "removed\n":
        raise RuntimeError("Mercury did not confirm removal while paired")
    print("Mercury confirmed removal while still paired")
    leg.click("Disconnect")
    leg.wait_text("Mercury · Disconnected")
    fixture.stdin.close()
    if fixture.wait(timeout=5) != 0:
        raise RuntimeError("Mercury fixture failed")


def stop_fixture_runtime(root):
    # Desktop may leave a detached Python worker alive after its window closes.
    # Only select Python processes holding the disposable home's own log open.
    log = root / "home/.hermes/logs/gateway.log"
    if not log.is_file() or log.is_symlink() or not log.resolve().is_relative_to(root.resolve()):
        print("Unable to verify worker cleanup without a fixture log", file=sys.stderr)
        return

    def workers():
        result = subprocess.run(["/usr/sbin/lsof", "-w", "-Fpfa", "-a", "-c", "python", str(log)],
                                capture_output=True, text=True, timeout=10)
        if result.returncode not in (0, 1) or result.stderr:
            raise RuntimeError("Cannot verify disposable runtime cleanup")
        writers = set()
        pid = None
        for field in result.stdout.splitlines():
            if field.startswith("p"):
                pid = int(field[1:])
            elif field in ("aw", "au"):
                if not pid:
                    raise RuntimeError("Missing worker identity in lsof output")
                writers.add(pid)
        return writers

    for pid in workers():
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    for _ in range(60):
        if not workers():
            return
        time.sleep(.5)
    raise RuntimeError("Disposable Desktop worker still active")


def main(root):
    try:
        run(root)
    finally:
        # Each launch owns a separate session. Give the leader time to close
        # normally, then retire any remaining members even if it exited early.
        for p in reversed(children):
            if p.poll() is None:
                p.terminate()
                try:
                    p.wait(5)
                except subprocess.TimeoutExpired:
                    pass
            try:
                os.killpg(p.pid, signal.SIGTERM)
                time.sleep(.3)
                os.killpg(p.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                # macOS can leave only protected or zombie members during exit.
                # Still reap our child and run all subsequent cleanup.
                if p.poll() is None:
                    p.kill()
            p.wait()
        stop_fixture_runtime(root)


if __name__ == "__main__":
    if sys.argv[1:] != ["--live"]:
        sys.exit("Pass --live to run the disposable macOS Desktop test")
    with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
        main(Path(tmp))
    print("PASS: both replies reopened in the same local/default Desktop chat")
