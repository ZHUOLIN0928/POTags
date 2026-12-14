#!/usr/bin/env python3
"""Run the POTags synthetic video regression through the real daemon, never a personal library."""
import argparse
import json
import os
from pathlib import Path
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time

from fixtures import BROKEN, CASES, TONES, generate, hashes, require, verify


def check_timeline(name, timeline):
    w, h, duration, cuts = CASES[name]
    require((timeline["width"], timeline["height"]) == (w, h), f"{name}: display dimensions")
    require(abs(timeline["duration_ms"] - duration) <= 130, f"{name}: invalid duration")
    segments = timeline["segments"]
    require(0 < len(segments) == timeline["kept_segments"] <= timeline["sampled_frames"],
            f"{name}: segment counts")
    end = 0
    for s in segments:
        require(end <= s["start_ms"] <= s["keyframe_ms"] < s["end_ms"] <= timeline["duration_ms"],
                f"{name}: unordered/out-of-bounds segment {s['segment_idx']}")
        end = s["end_ms"]
    if cuts:
        require(len(segments) < timeline["sampled_frames"], f"{name}: static frames never merged")
    for a, b in zip([0, *cuts], [*cuts, duration]):
        require(any(a <= s["keyframe_ms"] < b for s in segments), f"{name}: missing shot {a}..{b}")
    for cut in cuts:
        tolerance = 2500 if name == "vfr.mp4" else 1000
        require(any(abs(s["start_ms"] - cut) <= tolerance for s in segments[1:]),
                f"{name}: missed cut {cut}")
    ranges = timeline["audio_activity_segments"]
    require(timeline["has_audio"] == (name == "cuts.mp4"), f"{name}: audio track")
    for s in segments:
        overlap = any(a < s["end_ms"] and s["start_ms"] < b for a, b in ranges)
        require(s["has_audio_activity"] == overlap, f"{name}: inconsistent audio flag")
    if name == "cuts.mp4":
        require(len(ranges) == len(TONES), f"expected two tone intervals, got {ranges}")
        for (start, stop), (a, b) in zip(ranges, TONES):
            require(0 <= start < stop <= timeline["duration_ms"] and start < b and stop > a
                    and abs(start - a) <= 500 and abs(stop - b) <= 500, f"audio bounds {ranges}")
    else:
        require(not ranges, f"{name}: unexpected audio activity")


def backend(proc, root, db):
    seq = 0

    def rpc(method, **params):
        nonlocal seq
        seq += 1
        req = dict(id=seq, jsonrpc="2.0", method=method, params=params)
        proc.stdin.write(json.dumps(req) + "\n")
        proc.stdin.flush()
        line = proc.stdout.readline()
        require(line, f"{method}: potagsd closed stdout")
        reply = json.loads(line)
        require(reply["id"] == seq and "result" in reply, f"{method}: {reply.get('error')}")
        return reply["result"]

    rpc("system.ping")
    started = time.monotonic()
    lib = rpc("library.create", name="video-regression", db_dir=str(root),
              initial_root_paths=[str(root / "media")])["library_id"]
    scan_ms = round((time.monotonic() - started) * 1000)
    rpc("jobs.set_policy", library_id=lib, policy="immediate")

    # The background scheduler can replace asset IDs while verifying content hashes.
    # Wait for terminal, persisted results before listing or querying any asset IDs.
    conn = sqlite3.connect(db.as_uri() + "?mode=ro", uri=True)
    try:
        while True:
            states = dict(conn.execute("""
                SELECT a.primary_filename, COALESCE(c.status, 'not_run') FROM logical_assets a
                JOIN file_instances f ON f.asset_id=a.asset_id AND f.hash_state='verified'
                LEFT JOIN analysis_capability_state c ON c.asset_id=a.asset_id
                    AND c.capability='video_timeline'
            """))
            if len(states) == len(CASES) + 1 and (
                sys.platform != "darwin" or all(s in ("done", "failed") for s in states.values())
            ):
                break
            require(proc.poll() is None, "potagsd stopped while indexing")
            time.sleep(0.2)
        ready_ms = round((time.monotonic() - started) * 1000)
        vectors = conn.execute("""
            SELECT count(*) FROM analysis_video_segments WHERE length(vector_blob)>0
        """).fetchone()[0]
    finally:
        conn.close()

    jobs = rpc("jobs.status", library_id=lib)
    items = rpc("assets.list", library_id=lib, album_id="smart-videos", limit=20)["items"]
    names = {item["primary_filename"] for item in items}
    require(names == set(states) == {*CASES, BROKEN} and len(items) == len(names),
            f"incomplete/duplicate import: {names}, {states}")
    require(len({item["asset_id"] for item in items}) == len(items), "unexpected hash collision")
    print(json.dumps(dict(scan_ms=scan_ms, ready_ms=ready_ms, states=states,
                          models=jobs["models_status"]["packs"], vector_segments=vectors)), flush=True)
    for item in items:
        name = item["primary_filename"]
        require(item["asset_id"].startswith("b3:"), f"{name}: missing verified ID")
        detail = rpc("assets.detail", asset_id=item["asset_id"])
        signals = [s["payload_json"] for s in detail["signals"]
                   if s["extractor_name"] == "potags_video_timeline"]
        if name == BROKEN or sys.platform != "darwin":
            expected = "failed" if sys.platform == "darwin" else "not_run"
            require(states[name] == expected and not signals, f"{name}: false timeline")
            continue
        require(states[name] == "done" and len(signals) == 1, f"{name}: no unique timeline")
        tl = signals[0]
        print(json.dumps(dict(name=name, sampled=tl["sampled_frames"], kept=tl["kept_segments"],
                              asr=tl.get("asr_status"), activity=tl["audio_activity_segments"],
                              keys=[s["keyframe_ms"] for s in tl["segments"]])))
        check_timeline(name, tl)
    rpc("system.ping")
    if sys.platform != "darwin":
        print("SKIP: AVFoundation decoding, timeline quality and inference require macOS")
    print("OK: RPC import, verified IDs, no false timelines and responsive daemon")


def timeout(*_):
    raise TimeoutError("potagsd deadline exceeded")


def run(root, binary):
    media = generate(root)
    verify(media)
    before = hashes(media)
    print(json.dumps({"fixture_sha256": before}), flush=True)
    if binary is None:
        print("SKIP: potagsd (generation + oracle only)")
        return
    db = root / "sandbox.sqlite"
    env = dict(os.environ, HOME=str(root), ORT_CACHE_DIR=str(root / "ort-cache"))
    signal.signal(signal.SIGALRM, timeout)
    with subprocess.Popen([binary.resolve(), "--stdio", "--db", db], env=env, cwd=root,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as proc:
        try:
            signal.alarm(180)
            backend(proc, root, db)
            proc.stdin.close()
            require(proc.wait(timeout=10) == 0, "potagsd shutdown failed")
        finally:
            signal.alarm(0)
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            require(hashes(media) == before, "source files changed")
            print("OK: SHA-256 unchanged")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--potagsd", type=Path, help="path to a local POTags daemon")
    mode.add_argument("--oracle-only", action="store_true", help="skip POTags explicitly")
    parser.add_argument("--generate-dir", type=Path, help="retain fixtures in a NEW directory")
    args = parser.parse_args()
    if args.generate_dir:
        args.generate_dir.mkdir(mode=0o700)
        run(args.generate_dir.resolve(), args.potagsd)
    else:
        with tempfile.TemporaryDirectory(prefix="potags-video-") as temp:
            run(Path(temp).resolve(), args.potagsd)
