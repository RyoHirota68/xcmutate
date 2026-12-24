#!/usr/bin/env python3
"""Checks the input test-only-impact-map of the GitHub Action (action.yml): which production files the two runs of a
comparison of tests only get (action/compare-tests.py), with the real `xcmutate test-scope` of this checkout and a
stand-in for run.sh and for `xcmutate compare`, in seconds. scripts/verify-action-compare.sh runs it first.

A git repository is made from Fixtures/Impact (Price.swift and Cart.swift; PriceTests, CartTests, ReceiptTests and a
helper), with an impact map written by hand in the format of `run --write-impact-map`: PriceTests reached Price.swift,
CartTests Cart.swift, ReceiptTests both. Each case is a pull request of tests only and checks that both runs got the
same production files, never none, and what the scope file and the summary say:

  - a map that can answer: an edit of PriceTests runs Price.swift only, labelled partial
  - the input files with a map: the input files; fail-on-lost with a map: every file, and why
  - no map, an unreadable map, a map of another format version, a dirty map, a map of a commit that only the pull
    request has: every file, and why
  - a production file changed between the map and the merge base: every file, and why; only documents under docs/: the map is used
  - Markdown beside the tests changed between the map and the merge base (a resource a test may read): every file
  - a new suite, a changed helper, a removed test file, a suite removed from a file that stays: every file, and why
  - a changed test file that also declares what other files can use (also a member of a test type, or an extension of
    a test type of another file), or whose suite another file inherits from: every file, and why
  - a map of a run that skipped tests, select-tests: auto: every file, and why
  - a map of a run of changed lines or of single tests, or one that does not say, or one without the settings that
    made its mutants: every file, and why; runs whose settings differ from the map's, or a run of the merge base that
    ran other tests than the map's run: an incomplete comparison, without its lists of keys
  - a test file changed on the base branch after the map's commit (one of a selected suite, of another suite, or a
    helper), or a map of another version of the tool: every file, and why

The real runs, with xcodebuild and a map that a run wrote, are in scripts/verify-action-compare.sh.

    swift build && scripts/verify-action-scope.py      (XCMUTATE_BIN names another binary)
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent
FAILURES = []
PRICE, CART = "Sources/Shop/Price.swift", "Sources/Shop/Cart.swift"

STUB_RUN = r'''#!/bin/bash
# Stand-in for action/run.sh: records the files it was given, writes an empty report
side=after
[[ "$PWD" != "$STUB_REPO" ]] && side=before
printf '%s\n' "${INPUT_FILES:-}" | sed '/^$/d' | sort | tr '\n' ' ' | sed "s/^/$side: /;s/ *$//" >>"$STUB_DIR/runs.log"
echo >>"$STUB_DIR/runs.log"
# What git status says when the run of the checkout starts: the tool records a checkout with changes as dirty
[[ "$side" == after ]] && git status --porcelain >"$STUB_DIR/status.txt"
reports="${INPUT_REPORT_DIRECTORY:-mutation-report}"
mkdir -p "$reports"
printf '{"results": [], "generator": %s, "baseline": {"testCount": %s, "skippedTests": 0}}\n' \
  "${STUB_GENERATOR:-[\"operators default\"]}" "${STUB_TESTS:-6}" >"$reports/mutation.json"
if [[ "${INPUT_PULL_REQUEST_COMMENT:-false}" == true ]]; then echo '## Mutation testing' >"$reports/comment.md"; fi
echo "exit-code=0" >>"$GITHUB_OUTPUT"
exit 0
'''

STUB_XCMUTATE = r'''#!/usr/bin/env python3
import json, os, sys
if sys.argv[1] == "compare":
    print(json.dumps({"entries": [], "counts": {}, "problems": []}))
    sys.exit(0)
os.execv(os.environ["REAL_XCMUTATE"], [os.environ["REAL_XCMUTATE"]] + sys.argv[1:])
'''


def check(name, condition, detail):
    if not condition:
        FAILURES.append(f"{name}: {detail}")
    return condition


class Bench:
    def __init__(self, temp, binary):
        self.temp = temp
        self.repo = temp / "shop"
        shutil.copytree(ROOT / "Fixtures/Impact", self.repo, ignore=shutil.ignore_patterns(".build"))
        self.action = temp / "action"
        self.action.mkdir()
        shutil.copy(ROOT / "action/compare-tests.py", self.action)
        (self.action / "run.sh").write_text(STUB_RUN)
        (self.action / "run.sh").chmod(0o755)
        self.bin = temp / "bin"
        self.bin.mkdir()
        (self.bin / "xcmutate").write_text(STUB_XCMUTATE)
        (self.bin / "xcmutate").chmod(0o755)
        self.binary = binary
        self.version = subprocess.run([str(binary), "--version"], capture_output=True, text=True).stdout.strip()
        self.git("init", "-q", "-b", "main")
        self.git("add", "-A")
        self.git("commit", "-qm", "base")

    def git(self, *args):
        done = subprocess.run(["git", "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", *args],
                              cwd=self.repo, capture_output=True, text=True)
        if done.returncode != 0:
            raise SystemExit(f"git {' '.join(args)} failed: {done.stderr}")
        return done.stdout.strip()

    def write(self, path, text):
        (self.repo / path).parent.mkdir(parents=True, exist_ok=True)
        (self.repo / path).write_text(text)

    def edit(self, path, old, new):
        text = (self.repo / path).read_text()
        assert old in text, (path, old)
        self.write(path, text.replace(old, new))

    def map(self, name, commit, dirty=False, version=1, extra_suites=(), whole_files=True, whole_suites=True,
            generator=("operators default",), skipped=0):
        suites = ["ShopTests/CartTests", "ShopTests/PriceTests", "ShopTests/ReceiptTests", *extra_suites]
        files = {CART: ["ShopTests/CartTests", "ShopTests/ReceiptTests"],
                 PRICE: ["ShopTests/PriceTests", "ShopTests/ReceiptTests", *extra_suites]}
        path = self.temp / name
        data = {"version": version, "tool": self.version, "commit": commit, "dirty": dirty, "suites": sorted(suites),
                "files": files, "wholeFiles": whole_files, "wholeSuites": whole_suites, "testCount": 6, "skippedTests": skipped,
                "generator": list(generator) if generator is not None else None}
        for key in ("wholeFiles", "wholeSuites", "generator"):
            if data[key] is None:   # a map of an earlier version
                del data[key]
        path.write_text(json.dumps(data))
        return path

    def forget_excludes(self):
        """Empties .git/info/exclude, so that each case shows what it adds itself."""
        (self.repo / ".git/info/exclude").write_text("")

    def branch(self, name, start="main"):
        self.git("switch", "-q", "-c", name, start)

    def run(self, name, impact_map=None, files="", fail_on_lost="false", generator=None, tests=None, select=""):
        case = self.temp / "cases" / name
        case.mkdir(parents=True)
        shutil.rmtree(self.repo / "mutation-report", ignore_errors=True)
        env = dict(os.environ, PATH=f"{self.bin}{os.pathsep}{os.environ['PATH']}", REAL_XCMUTATE=str(self.binary),
                   STUB_DIR=str(case), STUB_REPO=str(self.repo.resolve()), GITHUB_EVENT_NAME="pull_request",
                   GITHUB_BASE_REF="main", INPUT_SINCE="main", INPUT_TEST_ONLY_PULL_REQUESTS="compare",
                   INPUT_FAIL_ON_LOST=fail_on_lost, INPUT_TEST_ONLY_IMPACT_MAP=str(impact_map or ""),
                   INPUT_FILES=files, INPUT_PACKAGE=".", INPUT_SELECT_TESTS=select, INPUT_PULL_REQUEST_COMMENT="true",
                   GITHUB_OUTPUT=str(case / "output"), GITHUB_STEP_SUMMARY=str(case / "summary.md"),
                   **({"STUB_GENERATOR": json.dumps(generator)} if generator is not None else {}),
                   **({"STUB_TESTS": str(tests)} if tests is not None else {}))
        (case / "summary.md").write_text("")
        log = subprocess.run([sys.executable, str(self.action / "compare-tests.py")], cwd=self.repo, env=env,
                             capture_output=True, text=True)
        scope_file = self.repo / "mutation-report/comparison-scope.json"
        output = {}
        for line in (case / "output").read_text().splitlines() if (case / "output").is_file() else []:
            key, _, value = line.partition("=")
            output.setdefault(key, []).append(value)
        status = (case / "status.txt").read_text() if (case / "status.txt").is_file() else None
        runs = (case / "runs.log").read_text().splitlines() if (case / "runs.log").is_file() else []
        return {"log": log.stdout + log.stderr, "runs": runs, "output": output, "status": status,
                "scope": json.loads(scope_file.read_text()) if scope_file.is_file() else {},
                "summary": (case / "summary.md").read_text()}


def expect(name, got, files, basis, reasons=(), notes=(), summary=()):
    """Both runs got the same files, which are the expected ones and never none; the checkout had no changes when the
    run of the pull request started; the scope and the output comparison-scope say the rest."""
    files = " ".join(sorted(files))
    ok = check(name, got["runs"] == [f"before: {files}", f"after: {files}"],
               f"the runs got {got['runs']}, not {files} each\n{got['log']}")
    ok &= check(name, files != "", "no files")
    ok &= check(name, got["status"] == "", f"git status of the checkout at the run of the pull request: {got['status']!r}")
    scope = got["scope"]
    value = {"files": "files", "impact-map": "partial" if scope.get("partial") else "full"}.get(basis, "full")
    ok &= check(name, got["output"].get("comparison-scope") == [value],
                f"comparison-scope {got['output'].get('comparison-scope')}, not [{value!r}]")
    ok &= check(name, scope.get("basis") == basis, f"basis {scope.get('basis')!r}, not {basis!r}\n{got['log']}")
    text = json.dumps(scope)
    for reason in reasons:
        ok &= check(name, any(reason in item for item in scope.get("fallbackReasons", [])),
                    f"no fallback reason with {reason!r}: {scope.get('fallbackReasons')}")
    if not reasons:
        ok &= check(name, not scope.get("fallbackReasons"), f"fallback reasons {scope.get('fallbackReasons')}")
    for note in notes:
        ok &= check(name, note in text, f"the scope does not say {note!r}: {text}")
    for line in summary:
        ok &= check(name, line in got["summary"], f"the job summary lacks {line!r}:\n{got['summary']}")
    if ok:
        print(f"  ok: {name}: {basis}, {files}")


def main():
    binary = Path(os.environ.get("XCMUTATE_BIN") or ROOT / ".build/debug/xcmutate")
    if not os.access(binary, os.X_OK):
        print(f"no xcmutate at {binary}: run swift build first, or name one with XCMUTATE_BIN")
        return 2
    with tempfile.TemporaryDirectory() as temp:
        bench = Bench(Path(temp).resolve(), binary)
        base = bench.git("rev-parse", "HEAD")
        good = bench.map("map.json", base)
        assertion = ("XCTAssertEqual(Price.discounted(50), 50) }",
                     "XCTAssertEqual(Price.discounted(50), 50); XCTAssertEqual(Price.discounted(100), 100) }")

        bench.branch("price")
        bench.edit("Tests/ShopTests/PriceTests.swift", *assertion)
        bench.git("commit", "-qam", "Test the discount at 100")
        expect("an edit of PriceTests with a map", bench.run("narrowed", good), [PRICE], "impact-map",
               notes=['"partial": true', '"selected": 1', '"total": 2', base],
               summary=["Production files: 1 of 2, chosen by the impact map", "**Partial comparison**"])
        expect("no map", bench.run("no-map"), [PRICE, CART], "full",
               summary=["Production files: all 2 that a run of whole files would mutate."])
        got = bench.run("files", good, files=CART + "\n")
        expect("the input files and a map", got, [CART], "files",
               notes=["the input files take precedence over test-only-impact-map"])
        expect("fail-on-lost and a map", bench.run("fail-on-lost", good, fail_on_lost="true"), [PRICE, CART], "full",
               notes=["fail-on-lost needs the full scope"])
        garbage = bench.temp / "garbage.json"
        garbage.write_text("not a map")
        expect("an unreadable map", bench.run("garbage", garbage), [PRICE, CART], "full", reasons=["could not be read"])
        expect("a missing map", bench.run("missing", bench.temp / "missing.json"), [PRICE, CART], "full",
               reasons=["could not be read"])
        expect("a map of another format", bench.run("version", bench.map("v2.json", base, version=2)), [PRICE, CART],
               "full", reasons=["format version 2"])
        expect("a dirty map", bench.run("dirty", bench.map("dirty.json", base, dirty=True)), [PRICE, CART], "full",
               reasons=["uncommitted changes"])
        expect("a map of a run of changed lines", bench.run("lines", bench.map("lines.json", base, whole_files=False)),
               [PRICE, CART], "full", reasons=["does not say that its run mutated every line"])
        expect("a map that does not say", bench.run("older", bench.map("older.json", base, whole_files=None)),
               [PRICE, CART], "full", reasons=["does not say that its run mutated every line"])
        expect("a map of a run of single tests", bench.run("tests", bench.map("tests.json", base, whole_suites=False)),
               [PRICE, CART], "full", reasons=["ran every test of its suites"])
        expect("a map without its settings", bench.run("settings", bench.map("settings.json", base, generator=None)),
               [PRICE, CART], "full", reasons=["which settings made its mutants"])
        expect("a map of a run that skipped tests", bench.run("skipped", bench.map("skipped.json", base, skipped=1)),
               [PRICE, CART], "full", reasons=["ran every test of its suites"])
        expect("select-tests: auto", bench.run("auto", good, select="auto"), [PRICE, CART], "full",
               reasons=["select-tests: auto: a selection that chooses"])
        expect("select-tests: reach", bench.run("reach", good, select="reach"), [PRICE], "impact-map")
        pull_request = bench.git("rev-parse", "--abbrev-ref", "HEAD")
        bench.git("switch", "-q", "main")
        bench.write("xcmutate.yml", "run:\n  selectTests: auto\n")
        bench.git("add", "xcmutate.yml")
        bench.git("commit", "-qm", "Select tests in the config")
        configured = bench.map("config.json", bench.git("rev-parse", "HEAD"))
        bench.branch("config")
        bench.edit("Tests/ShopTests/PriceTests.swift", *assertion)
        bench.git("commit", "-qam", "Test the discount at 100")
        expect("a config file that selects the tests", bench.run("config", configured), [PRICE, CART], "full",
               reasons=["xcmutate.yml sets the selection of tests"])
        bench.git("switch", "-q", "main")
        bench.git("rm", "-q", "xcmutate.yml")
        bench.git("commit", "-qm", "No config")
        bench.git("switch", "-q", pull_request)
        other_tool = bench.map("tool.json", base)
        other_tool.write_text(other_tool.read_text().replace(f'"tool": "{bench.version}"', '"tool": "0.0.1"'))
        expect("a map of another version", bench.run("tool", other_tool), [PRICE, CART], "full",
               reasons=["written by xcmutate 0.0.1"])
        # Runs whose mutants come from other settings than the map's: the narrowed comparison is not one
        got = bench.run("other-settings", good, generator=["operators default,boundary"])
        expect("runs with other settings than the map's", got, [PRICE], "impact-map")
        name = "runs with other settings than the map's"
        if check(name, got["output"].get("comparison-status") == ["incomplete"]
                 and "other settings than the run of the impact map" in got["output"].get("comparison-reason", [""])[0],
                 f"{got['output']}"):
            print(f"  ok: {name}: incomplete")
        check(name, "Detected" not in got["summary"] and "No comparison is shown: the runs made their mutants with other"
              in got["summary"] and "Partial comparison" in got["summary"], f"the job summary:\n{got['summary']}")
        got = bench.run("other-tests", good, tests=7)
        name = "a run of the merge base with other tests than the map's"
        if check(name, got["output"].get("comparison-status") == ["incomplete"]
                 and "ran 7 tests (0 skipped), the run of the impact map 6" in got["output"].get("comparison-reason", [""])[0]
                 and "Detected" not in got["summary"], f"{got['output']}\n{got['summary']}"):
            print(f"  ok: {name}: incomplete")
        head = bench.git("rev-parse", "HEAD")
        expect("a map of a commit of the pull request", bench.run("pr-commit", bench.map("head.json", head)),
               [PRICE, CART], "full", reasons=["is not an ancestor of the merge base"])
        relative = os.path.relpath(good, bench.repo)
        expect("a map by a path relative to the checkout", bench.run("relative", relative), [PRICE], "impact-map")
        # A map that the workflow downloaded into the checkout: not a change of the pull request
        inside = "impact/impact map.json"
        (bench.repo / "impact").mkdir()
        shutil.copy(good, bench.repo / inside)
        bench.forget_excludes()
        expect("a map inside the checkout", bench.run("inside", inside), [PRICE], "impact-map")
        bench.forget_excludes()
        expect("a map inside the checkout with the input files", bench.run("inside-files", inside, files=CART + "\n"),
               [CART], "files")
        # The usual run of a pull request that changes production code too, and run.sh on a push: no comparison,
        # and the map is still no change of the checkout
        bench.branch("mixed")
        bench.edit(PRICE, "total - 10", "total - 10 + 0")
        bench.git("commit", "-qam", "Change production code too")
        bench.forget_excludes()
        got = bench.run("inside-plain", inside)
        name = "a map inside the checkout, one usual run"
        if check(name, len(got["runs"]) == 1 and got["status"] == ""
                 and got["output"].get("comparison-status") == ["not-applicable"]
                 and got["output"].get("comparison-scope") == [""], f"{got['runs']} {got['status']!r} {got['output']}"):
            print(f"  ok: {name}: not-applicable, git status clean")
        bench.forget_excludes()
        with tempfile.TemporaryDirectory() as out:
            subprocess.run(["bash", str(ROOT / "action/run.sh")], cwd=bench.repo, capture_output=True, text=True,
                           env=dict(os.environ, GITHUB_EVENT_NAME="push", GITHUB_OUTPUT=str(Path(out) / "output"),
                                    INPUT_TEST_ONLY_PULL_REQUESTS="compare", INPUT_TEST_ONLY_IMPACT_MAP=inside,
                                    INPUT_PACKAGE=".", INPUT_SCHEME="", INPUT_PROJECT="", INPUT_WORKSPACE=""))
        status = bench.git("status", "--porcelain")
        name = "a map inside the checkout, run.sh on a push"
        if check(name, status == "", f"git status after run.sh: {status!r}"):
            print(f"  ok: {name}: git status clean")
        bench.git("switch", "-q", "price")
        shutil.rmtree(bench.repo / "impact")

        # A production file that changed after the map's commit and before the merge base: in the scope
        bench.git("switch", "-q", "main")
        bench.edit(CART, "{ items.count }", "{ items.reduce(0) { n, _ in n + 1 } }")
        bench.git("commit", "-qam", "Count the items")
        bench.branch("price-later")
        bench.edit("Tests/ShopTests/PriceTests.swift", *assertion)
        bench.git("commit", "-qam", "Test the discount at 100")
        got = bench.run("changed-since-map", good)
        expect("a production file changed since the map", got, [PRICE, CART], "full",
               reasons=["files changed on the base branch after the map's commit (Sources/Shop/Cart.swift)"])
        # Only documents changed since the map: it still answers
        bench.git("switch", "-q", "main")
        bench.write("docs/notes.md", "Notes\n")
        bench.git("add", "docs/notes.md")
        bench.git("commit", "-qm", "Notes")
        docs_map = bench.map("docs.json", bench.git("rev-parse", "HEAD~1"))
        bench.branch("price-docs")
        bench.edit("Tests/ShopTests/PriceTests.swift", *assertion)
        bench.git("commit", "-qam", "Test the discount at 100")
        expect("only documents changed since the map", bench.run("docs-since-map", docs_map), [PRICE], "impact-map")
        # Markdown beside the tests changed since the map: it may be a resource that a test reads
        bench.git("switch", "-q", "main")
        bench.write("Tests/ShopTests/expected.md", "Expected\n")
        bench.git("add", "Tests/ShopTests/expected.md")
        bench.git("commit", "-qm", "A fixture")
        resource_map = bench.map("resource.json", bench.git("rev-parse", "HEAD~1"))
        bench.branch("price-resource")
        bench.edit("Tests/ShopTests/PriceTests.swift", *assertion)
        bench.git("commit", "-qam", "Test the discount at 100")
        expect("Markdown beside the tests changed since the map", bench.run("resource-since-map", resource_map),
               [PRICE, CART], "full", reasons=["(Tests/ShopTests/expected.md)"])
        good = bench.map("current.json", bench.git("rev-parse", "main"))   # a map of main as it is now

        bench.branch("new-suite", "main")
        bench.write("Tests/ShopTests/BulkTests.swift",
                    "import XCTest\n@testable import Shop\n\nfinal class BulkTests: XCTestCase {\n"
                    "    func testBulk() { XCTAssertEqual(Price.discounted(200), 190) }\n}\n")
        bench.git("add", "Tests/ShopTests/BulkTests.swift")
        bench.git("commit", "-qm", "A new suite")
        expect("a new suite", bench.run("new-suite", good), [PRICE, CART], "full", reasons=["BulkTests is not in the map"])

        bench.branch("helper", "main")
        bench.edit("Tests/ShopTests/Helpers.swift", "[1, 2, 3]", "[1, 2, 3, 4]")
        bench.git("commit", "-qam", "A longer sample")
        expect("a changed helper", bench.run("helper", good), [PRICE, CART], "full", reasons=["declares no tests"])

        bench.branch("removed-file", "main")
        bench.git("rm", "-q", "Tests/ShopTests/CartTests.swift")
        bench.edit("Tests/ShopTests/PriceTests.swift", *assertion)
        bench.git("commit", "-qam", "Drop CartTests")
        expect("a removed test file", bench.run("removed-file", good), [PRICE, CART], "full",
               reasons=["CartTests.swift was removed or renamed"])

        bench.branch("renamed-file", "main")
        bench.git("mv", "Tests/ShopTests/PriceTests.swift", "Tests/ShopTests/PricingTests.swift")
        bench.git("commit", "-qam", "Rename the file of PriceTests")
        expect("a renamed test file", bench.run("renamed-file", good), [PRICE, CART], "full",
               reasons=["PriceTests.swift was removed or renamed"])

        # A suite removed from a file that stays: the merge base's file declared DiscountTests too, which the map knows
        bench.git("switch", "-q", "main")
        bench.edit("Tests/ShopTests/PriceTests.swift", "final class PriceTests",
                   "final class DiscountTests: XCTestCase {\n    func testCap() { XCTAssertEqual(Price.discounted(1000), 990) }\n}\n\n"
                   "final class PriceTests")
        bench.git("commit", "-qam", "Add DiscountTests")
        with_discount = bench.map("discount.json", bench.git("rev-parse", "HEAD"), extra_suites=["ShopTests/DiscountTests"])
        bench.branch("drop-suite")
        bench.edit("Tests/ShopTests/PriceTests.swift", *assertion)
        bench.git("commit", "-qam", "Test the discount at 100")
        expect("an edit that keeps every suite", bench.run("keep-suite", with_discount), [PRICE], "impact-map")
        text = (bench.repo / "Tests/ShopTests/PriceTests.swift").read_text()
        start = text.index("final class DiscountTests")
        bench.write("Tests/ShopTests/PriceTests.swift", text[:start] + text[text.index("final class PriceTests"):])
        bench.git("commit", "-qam", "Drop DiscountTests")
        expect("a suite removed from a file that stays", bench.run("drop-suite", with_discount), [PRICE, CART], "full",
               reasons=["no longer declares DiscountTests"])

        # A changed test file that offers other files something, or a suite that another file may inherit from
        bench.git("switch", "-q", "main")
        current = bench.map("shared.json", bench.git("rev-parse", "HEAD"), extra_suites=["ShopTests/DiscountTests"])
        bench.branch("shared")
        bench.edit("Tests/ShopTests/PriceTests.swift", *assertion)
        bench.write("Tests/ShopTests/PriceTests.swift", (bench.repo / "Tests/ShopTests/PriceTests.swift").read_text()
                    + "\nextension Cart { static var sample: Cart { Cart(items: [1, 2, 3]) } }\n")
        bench.git("commit", "-qam", "Test the discount at 100, with a sample cart")
        expect("a changed test file with a helper for other files", bench.run("shared", current), [PRICE, CART], "full",
               reasons=["also declares what other files can use (extension Cart)"])
        bench.git("switch", "-q", "main")
        bench.branch("member")
        bench.edit("Tests/ShopTests/PriceTests.swift", "final class PriceTests: XCTestCase {",
                   "final class PriceTests: XCTestCase {\n    static func fixture() -> [Int] { [1, 2, 3] }")
        bench.git("commit", "-qam", "A fixture in PriceTests")
        expect("a changed test file with a member for other files", bench.run("member", current), [PRICE, CART], "full",
               reasons=["also declares what other files can use (PriceTests.fixture)"])
        bench.git("switch", "-q", "main")
        bench.edit("Tests/ShopTests/PriceTests.swift", "final class PriceTests", "class PriceTests")
        bench.git("commit", "-qam", "PriceTests without final")
        open_map = bench.map("open.json", bench.git("rev-parse", "HEAD"), extra_suites=["ShopTests/DiscountTests"])
        bench.branch("open-class")
        bench.edit("Tests/ShopTests/PriceTests.swift", *assertion)
        bench.git("commit", "-qam", "Test the discount at 100")
        expect("a suite without final that no file inherits from", bench.run("open-class", open_map), [PRICE], "impact-map")
        bench.git("switch", "-q", "main")
        bench.write("Tests/ShopTests/MorePriceTests.swift",
                    "import XCTest\n@testable import Shop\n\nfinal class MorePriceTests: PriceTests {}\n")
        bench.git("add", "Tests/ShopTests/MorePriceTests.swift")
        bench.git("commit", "-qm", "Inherit the tests of PriceTests")
        sub_map = bench.map("subclass.json", bench.git("rev-parse", "HEAD"),
                            extra_suites=["ShopTests/DiscountTests", "ShopTests/MorePriceTests"])
        bench.branch("subclassed")
        bench.edit("Tests/ShopTests/PriceTests.swift", *assertion)
        bench.git("commit", "-qam", "Test the discount at 100")
        expect("a suite that another file inherits from", bench.run("subclassed", sub_map), [PRICE, CART], "full",
               reasons=["Tests/ShopTests/MorePriceTests.swift may inherit from"])

        # Test files that changed on the base branch after the map was made, before the merge base
        def after_the_map(name, path, old, new, files, basis, reasons=()):
            bench.git("switch", "-q", "main")
            current = bench.map(f"{name}.json", bench.git("rev-parse", "HEAD"), extra_suites=["ShopTests/DiscountTests"])
            bench.edit(path, old, new)
            bench.git("commit", "-qam", f"Change {path} on main")
            bench.branch(name)
            bench.edit("Tests/ShopTests/PriceTests.swift", "XCTAssertEqual(Price.discounted(50), 50) }",
                       "XCTAssertEqual(Price.discounted(50), 50); XCTAssertEqual(Price.discounted(51), 51) }")
            bench.git("commit", "-qam", "Test the discount at 51")
            expect(f"{path} changed after the map", bench.run(name, current), files, basis, reasons=reasons)
        after_the_map("stale-own", "Tests/ShopTests/PriceTests.swift", "func testTotal()",
                      "func testCount() { XCTAssertEqual(Cart(items: [1]).count, 1) }\n    func testTotal()",
                      [PRICE, CART], "full", reasons=["(Tests/ShopTests/PriceTests.swift): the map recorded"])
        after_the_map("stale-other", "Tests/ShopTests/CartTests.swift", "func testCount()",
                      "func testMore() { XCTAssertEqual(Cart(items: [1, 2, 3]).count, 3) }\n    func testCount()",
                      [PRICE, CART], "full", reasons=["(Tests/ShopTests/CartTests.swift): the map recorded"])
        after_the_map("stale-helper", "Tests/ShopTests/Helpers.swift", "[1, 2, 3]", "[1, 2, 3, 5]",
                      [PRICE, CART], "full", reasons=["(Tests/ShopTests/Helpers.swift): the map recorded"])

    if FAILURES:
        print("\n".join(f"FAIL: {failure}" for failure in FAILURES))
        return 1
    print("all checks of test-only-impact-map passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
