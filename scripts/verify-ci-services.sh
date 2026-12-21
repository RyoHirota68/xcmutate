#!/bin/bash
# Runs the examples for Xcode Cloud, Bitrise and GitLab CI (examples/ci-services/, examples/ci.sh) on this Mac, with the
# environment that each service gives them, against the iOS app of xcmutate-action-test (App/). It checks the shell
# of the examples: the base of the change request from a shallow clone, the run, the exit code, where the reports go
# and the requests that post and then edit the comment (sent to a fake API on 127.0.0.1). It cannot check what only
# the services do: their YAML schemas, the clone they make, the steps of Bitrise's step library, the runners.
#
#   scripts/verify-ci-services.sh <SIMULATOR-UDID> <checkout of xcmutate-action-test>
#
# The caller prepares the simulator (boot it first). Everything goes to .build/ci-services-check/. The tool is built
# from this checkout and put on the PATH, except for the GitLab job, which installs the release in XCMUTATE_VERSION
# from GitHub as the example does (set XCMUTATE_VERSION=local to use the built tool there too, which also checks the
# codequality report when the release has no such format).
set -uo pipefail
[ $# -eq 2 ] || { echo "usage: $0 <SIMULATOR-UDID> <checkout of xcmutate-action-test>"; exit 64; }
UDID="$1"
APP_SOURCE="$(cd "$2/App" && pwd)" || exit 64
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/.build/ci-services-check"
rm -rf "$OUT"
mkdir -p "$OUT"
failures=0
check() { local name="$1"; shift; if "$@"; then echo "ok: $name"; else echo "FAILED: $name"; failures=$((failures + 1)); fi; }

(cd "$ROOT" && swift build --product xcmutate >/dev/null) || { echo "swift build failed"; exit 1; }
mkdir -p "$OUT/bin"
cp "$ROOT/.build/debug/xcmutate" "$OUT/bin/xcmutate"
TOOL_PATH="$OUT/bin:$PATH"
yaml_json() { /usr/bin/ruby -ryaml -rjson -e 'puts JSON.generate(YAML.safe_load(File.read(ARGV[0])))' "$1"; }

# A repository with a change request: main holds the app, the branch `feature` adds a property that no test checks
git init -q --bare "$OUT/origin.git"
git -C "$OUT/origin.git" symbolic-ref HEAD refs/heads/main
SEED="$OUT/seed"
mkdir -p "$SEED/ci"
cp -R "$APP_SOURCE"/. "$SEED"/
cp "$ROOT/examples/ci.sh" "$SEED/ci/xcmutate.sh"
cp "$ROOT/examples/ci-services/post-comment.py" "$SEED/ci/post-comment.py"
mkdir -p "$SEED/ci_scripts"
cp "$ROOT/examples/ci-services/xcode-cloud/ci_post_xcodebuild.sh" "$SEED/ci_scripts/"
cp "$ROOT/examples/ci.sh" "$SEED/ci_scripts/ci.sh"
cp "$ROOT/examples/ci-services/post-comment.py" "$SEED/ci_scripts/"
printf '.build/\nmutation-report/\n' > "$SEED/.gitignore"
gitc() { git -C "$SEED" -c user.name=check -c user.email=check@example.invalid "$@"; }
gitc init -q -b main && gitc add -A && gitc commit -qm base
for i in 1 2 3; do echo "// history $i" >> "$SEED/App/AppMain.swift"; gitc commit -qam "history $i"; done
gitc remote add origin "$OUT/origin.git" && gitc push -q origin main
BASE_SHA="$(gitc rev-parse HEAD)"
gitc checkout -qb feature
perl -0pi -e 's/(    var summary: String \{)/    var isLarge: Bool {\n        prices.count > 3\n    }\n\n$1/' "$SEED/App/Cart.swift"
gitc commit -qam "Add isLarge" && gitc push -q origin feature
# main moves on after the branch: the merge base is not the tip of main
gitc checkout -q main && echo "// later on main" >> "$SEED/App/AppMain.swift" && gitc commit -qam "later" && gitc push -q origin main
TARGET_SHA="$(gitc rev-parse main)"

# The fake API: GitHub's issue comments and GitLab's merge request notes, kept in memory; every request is logged
PORT_FILE="$OUT/api.port"
/usr/bin/python3 -I - "$OUT/api.jsonl" "$PORT_FILE" <<'PY' &
import json, sys, re
from http.server import BaseHTTPRequestHandler, HTTPServer
log, port_file = sys.argv[1], sys.argv[2]
store = {}
class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def handle_any(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(length) or b"null") if length else None
        path = self.path.split("?")[0]
        with open(log, "a") as f:
            f.write(json.dumps({"method": self.command, "path": path, "auth": self.headers.get("Authorization") or self.headers.get("PRIVATE-TOKEN"), "body": body}) + "\n")
        m = re.match(r"^(/repos/[^/]+/[^/]+/issues/\d+/comments|/api/v4/projects/\d+/merge_requests/\d+/notes)$", path)
        e = re.match(r"^(?:/repos/[^/]+/[^/]+/issues/comments/(\d+)|/api/v4/projects/\d+/merge_requests/\d+/notes/(\d+))$", path)
        status, result = 404, {"message": "not found"}
        if "/projects/999/" in path:  # a project that the token may not see
            pass
        elif m and self.command == "GET":
            status, result = 200, store.get(m.group(1), [])
        elif m and self.command == "POST":
            item = {"id": 100 + sum(len(v) for v in store.values()), "body": body["body"]}
            store.setdefault(m.group(1), []).append(item)
            status, result = 201, item
        elif e and self.command in ("PATCH", "PUT"):
            ident = int(e.group(1) or e.group(2))
            for items in store.values():
                for item in items:
                    if item["id"] == ident:
                        item["body"] = body["body"]
                        status, result = 200, item
        data = json.dumps(result).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    do_GET = do_POST = do_PATCH = do_PUT = handle_any
server = HTTPServer(("127.0.0.1", 0), Handler)
open(port_file, "w").write(str(server.server_address[1]))
server.serve_forever()
PY
API_PID=$!
trap 'kill $API_PID 2>/dev/null' EXIT
for _ in $(seq 50); do [ -s "$PORT_FILE" ] && break; sleep 0.1; done
API="http://127.0.0.1:$(cat "$PORT_FILE")"
requests() { /usr/bin/python3 -I -c "import json,sys; print(' '.join(r['method']+' '+r['path'] for r in map(json.loads, open(sys.argv[1])) if sys.argv[2] in r['path']))" "$OUT/api.jsonl" "$1"; }

# A shallow clone of the branch, as the services make by default
clone() { git clone -q --depth 1 --branch feature "file://$OUT/origin.git" "$1"; }

# --- GitLab CI: the job's script and after_script, with the variables of the job and of a merge request pipeline
GL="$OUT/gitlab"
clone "$GL"
yaml_json "$ROOT/examples/ci-services/gitlab-ci.yml" > "$OUT/gitlab.json"
check "gitlab-ci.yml: one job, only in merge request pipelines, keeps the reports when it fails" /usr/bin/python3 -I -c "
import json,sys; j=json.load(open(sys.argv[1]))['mutation-testing']
sys.exit(0 if j['rules'][0]['if']=='\$CI_PIPELINE_SOURCE == \"merge_request_event\"' and j['artifacts']['when']=='always' and j['artifacts']['paths']==['mutation-report/'] and j['allow_failure']['exit_codes']==[7] else 1)" "$OUT/gitlab.json"
gl_job() {  # <script|after_script>
  /usr/bin/python3 -I -c "import json,sys; print('\n'.join(json.load(open(sys.argv[1]))['mutation-testing'][sys.argv[2]]))" "$OUT/gitlab.json" "$1" > "$OUT/gitlab-$1.sh"
  local version path="$TOOL_PATH"
  version="$(/usr/bin/python3 -I -c "import json,sys; print(json.load(open(sys.argv[1]))['mutation-testing']['variables']['XCMUTATE_VERSION'])" "$OUT/gitlab.json")"
  if [ "${XCMUTATE_VERSION:-}" != local ]; then path="$PATH"; fi
  (cd "$GL" && env -i HOME="$HOME" PATH="$path" TMPDIR="$OUT/tmp-gitlab/" \
     XCMUTATE_VERSION="$version" SCHEME=App PROJECT=App.xcodeproj UDID="$UDID" TIME_LIMIT=20m \
     CI=true GITLAB_CI=true CI_PIPELINE_SOURCE=merge_request_event CI_PROJECT_DIR="$GL" \
     CI_MERGE_REQUEST_TARGET_BRANCH_NAME=main CI_MERGE_REQUEST_IID=7 CI_PROJECT_ID=42 \
     CI_API_V4_URL="$API/api/v4" CI_JOB_URL="https://gitlab.example/jobs/1" COMMENT_TOKEN=gitlab-token \
     bash -e "$OUT/gitlab-$1.sh")
}
mkdir -p "$OUT/tmp-gitlab"
gl_job script > "$OUT/gitlab-script.log" 2>&1
status=$?
echo "gitlab: script exit $status"
check "GitLab: an undetected mutant on the changed line fails the gate (exit 3)" [ "$status" -eq 3 ]
check "GitLab: the shallow clone was deepened to the merge base" grep -q "fetching the whole history" "$OUT/gitlab-script.log"
check "GitLab: the run took the lines changed since the merge base, not main's later change" /usr/bin/python3 -I -c "
import json,sys; r=json.load(open(sys.argv[1])); files={x['mutant']['file'] for x in r['results']}
sys.exit(0 if r['scope']=='diff' and files=={'App/Cart.swift'} and all(x['status'] in ('Survived','NotReached') for x in r['results']) else 1)" "$GL/mutation-report/mutation.json"
check "GitLab: the artifacts are in mutation-report/" bash -c "ls '$GL/mutation-report' | sort | tr '\n' ' ' | grep -q 'mutation-comment.md mutation.html mutation.json mutation.md'"
if [ -e "$GL/mutation-report/mutation-codequality.json" ] || [ "${XCMUTATE_VERSION:-}" = local ]; then
check "GitLab: the Code Quality report that the job hands to GitLab has one finding per undetected mutant, with GitLab's fields" /usr/bin/python3 -I -c "
import json,sys
findings=json.load(open(sys.argv[1])); r=json.load(open(sys.argv[2])); job=open(sys.argv[3]).read()
undetected=[x for x in r['results'] if x['status'] in ('Survived','NotReached')]
ok=isinstance(findings,list) and len(findings)==len(undetected)>0 and len({f['fingerprint'] for f in findings})==len(findings)
ok=ok and all(set(f)=={'description','check_name','fingerprint','severity','location'} and f['location']['path']=='App/Cart.swift' and isinstance(f['location']['lines']['begin'],int) and f['severity'] in ('major','minor') for f in findings)
sys.exit(0 if ok and 'codequality: mutation-report/mutation-codequality.json' in job else 1)" "$GL/mutation-report/mutation-codequality.json" "$GL/mutation-report/mutation.json" "$ROOT/examples/ci-services/gitlab-ci.yml"
else
  # A release before the format: ci.sh leaves the report out rather than stop (XCMUTATE_VERSION=local checks the report)
  echo "GitLab: the release of the example has no codequality report; ci.sh left it out (XCMUTATE_VERSION=local checks it)"
fi
gl_job after_script > "$OUT/gitlab-after.log" 2>&1
gl_job after_script >> "$OUT/gitlab-after.log" 2>&1
check "GitLab: the note is posted, then edited (not posted twice)" [ "$(requests /api/v4/)" = "GET /api/v4/projects/42/merge_requests/7/notes POST /api/v4/projects/42/merge_requests/7/notes GET /api/v4/projects/42/merge_requests/7/notes PUT /api/v4/projects/42/merge_requests/7/notes/100" ]
check "GitLab: with PRIVATE-TOKEN, and the link to the job" /usr/bin/python3 -I -c "
import json,sys; rs=[json.loads(l) for l in open(sys.argv[1]) if '/api/v4/' in l]
sys.exit(0 if all(r['auth']=='gitlab-token' for r in rs) and rs[1]['body']['body'].startswith('<!-- xcmutate: pull request comment -->') and 'https://gitlab.example/jobs/1' in rs[1]['body']['body'] else 1)" "$OUT/api.jsonl"

# --- Bitrise: the steps of the workflow in order; a failed step skips the next ones unless they are always run
BR="$OUT/bitrise"
clone "$BR"
yaml_json "$ROOT/examples/ci-services/bitrise.yml" > "$OUT/bitrise.json"
mkdir -p "$OUT/bitrise-deploy"
/usr/bin/python3 -I - "$OUT/bitrise.json" "$OUT/bitrise-steps" <<'PY'
import json, os, sys
workflow = json.load(open(sys.argv[1]))["workflows"]["mutation-testing"]
os.makedirs(sys.argv[2], exist_ok=True)
with open(os.path.join(sys.argv[2], "envs"), "w") as f:
    for env in workflow["envs"]:
        for key, value in env.items():
            f.write(f"{key}={value}\n")
for index, step in enumerate(workflow["steps"]):
    (name, body), = step.items()
    body = body or {}
    inputs = {k: v for item in body.get("inputs", []) for k, v in item.items()}
    always = body.get("is_always_run", name.startswith("deploy-to-bitrise-io"))  # the deploy step is always run by default
    with open(os.path.join(sys.argv[2], f"{index}-{name.split('@')[0]}"), "w") as f:
        json.dump({"name": name, "always": always, "content": inputs.get("content"), "deploy_path": inputs.get("deploy_path")}, f)
PY
build_failed=0
deploy_path=""
for step in $(ls "$OUT/bitrise-steps" | grep -v envs | sort -n); do
  json="$OUT/bitrise-steps/$step"
  always="$(/usr/bin/python3 -I -c "import json,sys; print(json.load(open(sys.argv[1]))['always'])" "$json")"
  if [ "$build_failed" -ne 0 ] && [ "$always" != True ]; then echo "bitrise: $step skipped"; continue; fi
  case "$step" in
    *-git-clone) continue ;;  # the clone above
    *-deploy-to-bitrise-io)
      deploy_path="$(/usr/bin/python3 -I -c "import json,sys; print(json.load(open(sys.argv[1]))['deploy_path'])" "$json")"
      continue ;;
  esac
  /usr/bin/python3 -I -c "import json,sys; print(json.load(open(sys.argv[1]))['content'])" "$json" > "$OUT/bitrise-$step.sh"
  (cd "$BR" && env -i HOME="$HOME" PATH="$TOOL_PATH" $(cat "$OUT/bitrise-steps/envs" | grep -v '^DEVICE=\|^WORKSPACE=\|^SCHEME=') \
     SCHEME=App PROJECT=App.xcodeproj UDID="$UDID" TIME_LIMIT=20m \
     CI=true PR=true BITRISE_SOURCE_DIR="$BR" BITRISE_DEPLOY_DIR="$OUT/bitrise-deploy" BITRISEIO_GIT_BRANCH_DEST=main \
     BITRISE_PULL_REQUEST=5 GIT_REPOSITORY_URL=https://github.com/example/app.git BITRISE_BUILD_URL=https://app.bitrise.example/build/1 \
     GITHUB_API_URL="$API" COMMENT_TOKEN=bitrise-token bash "$OUT/bitrise-$step.sh") > "$OUT/bitrise-$step.log" 2>&1
  status=$?
  echo "bitrise: $step exit $status"
  [ "$status" -ne 0 ] && [ "$build_failed" -eq 0 ] && build_failed=$status
done
check "Bitrise: the gate fails the build (exit 3), and the comment and deploy steps still run" [ "$build_failed" -eq 3 ]
check "Bitrise: the deploy step uploads mutation-report/ of the deploy directory" bash -c "[ '$deploy_path' = '\$BITRISE_DEPLOY_DIR/mutation-report' ] && [ -f '$OUT/bitrise-deploy/mutation-report/mutation.html' ]"
check "Bitrise: the comment goes to the pull request of the repository's URL" [ "$(requests /repos/)" = "GET /repos/example/app/issues/5/comments POST /repos/example/app/issues/5/comments" ]

# --- Xcode Cloud: ci_post_xcodebuild.sh after each xcodebuild action of a test action of a pull request build
XC="$OUT/xcode-cloud"
clone "$XC/repository"
xc_env() {
  env -i HOME="$HOME" PATH="$TOOL_PATH" CI=TRUE CI_XCODE_CLOUD=TRUE CI_WORKSPACE_PATH="$XC" CI_PRIMARY_REPOSITORY_PATH="$XC/repository" \
    CI_PROJECT_FILE_PATH="$XC/repository/App.xcodeproj" CI_XCODE_SCHEME=App CI_PRODUCT_PLATFORM=iOS \
    CI_PULL_REQUEST_NUMBER=3 CI_PULL_REQUEST_TARGET_BRANCH=main CI_PULL_REQUEST_TARGET_COMMIT="$TARGET_SHA" \
    CI_PULL_REQUEST_TARGET_REPO=example/app CI_PULL_REQUEST_SOURCE_REPO=example/app CI_BUILD_URL=https://appstoreconnect.example/build/1 \
    CI_TEST_DESTINATION_UDID="$UDID" CI_TEST_DESTINATION_DEVICE_TYPE="iPhone 17" \
    GITHUB_API_URL="$API" COMMENT_TOKEN=xcode-cloud-token TIME_LIMIT=20m XCMUTATE_VERSION=unused "$@"
}
(cd "$XC/repository/ci_scripts" && xc_env CI_XCODEBUILD_ACTION=test-without-building CI_XCODEBUILD_EXIT_CODE=0 ./ci_post_xcodebuild.sh) > "$OUT/xcode-cloud-test.log" 2>&1
status=$?
check "Xcode Cloud: nothing after test-without-building" bash -c "[ $status -eq 0 ] && grep -q 'build-for-testing only' '$OUT/xcode-cloud-test.log'"
(cd "$XC/repository/ci_scripts" && xc_env CI_XCODEBUILD_ACTION=build-for-testing CI_XCODEBUILD_EXIT_CODE=0 CI_PRODUCT_PLATFORM=macOS ./ci_post_xcodebuild.sh) > "$OUT/xcode-cloud-macos.log" 2>&1
status=$?
check "Xcode Cloud: nothing after the build of a macOS test action" bash -c "[ $status -eq 0 ] && grep -q 'iOS test action only' '$OUT/xcode-cloud-macos.log'"
(cd "$XC/repository/ci_scripts" && xc_env CI_XCODEBUILD_ACTION=build-for-testing CI_XCODEBUILD_EXIT_CODE=0 ./ci_post_xcodebuild.sh) > "$OUT/xcode-cloud.log" 2>&1
status=$?
echo "xcode cloud: exit $status"
check "Xcode Cloud: the gate's exit code is the script's (3)" [ "$status" -eq 3 ]
check "Xcode Cloud: the target commit was missing from the shallow clone, so the target branch was fetched" grep -q "fetching the whole history" "$OUT/xcode-cloud.log"
check "Xcode Cloud: the Markdown report is in the log" grep -q "^## Mutation testing" "$OUT/xcode-cloud.log"
check "Xcode Cloud: the comment goes to the target repository's pull request" bash -c "[ \"\$(/usr/bin/python3 -I -c \"import json,sys; print(' '.join(r['method']+' '+r['path'] for r in map(json.loads, open(sys.argv[1])) if r['auth']=='Bearer xcode-cloud-token'))\" '$OUT/api.jsonl')\" = 'GET /repos/example/app/issues/3/comments POST /repos/example/app/issues/3/comments' ]"

# A comment that the service refuses is a warning, not a failure of the job
(cd "$GL" && env -i PATH="$PATH" CI_API_V4_URL="$API/api/v4" CI_PROJECT_ID=999 CI_MERGE_REQUEST_IID=1 COMMENT_TOKEN=t \
   /usr/bin/python3 ci/post-comment.py mutation-report/mutation-comment.md) > "$OUT/refused.log" 2>&1
status=$?
check "post-comment.py: a refused request warns and exits 0" bash -c "[ $status -eq 0 ] && grep -q 'warning: no comment, 404' '$OUT/refused.log'"

if [ "$failures" -gt 0 ]; then
  echo "ci services: $failures check(s) failed (details in $OUT)"
  exit 1
fi
echo "ci services: all checks passed"
