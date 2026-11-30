#!/usr/bin/env python3
"""UVM regression for the PCIe-style data link layer on the Vivado simulator (xsim).

  python scripts/run_regression.py                 # clean design, 8 seeds
  python scripts/run_regression.py --mutate        # also run every injected bug
  python scripts/run_regression.py --seeds 4 --tlps 3000 --mutate

Needs Vivado's xvlog/xelab/xsim on PATH (run settings64.bat first, or use
run_sim.bat which does that). Writes:
  docs/test_results.md       per-seed results for the clean design, incl. sim speed
  docs/mutation_results.md   which checker caught each injected bug
  reports/junit.xml          JUnit report (one testcase per seed / mutant)
  reports/regression.json    everything above, machine-readable
Exit code is 0 only if every clean seed passes and every mutant is caught.
"""
import argparse
import functools
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from xml.sax.saxutils import escape

print = functools.partial(print, flush=True)  # live output in run_logs
ROOT = Path(__file__).resolve().parent.parent
SOURCES = [
    "sva/pcie_dll_sva.sv",
    "rtl/pcie_dll.sv",
    "tb/pcie_if.sv",
    "tb/pcie_pkg.sv",
    "tb/tb_top.sv",
]
INCLUDE_DIRS = ["tb/uvm"]
MUTANTS = {
    "BUG_LCRC_NO_SEQ":       "TX LCRC computed without the sequence number",
    "BUG_REPLAY_SKIP":       "replay starts one entry after the oldest unACKed TLP (seq off-by-one)",
    "BUG_PURGE_OFF_BY_ONE":  "an ACK purges one replay-buffer entry fewer than it acknowledges",
    "BUG_TIMER_NO_RESET":    "replay timer not reset by an ACK that makes forward progress",
    "BUG_NAK_IGNORED":       "NAK purges the buffer but never starts a replay",
    "BUG_CREDIT_OFF_BY_ONE": "data-credit gate lets a TLP go out one DW over the limit",
    "BUG_RX_LCRC_IGNORED":   "receiver does not check the LCRC (corrupted TLPs delivered)",
    "BUG_RX_DUP_DELIVER":    "receiver delivers duplicate (already received) TLPs",
}
RESULT_RE = re.compile(r"PCIE_RESULT (.*)")
SVA_RE = re.compile(r"PCIE_SVA (.*)")
ERR_ID_RE = re.compile(r"UVM_ERROR [^@\n]*@ [^:]*: [^\[]*\[([A-Za-z0-9_]+)\]")
INT_KEYS = ("cycles", "tlps", "link_tlps", "retx", "replays", "nak_replays", "tmo_replays",
            "rollovers", "acks_in", "naks_in", "bad_dllp", "updfc", "partner_ok", "partner_lost",
            "partner_nak_inj", "rx_tlps", "rx_sent", "rx_delivered", "rx_corrupt", "rx_drop", "rx_dup",
            "rx_acks", "rx_naks", "starve_hdr_cyc", "starve_data_cyc", "checks", "sb_mismatch",
            "credit_checks", "sva_fail", "timeouts", "uvm_errors", "wraps")


def tool(name):
    for cand in (name, name + ".bat", name + ".exe"):
        p = shutil.which(cand)
        if p:
            return p
    sys.exit(f"[run] ERROR: {name} not found on PATH - run Vivado's settings64.bat first")


def sh(cmd, cwd, log):
    """Run a command, append its output to log, return the exit code."""
    with open(log, "a", encoding="utf-8", errors="replace") as f:
        f.write("\n$ " + " ".join(cmd) + "\n")
        f.flush()
        proc = subprocess.run(cmd, cwd=cwd, stdout=f, stderr=subprocess.STDOUT,
                              shell=(os.name == "nt"))
    return proc.returncode


def build(variant, build_root):
    """Compile + elaborate one variant ('clean' or a BUG_ define)."""
    d = build_root / variant
    if d.exists():
        shutil.rmtree(d, ignore_errors=True)
    d.mkdir(parents=True, exist_ok=True)
    log = d / "build.log"
    xvlog = [tool("xvlog"), "-sv", "-L", "uvm", "-d", "PCIE_UVM"]
    if variant != "clean":
        xvlog += ["-d", variant]
    for inc in INCLUDE_DIRS:
        xvlog += ["-i", str(ROOT / inc)]
    xvlog += [str(ROOT / s) for s in SOURCES]
    if sh(xvlog, d, log) != 0:
        return None, log
    xelab = [tool("xelab"), "tb_top", "-L", "uvm", "-s", "snap", "-timescale", "1ns/1ps"]
    if sh(xelab, d, log) != 0:
        return None, log
    return d, log


def run_seed(d, seed, tlps, rx, test, cov_target):
    log = d / f"xsim_s{seed}.log"
    if log.exists():
        log.unlink()
    # options go in a file: cmd.exe / xsim.bat would split "a=b" arguments
    opts = d / f"xsim_s{seed}.opts"
    opts.write_text("\n".join([
        "-R", "-sv_seed", str(seed),
        "-testplusarg", f"UVM_TESTNAME={test}",
        "-testplusarg", f"SEED={seed}",
        "-testplusarg", f"NUM_TLP={tlps}",
        "-testplusarg", f"NUM_RX={rx}",
        "-testplusarg", f"COV_TARGET={cov_target}",
    ]) + "\n")
    cmd = [tool("xsim"), "snap", "-f", opts.name]
    t0 = time.time()
    sh(cmd, d, log)
    dt = time.time() - t0
    text = log.read_text(encoding="utf-8", errors="replace")
    m = None
    for m in RESULT_RE.finditer(text):
        pass
    res = {"seed": seed, "time_s": round(dt, 1), "log": str(log)}
    if m is None:
        res.update(status="NO_RESULT")
        res["tail"] = "\n".join(text.splitlines()[-25:])
        return res
    for kv in m.group(1).split():
        k, _, v = kv.partition("=")
        try:
            v = float(v) if "." in v else int(v)
        except ValueError:
            pass
        res[k] = v
    if res.get("cycles") and dt > 0:
        res["cycles_per_s"] = int(res["cycles"] / dt)
    s = None
    for s in SVA_RE.finditer(text):
        pass
    res["sva_rules"] = s.group(1).strip() if s else ""
    body = text.split("Report counts")[0]
    res["error_ids"] = sorted({e for e in ERR_ID_RE.findall(body) if e != "SVA"})
    first_err = re.search(r"UVM_ERROR [^@\n]*@[^\n]*", body) if res.get("status") != "PASS" else None
    res["first_error"] = first_err.group(0)[:300] if first_err else ""
    return res


def caught_by(r):
    who = []
    ids = r.get("error_ids", [])
    sb = sorted(i for i in ids if re.match(r"S\d+_", i))
    if sb:
        who.append("scoreboard " + "/".join(i.split("_")[0] for i in sb))
    if r.get("sva_fail", 0):
        who.append("SVA")
    if "RX_OVERFLOW" in ids:
        who.append("partner overflow")
    if r.get("timeouts", 0) or "DRAIN" in ids or "SB_END" in ids or "HANG" in ids:
        who.append("hang/drain check")
    if not who and r.get("status") == "FAIL":
        who.append("coverage/other")
    return who


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seeds", type=int, default=8)
    ap.add_argument("--tlps", type=int, default=5000, help="TL TX TLPs per seed")
    ap.add_argument("--rx", type=int, default=None, help="RX TLPs per seed (default = --tlps)")
    ap.add_argument("--mutate", action="store_true", help="also run the injected bugs")
    ap.add_argument("--mutant-seeds", type=int, default=2)
    ap.add_argument("--mutant-tlps", type=int, default=2000)
    ap.add_argument("--only-mutants", action="store_true")
    ap.add_argument("--only", default="", help="comma-free: run just this mutant")
    ap.add_argument("--cov-target", type=float, default=100.0)
    ap.add_argument("--test", default="pcie_full_test")
    args = ap.parse_args()
    rx = args.rx if args.rx is not None else args.tlps

    build_root = Path(tempfile.gettempdir()) / "pcie_build"
    print(f"[run] build dir: {build_root}")
    summary = {"clean": [], "mutants": {}, "tlps": args.tlps, "rx": rx,
               "mutant_tlps": args.mutant_tlps, "cov_target": args.cov_target}
    ok = True

    if not args.only_mutants:
        d, log = build("clean", build_root)
        if d is None:
            print(f"[run] clean build FAILED - see {log}")
            print(log.read_text(errors="replace")[-4000:])
            return 2
        for seed in range(1, args.seeds + 1):
            r = run_seed(d, seed, args.tlps, rx, args.test, args.cov_target)
            summary["clean"].append(r)
            if r.get("status") != "PASS":
                ok = False
            print("[run] seed {:2d}  tlps {:>5}  rx {:>5}  replays {:>4} (nak {:>4} tmo {:>3} roll {:>2})  "
                  "checks {:>7}  mism {}  sva {}  cov {}/{}/{}/{}  cyc {:>6}  {:>6} cyc/s  {}  ({}s)".format(
                      seed, r.get("tlps", "-"), r.get("rx_delivered", "-"), r.get("replays", "-"),
                      r.get("nak_replays", "-"), r.get("tmo_replays", "-"), r.get("rollovers", "-"),
                      r.get("checks", "-"), r.get("sb_mismatch", "-"), r.get("sva_fail", "-"),
                      r.get("cov_replay", "-"), r.get("cov_tlp", "-"), r.get("cov_dllp", "-"),
                      r.get("cov_rx", "-"), r.get("cycles", "-"), r.get("cycles_per_s", "-"),
                      r.get("status"), r["time_s"]))
            if r.get("status") != "PASS":
                print("        " + (r.get("first_error") or r.get("tail", ""))[:1500])
        passed = sum(1 for r in summary["clean"] if r.get("status") == "PASS")
        checks = sum(r.get("checks", 0) for r in summary["clean"])
        print(f"[run] {passed}/{args.seeds} seeds passed, {checks} checks")

    if args.mutate or args.only_mutants or args.only:
        bugs = {args.only: MUTANTS[args.only]} if args.only else MUTANTS
        for bug, desc in bugs.items():
            d, log = build(bug, build_root)
            if d is None:
                print(f"[{bug}] build FAILED - see {log}")
                ok = False
                summary["mutants"][bug] = {"desc": desc, "runs": [], "killed": 0, "build": "FAILED"}
                continue
            runs = []
            for seed in range(1, args.mutant_seeds + 1):
                r = run_seed(d, seed, args.mutant_tlps, args.mutant_tlps, args.test, 0)
                runs.append(r)
                print(f"[{bug}] seed {seed}  {r.get('status')}  caught by: {', '.join(caught_by(r)) or '-'}"
                      f"  sva: {r.get('sva_rules', '')}  ({r['time_s']}s)")
            killed = sum(1 for r in runs if r.get("status") == "FAIL")
            summary["mutants"][bug] = {"desc": desc, "runs": runs, "killed": killed}
            print(f"[run] {bug}: {'KILLED' if killed else 'SURVIVED'} by {killed}/{len(runs)} seeds")
            if killed == 0 or any(r.get("status") == "NO_RESULT" for r in runs):
                ok = False

    write_reports(summary, args)
    return 0 if ok else 1


def write_reports(summary, args):
    (ROOT / "docs").mkdir(exist_ok=True)
    (ROOT / "reports").mkdir(exist_ok=True)
    stamp = time.strftime("%Y-%m-%d %H:%M")

    clean = summary["clean"]
    if clean:
        tot = lambda k: sum(r.get(k, 0) for r in clean if isinstance(r.get(k, 0), (int, float)))
        lines = [
            "# Regression results (clean design)", "",
            f"Generated {stamp} by `scripts/run_regression.py` on Vivado xsim. Each seed sends "
            f"{summary['tlps']} TLPs through the DUT transmitter and {summary['rx']} TLPs into its "
            "receiver while the link partner cycles through 12 error/back-pressure scenarios.", "",
            "| Seed | TL TLPs | Link TLPs | Replays (NAK / timer) | Rollovers | ACK/NAK in | RX TLPs sent | RX delivered | RX NAKs | "
            "Checks | Mismatches | SVA fails | cg_replay | cg_tlp | cg_dllp | cg_rx | Cycles | Cycles/s | Result |",
            "|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|:--|",
        ]
        for r in clean:
            g = lambda k: r.get(k, "-")
            lines.append(f"| {g('seed')} | {g('tlps')} | {g('link_tlps')} | {g('replays')} ({g('nak_replays')} / "
                         f"{g('tmo_replays')}) | {g('rollovers')} | {g('acks_in')}/{g('naks_in')} | {g('rx_sent')} | "
                         f"{g('rx_delivered')} | {g('rx_naks')} | {g('checks')} | {g('sb_mismatch')} | {g('sva_fail')} | "
                         f"{g('cov_replay')}% | {g('cov_tlp')}% | {g('cov_dllp')}% | {g('cov_rx')}% | {g('cycles')} | "
                         f"{g('cycles_per_s')} | {g('status')} |")
        passed = sum(1 for r in clean if r.get("status") == "PASS")
        cps = [r["cycles_per_s"] for r in clean if r.get("cycles_per_s")]
        lines += ["", f"**{passed}/{len(clean)} seeds passed, {tot('checks')} checks, "
                      f"{tot('sb_mismatch')} mismatches, {tot('sva_fail')} assertion failures. "
                      f"{tot('tlps')} TX TLPs ({tot('link_tlps')} link transmissions, {tot('replays')} replays, "
                      f"{tot('rollovers')} REPLAY_NUM rollovers) and {tot('rx_delivered')} RX TLPs delivered. "
                      f"{tot('cycles')} cycles simulated.**", ""]
        if cps:
            lines += [f"Simulation speed: {min(cps)}-{max(cps)} cycles/s per seed (wall clock of the xsim "
                      "run, including xsim start-up).", ""]
        (ROOT / "docs" / "test_results.md").write_text("\n".join(lines), encoding="utf-8")

    if summary["mutants"]:
        lines = ["# Mutation results", "",
                 f"Generated {stamp}. Each bug is compiled in with `-d BUG_...` and run on "
                 f"{args.mutant_seeds} seeds of {summary['mutant_tlps']} TLPs each way. "
                 "A bug is *killed* if the regression fails.", "",
                 "| Injected bug | What it breaks | Killed | Caught by | Assertions that fired |",
                 "|---|---|:-:|---|---|"]
        for bug, m in summary["mutants"].items():
            merged = {"error_ids": sorted({e for r in m["runs"] for e in r.get("error_ids", [])}),
                      "sva_fail": sum(r.get("sva_fail", 0) for r in m["runs"]),
                      "timeouts": sum(r.get("timeouts", 0) for r in m["runs"]),
                      "status": "FAIL" if m["killed"] else "PASS"}
            who = caught_by(merged)
            rules = sorted({rule.split(":")[0] for r in m["runs"] for rule in r.get("sva_rules", "").split()})
            lines.append(f"| `{bug}` | {m['desc']} | {m['killed']}/{len(m['runs'])} | "
                         f"{', '.join(who) or '-'} | {', '.join(rules) or '-'} |")
        killed = sum(1 for m in summary["mutants"].values() if m["killed"])
        lines += ["", f"**{killed}/{len(summary['mutants'])} injected bugs caught.**", ""]
        (ROOT / "docs" / "mutation_results.md").write_text("\n".join(lines), encoding="utf-8")

    cases = []
    for r in clean:
        body = "" if r.get("status") == "PASS" else \
            f'<failure message="{escape(str(r.get("status")))}">{escape(r.get("first_error") or r.get("tail", ""))}</failure>'
        cases.append(f'  <testcase classname="pcie_dll" name="clean.seed{r["seed"]}" time="{r["time_s"]}">{body}</testcase>')
    for bug, m in summary["mutants"].items():
        body = "" if m["killed"] else '<failure message="mutant survived">no checker failed</failure>'
        t = sum(r["time_s"] for r in m["runs"])
        cases.append(f'  <testcase classname="pcie_dll.mutation" name="{bug}" time="{t:.1f}">{body}</testcase>')
    fails = sum(1 for c in cases if "<failure" in c)
    xml = ['<?xml version="1.0" encoding="UTF-8"?>',
           f'<testsuite name="pcie-link-layer-uvm" tests="{len(cases)}" failures="{fails}">'] + cases + ["</testsuite>", ""]
    (ROOT / "reports" / "junit.xml").write_text("\n".join(xml), encoding="utf-8")

    slim = json.loads(json.dumps(summary, default=str))
    for r in slim["clean"]:
        r.pop("log", None)
    for m in slim["mutants"].values():
        for r in m["runs"]:
            r.pop("log", None)
    (ROOT / "reports" / "regression.json").write_text(json.dumps(slim, indent=2), encoding="utf-8")
    print("[run] wrote docs/test_results.md, docs/mutation_results.md, reports/junit.xml, reports/regression.json")


if __name__ == "__main__":
    sys.exit(main())
