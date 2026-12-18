#!/usr/bin/env python3
"""Posts the comment report of a run (`--report comment:<file>`) on a GitHub pull request or a GitLab merge request.

    examples/ci-services/post-comment.py mutation-report/mutation-comment.md

A run writes the report with a hidden marker in its first line. When the pull request already has a comment with
that marker, this edits it, so that a change request keeps one comment that follows its pushes (as the GitHub Action
does). Only the standard library is used.

GitHub (Xcode Cloud, Bitrise, or any CI that builds GitHub pull requests):
    COMMENT_TOKEN       a token that can write to pull requests: a fine-grained token with "Pull requests: write", or
                        a classic token with the repo scope
    GITHUB_REPOSITORY   owner/name
    PULL_REQUEST        the number of the pull request
    GITHUB_API_URL      default https://api.github.com (GitHub Enterprise Server: https://<host>/api/v3)

GitLab (GitLab CI; the job token cannot write notes):
    COMMENT_TOKEN       a project access token (or a personal one) with the api scope, sent as PRIVATE-TOKEN
    CI_API_V4_URL, CI_PROJECT_ID, CI_MERGE_REQUEST_IID   as GitLab CI sets them in a merge request pipeline

Exit code 0 also when there is nothing to post (no report, no change request): a comment is not a gate.
1 when the service refused the request.
"""
import json
import os
import sys
import urllib.error
import urllib.request

MARKER = "<!-- xcmutate: pull request comment -->"


def request(method, url, headers, body=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(url, data=data, method=method, headers={**headers, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as response:
        text = response.read().decode()
        return json.loads(text) if text else None, response.headers


def next_link(headers):
    for part in (headers.get("Link") or "").split(","):
        if 'rel="next"' in part:
            return part[part.index("<") + 1:part.index(">")]
    return None


def pages(url, headers):
    while url:
        items, response_headers = request("GET", url, headers)
        yield from items or []
        url = next_link(response_headers)


def github(body):
    api = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")
    repository, number = os.environ.get("GITHUB_REPOSITORY"), os.environ.get("PULL_REQUEST")
    if not repository or not number:
        print("post-comment: GITHUB_REPOSITORY or PULL_REQUEST is not set; not a pull request, no comment")
        return 0
    headers = {"Authorization": f"Bearer {os.environ['COMMENT_TOKEN']}", "Accept": "application/vnd.github+json"}
    comments = f"{api}/repos/{repository}/issues/{number}/comments"
    existing = next((c for c in pages(comments + "?per_page=100", headers) if c.get("body", "").startswith(MARKER)), None)
    if existing:
        request("PATCH", f"{api}/repos/{repository}/issues/comments/{existing['id']}", headers, {"body": body})
        print(f"post-comment: updated the comment on pull request #{number}")
    else:
        request("POST", comments, headers, {"body": body})
        print(f"post-comment: commented on pull request #{number}")
    return 0


def gitlab(body):
    api, project, iid = os.environ["CI_API_V4_URL"].rstrip("/"), os.environ.get("CI_PROJECT_ID"), os.environ.get("CI_MERGE_REQUEST_IID")
    if not project or not iid:
        print("post-comment: CI_MERGE_REQUEST_IID is not set; not a merge request pipeline, no comment")
        return 0
    headers = {"PRIVATE-TOKEN": os.environ["COMMENT_TOKEN"]}
    notes = f"{api}/projects/{project}/merge_requests/{iid}/notes"
    existing = next((n for n in pages(notes + "?per_page=100", headers) if n.get("body", "").startswith(MARKER)), None)
    if existing:
        request("PUT", f"{notes}/{existing['id']}", headers, {"body": body})
        print(f"post-comment: updated the note on merge request !{iid}")
    else:
        request("POST", notes, headers, {"body": body})
        print(f"post-comment: commented on merge request !{iid}")
    return 0


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        return 64
    path = sys.argv[1]
    if not os.path.isfile(path):
        print(f"post-comment: {path} does not exist (the run wrote no report); no comment")
        return 0
    if not os.environ.get("COMMENT_TOKEN"):
        print("post-comment: COMMENT_TOKEN is not set; no comment")
        return 0
    body = open(path, encoding="utf-8").read()
    if os.environ.get("CI_JOB_URL"):
        body += f"\n\n[The job]({os.environ['CI_JOB_URL']})\n"
    elif os.environ.get("BUILD_URL"):
        body += f"\n\n[The build]({os.environ['BUILD_URL']})\n"
    try:
        return gitlab(body) if os.environ.get("CI_API_V4_URL") else github(body)
    except urllib.error.HTTPError as error:
        # A comment is not a gate: like the GitHub Action, warn and let the job pass or fail on the run alone
        print(f"post-comment: warning: no comment, {error.code} {error.reason} from {error.url}: {error.read().decode(errors='replace')[:300]}")
        return 0
    except urllib.error.URLError as error:
        print(f"post-comment: warning: no comment, {error.reason}")
        return 0


if __name__ == "__main__":
    sys.exit(main())
