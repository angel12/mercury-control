"""Mercury Control's local Cua S1 tie-breaker.

A single-threaded HTTP server on 127.0.0.1 that keeps cua-s1-4b-0.2 (text modality) loaded and
scores a closed list of candidate elements against what the user said.

  GET  /health  -> {"ready": bool, "error": str | null, "model": str}
  POST /choose  {"goal", "app", "axTree", "options": [{"id", "role", "label", "action"}]}
                -> {"probabilities": {id: p}, "ms": int}

Started and stopped by the app; run by hand with:
  venv/bin/python server.py --port 47811
"""

from __future__ import annotations

import argparse
import json
import os
import threading
import time
import traceback
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent
BASE = Path(os.environ.get("S1_BASE_MODEL_PATH", ROOT / "models" / "Qwen3.5-4B"))
ADAPTER = Path(os.environ.get("S1_ADAPTER_PATH", ROOT / "models" / "cua-s1-4b-0.2"))
DEVICE = os.environ.get("S1_DEVICE", "mps")
DTYPE = os.environ.get("S1_DTYPE", "float16")

state: dict = {"model": None, "error": None}


def log(message: str) -> None:
    print(f"{time.strftime('%H:%M:%S')} {message}", flush=True)


def load_model() -> None:
    try:
        from cua_s1.four_b import FourBModel, Option

        started = time.time()
        model = FourBModel(
            base_model=str(BASE), lora_adapter_path=str(ADAPTER), device=DEVICE, dtype=DTYPE, modality="text"
        )
        model.load()
        log(f"loaded in {time.time() - started:.1f}s on {DEVICE}/{DTYPE}")

        # The first forward pass on MPS compiles kernels; pay for it now, not on a user's command.
        started = time.time()
        model.forward(
            [Option("a", "AXButton", "Follow", "click"), Option("b", "AXLink", "Profile", "click")],
            app="Warm-up", task_family="closed-candidate decision", ax_tree='- AXButton "Follow"', goal="warm up",
        )
        log(f"warmed up in {time.time() - started:.2f}s")
        state["model"] = model
    except Exception as error:  # surfaced through /health
        state["error"] = f"{type(error).__name__}: {error}"
        log(traceback.format_exc())


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args) -> None:  # quiet default access log
        pass

    def reply(self, status: int, body: dict) -> None:
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self) -> None:
        if self.path != "/health":
            return self.reply(404, {"error": "not found"})
        self.reply(200, {"ready": state["model"] is not None, "error": state["error"], "model": "cua-s1-4b-0.2:text"})

    def do_POST(self) -> None:
        if self.path != "/choose":
            return self.reply(404, {"error": "not found"})
        model = state["model"]
        if model is None:
            return self.reply(503, {"error": state["error"] or "loading"})
        try:
            from cua_s1.four_b import Option

            request = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
            options = [Option(o["id"], o["role"], o["label"], o["action"]) for o in request["options"]]
            started = time.time()
            scores = model.forward(
                options,
                app=request.get("app") or "macOS",
                task_family="closed-candidate decision",
                ax_tree=request["axTree"],
                goal=request["goal"],
            )
            ms = int((time.time() - started) * 1000)
            probabilities = {score.element_id: score.probability for score in scores}
            best = max(scores, key=lambda s: s.probability)
            log(f"{ms} ms, {len(options)} options, goal {request['goal']!r} -> {best.label!r} ({best.probability:.2f})")
            self.reply(200, {"probabilities": probabilities, "ms": ms})
        except Exception as error:
            log(traceback.format_exc())
            self.reply(400, {"error": f"{type(error).__name__}: {error}"})


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=47811)
    args = parser.parse_args()
    threading.Thread(target=load_model, daemon=True).start()
    # Single-threaded on purpose: one model, one decision at a time.
    server = HTTPServer(("127.0.0.1", args.port), Handler)
    log(f"listening on 127.0.0.1:{args.port}")
    server.serve_forever()


if __name__ == "__main__":
    main()
