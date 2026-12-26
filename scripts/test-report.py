#!/usr/bin/env python3
"""test-report.py [--only-machine] <xcodebuild's exit code> <test log> [crash report…] – says in plain words how a test run went, and whose fault a
failure is. Exit 1 when something has to be done. Also written to the summary page of the run ($GITHUB_STEP_SUMMARY).

  APP BUG       the app or its widget crashed, froze or kept memory, or one of its own checks failed (HiddenSelfTest: hiding, freeing up
                and restoring lose no photo). Never forgiven, even if the second try passed. One exception: a freeze of
                4 to 8 s that does not come back (these Macs are at a load of hundreds) is UNSTABLE.
  FAILED        a check failed twice in a row: it can be repeated. The app or the test is wrong; the line says which check.
  UNSTABLE      a check failed, then passed on the same build. The run goes on, but the test (or a race in the app) needs work.
  TEST MACHINE  the simulator or Xcode gave up. Nothing is known about the app.

--only-machine prints and writes nothing; exit 0 if TEST MACHINE is all that went wrong, so that trying again makes sense.

A report named ExcUserFault_… is no crash: a library of iOS notes a complaint (os_fault_with_payload) and returns, the process goes on.
The simulator does so about its own XPC code whenever a widget of an unsigned build starts. It counts only when the app's own code
asked for it. (Before, the widget had to write something to the log after the report; whether it did was a matter of luck.)
"""
import json, os, re, sys

MACHINE = re.compile(r"requesting screenshot|Failed to (get matching snapshot|launch|terminate|initialize|synthesize(?!.*keyboard focus))|Lost connection|"
                     r"Unable to (update|monitor)|test runner .*(exited|crashed|hung)|Timed out while (enabling|evaluating|loading)", re.I)
APP = re.compile(r"the app is gone|so it had crashed|the app stands still|the app was frozen|stayed in memory|memory grows|crashed after|"
                 r"the app's own check failed")
FREEZE = re.compile(r'\("(\d+)"\) is not less than \("(\d+)"\).*the app was frozen')
# in every stack of the main thread, whatever goes on there
ENTRY = re.compile(r"^(main|start|__debug_main.*|static FotosApp\.\$main\(\).*|\$s5Fotos0A3AppV5\$main.*)$")


def crash(path):
    """(is it a crash, what to say)"""
    name = os.path.basename(path)
    try:
        d = json.loads(open(path, errors="replace").read().split("\n", 1)[1])
        images = d["usedImages"]
        frames = next(t for t in d["threads"] if t.get("triggered"))["frames"]
        ours = [f.get("symbol", "?") for f in frames if images[f["imageIndex"]].get("name", "").startswith("Fotos")]
        ours = [s for s in ours if not ENTRY.match(s)]
        if name.startswith("ExcUserFault") and frames[0].get("symbol") == "os_fault_with_payload" and not ours:
            return False, f"{name}: a note of iOS about its own code, nothing crashed"
        return True, f"{name}: {d.get('procName', '?')} crashed ({d.get('exception', {}).get('type', '?')}) in {ours[0] if ours else frames[0].get('symbol', '?')}"
    except Exception as e:
        return True, f"{name}: a crash report that cannot be read ({e})"


def tests(log):
    """name → its tries in order, each (passed, seconds, its errors)"""
    out, errors = {}, []
    for line in log.splitlines():
        if re.search(r"Test Case '-\[\S+ \w+\]' started", line): errors = []
        elif m := re.search(r"([\w-]+\.swift:\d+|<unknown>:0): error: -\[\S+ \w+\] : (.*)", line): errors.append(f"{m[1]}: {m[2]}")
        elif m := re.search(r"Test Case '-\[\S+ (\w+)\]' (passed|failed) \(([\d.]+)", line):
            out.setdefault(m[1], []).append((m[2] == "passed", float(m[3]), errors)); errors = []
    return out


def short_freeze(error):
    m = FREEZE.search(error)
    return m is not None and int(m[2]) == 4000 and int(m[1]) < 8000


def report(code, log, reports):
    bad, told = False, []
    for path in reports:
        is_crash, words = crash(path)
        bad = bad or is_crash
        told.append(("APP BUG" if is_crash else "fine", words))
    ran, failed = tests(log), False
    for name, tries in ran.items():
        wrong = [t for t in tries if not t[0]]
        if not wrong: continue
        errors = wrong[-1][2] or ["no reason given: it ran out of time or the runner stopped"]
        text = f"{name}: " + "; ".join(errors[:3])
        bugs = [e for t in wrong for e in t[2] if APP.search(e)]
        if bugs and not (tries[-1][0] and all(map(short_freeze, bugs))): kind = "APP BUG"
        elif tries[-1][0]: kind = "UNSTABLE"
        elif any(MACHINE.search(e) for e in errors): kind = "TEST MACHINE"
        else: kind = "FAILED"
        if kind != "UNSTABLE": bad = failed = True
        told.append((kind, text))
    if not ran or (code != 0 and not failed):
        bad = True
        told.append(("TEST MACHINE", f"xcodebuild ended with {code} after {len(ran)} tests and no failed check: see the end of the log"))
    return bad, told, ran


if __name__ == "__main__":
    if sys.argv[1] == "--only-machine":
        bad, told, _ = report(int(sys.argv[2]), open(sys.argv[3], errors="replace").read(), sys.argv[4:])
        sys.exit(0 if bad and all(kind in ("TEST MACHINE", "fine") for kind, _ in told) else 1)
    bad, told, ran = report(int(sys.argv[1]), open(sys.argv[2], errors="replace").read(), sys.argv[3:])
    for kind, words in told:
        level = {"fine": "", "UNSTABLE": "::warning::"}.get(kind, "::error::")
        print(f"{level}{kind}: {words}")
    times = sorted(((sum(t[1] for t in tries), n, len(tries)) for n, tries in ran.items()), reverse=True)
    for s, n, k in times: print(f"{s:6.0f} s  {n}" + (f" ({k} tries)" if k > 1 else ""))
    if page := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(page, "a") as f:
            f.write(f"### {'Something to do' if bad else 'All good'}\n\n")
            f.writelines(f"- **{kind}** {words}\n" for kind, words in told)
            f.write("\n| Test | Seconds |\n|---|---|\n" + "".join(f"| {n} | {s:.0f} |\n" for s, n, _ in times))
    sys.exit(1 if bad else 0)
