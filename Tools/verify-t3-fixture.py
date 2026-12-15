#!/usr/bin/env python3
"""Run T3 against one newly created, offline project and a failing local Codex stub.

The installed GUI, server, agent sessions, accounts and user projects are not
involved. Server writes are confined to a temporary directory by sandbox-exec.
"""

import argparse
import json
import os
from pathlib import Path
import shlex
import signal
import socket
import sqlite3
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]


def require(value, reason):
    if not value:
        raise RuntimeError(reason)


def run():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--voice", type=Path, help="Run the actual voice loop on voice-fixtures-mac.py output.")
    options = parser.parse_args()
    if options.voice:
        require((options.voice / "manifest.json").is_file(), "Supply generated voice fixtures for the spoken test.")
    launcher = Path.home() / ".t3/bin/t3"
    require(launcher.is_file(), "The installed desktop T3 CLI is needed for this test.")
    require(Path("/usr/bin/sandbox-exec").exists(), "This test requires the macOS sandbox.")
    with tempfile.TemporaryDirectory(prefix="voice-T3-") as directory:
        path = Path(directory).resolve()
        server = path / "base"
        project = path / "Studio"
        project.mkdir()
        (path / "bin").mkdir()
        stub = path / "bin/codex"
        stub.write_text("#!/bin/sh\nexit 1\n")
        stub.chmod(0o700)
        cli = path / "t3"
        script = launcher.read_text()
        require(
            "ELECTRON_RUN_AS_NODE=1" in script and "T3CODE_HOME" in script,
            "Expected the installed desktop wrapper. Refusing a different CLI.",
        )
        cli.write_text(script.replace(str(Path.home() / ".t3"), str(server)))
        cli.chmod(0o700)
        policy = path / "locked.sb"
        policy.write_text(f'''(version 1)(allow default)
            (deny network-outbound)(allow network-outbound (remote ip "localhost:*") (remote unix-socket))
            (deny file-read* file-write* (subpath "{Path.home()}/.t3") (subpath "{Path.home()}/.codex")
                   (subpath "{Path.home()}/Developer") (subpath "{Path.home()}/Documents")
                   (subpath "{Path.home()}/Downloads") (subpath "{Path.home()}/Desktop"))
            (deny file-write* (subpath "{Path.home()}"))''')
        wrapper = path / "fixture-t3"
        env = [
            "PATH=" + str(path / "bin") + ":/usr/bin:/bin",
            "HOME=" + str(path),
            "TMPDIR=" + str(path),
            "CODEX_HOME=" + str(path / "codex"),
            "T3CODE_HOME=" + str(server),
            "USER=" + os.environ["USER"],
            "LANG=en_US.UTF-8",
        ]
        args = ["/usr/bin/env", "-i", *env, "/usr/bin/sandbox-exec", "-f", str(policy), str(cli)]
        wrapper.write_text(
            "#!/bin/sh\nset -eu\ncd " + shlex.quote(str(path)) + "\nexec " + shlex.join(args) + ' "$@"\n'
        )
        wrapper.chmod(0o700)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = str(sock.getsockname()[1])

        def command(*action):
            return subprocess.run(
                [wrapper, *action], cwd=directory, capture_output=True, text=True, check=True, timeout=15
            ).stdout

        with (path / "server.log").open("wb") as log:
            proc = subprocess.Popen(
                [wrapper, "serve", "--host", "127.0.0.1", "--port", port, "--no-browser", "--base-dir", server],
                cwd=directory,
                stdin=subprocess.DEVNULL,
                stdout=log,
                stderr=log,
                start_new_session=True,
            )
        try:
            runtime = server / "userdata/server-runtime.json"
            for _ in range(125):
                if proc.poll() is not None or runtime.exists():
                    break
                time.sleep(0.16)
            require(proc.poll() is None and runtime.exists(), "The private test server failed to start")
            command("project", "add", "--title", "Test Studio", str(project))
            with sqlite3.connect(f"file:{server}/userdata/statev2.sqlite?mode=ro", uri=True) as db:
                rows = db.execute("SELECT project_id, workspace_root FROM projection_projects").fetchall()
            require(len(rows) == 1 and rows[0][1] == str(project), "Refusing anything but a disposable test workspace")
            pid = rows[0][0]
            (path / "test-id").write_text(pid)
            test_env = {**os.environ, "VOICE_TEST_DISPOSABLE_T3": str(path)}
            test_env.pop("VOICE_TEST_T3_WITH_SPEECH", None)
            if options.voice:
                test_env["VOICE_TEST_T3_WITH_SPEECH"] = str(options.voice.resolve())
            result = subprocess.run(
                [ROOT / "Tools/test", "--filter", "T3InstallationTests"],
                cwd=ROOT,
                env=test_env,
                timeout=300,
            )
            require(result.returncode == 0, "Swift T3 verification failed")
            threads = json.loads(command("thread", "list", "--json", "--project", pid))
            require(len(threads) == 3, "Wrong number of test threads")
            expected = "Review the layout by Tuesday." if options.voice else "Fixture context goes only to thread two."
            second = "check the layout" if options.voice else "line 2"
            require(sum(second in t["title"].lower() for t in threads) == 1, "No unique second thread")
            for thread in threads:
                state = json.loads(command("thread", "show", "--json", "--messages", "10", thread["threadId"]))
                texts = [m["text"] for m in state["messages"] if m.get("role") == "user"]
                print("Offline fixture", thread["title"], thread["status"], texts, flush=True)
                target = second in thread["title"].lower()
                require(len(texts) == (2 if target else 1), "Unexpected submission count")
                require(
                    any(expected in text for text in texts) == target, "Handoff did not reach only the second thread"
                )
                require(all("private old text" not in text for text in texts), "Older quoted content escaped")
            print("Real T3 CLI verified three isolated threads, four messages, one handoff, no working provider.")
        finally:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGTERM)
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait()


if __name__ == "__main__":
    run()
