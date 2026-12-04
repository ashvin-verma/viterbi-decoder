#!/usr/bin/env python3
"""FPGA validation of the chip RTL on the PYNQ-Z2: the decoder at speed, the
CCSDS transmitter, the transmitter looped back into the decoder, and switching
between the two. Talks to pynq_agent/agent.py on the board; prints one
PASS/FAIL line per check and a summary, exit code 0 only if all passed.

    python run_validation.py                      everything, about 30 minutes (18e9 decoded bits)
    python run_validation.py --quick              small sizes, about 1 minute
    python run_validation.py --only loopback,switching
    python run_validation.py --ber-bits 1e9       decoded bits per noise level (default 2e9)

What it does on the board: takes a lease on the agent (the web demo gets
"board is reserved" answers meanwhile), loads viterbi_ps7_k7chip.bit (the
decoder as src/project.v builds it; see scripts/build_all_k.tcl), runs the
checks of checks.py, then loads the bitstream that was there before and
releases the lease. If this script dies, the lease runs out after 5 minutes
and the agent puts the web demo's bitstream back at the next request.

The same checks run on the RTL in simulation: sim/test_txrx.py.
"""
import argparse
import json
import os
import subprocess
import sys
import time
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "scripts"))
sys.path.insert(0, os.path.join(HERE, "..", "web"))
import checks as ck                      # noqa: E402
import ccsds_ref as cc                   # noqa: E402
import fbdev as fd                       # noqa: E402
from chip_params import chip_params, min_wm   # noqa: E402


def src_tree_id():
    """First 32 bits of the git tree id of src/ (what the build stores in
    SRC_ID), or None if src/ has uncommitted changes or git fails."""
    root = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
    try:
        if subprocess.run(["git", "-C", root, "status", "--porcelain", "--", "src"],
                          capture_output=True, text=True, check=True).stdout.strip():
            return None
        out = subprocess.run(["git", "-C", root, "rev-parse", "HEAD:src"],
                             capture_output=True, text=True, check=True).stdout.strip()
        return int(out[:8], 16)
    except Exception:
        return None


class Runner:
    def __init__(self, only=None):
        self.results = []
        self.only = only

    def step(self, name, fn, *args, **kw):
        if self.only and not any(name.startswith(o) for o in self.only):
            return None
        t0 = time.time()
        try:
            msg = fn(*args, **kw)
            ok = True
        except AssertionError as e:
            ok, msg = False, str(e) or "assertion failed"
        except Exception as e:                      # a broken link or agent is a failure too
            ok, msg = False, f"{type(e).__name__}: {e}"
            traceback.print_exc()
        dt = time.time() - t0
        self.results.append({"name": name, "ok": ok, "seconds": round(dt, 1), "detail": msg})
        print(f"[{'PASS' if ok else 'FAIL'}] {name} ({dt:.1f} s)\n       {msg}", flush=True)
        return ok

    def skip(self, name, why):
        if self.only and not any(name.startswith(o) for o in self.only):
            return
        self.results.append({"name": name, "ok": None, "seconds": 0, "detail": why})
        print(f"[SKIP] {name}\n       {why}", flush=True)


def ber_sweep(ctx, ref, bits, results):
    """All noise levels of the model table; returns the summary line."""
    lines = []
    total = 0
    for i, pt in enumerate(ref["points"]):
        r = ck.check_ber_point(ctx, pt, bits, seed=0x1D872B41 + 0x9E3779B1 * i)
        results.append(r)
        total += r["bits"]
        tail = f"z = {r['z']:+.2f}" if "z" in r else f"union bound {r['union_bound']:.2e}"
        line = (f"p = {r['p']:.3f}: {r['errs']:>11,} errors in {r['bits']:.3g} bits, BER {r['ber']:.3e}; "
                f"model {r['model_ber']:.3e} ({tail}); {r['clocks_per_bit']:.3f} clocks/bit")
        print("         " + line, flush=True)
        lines.append(line)
    return f"{len(lines)} noise levels, {total:.3g} decoded bits, all consistent with the bit-exact model"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--url", default=os.environ.get("PYNQ_AGENT_URL", "http://192.168.2.99:8800"))
    ap.add_argument("--k", type=int, default=7)
    ap.add_argument("--variant", default="chip", help="bitstream viterbi_ps7_k<K><variant>.bit ('' = web demo's)")
    ap.add_argument("--no-program", action="store_true", help="test the bitstream that is loaded")
    ap.add_argument("--quick", action="store_true")
    ap.add_argument("--only", help="comma-separated prefixes of check names")
    ap.add_argument("--ber-bits", type=float, default=2e9, help="decoded bits per noise level")
    ap.add_argument("--clean-bits", type=float, default=4e9, help="decoded bits of the error-free run")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--allow-src-mismatch", action="store_true",
                    help="do not fail when the bitstream was built from another src/ tree")
    ap.add_argument("--source", default="auto",
                    help="local address to send from (default: this machine's address on the board's subnet)")
    ap.add_argument("--json", default=os.path.join(HERE, "last_run.json"))
    a = ap.parse_args()
    q = a.quick
    only = [s.strip() for s in a.only.split(",")] if a.only else None
    run = Runner(only)
    t_start = time.time()

    # ---- software references first: nothing on the board is touched if these fail
    run.step("reference: RS(255,223) encoder against gr-satellites vectors",
             lambda: f"{cc.check_rs_vectors()} codewords match")

    bus = fd.AgentBus(a.url, token=os.environ.get("AGENT_TOKEN", ""), source=a.source)
    print(f"requests go out from {bus.source or 'the default route'}")
    ping = bus.call("/ping", timeout=10)
    before = (ping.get("k"), ping.get("variant") or "")
    print(f"agent {a.url}: K={before[0]} variant '{before[1]}' loaded, lease: {ping.get('lease')}")
    if "variant" not in ping:
        sys.exit("the agent on the board is an older one (no /regs, no lease): run pynq_agent/deploy.py first")
    if ping.get("lease"):
        sys.exit(f"the board is leased to {ping['lease']}; try again later")
    owner = f"validate-{os.getpid()}-{int(time.time())}"
    bus.call("/lease", {"owner": owner, "ttl_s": 300})
    bus.owner = owner
    ber_points = []
    info = None
    try:
        if not a.no_program:
            r = bus.call("/program", {"k": a.k, "variant": a.variant}, timeout=90)
            print(f"loaded viterbi_ps7_k{a.k}{a.variant}.bit: {r.get('message')}")
        ctx = ck.Ctx(fd.FrameBuf(bus), seed=a.seed)
        info = ctx.info
        print("bitstream:", ck.describe(info))

        # ---- identity ------------------------------------------------------
        expect = None
        if a.variant == "chip":
            cp = chip_params()
            expect = {"k": cp["k"], "d": cp["d"], "g0": cp["g0"], "g1": cp["g1"], "variant": 1, "dbg": False,
                      "wm": min_wm(cp["k"]), "ber_wm": min_wm(cp["k"]), "ber_txpar": cp["k"] == 7}
            if not a.allow_src_mismatch:
                expect["src_id"] = src_tree_id()
        run.step("identity: bitstream is the chip configuration of this checkout",
                 ck.check_identity, ctx, expect)
        run.step("register map: old map unchanged, new registers", ck.check_register_map, ctx)

        # ---- decoder, Mode 1 -------------------------------------------------
        run.step("mode1 frames: known-answer frames, clean and noisy", ck.check_frames, ctx, 200 if q else 10000)
        run.step("mode1 frames with force_state0", ck.check_frames, ctx, 40 if q else 2000, force0=True)
        run.step("mode1 stream: clean, buffers chained without reset", ck.check_stream, ctx, 8 if q else 64, 0.0)
        run.step("mode1 stream: 4% flips, buffers chained without reset", ck.check_stream, ctx,
                 16 if q else 256, 0.04)

        # ---- transmitter -----------------------------------------------------
        run.step("tx: symbols against the CCSDS reference, all options", ck.check_tx_configs, ctx,
                 n_random=10 if q else 300)
        run.step("tx: sessions over several runs", ck.check_tx_session, ctx)
        run.step("tx: Reed-Solomon parity against gr-satellites vectors", ck.check_tx_rs_vectors, ctx)

        # ---- transmitter -> decoder -------------------------------------------
        if info["k"] == 7:
            run.step("loopback: transmitter decoded by the decoder (plain, randomizer, RS)",
                     ck.check_loopback, ctx, 2 if q else 50)
            if ctx.reversed_order:
                run.step("loopback, time-reversed (diagnostic for reversed generators)",
                         ck.check_loopback_reversed, ctx, 1)
        else:
            run.skip("loopback", "the transmitter's code is K=7")

        # ---- switching ---------------------------------------------------------
        run.step("switching: ready hold after transmit mode", ck.check_ready_hold, ctx)
        run.step("switching: decode / transmit / decode, random timing", ck.check_switching, ctx,
                 40 if q else 5000)
        n_sweep = 300 if q else 12 + 4 * ((ctx.d + ctx.m + 3) // 4 + 2) * (ctx.sym_period + 1) + 200
        run.step("switching: transmitter takes over at every clock of a decode", ck.check_switching, ctx,
                 n_sweep, salt="sweep", delays=list(range(n_sweep)), frame_bytes=(ctx.d + ctx.m + 3) // 4 + 2)

        # ---- decoder at speed ----------------------------------------------------
        lanes = info["ber_lanes_status"]
        if lanes:
            run.step("ber: error-free channel at speed", ck.check_ber_clean, ctx,
                     int(1e8 if q else a.clean_bits), poll_s=1.0)
            rpath = os.path.join(HERE, "ber_reference_chip.json")
            ref = json.load(open(rpath)) if os.path.exists(rpath) else None
            if ref and ref["config"] == {key: info[key] for key in ("k", "d", "g0", "g1")}:
                run.step("ber: noise sweep at speed against the model", ber_sweep, ctx, ref,
                         int(5e7 if q else a.ber_bits), ber_points)
            else:
                run.skip("ber: noise sweep at speed against the model",
                         "no model table for this code (python ber_model.py)")
            gpath = os.path.join(HERE, f"ber_golden_chip_l{lanes}.json")
            cfg = {key: info.get(key) for key in ("k", "d", "g0", "g1", "lanes", "ber_wm", "ber_txpar")}
            if os.path.exists(gpath) and json.load(open(gpath))["config"] == cfg:
                run.step("ber: counters equal the RTL simulation exactly", ck.check_ber_golden, ctx,
                         json.load(open(gpath))["runs"])
            else:
                run.skip("ber: counters equal the RTL simulation exactly",
                         f"no simulation counters for this configuration ({os.path.basename(gpath)}); "
                         "make them with BER_GOLDEN_OUT in sim/test_txrx.py")
        else:
            run.skip("ber", "bitstream has no BER tester")
    finally:
        # ---- put the board back ---------------------------------------------------
        try:
            if not a.no_program and (a.variant or before[0] != a.k):
                k_back = before[0] or 7
                bus.call("/program", {"k": k_back}, timeout=90)
                print(f"restored the web demo's K={k_back} bitstream")
        except Exception as e:
            print(f"WARNING: could not load the previous bitstream again: {e}")
        try:
            bus.call("/lease", {"owner": owner, "release": True})
        except Exception as e:
            print(f"WARNING: could not release the lease: {e}")

    n_pass = sum(r["ok"] is True for r in run.results)
    n_fail = sum(r["ok"] is False for r in run.results)
    n_skip = sum(r["ok"] is None for r in run.results)
    print("\n" + "=" * 100)
    for r in run.results:
        tag = {True: "PASS", False: "FAIL", None: "SKIP"}[r["ok"]]
        print(f"{tag}  {r['name']:<72} {r['seconds']:>7.1f} s")
    print("=" * 100)
    print(f"{bus.calls} register batches, {bus.retries} requests repeated after a transport error")
    print(f"{n_pass} passed, {n_fail} failed, {n_skip} skipped in {time.time() - t_start:.0f} s"
          f"  ->  {'ALL PASS' if n_fail == 0 and n_skip == 0 else 'FAILURES' if n_fail else 'PASS with skips'}")
    with open(a.json, "w") as fh:
        json.dump({"when": time.strftime("%Y-%m-%d %H:%M:%S"), "url": a.url, "bitstream": info,
                   "results": run.results, "ber_points": ber_points,
                   "register_batches": bus.calls, "transport_retries": bus.retries}, fh, indent=1)
    sys.exit(1 if n_fail else 0)


if __name__ == "__main__":
    main()
