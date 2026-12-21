#!/usr/bin/env python3
"""Tiered offline verification and read-only live health check for Freefall.

Usage:
  python3 scripts/verify_freefall.py --tier fast
  python3 scripts/verify_freefall.py --tier offline
  python3 scripts/verify_freefall.py --check-running
  python3 scripts/verify_freefall.py --tier offline --check-running
"""

from __future__ import annotations

import argparse
import difflib
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
APP_DIR = ROOT / "app"
PYTEST = ROOT / ".venv/bin/pytest"

FAST_PY_SUITES = [
    "tests/test_scenario_acceptance.py",
    "tests/test_requirement_understanding.py",
    "tests/test_autonomy_and_recovery.py",
]

OFFLINE_PY_SUITES = [
    "tests/test_scenario_acceptance.py",
    "tests/test_requirement_understanding.py",
    "tests/test_autonomy_and_recovery.py",
    "tests/test_complex_loop_upgrade.py",
    "tests/test_background_recovery.py",
    "tests/test_user_yield_resume.py",
    "tests/test_task_workflow_improvements.py",
    "tests/test_voice_pipeline_improvements.py",
    "tests/test_voice_understanding.py",
    "tests/test_voice_and_live_safety.py",
    "tests/test_live_delegate_and_responses.py",
    "tests/test_live_root_cause_routing.py",
    "tests/test_live.py",
    "tests/test_cantonese_support.py",
    "tests/test_skydive_acceptance.py",
    "tests/test_server.py",
    "tests/test_protocol_spec.py",
    "tests/test_planner_repeats.py",
    "tests/test_private_drive_shortcuts.py",
    "tests/test_open_links.py",
    "tests/test_instant_shortcuts.py",
    "tests/test_instant_browser_only.py",
    "tests/test_model_errors.py",
]

KNOWN_PREEXISTING = [
    ("tests/test_routines.py", "FAIL (2 dry-run recording tests at HEAD)"),
    ("tests/bench/everyday_requests/test_everyday_requests.py", "FAIL (open-safari-and-mail 9/10)"),
    ("tests/test_lines_parity_fixture.py", "FAIL (4 rightcmd hold-conflict tests)"),
    ("tests/test_gate_backtracking.py", "TIMEOUT (>45s)"),
    ("tests/test_install_script.py", "TIMEOUT (>45s)"),
]

SAFE_CLIENT_FILES = {
    "ApplicationNamesTests.swift", "BackgroundSelectAllTests.swift", "BrainProofTests.swift",
    "CaptureStartTests.swift", "ClientTests.swift", "CompanionClientTests.swift",
    "ConfirmPillTests.swift", "DiscreteMicrophoneTests.swift", "DisplayMoveTests.swift",
    "DrawClientTests.swift", "FlightDispatchTests.swift", "FrameGateDriftTests.swift",
    "GuideTests.swift", "HeadlessLiveTests.swift", "InstantClientTests.swift",
    "KeychainDraftTests.swift", "MaskTests.swift", "MicTapFormatTests.swift",
    "OnDeviceSpeechTests.swift", "PermissionAdvanceTests.swift", "PlanningTakeoverTests.swift",
    "QuietStreamTests.swift", "RestingLabelTests.swift", "SecureFieldMaskTests.swift",
    "SecureFieldWebFocusTests.swift", "SkydiveClientGapTests.swift",
}
EXCLUDED_CLIENT_FILES = {
    "AXSearchTests.swift", "BrainProcessTests.swift", "GuideEndToEndTests.swift",
    "KeysEndToEndTests.swift", "ProcessIdentityTests.swift", "SecureFieldMaskLiveTests.swift",
    "SpokenReplyTests.swift", "TransientTargetsEndToEndTests.swift",
}


def run_at_state_lint() -> bool:
    bad = []
    for p in sorted((APP_DIR / "Sources/FreefallApp").rglob("*.swift")):
        for i, line in enumerate(p.read_text(encoding="utf-8").splitlines(), 1):
            if line.lstrip().startswith("//"):
                continue
            if re.search(r"@State\b", line):
                bad.append(f"{p.relative_to(ROOT)}:{i}: {line.strip()}")
    if bad:
        print("AT_STATE_LINT=FAIL")
        for line in bad:
            print(" ", line)
        return False
    print("AT_STATE_LINT=OK (0 bare @State)")
    return True


def run_pytest_suites(suites: list[str], *, per_suite_timeout: int = 90) -> bool:
    ok = True
    total_passed = 0
    tmp_diag = pathlib.Path(tempfile.mkdtemp(prefix="ff-pytest-diag-")) / "recent-runs.jsonl"
    py_env = os.environ.copy()
    py_env["FREEFALL_DIAGNOSTICS_PATH"] = str(tmp_diag)
    for suite in suites:
        cmd = [str(PYTEST), "-o", "addopts=", "--tb=short", suite]
        try:
            r = subprocess.run(cmd, cwd=ROOT, env=py_env, capture_output=True, text=True, timeout=per_suite_timeout)
        except subprocess.TimeoutExpired:
            print(f"PY_SUITE TIMEOUT ({per_suite_timeout}s): {suite}")
            ok = False
            continue
        out = (r.stdout + "\n" + r.stderr).strip()
        m = re.search(r"(\d+)\s+passed", out)
        n_pass = int(m.group(1)) if m else 0
        if r.returncode != 0:
            print(f"PY_SUITE FAIL rc={r.returncode}: {suite}")
            for ln in out.splitlines()[-15:]:
                print(" ", ln)
            ok = False
        else:
            total_passed += n_pass
            print(f"PY_SUITE PASS ({n_pass}): {suite}")
    print(f"PY_TOTAL_PASSED={total_passed} SUITES={len(suites)} OK={ok}")
    return ok


def _decls_in(tests_dir: pathlib.Path, files: set[str]) -> tuple[set[str], set[str]]:
    suites, funcs = set(), set()
    for fname in files:
        txt = (tests_dir / fname).read_text(encoding="utf-8")
        for m in re.finditer(
            r"(?:^|\n)\s*(?:@[A-Za-z_]\w*(?:\([^)]*\))?\s+)*(?:final\s+)?(?:struct|class)\s+(\w+)", txt
        ):
            suites.add(m.group(1))
        for m in re.finditer(
            r"(?:^|\n)(?:@[A-Za-z_]\w*(?:\([^)]*\))?\s+)*@Test(?:\([^)]*\))?\s+(?:@[A-Za-z_]\w*(?:\([^)]*\))?\s+)*func\s+(\w+)",
            txt,
        ):
            funcs.add(m.group(1))
    return suites, funcs


def run_swift_offline() -> bool:
    tests_dir = APP_DIR / "Tests/FreefallClientTests"
    actual_files = {f.name for f in tests_dir.iterdir() if f.suffix == ".swift"}
    if actual_files != (SAFE_CLIENT_FILES | EXCLUDED_CLIENT_FILES) or (SAFE_CLIENT_FILES & EXCLUDED_CLIENT_FILES):
        print("CLIENT_ALLOWLIST_ERROR: file set mismatch", actual_files ^ (SAFE_CLIENT_FILES | EXCLUDED_CLIENT_FILES))
        return False

    tmp_root = pathlib.Path(tempfile.mkdtemp(prefix="ff-verify-"))
    tmp_home = tmp_root / "home"
    tmp_tmp = tmp_root / "tmp"
    tmp_profile = tmp_root / "profile"
    for d in (tmp_home, tmp_tmp, tmp_profile):
        d.mkdir(parents=True, exist_ok=True)
    env = os.environ.copy()
    for k in (
        "FREEFALL_E2E_KEYS", "FREEFALL_E2E_GUIDE", "FREEFALL_E2E_TRANSIENT",
        "FREEFALL_LIVE_AX", "FREEFALL_KEYCHAIN_TESTS", "FREEFALL_AUDIT_PNG_DIR",
    ):
        env.pop(k, None)
    env["HOME"] = str(tmp_home)
    env["TMPDIR"] = str(tmp_tmp)
    env["FREEFALL_UPDATE_PROFILE"] = str(tmp_profile)
    env["FREEFALL_KEYCHAIN_SERVICE"] = "ai.freefall.offline-tests"
    env["FREEFALL_DISABLE_HISTORY_STORE"] = "1"
    env["FREEFALL_DIAGNOSTICS"] = "0"

    b = subprocess.run(["swift", "build", "--package-path", str(APP_DIR), "--build-tests"], capture_output=True, text=True)
    if b.returncode != 0:
        print(f"SWIFT_BUILD=FAIL rc={b.returncode}")
        print((b.stdout + b.stderr)[-2500:])
        return False
    print("SWIFT_BUILD=OK")

    safe_suites, safe_funcs = _decls_in(tests_dir, SAFE_CLIENT_FILES)
    excl_suites, excl_funcs = _decls_in(tests_dir, EXCLUDED_CLIENT_FILES)
    if (safe_suites & excl_suites) or (safe_funcs & excl_funcs):
        print("CLIENT_ALLOWLIST_ERROR: overlapping declarations")
        return False

    enum_r = subprocess.run(
        ["swift", "test", "--package-path", str(APP_DIR), "--skip-build", "list"],
        env=env, capture_output=True, text=True,
    )
    if enum_r.returncode != 0:
        print(f"CLIENT_ENUM=FAIL rc={enum_r.returncode}")
        return False
    all_client = [ln.strip() for ln in enum_r.stdout.splitlines() if ln.startswith("FreefallClientTests.")]
    safe_ids, excl_ids, unknown_ids = [], [], []
    for full in all_client:
        rest = full.split(".", 1)[1]
        if "/" in rest:
            suite = rest.split("/", 1)[0]
            if suite in safe_suites:
                safe_ids.append(full)
            elif suite in excl_suites:
                excl_ids.append(full)
            else:
                unknown_ids.append(full)
        else:
            fn = rest.split("(", 1)[0]
            if fn in safe_funcs:
                safe_ids.append(full)
            elif fn in excl_funcs:
                excl_ids.append(full)
            else:
                unknown_ids.append(full)
    if unknown_ids:
        print("CLIENT_ALLOWLIST_ERROR: unknown ids", unknown_ids[:10])
        return False
    active_suites = sorted({tid.split(".", 1)[1].split("/", 1)[0] for tid in safe_ids if "/" in tid})
    active_funcs = sorted({tid.split(".", 1)[1].split("(", 1)[0] for tid in safe_ids if "/" not in tid})
    parts = []
    if active_suites:
        parts.append("(" + "|".join(re.escape(s) for s in active_suites) + r")/")
    if active_funcs:
        parts.append("(" + "|".join(re.escape(f) for f in active_funcs) + r")\(")
    allow_pattern = r"^FreefallClientTests\.(" + "|".join(parts) + r")"
    rx = re.compile(allow_pattern)
    sel_set = {tid for tid in all_client if rx.search(tid)}
    safe_set, excl_set = set(safe_ids), set(excl_ids)
    overlap = sel_set & excl_set
    diff = list(difflib.unified_diff(sorted(safe_set), sorted(sel_set), lineterm=""))
    sha = hashlib.sha256("\n".join(sorted(sel_set)).encode()).hexdigest()
    print(
        f"ENUM_EXIT=0 CLIENT_TOTAL={len(all_client)} SAFE={len(safe_set)} EXCLUDED={len(excl_set)} "
        f"UNKNOWN=0 SELECTED={len(sel_set)} OVERLAP={len(overlap)} SET_EQUALITY={sel_set == safe_set} "
        f"DIFF_LINES={len(diff)} SHA256={sha}"
    )
    if sel_set != safe_set or overlap or diff:
        return False

    ok = True
    for label, args in [
        ("CORE", ["swift", "test", "--package-path", str(APP_DIR), "--skip-build", "--filter", r"^FreefallCoreTests\."]),
        ("APP", ["swift", "test", "--package-path", str(APP_DIR), "--skip-build", "--filter", r"^FreefallAppTests\."]),
        ("CLIENT", ["swift", "test", "--package-path", str(APP_DIR), "--skip-build", "--filter", allow_pattern]),
    ]:
        r = subprocess.run(args, env=env, capture_output=True, text=True)
        combined = r.stdout + "\n" + r.stderr
        run_lines = [ln for ln in combined.splitlines() if "Test run with" in ln]
        print(f"{label}_EXIT={r.returncode} {run_lines[-1] if run_lines else ''}")
        if label == "CLIENT":
            ran_excl = [tid for tid in excl_set if tid.split(".", 1)[1].split("(", 1)[0].split("/")[-1] in combined]
            print(f"CLIENT_EXCLUDED_EXECUTED={len(ran_excl)}")
            if ran_excl:
                ok = False
        if r.returncode != 0:
            print(combined[-2000:])
            ok = False
    return ok


def check_running() -> None:
    print("\n=== TIER 3: READ-ONLY LIVE HEALTH CHECK ===")
    ps = subprocess.run(["ps", "-ax", "-o", "pid,lstart,command"], capture_output=True, text=True)
    for ln in ps.stdout.splitlines():
        if ("/app/build/Freefall" in ln and "/Contents/MacOS/Freefall" in ln) or "freefall.cli serve" in ln:
            print("PROC:", ln.strip()[:220])
    build_dir = APP_DIR / "build"
    bundles = sorted(
        [p for p in build_dir.iterdir() if p.suffix == ".app" and p.name.startswith("Freefall")],
        key=lambda p: p.stat().st_mtime,
        reverse=True,
    )
    for b in bundles:
        cs = subprocess.run(["codesign", "--verify", "--strict", str(b)], capture_output=True, text=True)
        print(f"BUNDLE: {b.name} codesign={'OK' if cs.returncode == 0 else 'FAIL'}")
    py_files = [
        ROOT / "src/freefall/brain/loop.py",
        ROOT / "src/freefall/brain/prompt.py",
        ROOT / "src/freefall/instant.py",
        ROOT / "src/freefall/tasks/routing.py",
        ROOT / "src/freefall/server/dispatch.py",
        ROOT / "src/freefall/server/session.py",
        ROOT / "src/freefall/server/diagnostics.py",
    ]
    newest_py = max(py_files, key=lambda p: p.stat().st_mtime) if py_files else None
    if newest_py:
        print(f"NEWEST_PY: {newest_py.relative_to(ROOT)} mtime={newest_py.stat().st_mtime:.0f}")
    diag = pathlib.Path.home() / "Library/Logs/Freefall/recent-runs.jsonl"
    if diag.exists():
        lines = [ln for ln in diag.read_text(encoding="utf-8", errors="ignore").splitlines() if ln.strip()]
        print(f"DIAGNOSTICS: {diag} entries={len(lines)}")
        for ln in lines[-5:]:
            try:
                obj = json.loads(ln)
                print(
                    f"  status={obj.get('status')} outcome={obj.get('outcome_class')} "
                    f"turns={obj.get('turns')} wait={obj.get('wait_turns')} "
                    f"stale={obj.get('stale_count')} front={obj.get('frontmost_start')}->{obj.get('frontmost_end')}"
                )
            except json.JSONDecodeError:
                continue
    else:
        print(f"DIAGNOSTICS: not yet created ({diag}) — appears after running updated brain")
    print("\nIsolated 3-Step Real-Mac Acceptance Checklist:")
    print("  1. Blank Terminal read-only: confirm answer matches pwd/branch with 0 typing/press steps.")
    print("  2. Blank TextEdit multiline + mid-task Cantonese correction: verify no Enter/submit, draft kept.")
    print("  3. Slow output / ambiguity test: verify no false stale_target on opposite-corner updates & honest badge.")


def main() -> int:
    ap = argparse.ArgumentParser(description="Tiered Freefall verification harness")
    ap.add_argument("--tier", choices=("fast", "offline"), help="Verification tier to execute")
    ap.add_argument("--check-running", action="store_true", help="Run read-only Tier 3 live health check")
    args = ap.parse_args()
    if not args.tier and not args.check_running:
        args.tier = "fast"

    ok = True
    if args.tier == "fast":
        ok = run_at_state_lint() and ok
        ok = run_pytest_suites(FAST_PY_SUITES) and ok
    elif args.tier == "offline":
        ok = run_at_state_lint() and ok
        ok = run_pytest_suites(OFFLINE_PY_SUITES) and ok
        ok = run_swift_offline() and ok
        print("\n=== KNOWN PRE-EXISTING UPSTREAM FAILURES/TIMEOUTS (NOT CLAIMED PASS) ===")
        for path, note in KNOWN_PREEXISTING:
            print(f"  {path}: {note}")
    if args.check_running:
        check_running()
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
