#!/usr/bin/env python3
"""Minimal UI-test control server shared by scan_to_cad video/reel scripts.

Talks to ``TutorialTakeUITests`` over loopback HTTP so host scripts can drive
simulator taps alongside the agent bridge.
"""

from http.server import BaseHTTPRequestHandler, HTTPServer
import os
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
BRIDGE_PORT = os.environ.get("OS3D_TUTORIAL_BRIDGE_PORT", "8931")
CONTROL_PORT = int(os.environ.get("OS3D_TUTORIAL_CONTROL_PORT", "8930"))
DD = os.environ.get("OS3D_VIDEO_DD", os.path.join(HERE, "dd"))
ORIENTATION = os.environ.get("OS3D_VIDEO_ORIENTATION", "landscape")


def log(message):
    print(f"[{time.strftime('%H:%M:%S')}] {message}", flush=True)


class Control:
    def __init__(self, port=CONTROL_PORT):
        self.pending, self.events, self.lock = "", [], threading.Lock()
        self.touches = []
        outer = self

        class H(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_GET(self):
                with outer.lock:
                    body = outer.pending if self.path == "/next" else ""
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body.encode())

            def do_POST(self):
                n = int(self.headers.get("Content-Length", 0))
                msg = self.rfile.read(n).decode()
                with outer.lock:
                    if msg.startswith("vis:"):
                        outer.touches.append((time.time(), msg[4:]))
                    else:
                        outer.events.append(msg)
                        if msg.startswith("done"):
                            outer.pending = ""
                self.send_response(200)
                self.send_header("Content-Length", "0")
                self.end_headers()

        self.server = HTTPServer(("127.0.0.1", port), H)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def wait_event(self, prefix, timeout):
        end = time.time() + timeout
        while time.time() < end:
            with self.lock:
                for e in self.events:
                    if e.startswith(prefix):
                        self.events.remove(e)
                        return e
            time.sleep(0.05)
        sys.exit(f"timed out waiting for the test to report {prefix!r}")

    def act(self, action, timeout=30):
        log(f"touch: {action}")
        with self.lock:
            self.pending = action
        r = self.wait_event("done", timeout)
        if r != "done":
            log(f"   -> {r}")
        return r

    def finish(self):
        with self.lock:
            self.pending = "finish"


def start_test(udid, log_path, test="TutorialTakeUITests"):
    env = dict(
        os.environ,
        TEST_RUNNER_OS3D_TUTORIAL_CONTROL_PORT=str(CONTROL_PORT),
        TEST_RUNNER_OS3D_TUTORIAL_BRIDGE_PORT=BRIDGE_PORT,
        TEST_RUNNER_OS3D_TAKE_ORIENTATION=ORIENTATION,
        TEST_RUNNER_OS3D_TUTORIAL_TAKE="1",
    )
    cmdline = [
        "xcodebuild",
        "test",
        "-project",
        os.path.join(ROOT, "openshape3d.xcodeproj"),
        "-scheme",
        "openshape3d",
        "-destination",
        f"platform=iOS Simulator,id={udid}",
        "-derivedDataPath",
        DD,
        "-parallel-testing-enabled",
        "NO",
        f"-only-testing:openshape3dUITests/{test}",
    ]
    return subprocess.Popen(cmdline, env=env, stdout=open(log_path, "w"), stderr=subprocess.STDOUT)
