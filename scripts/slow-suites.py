#!/usr/bin/python3
"""Lists the slowest suites of a `swift test` run, from its output, as Markdown.

    scripts/slow-suites.py .build/portable-unit-tests/test.log
    scripts/slow-suites.py --top 5 test.log >> "$GITHUB_STEP_SUMMARY"

It reads the lines of Swift Testing that end a suite (`Suite <name> passed after <s> seconds.`, or `failed`) and the
one that ends the run (`Test run with <n> tests in <m> suites passed after <s> seconds.`), and prints the run's time
(one per process when each test target runs in a process of its own, as with two test targets) and the `--top` suites that took longest (default 10). Suites run side by side, so their times overlap and add up to
more than the run's. XCTest's lines are not read.

The jobs of .github/workflows/ci.yml that run the unit tests write this to their summary, for reading only: a slow
suite fails nothing. Exit status: 0 written (also when the log has no such line: it says so), 2 the log cannot be read.
"""

import argparse
import re
import sys

ANSI = re.compile(r"\x1b\[[0-9;]*m")
SUITE = re.compile(r'Suite (?:"(?P<quoted>[^"]+)"|(?P<plain>\S+)) (?P<result>passed|failed) after (?P<seconds>[0-9.]+) seconds')
RUN = re.compile(r"Test run with (?P<tests>[0-9]+) tests? in (?P<suites>[0-9]+) suites? (?P<result>passed|failed) after "
                 r"(?P<seconds>[0-9.]+) seconds")


def main():
    parser = argparse.ArgumentParser(description="Lists the slowest suites of a swift test run, from its output.")
    parser.add_argument("log", help="the output of swift test")
    parser.add_argument("--top", type=int, default=10, help="how many suites to list (default 10)")
    args = parser.parse_args()
    try:
        with open(args.log, encoding="utf-8", errors="replace") as f:
            lines = [ANSI.sub("", line) for line in f]
    except OSError as error:
        print(f"slow-suites: cannot read {args.log}: {error}", file=sys.stderr)
        sys.exit(2)

    suites, runs = [], []
    for line in lines:
        if m := RUN.search(line):
            runs.append(m)
        elif m := SUITE.search(line):
            suites.append((float(m["seconds"]), m["quoted"] or m["plain"], m["result"]))

    print("#### Slowest test suites")
    print()
    described = [f"{run['tests']} tests in {run['suites']} suites, {run['result']} after {float(run['seconds']):.1f} s"
                 for run in runs]
    if len(described) == 1:
        print(f"The run: {described[0]}. Suites run side by side, so their times overlap.")
    elif described:
        print(f"The runs, one per process: {'; '.join(described)}. Suites run side by side, so their times overlap.")
    else:
        print("The log has no line that ends a Swift Testing run.")
    if not suites:
        print()
        print("No suite ended in the log.")
        return
    print()
    print("| Suite | Seconds | Result |")
    print("|---|---:|---|")
    for seconds, name, result in sorted(suites, key=lambda s: (-s[0], s[1]))[:max(args.top, 0)]:
        print(f"| {name} | {seconds:.1f} | {result} |")


if __name__ == "__main__":
    main()
