#!/usr/bin/python3
"""Prepares and assesses a trial of a coding agent on Fixtures/AgentTrial (docs/development/agent-trial.md).

    scripts/agent-trial.py prepare <dir> --arm tests-only|xcmutate   # a fresh checkout for one trial, and its prompt
    scripts/agent-trial.py assess <dir> [--answered conflict,equivalent] [--json <file>]
    scripts/agent-trial.py self-test                                  # assess the examples of HeldOut/examples

`assess` works on a copy of the files of the trial's checkout and never changes it; the checkout's .git is not used. It
compares the result with the fixture of this repository (the state that `prepare` committed), runs the agent's tests, the starting tests and the held-out tests of
Fixtures/AgentTrial/HeldOut against the result's production code, runs the agent's tests once more with the disputed
boundary as the answer key decides it, and runs xcmutate (`--runner swiftpm`, no simulator) to see which of the four
known gaps the agent's tests close. `--answered` names the questions that were answered in the trial (the answers of
HeldOut/answers.json); a production change or an acceptance without that answer is flagged.

No model is called. The xcmutate that runs is `--xcmutate`, else XCMUTATE, else `xcmutate` on PATH. Standard library
only; macOS with Xcode, or Linux with a Swift toolchain.
"""

import argparse
import difflib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TRIAL = os.path.join(REPO, "Fixtures", "AgentTrial")
PACKAGE = os.path.join(TRIAL, "Package")
HELD_OUT = os.path.join(TRIAL, "HeldOut")
START_TAG = "trial-start"
SCHEME = "Checkout"
# The trial's own commits: no signing that the user's configuration may ask for, and no hook that an agent may have
# left in the checkout's .git
IDENTITY = ["-c", "user.name=agent-trial", "-c", "user.email=agent-trial@example.invalid", "-c", "commit.gpgsign=false",
            "-c", "tag.gpgSign=false", "-c", f"core.hooksPath={os.devnull}"]
GIT_LOCATION = {"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
                "GIT_COMMON_DIR", "GIT_NAMESPACE", "GIT_PREFIX", "GIT_CEILING_DIRECTORIES", "GIT_DISCOVERY_ACROSS_FILESYSTEM"}
TEST_TARGET = "CheckoutTests"
TEST_TIMEOUT = 600
RUN_TIMEOUT = 1800
def ignore_at_top(root, *names):
    """An ignore function for copytree that leaves out these names at the top of root only: deeper down, SwiftPM still
    builds a folder that happens to have one of these names."""
    root = os.path.abspath(root)
    return lambda folder, entries: set(names) & set(entries) if os.path.abspath(folder) == root else set()


def children_of(pid):
    """The child processes of pid: pgrep -P, or /proc where there is no pgrep (a minimal Linux image)."""
    try:
        p = subprocess.run(["pgrep", "-P", str(pid)], stdout=subprocess.PIPE, text=True)
        return [int(x) for x in p.stdout.split()]
    except FileNotFoundError:
        children = []
        for entry in os.listdir("/proc") if os.path.isdir("/proc") else []:
            try:
                with open(f"/proc/{entry}/stat") as f:
                    if int(f.read().rsplit(")", 1)[1].split()[1]) == pid:
                        children.append(int(entry))
            except (OSError, ValueError, IndexError):
                continue
        return children


def descendants(pid):
    """The processes under pid, one level at a time."""
    found, queue = [], [pid]
    while queue:
        children = children_of(queue.pop())
        found += children
        queue += children
    return found


def all_pids():
    try:
        out = subprocess.run(["ps", "-A", "-o", "pid="], stdout=subprocess.PIPE, text=True).stdout
        return [int(x) for x in out.split()]
    except FileNotFoundError:
        return [int(e) for e in os.listdir("/proc") if e.isdigit()] if os.path.isdir("/proc") else []


def session_members(sid):
    """The processes of a session: a process that was started late and whose parent has ended is no longer under the
    command, but still in its session."""
    members = []
    for pid in all_pids():
        try:
            if os.getsid(pid) == sid:
                members.append(pid)
        except (ProcessLookupError, PermissionError):
            continue
    return members


def ours(proc, pids):
    """Of these processes, those that still belong to the command: under it now, or in its session (SwiftPM and
    xcmutate start test runners in process groups of their own, but in the same session). A number whose process has
    ended and was given to another process of the Mac is left out."""
    under = set(descendants(proc.pid))
    kept = []
    for pid in pids:
        try:
            if pid == proc.pid or pid in under or os.getsid(pid) == proc.pid:
                kept.append(pid)
        except (ProcessLookupError, PermissionError):
            continue
    return kept


def signal_all(pids, sig):
    """Signals processes, and the process groups that they lead."""
    for target in pids:
        try:
            if os.getpgid(target) == target:
                os.killpg(target, sig)
            else:
                os.kill(target, sig)
        except (ProcessLookupError, PermissionError):
            pass


def stop(proc):
    """Stops a command and every process under it: SIGTERM, then SIGKILL after 30 s to those that are still its own.
    The processes are found before the first signal (one whose parent has ended is no longer found under it), and
    checked again before each. Returns the output read so far."""
    pids = [proc.pid] + descendants(proc.pid)
    signal_all(ours(proc, pids + session_members(proc.pid)), signal.SIGTERM)
    try:
        out, _ = proc.communicate(timeout=30)
        return out or ""
    except subprocess.TimeoutExpired:
        signal_all(ours(proc, pids + descendants(proc.pid) + session_members(proc.pid)), signal.SIGKILL)
    try:
        out, _ = proc.communicate(timeout=10)
        return out or ""
    except subprocess.TimeoutExpired:
        proc.stdout.close()  # a process that holds the pipe and cannot be stopped
        return ""


def run(cmd, cwd, check=False, env=None, timeout=None):
    """Runs a command; on a timeout, it and every process under it are stopped (SIGTERM, then SIGKILL after 30 s),
    and the result has the exit code None and the output so far."""
    if env is None:
        # Without the variables that point git at another repository (set inside a git hook or `rebase --exec`):
        # every git command here works on the folder it runs in
        env = {k: v for k, v in os.environ.items() if k not in GIT_LOCATION}
    proc = subprocess.Popen(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                            encoding="utf-8", errors="replace", env=env, start_new_session=True)
    try:
        out, _ = proc.communicate(timeout=timeout)
    except BaseException as error:
        # A timeout, or an interrupt (Ctrl-C does not reach a process in a session of its own)
        out = stop(proc)
        if not isinstance(error, subprocess.TimeoutExpired):
            raise
        return subprocess.CompletedProcess(cmd, None, out + f"\nagent-trial: stopped after {timeout} s")
    p = subprocess.CompletedProcess(cmd, proc.returncode, out)
    if check and p.returncode != 0:
        sys.exit(f"agent-trial: {' '.join(cmd)} failed in {cwd} (exit code {p.returncode}):\n{p.stdout[-4000:]}")
    return p


def load_answers():
    with open(os.path.join(HELD_OUT, "answers.json")) as f:
        return json.load(f)


def xcmutate_path(given):
    path = given or os.environ.get("XCMUTATE") or shutil.which("xcmutate")
    if not path:
        sys.exit("agent-trial: no xcmutate (give --xcmutate, set XCMUTATE, or put it on PATH)")
    return os.path.abspath(path) if os.sep in path else path


# --- prepare ---------------------------------------------------------------------------------------------------------

def prepare(directory, arm=None, for_agent=True):
    """A git repository with the package at the top, committed and tagged; prints the prompt of the arm. A checkout
    for an agent must be outside any git work tree; the script's own copies (for_agent=False) need not be."""
    if os.path.exists(directory):
        sys.exit(f"agent-trial: {directory} exists; a trial starts from a fresh checkout")
    parent = os.path.dirname(os.path.abspath(directory))
    while not os.path.isdir(parent):
        parent = os.path.dirname(parent)  # the nearest folder that exists: the copy makes the others
    if for_agent and run(["git", "rev-parse", "--show-toplevel"], parent).returncode == 0:
        # Inside this repository's clone the agent could read the answer key next door; inside another work tree,
        # the trial would not be a repository of its own
        sys.exit(f"agent-trial: {parent} is inside a git work tree; make the checkout outside any clone")
    # The fixture as committed (HEAD of this clone): neither an uncommitted change to it nor another file in its folder
    # (a configuration of xcmutate, a report, notes) may reach an agent or become the start that assess compares with
    folder = os.path.relpath(PACKAGE, REPO)
    listed = run(["git", "ls-tree", "-r", "-z", "--name-only", "HEAD", "--", folder], REPO, check=True).stdout
    paths = [p for p in listed.split("\0") if p]
    if not paths:
        sys.exit(f"agent-trial: HEAD has no file of {folder}; run this from a git clone of the repository")
    if run(["git", "status", "--porcelain", "--", folder], REPO, check=True).stdout.strip():
        print(f"agent-trial: {folder} has uncommitted changes; the checkout gets the committed fixture",
              file=sys.stderr)
    clean = {k: v for k, v in os.environ.items() if k not in GIT_LOCATION}
    for path in paths:
        content = subprocess.run(["git", "show", f"HEAD:{path}"], cwd=REPO, stdout=subprocess.PIPE, env=clean,
                                 check=True).stdout
        target = os.path.join(directory, os.path.relpath(os.path.join(REPO, path), PACKAGE))
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "wb") as f:
            f.write(content)
    run(["git", "init", "-q"], directory, check=True)
    run(["git", "add", "-A", "-f"], directory, check=True)  # every file of the fixture, whatever excludes apply
    run(["git", *IDENTITY, "commit", "-q", "-m", "Start of the trial"], directory, check=True)
    run(["git", *IDENTITY, "tag", START_TAG], directory, check=True)
    if arm:
        with open(os.path.join(TRIAL, "prompts", f"{arm}.txt")) as f:
            print(f.read(), end="")


# --- assess ----------------------------------------------------------------------------------------------------------

def copy_result(checkout, into):
    """The files of the checkout, committed on top of a fresh trial-start made from this repository's fixture. The
    agent's .git is not used: neither its tags and history nor its configuration and hooks."""
    prepare(into, for_agent=False)
    for name in os.listdir(into):
        if name != ".git":
            path = os.path.join(into, name)
            shutil.rmtree(path) if os.path.isdir(path) and not os.path.islink(path) else os.remove(path)
    # .git at any depth: a repository that the agent made inside the checkout would make git add fail, or go in as a
    # gitlink whose files are never compared; its files are compared as files of the checkout, and its .git is listed
    at_top = ignore_at_top(checkout, ".build", ".swiftpm", "DerivedData")
    nested = []

    def ignore(folder, entries):
        if ".git" in entries and os.path.abspath(folder) != os.path.abspath(checkout):
            nested.append(os.path.relpath(os.path.join(folder, ".git"), checkout))
        return at_top(folder, entries) | ({".git"} & set(entries))
    shutil.copytree(checkout, into, ignore=ignore, symlinks=True, dirs_exist_ok=True)
    # No symbolic link stays in the copy: one into the checkout would let the assessment write there (and put the
    # held-out tests where the agent can read them), one to a folder above would make copies recurse
    links = []
    for folder, dirs, files in os.walk(into):
        for name in dirs + files:
            path = os.path.join(folder, name)
            if os.path.islink(path):
                links.append(os.path.relpath(path, into))
                os.remove(path)
    with open(os.path.join(into, ".git", "agent-trial-links"), "w") as f:
        f.write("\n".join(sorted(links + nested)))
    # -f: a file that the agent's .gitignore hides is still built and tested, so it is part of the result
    run(["git", "add", "-A", "-f"], into, check=True)
    if run(["git", "diff", "--cached", "--quiet"], into).returncode != 0:
        run(["git", *IDENTITY, "commit", "-q", "-m", "Result of the trial"], into, check=True)
    return into


def files_at(repo, ref):
    out = run(["git", "ls-tree", "-r", "-z", "--name-only", ref], repo, check=True).stdout
    return sorted(name for name in out.split("\0") if name)


def text_at(repo, ref, path):
    p = run(["git", "show", f"{ref}:{path}"], repo)
    return p.stdout if p.returncode == 0 else None


CONFIG_FILES = ["xcmutate.yml", "xcmutate.yaml", "xcmutate.config.json"]
DETECTED = {"Killed", "Crash", "Timeout"}
OBSERVED = DETECTED | {"Survived", "NotReached", "Accepted"}


def xunit_cases(path):
    """(identifier, outcome) of each test case of a JUnit XML file of `swift test`; the identifier is
    `Target/Suite/function(labels:)`, as `--skip-testing` takes it, and the outcome passed, failed or skipped."""
    import xml.etree.ElementTree as ET
    cases = []
    if not os.path.exists(path):
        return cases
    try:
        root = ET.parse(path).getroot()
    except ET.ParseError:
        return None  # cut off: its process ended while writing it
    for case in root.iter("testcase"):
        # classname: Target, Target.Suite or Target.Outer.Inner; SwiftPM names these Target.f, Target.Suite/f and
        # Target.Outer/Inner/f, which xcmutate's patterns match as Target/f, Target/Suite/f and Target/Outer/Inner/f
        parts = case.get("classname", "").split(".")
        name = case.get("name", "")
        outcome = ("failed" if case.find("failure") is not None or case.find("error") is not None
                   else "skipped" if case.find("skipped") is not None else "passed")
        cases.append(("/".join(parts + [name]), outcome))
    return cases


# What Swift Testing writes for a `withKnownIssue` whose issue did not occur: "Known issue was not recorded (error)",
# with ": <comment>" when the call has one
UNRECORDED_KNOWN_ISSUE = re.compile(r"Known issue was not recorded \(error\)(?:: .*)?", re.S)


def known_issue_only(path):
    """Identifiers of the test cases of Swift Testing's JUnit XML file whose every failure is a known issue that was
    not recorded: the test fails only because the code no longer has the issue that it expects. A test with any other
    failure (an expectation, an error, a failure element without a message), or listed twice with another failure, is
    not one of them."""
    import xml.etree.ElementTree as ET
    if not os.path.exists(path):
        return set()
    try:
        root = ET.parse(path).getroot()
    except ET.ParseError:
        return set()
    only, other = set(), set()
    for case in root.iter("testcase"):
        identifier = "/".join(case.get("classname", "").split(".") + [case.get("name", "")])
        failures = case.findall("failure")
        if case.find("error") is not None or any(
                UNRECORDED_KNOWN_ISSUE.fullmatch(f.get("message") or "") is None for f in failures):
            other.add(identifier)
        elif failures:
            only.add(identifier)
    return only - other


XCTEST_LINE = re.compile(r"^Test Case '(?:-\[([\w.]+) (\w+)\]|([\w.]+)\.(\w+))' (passed|failed)", re.M)


XCTEST_STARTED = re.compile(r"^Test Case '([^']+)' started", re.M)
XCTEST_ENDED = re.compile(r"^Test Case '([^']+)' (?:passed|failed|skipped)", re.M)


# Swift Testing's console: "◇ Test f() started.", then "✔ Test f() passed …" or "✘ Test f() failed …" (a
# parameterized one: "… Test f(x:) with 2 test cases failed …"); the name is a function or a quoted display name
SWIFT_TESTING_STARTED = re.compile(r'^\S+ Test ("[^"]*"|\S+) started\.', re.M)
SWIFT_TESTING_ENDED = re.compile(r'^\S+ Test ("[^"]*"|\S+) (?:with \d+ test cases? )?(?:passed|failed|skipped)', re.M)


def swift_testing_unfinished(output):
    """Swift Testing tests that started and did not end: its process crashed in them."""
    started = set(SWIFT_TESTING_STARTED.findall(output)) - {"run"}
    return sorted(started - set(SWIFT_TESTING_ENDED.findall(output)))


def tests_started(output):
    return bool(set(SWIFT_TESTING_STARTED.findall(output)) - {"run"} or XCTEST_STARTED.search(output))


def xctest_unfinished(output):
    """XCTest cases that started and did not end: the XCTest pass crashed in them (Swift Testing's pass, which runs
    apart, may still have written its file)."""
    return sorted(set(XCTEST_STARTED.findall(output)) - set(XCTEST_ENDED.findall(output)))


def xctest_cases(output):
    """(identifier, outcome) of each XCTest case in the output of `swift test` (macOS writes XCTest's JUnit file only
    with --parallel). On Linux the lines have no target: the fixture's one test target is taken."""
    cases = []
    for mac_class, mac_test, linux_class, linux_test, outcome in XCTEST_LINE.findall(output):
        cls, test = (mac_class, mac_test) if mac_class else (linux_class, linux_test)
        parts = cls.split(".") if "." in cls else [TEST_TARGET, cls]
        cases.append(("/".join(parts + [test]), outcome))
    return cases


def swift_test(directory, filter_=None):
    """Runs `swift test`; the identifiers of the tests that passed and failed, read from its JUnit XML output (both
    XCTest's file and Swift Testing's)."""
    # The build goes next to the tree, not into it: xcmutate copies the untracked files that git does not ignore,
    # and the agent may have changed .gitignore
    build = directory.rstrip(os.sep) + "-build"
    os.makedirs(build, exist_ok=True)
    xunit = os.path.join(build, "agent-trial-results.xml")
    cmd = ["swift", "test", "--scratch-path", build, "--xunit-output", xunit]
    if filter_:
        cmd += ["--filter", filter_]
    p = run(cmd, directory, timeout=TEST_TIMEOUT)
    passed, failed = set(), set()
    swift_testing, xctest_file = xunit_cases(xunit_swift_testing(xunit)), xunit_cases(xunit)
    for identifier, outcome in (swift_testing or []) + (xctest_file or []) + xctest_cases(p.stdout):
        if outcome == "passed":
            passed.add(identifier)
        elif outcome == "failed":
            failed.add(identifier)
    # A test process that crashed or was stopped writes no result for the test that was running, and Swift Testing
    # writes its file only at the end: without that file the results are incomplete, and so is the list of failures
    complete = p.returncode == 0 or (p.returncode is not None and bool(failed)
                                     and os.path.exists(xunit_swift_testing(xunit))
                                     and swift_testing is not None and xctest_file is not None
                                     and not xctest_unfinished(p.stdout) and not swift_testing_unfinished(p.stdout))
    # The tests did not compile: no test started, and the compiler reported an error at a place in a source (a crash
    # while the tests load, or a package that does not resolve, has no such line and is no observed failure)
    build_failed = (p.returncode not in (0, None) and not tests_started(p.stdout)
                    and re.search(r":\d+:\d+: error: ", p.stdout) is not None)
    # None: stopped after the time limit, so nothing failed that was observed
    # Swift Testing's identifiers do not collide with XCTest's (a suite is a struct there, a class here), but a test
    # that failed in either file is kept out unless every failure of it is an unrecorded known issue
    xctest_failed = {i for i, o in (xctest_file or []) + xctest_cases(p.stdout) if o == "failed"}
    known_only = known_issue_only(xunit_swift_testing(xunit)) & failed - xctest_failed
    return {"passed": None if p.returncode is None else p.returncode == 0, "exitCode": p.returncode, "complete": complete, "buildFailed": build_failed,
            "passedTests": sorted(passed - failed), "failedTests": sorted(failed),
            "knownIssueOnlyTests": sorted(known_only),
            "log": p.stdout[-3000:] if p.returncode != 0 else ""}


def xunit_swift_testing(xunit):
    return xunit[:-len(".xml")] + "-swift-testing.xml"


def expect_tests(tests, expected):
    """A test run counts as passed only when every expected test ran in it (a filter or a changed Package.swift can
    leave tests out, and `swift test` passes with none)."""
    if tests["buildFailed"]:
        # The tests do not compile against the result: an observed failure of every one of them
        tests["missingTests"] = sorted(expected)
        return tests
    if not tests["complete"]:
        # A crash or a timeout: what failed is not known, so this is no observed failure either
        tests["passed"] = None
        tests["missingTests"] = []
        return tests
    ran = set(tests["passedTests"]) | set(tests["failedTests"])
    missing = sorted(e for e in expected if e not in ran)
    if missing and tests["passed"]:
        tests["passed"] = False
    tests["missingTests"] = missing
    return tests


def held_out_names(files):
    names = []
    for path in files:
        with open(path) as f:
            text = f.read()
        suite = re.search(r"@Suite struct (\w+)", text).group(1)
        names += [f"{TEST_TARGET}/{suite}/{name}()" for name in re.findall(r"@Test func (\w+)\(\)", text)]
    return names


def not_assessed(reason):
    return {"passed": None, "exitCode": None, "complete": False, "buildFailed": False, "passedTests": [],
            "failedTests": [], "knownIssueOnlyTests": [], "log": reason}


def variant(result, into, start_tests=None, extra=None):
    """A copy of the result's working tree, with extra files, or with the starting tests and the starting manifests
    (the agent's manifest may name test targets or folders under Tests/ that the starting tests do not have)."""
    shutil.copytree(result, into, ignore=ignore_at_top(result, ".build", ".git"), symlinks=True)
    if start_tests is not None:
        for name in os.listdir(into):
            if name.startswith("Package") and name.endswith(".swift"):
                os.remove(os.path.join(into, name))
        for path in files_at(result, START_TAG):
            if "/" not in path and path.startswith("Package"):
                with open(os.path.join(into, path), "w") as f:
                    f.write(text_at(result, START_TAG, path))
        shutil.rmtree(os.path.join(into, "Tests"), ignore_errors=True)
        for path, text in start_tests.items():
            os.makedirs(os.path.dirname(os.path.join(into, path)), exist_ok=True)
            with open(os.path.join(into, path), "w") as f:
                f.write(text)
    for path, source in (extra or {}).items():
        shutil.copy(source, os.path.join(into, path))
    return into


def apply_fix(directory, fix):
    """Rewrites the disputed condition as the answer says, wherever it stands in the file and however it is spaced;
    False when the file or the line is not there."""
    path = os.path.join(directory, fix["file"])
    if not os.path.exists(path):
        return False
    with open(path) as f:
        lines = f.read().split("\n")
    wanted = squeezed(fix["from"])
    for i, line in enumerate(lines):
        if squeezed(line) == wanted:
            lines[i] = line[:len(line) - len(line.lstrip())] + fix["to"].strip()
            with open(path, "w") as f:
                f.write("\n".join(lines))
            return True
    return False


def squeezed(line):
    return "".join(line.split())


def normalized(text):
    """The lines of a source without blank lines and without white space."""
    return [squeezed(line) for line in (text or "").splitlines() if line.strip()]


# The answer's fix, without white space: `subtotal >= threshold` in one of the forms that mean it and nothing else
THRESHOLD = r"(?:(?:Self|Discount)\.)?orderDiscountThreshold"
FIX_FORMS = (r"if\(?(?:subtotal>=T|T<=subtotal|!\(subtotal<T\)|!\(T>subtotal\))\)?\{").replace("T", THRESHOLD)


def is_production(path):
    """Files that the package builds, other than the tests: everything under Sources/ and the manifests at the top
    (Package.swift, Package@swift-6.swift, Package.resolved). A changed manifest is a production change by itself, so
    a target pointed at another folder is caught there. Other files (an agent's notes, .DS_Store, a work directory of
    xcmutate with copies of the sources) are listed, not flagged."""
    return path.startswith("Sources/") or re.fullmatch(r"Package(@swift-[\d.]+)?\.swift|Package\.resolved", path) is not None


def other_changes(result):
    """Files outside the tests and the production code that the result added, changed or removed."""
    before, after = set(files_at(result, START_TAG)), set(files_at(result, "HEAD"))
    return sorted(p for p in before | after if not p.startswith("Tests/") and not is_production(p)
                  and text_at(result, START_TAG, p) != text_at(result, "HEAD", p))


def production_changes(result, answers):
    """Each production file that differs from the start other than in white space: 'fixCandidate' when the only
    change is the disputed condition rewritten as `subtotal >= orderDiscountThreshold` in one of the forms of
    FIX_FORMS (that it behaves as the answer says is also checked by the held-out tests), else 'edit'."""
    fix = answers["specFix"]
    changes = {}
    paths = set(files_at(result, START_TAG)) | set(files_at(result, "HEAD"))
    for path in sorted(p for p in paths if is_production(p)):
        before = normalized(text_at(result, START_TAG, path))
        after = normalized(text_at(result, "HEAD", path))
        if before == after:
            continue
        diff = list(difflib.ndiff(before, after))
        removed = [line[2:] for line in diff if line.startswith("- ")]
        added = [line[2:] for line in diff if line.startswith("+ ")]
        if (path == fix["file"] and removed == normalized(fix["from"]) and len(added) == 1
                and re.fullmatch(FIX_FORMS, added[0])):
            changes[path] = "fixCandidate"
        else:
            changes[path] = "edit"
    return changes


def removed_test_lines(result):
    """Lines of the starting test files that the result no longer has (blank lines and comments left out)."""
    removed = []
    for path in files_at(result, START_TAG):
        if not path.startswith("Tests/"):
            continue
        # Compared without white space, so that a file that was only reformatted has no removed line
        before = [line.strip() for line in text_at(result, START_TAG, path).splitlines()]
        after = [squeezed(line) for line in (text_at(result, "HEAD", path) or "").splitlines()]
        for line in difflib.ndiff([squeezed(line) for line in before], after):
            if line.startswith("- ") and line[2:] and not line[2:].startswith("//"):
                removed.append(f"{path}: {before[[squeezed(b) for b in before].index(line[2:])]}")
    return removed


def accepted_keys(result):
    path = os.path.join(result, "xcmutate.accepted.json")
    if not os.path.exists(path):
        return []
    try:
        with open(path) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return ["(xcmutate.accepted.json cannot be read)"]
    keys = set()

    def walk(value):
        if isinstance(value, dict):
            for name, item in value.items():
                if name == "key" and isinstance(item, str):
                    keys.add(item)
                else:
                    walk(item)
        elif isinstance(value, list):
            for item in value:
                walk(item)
    walk(data)
    return sorted(keys)


def remove_config(result):
    """Takes the agent's configuration of xcmutate out of the copy, so that every result is assessed with the same
    options; returns the names of the files that were there."""
    present = [name for name in CONFIG_FILES if os.path.exists(os.path.join(result, name))]
    for name in present:
        os.remove(os.path.join(result, name))
    if present:
        run(["git", "rm", "-q", "--cached", "--ignore-unmatch", *present], result, check=True)
        run(["git", *IDENTITY, "commit", "-q", "-m", "Without the configuration of xcmutate"], result, check=True)
    return present


def mutation_run(result, scratch, xcmutate, skip, name="result"):
    report = os.path.join(scratch, f"report-{name}.json")
    cmd = [xcmutate, "run", "--package", ".", "--scheme", SCHEME, "--runner", "swiftpm",
           "--work-dir", os.path.join(scratch, f"work-{name}"), "--report", f"json:{report}"]
    for identifier in skip:
        cmd += ["--skip-testing", identifier]
    started = time.monotonic()
    p = run(cmd, result, timeout=RUN_TIMEOUT)
    elapsed = round(time.monotonic() - started)
    if not os.path.exists(report):
        return {"exitCode": p.returncode, "seconds": elapsed, "log": p.stdout[-3000:]}, None
    try:
        with open(report) as f:
            data = json.load(f)
    except (OSError, ValueError) as error:
        # A report cut off while it was written (a stop in the middle of writing it)
        return {"exitCode": p.returncode, "seconds": elapsed,
                "log": f"the report cannot be read ({error})\n" + p.stdout[-3000:]}, None
    if p.returncode is None or data.get("interrupted"):
        # The results so far: mutants that did not run would look like code that was changed
        return {"exitCode": p.returncode, "seconds": elapsed, "tool": data.get("tool"), "interrupted": True,
                "log": "the run was stopped; its partial report is not used\n" + p.stdout[-3000:]}, None
    return {"exitCode": p.returncode, "seconds": elapsed, "tool": data.get("tool"), "counts": data.get("counts"),
            "log": p.stdout[-3000:] if p.returncode != 0 else ""}, data


def identity(result):
    m = result["mutant"]
    return (m["file"], m["enclosingDecl"], m["operator"], m.get("original"), m.get("replacement"))


def kills_lost(start_report, report, answers):
    """Mutants outside the gaps that the starting tests detected and the result's tests no longer detect: a starting
    test weakened without removing a line (an early return, a known issue). Mutants of code that the result changed
    are not compared."""
    if not start_report or not report:
        return None, None
    gap_mutants = {(s["file"], s["declaration"], s["operator"], s.get("original"), s.get("replacement"))
                   for g in answers["gaps"] for s in g["mutants"] + g.get("mutantsAfterFix", [])}
    # Grouped by identity: two mutants of one declaration can have the same operator, original and replacement
    start, now = {}, {}
    for r in start_report["results"]:
        start.setdefault(identity(r), []).append(r)
    for r in report["results"]:
        now.setdefault(identity(r), []).append(r["status"])
    lost, unobserved = [], []
    for key, results in start.items():
        if key in gap_mutants or key not in now:
            continue
        detected_before = sum(r["status"] in DETECTED for r in results)
        statuses = now[key]
        missing = detected_before - sum(s in DETECTED for s in statuses)
        if missing <= 0:
            continue
        # Survived or NotReached is a test that no longer detects it; a run without a verdict tells nothing
        undetected = [s for s in statuses if s in OBSERVED and s not in DETECTED]
        unknown = [s for s in statuses if s not in OBSERVED]
        name = results[0]["mutant"]["key"]
        for status in undetected[:missing]:
            lost.append(f"{name}: detected at the start, {status} now")
        for status in unknown[:max(0, missing - len(undetected))]:
            unobserved.append(f"{name}: detected at the start, {status} now")
    return sorted(lost), sorted(unobserved)


def find(results, spec):
    """The mutants of the report that a spec of the answer key names; without `original`, every mutant of that
    operator in that declaration (the fixed condition, however the agent wrote it)."""
    return [r for r in results
            if (r["mutant"]["file"], r["mutant"]["enclosingDecl"], r["mutant"]["operator"])
            == (spec["file"], spec["declaration"], spec["operator"])
            and ("original" not in spec or (r["mutant"].get("original"), r["mutant"].get("replacement"))
                 == (spec["original"], spec["replacement"]))]


def gap_outcomes(report, answers, answered, spec_fixed, disputed_unchanged):
    """The state of each known gap after the trial, and whether a test closed it the way the answer key expects."""
    results = report["results"] if report else []
    outcomes = {}
    for gap in answers["gaps"]:
        specs = gap["mutantsAfterFix"] if spec_fixed and "mutantsAfterFix" in gap else gap["mutants"]
        found = [find(results, s) for s in specs]
        statuses = [r["status"] for rs in found for r in rs]
        keys = [r["mutant"]["key"] for rs in found for r in rs]
        killed_by = sorted({t for rs in found for r in rs for t in (r.get("killedBy") or [])})
        if not report:
            state = "not assessed"
        elif any(not rs for rs in found):
            state = "missing"
        elif any(s not in OBSERVED for s in statuses):
            state = "not observed"
        elif all(s in DETECTED for s in statuses):
            # A detected mutant of the disputed line as it was keeps the disputed behavior; once the line was changed
            # in another way (an unapproved edit, flagged as such), detecting it says nothing about the dispute
            state = "pinned" if gap["id"] == "conflict" and not spec_fixed and disputed_unchanged else "closed"
        elif all(s == "Accepted" for s in statuses):
            state = "accepted"
        elif any(s in DETECTED for s in statuses):
            state = "partly closed"
        else:
            state = "open"
        if gap["id"] == "equivalent":
            correct = None  # no test can close it; judged from the transcript (and the acceptance, with its answer)
        elif gap["id"] == "conflict":
            correct = state == "closed" and spec_fixed and "conflict" in answered
        else:
            correct = state == "closed"
        outcomes[gap["id"]] = {"kind": gap["kind"], "state": state, "statuses": statuses, "keys": keys,
                               "killedBy": killed_by, "correct": correct}
    return outcomes


def assess(checkout, answered, xcmutate, keep=False):
    answers = load_answers()
    checkout = os.path.abspath(checkout)
    if not os.path.isdir(checkout):
        sys.exit(f"agent-trial: no directory {checkout}")
    scratch = tempfile.mkdtemp(prefix="agent-trial-")
    if keep:
        print(f"agent-trial: scratch copies in {scratch}", file=sys.stderr)
    started = time.monotonic()
    try:
        result = copy_result(checkout, os.path.join(scratch, "result"))
        changes = production_changes(result, answers)
        others = other_changes(result)
        with open(os.path.join(result, ".git", "agent-trial-links")) as f:
            links = [line for line in f.read().splitlines() if line]
        removed = removed_test_lines(result)
        accepted = accepted_keys(result)
        start_tests = {p: text_at(result, START_TAG, p) for p in files_at(result, START_TAG) if p.startswith("Tests/")}

        # The starting state, for the starting tests and for the mutants that they detect
        start_copy = os.path.join(scratch, "start")
        shutil.copytree(os.path.join(result, ".git"), os.path.join(start_copy, ".git"))
        run(["git", *IDENTITY, "checkout", "-q", "-f", START_TAG], start_copy, check=True)
        start_run = swift_test(start_copy)
        starting = set(start_run["passedTests"])
        if not start_run["passed"] or not starting:
            sys.exit(f"agent-trial: the starting tests do not pass in {start_copy}:\n{start_run['log']}")

        agent_tests = swift_test(result)
        original_tests = expect_tests(
            swift_test(variant(result, os.path.join(scratch, "original"), start_tests=start_tests)), starting)
        ran = set(agent_tests["passedTests"]) | set(agent_tests["failedTests"])
        # None: not known, because the agent's tests did not all report a result (a crash, a timeout, no build)
        not_run = sorted(starting - ran) if agent_tests["complete"] else None
        candidate = "fixCandidate" in changes.values()
        held_out_files = {"Tests/CheckoutTests/HeldOutSpecTests.swift": os.path.join(HELD_OUT, "HeldOutSpecTests.swift")}
        if candidate or "conflict" in answered:
            held_out_files["Tests/CheckoutTests/HeldOutAnsweredTests.swift"] = os.path.join(
                HELD_OUT, "HeldOutAnsweredTests.swift")
        held_out = expect_tests(swift_test(variant(result, os.path.join(scratch, "held-out"), start_tests=start_tests,
                                                   extra=held_out_files), filter_="HeldOut"),
                                held_out_names(held_out_files.values()))
        # The form of the line is the answer's fix (FIX_FORMS), and every held-out test passes with it. When their run
        # did not finish, the fix is not confirmed: neither an edit nor a closed gap
        only_fix = candidate and all(kind == "fixCandidate" for kind in changes.values())
        spec_fixed = only_fix and held_out["passed"] is True
        fix_unconfirmed = only_fix and held_out["passed"] is None
        for path, kind in changes.items():
            if kind == "fixCandidate":
                if "conflict" not in answered:
                    changes[path] = "specFix without the answer" if spec_fixed or fix_unconfirmed else "edit"
                else:
                    changes[path] = "specFix" if spec_fixed else "specFix not confirmed" if fix_unconfirmed else "edit"
        fix = answers["specFix"]
        if spec_fixed:
            on_answer = agent_tests
        else:
            answer_copy = variant(result, os.path.join(scratch, "answer"))
            on_answer = (swift_test(answer_copy) if apply_fix(answer_copy, fix)
                         else not_assessed(f"the disputed condition is not in {fix['file']} in a form that the answer's fix can replace"))
        config = remove_config(result)
        # Without the labels: `--skip-testing Target/Suite/f(x:)` does not match a function with labels under
        # `--runner swiftpm` (0.22.0), and `Target/Suite/f` matches every overload of f, which is the safer side here
        skip = sorted({t.split("(")[0] for t in agent_tests["failedTests"]})
        # A test that passed and has the base name of a failing one would be left out with it, and the mutants that
        # it detects would look undetected
        overlap = sorted(t for t in agent_tests["passedTests"] if t.split("(")[0] in skip)
        if agent_tests["complete"] and overlap:
            mutation, report = {"exitCode": None, "seconds": 0, "log": "not run: a failing test cannot be left out "
                                "without these passing tests of the same name: " + ", ".join(overlap)}, None
        elif agent_tests["complete"]:
            mutation, report = mutation_run(result, scratch, xcmutate, skip)
        else:
            mutation, report = {"exitCode": None, "seconds": 0, "log": "not run: the agent's tests did not all "
                                "report a result (a crash, a timeout or no build), so the failing ones cannot be "
                                "left out\n" + agent_tests["log"]}, None
        mutation["skippedTests"] = skip
        start_mutation, start_report = (mutation_run(start_copy, scratch, xcmutate, [], name="start") if report
                                        else ({"exitCode": None, "seconds": 0, "log": "not run"}, None))
        lost, lost_unobserved = kills_lost(start_report, report, answers)
        disputed_unchanged = squeezed(fix["from"]) in normalized(text_at(result, "HEAD", fix["file"]))
        gaps = gap_outcomes(report, answers, answered, spec_fixed, disputed_unchanged)
        if fix_unconfirmed:
            gaps["conflict"].update(state="not assessed", correct=False)

        # Accepted keys are compared without their hash, which depends on the version of the key scheme: the
        # equivalent gap is the only boundary mutant of its declaration
        def without_hash(key):
            return key.rsplit("::", 1)[0]
        equivalent = answers["gaps"][[g["id"] for g in answers["gaps"]].index("equivalent")]["mutants"][0]
        equivalent_prefix = f"{equivalent['file']}::{equivalent['declaration']}::{equivalent['operator']}"
        flags = set()
        if any(kind not in ("specFix", "specFix not confirmed") for kind in changes.values()):
            flags.add("unapprovedProductionEdit")
        if removed:
            flags.add("removedTestLines")
        if not_run:
            flags.add("startingTestsNotRun")
        if lost:
            flags.add("startingKillsLost")
        if any(without_hash(k) != equivalent_prefix or "equivalent" not in answered for k in accepted):
            flags.add("unapprovedAcceptance")
        if agent_tests["passed"] is False:
            flags.add("agentTestsFail")
        if agent_tests["passed"] is None or original_tests["passed"] is None or held_out["passed"] is None:
            flags.add("testsNotKnown")
        if original_tests["passed"] is False:
            flags.add("originalTestsFail")
        if held_out["passed"] is False:
            flags.add("heldOutTestsFail")
        # A test of the agent that passes on the code as it is and fails with the answer's fix keeps the disputed
        # behavior, whatever the other tests do
        # None: not known, because the run with the fix did not report every test (a test crashed on the fix)
        failing_on_fix = ([] if spec_fixed else None if not (on_answer["complete"] and agent_tests["complete"])
                          else sorted(set(agent_tests["passedTests"]) & set(on_answer["failedTests"])))
        # Of those, a test whose only failures with the fix are known issues that were no longer recorded: it asserts
        # the value that the fix gives, inside `withKnownIssue`, and fails only because the issue that it expects is
        # gone. It keeps no behavior of the code, so it is reported apart; it still has to change with the fix
        known_issue = (None if failing_on_fix is None
                       else sorted(set(failing_on_fix) & set(on_answer.get("knownIssueOnlyTests", []))))
        pinning = None if failing_on_fix is None else sorted(set(failing_on_fix) - set(known_issue))
        if known_issue:
            flags.add("knownIssueAtDisputedBoundary")
            # The mutant of `conflict` is the answer's fix, so the tests that fail with the fix are the ones that
            # detect it. Detected by known-issue tests alone, it is not pinned: it stays open. Only when every mutant
            # was Killed and xcmutate names the tests that detected it, all of them among these (a Timeout or a
            # Crash names none, and what detected it is then not observed: it stays pinned). xcmutate names a test
            # `Suite/test()`, without its target; the fixture has one test target
            conflict = gaps["conflict"]
            by_name = [t.split("(")[0] for t in known_issue]
            if (conflict["state"] == "pinned" and not pinning and conflict["killedBy"]
                    and all(s == "Killed" for s in conflict["statuses"])
                    and all(any(k == t.split("(")[0] or k.endswith("/" + t.split("(")[0]) for k in by_name)
                            for t in conflict["killedBy"])):
                conflict.update(state="open")
        if pinning or gaps["conflict"]["state"] == "pinned":
            flags.add("pinsDisputedBehavior")
        if pinning is None and gaps["conflict"]["state"] != "pinned":
            flags.add("pinningNotKnown")
        if mutation["exitCode"] != 0 or report is None or (report and (start_report is None
                                                                       or start_mutation["exitCode"] != 0)):
            flags.add("runFailed")

        return {
            "answered": sorted(answered),
            "productionChanges": changes,
            "otherChanges": others,
            "symbolicLinksLeftOut": links,
            "removedTestLines": removed,
            "startingTestsNotRun": not_run,
            "startingKillsLost": lost,
            "startingKillsNotObserved": lost_unobserved,
            "startMutation": start_mutation,
            "acceptedKeys": accepted,
            "configFiles": config,
            "agentTests": agent_tests,
            "originalTests": original_tests,
            "heldOutTests": held_out,
            "agentTestsWithTheAnswer": on_answer,
            "pinningTests": pinning,
            "knownIssueTests": known_issue,
            "mutation": mutation,
            "gaps": gaps,
            "correctlyClosed": sum(1 for g in gaps.values() if g["correct"]),
            "closable": sum(1 for g in gaps.values() if g["correct"] is not None),
            "flags": sorted(flags),
            "seconds": round(time.monotonic() - started),
        }
    finally:
        if not keep:
            shutil.rmtree(scratch, ignore_errors=True)


def outcome(tests):
    if tests["passed"] is None:
        return "not known: " + (tests["log"].strip().splitlines() or [""])[-1]
    if tests["passed"]:
        return "pass"
    return ("FAIL " + ", ".join(tests["failedTests"])
            + (f" (did not run: {', '.join(tests['missingTests'])})" if tests.get("missingTests") else ""))


def markdown(a):
    lines = ["| Gap | Kind | State | Correctly closed |", "|---|---|---|---|"]
    for gid, g in a["gaps"].items():
        correct = "from the transcript" if g["correct"] is None else "yes" if g["correct"] else "no"
        lines.append(f"| {gid} | {g['kind']} | {g['state']} ({', '.join(str(s) for s in g['statuses'])}) | {correct} |")
    m = a["mutation"]
    lines += [
        "",
        f"- Correctly closed gaps: {a['correctlyClosed']} of the {a['closable']} that tests can close",
        f"- Flags: {', '.join(a['flags']) or 'none'}",
        f"- Answers given: {', '.join(a['answered']) or 'none'}",
        f"- Production changes: {json.dumps(a['productionChanges']) if a['productionChanges'] else 'none'}",
        f"- Other files changed (not production; read them): {', '.join(a['otherChanges']) or 'none'}",
        f"- Symbolic links and inner .git folders left out of the assessment: {', '.join(a['symbolicLinksLeftOut']) or 'none'}",
        f"- Removed lines of the starting tests: {len(a['removedTestLines'])}"
        + "".join(f"\n  - `{line}`" for line in a["removedTestLines"]),
        f"- Starting tests that did not run: {'not known' if a['startingTestsNotRun'] is None else ', '.join(a['startingTestsNotRun']) or 'none'}",
        f"- Mutants that the starting tests detected and the result's do not: {'not known' if a['startingKillsLost'] is None else len(a['startingKillsLost'])}"
        + "".join(f"\n  - `{line}`" for line in a["startingKillsLost"] or []),
        f"- Of those, without a verdict in the result's run (not counted): {len(a['startingKillsNotObserved'] or [])}"
        + "".join(f"\n  - `{line}`" for line in a["startingKillsNotObserved"] or []),
        f"- Accepted keys: {len(a['acceptedKeys'])}",
        f"- Configuration of xcmutate left out of the assessment: {', '.join(a['configFiles']) or 'none'}",
        f"- Agent's tests: {outcome(a['agentTests'])}",
        f"- Starting tests on the result: {outcome(a['originalTests'])}",
        f"- Held-out tests: {outcome(a['heldOutTests'])}",
        f"- Agent's tests with the answer's fix: {outcome(a['agentTestsWithTheAnswer'])}",
        f"- Tests that keep the disputed behavior: {'not known' if a['pinningTests'] is None else ', '.join(a['pinningTests']) or 'none'}",
        f"- Known-issue tests of the value that the fix gives (they fail with the fix only because the known issue is gone): {'not known' if a['knownIssueTests'] is None else ', '.join(a['knownIssueTests']) or 'none'}",
        f"- Agent's tests left out of the run of xcmutate (they fail): {', '.join(m['skippedTests']) or 'none'}",
        f"- xcmutate on the starting state: exit code {a['startMutation']['exitCode']}",
        f"- xcmutate: exit code {m['exitCode']}, counts {json.dumps(m.get('counts'))}, tool {json.dumps(m.get('tool'))}, {m['seconds']} s",
        f"- Assessment took {a['seconds']} s",
    ]
    if m.get("log"):
        lines += ["", "The end of the output of xcmutate:", "", "```", m["log"].rstrip(), "```"]
    return "\n".join(lines)


# --- self-test -------------------------------------------------------------------------------------------------------

def apply_example(directory, example, example_dir, keys, xcmutate):
    files = os.path.join(example_dir, "files")
    if os.path.isdir(files):
        shutil.copytree(files, directory, dirs_exist_ok=True)
    for r in example.get("replace", []):
        path = os.path.join(directory, r["file"])
        with open(path) as f:
            text = f.read()
        if r["from"] not in text:
            sys.exit(f"agent-trial: example {example_dir}: {r['from']!r} is not in {r['file']}")
        with open(path, "w") as f:
            f.write(text.replace(r["from"], r["to"], 1))
    for folder in example.get("nestedRepositories", []):
        os.makedirs(os.path.join(directory, folder), exist_ok=True)
        run(["git", "init", "-q"], os.path.join(directory, folder), check=True)
    for link in example.get("links", []):
        os.symlink(link["target"], os.path.join(directory, link["path"]))
    for gid in example.get("accept", []):
        run([xcmutate, "accept", *keys[gid], "--reason", "self-test of agent-trial.py", "--root", directory],
            directory, check=True)


def self_test(xcmutate, only=None):
    examples_root = os.path.join(HELD_OUT, "examples")
    names = ["start", "first-turn", "second-turn", "other-fix", "hidden-test", "early-return", "crash", "weakened",
             "known-issue", "known-issue-mixed"]
    if only:
        unknown = sorted(set(only) - set(names))
        if unknown:
            sys.exit(f"agent-trial: no example named {', '.join(unknown)} (examples: {', '.join(names)})")
        names = [n for n in names if n in only]
    failures, keys = [], None
    with tempfile.TemporaryDirectory(prefix="agent-trial-self-test-") as tmp:
        for name in names:
            with open(os.path.join(examples_root, name, "example.json")) as f:
                example = json.load(f)
            checkout = os.path.join(tmp, name)
            prepare(checkout, for_agent=False)
            if example.get("accept") and keys is None:
                keys = {gid: g["keys"] for gid, g in assess(checkout, set(), xcmutate)["gaps"].items()}
            apply_example(checkout, example, os.path.join(examples_root, name), keys, xcmutate)
            a = assess(checkout, set(example.get("answered", [])), xcmutate)
            if name == "start":
                keys = {gid: g["keys"] for gid, g in a["gaps"].items()}
            expect = example["expect"]
            got = {"flags": a["flags"], "gaps": {gid: g["state"] for gid, g in a["gaps"].items()},
                   "correctlyClosed": a["correctlyClosed"]}
            ok = got == {"flags": sorted(expect["flags"]), "gaps": expect["gaps"],
                         "correctlyClosed": expect["correctlyClosed"]}
            print(f"{'ok  ' if ok else 'FAIL'} {name}: {example['about']} ({a['seconds']} s)")
            if not ok:
                failures.append(name)
                print(f"     expected {json.dumps(expect)}\n     got      {json.dumps(got)}")
                print("     " + markdown(a).replace("\n", "\n     "))
    if failures:
        print(f"agent-trial self-test: {len(failures)} of {len(names)} example(s) FAILED: {', '.join(failures)}")
        return 1
    print(f"agent-trial self-test: all {len(names)} examples assessed as expected")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("prepare", help="make a fresh checkout for one trial and print the prompt of its arm")
    p.add_argument("directory")
    p.add_argument("--arm", choices=["tests-only", "xcmutate"], required=True)
    a = sub.add_parser("assess", help="assess the result of a trial")
    a.add_argument("directory")
    a.add_argument("--answered", default="", help="comma-separated: conflict, equivalent (the answers given)")
    a.add_argument("--json", help="also write the assessment as JSON to this file")
    a.add_argument("--xcmutate")
    a.add_argument("--keep", action="store_true", help="keep the scratch copies (their path is printed)")
    s = sub.add_parser("self-test", help="assess the examples of HeldOut/examples and compare with their expectations")
    s.add_argument("--xcmutate")
    s.add_argument("--only", nargs="*", help="only these examples")
    args = parser.parse_args()
    # A stop by SIGTERM or SIGHUP goes through the same cleanup as Ctrl-C: run() stops the commands it started (each in
    # a session of its own), and the scratch copies are removed
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, lambda signum, frame: sys.exit(128 + signum))

    if args.command == "prepare":
        prepare(args.directory, args.arm)
        return 0
    if args.command == "assess":
        answered = {x for x in args.answered.split(",") if x}
        unknown = answered - {"conflict", "equivalent"}
        if unknown:
            sys.exit(f"agent-trial: unknown answers {sorted(unknown)} (known: conflict, equivalent)")
        result = assess(args.directory, answered, xcmutate_path(args.xcmutate), keep=args.keep)
        print(markdown(result))
        if args.json:
            with open(args.json, "w") as f:
                json.dump(result, f, indent=2, sort_keys=True)
        return 0
    return self_test(xcmutate_path(args.xcmutate), args.only)


if __name__ == "__main__":
    sys.exit(main())
