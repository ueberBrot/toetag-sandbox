#!/usr/bin/env python3
"""A small GitHub for the test of the action. The real `gh` talks to it through an HTTP proxy.

Usage: github.py <bare git repo> <state file>. It prints its port. Each request is a line in
<state file>.log, and a file <state file>.fail with a part of a request makes the next such one fail. The last word of that file is the status.
"""

import http.server, json, os, re, subprocess, sys, urllib.parse

GIT, STATE = sys.argv[1], sys.argv[2]
REPO = "/repos/me/demo"
BOT = {"login": "github-actions[bot]"}


def git(*args, data=None):
    run = subprocess.run(["git", "-C", GIT, *args], input=data, capture_output=True)
    if run.returncode:
        raise Refused(422, run.stderr.decode())
    return run.stdout.decode().strip()


class Refused(Exception):
    pass


def load():
    try:
        with open(STATE) as file:
            return json.load(file)
    except FileNotFoundError:
        return {"pulls": [], "releases": [], "next": 1}


def answer(method, path, query, body, state):
    def number():
        state["next"] += 1
        return state["next"]

    if path == f"{REPO}/git/trees" and method == "POST":
        lines = [line for line in git("ls-tree", "-r", body["base_tree"]).splitlines()]
        files = {line.split("\t", 1)[1]: line.split("\t", 1)[0] for line in lines}
        for entry in body["tree"]:
            if entry.get("sha", "") is None:
                del files[entry["path"]]
            else:
                blob = git("hash-object", "-w", "--stdin", data=entry["content"].encode())
                files[entry["path"]] = f"{entry['mode']} blob {blob}"
        index = {**os.environ, "GIT_INDEX_FILE": STATE + ".index"}
        if os.path.exists(STATE + ".index"):
            os.remove(STATE + ".index")
        data = "".join(f"{meta.replace(' blob', '')}\t{name}\n" for name, meta in files.items())
        subprocess.run(["git", "-C", GIT, "update-index", "--add", "--index-info"], input=data.encode(), env=index, check=True)
        return 201, {"sha": subprocess.run(["git", "-C", GIT, "write-tree"], env=index, check=True, capture_output=True).stdout.decode().strip()}
    if path == f"{REPO}/git/commits" and method == "POST":
        assert "author" not in body and "committer" not in body, "then GitHub would not sign it"
        parents = [word for parent in body["parents"] for word in ("-p", parent)]
        return 201, {"sha": git("commit-tree", body["tree"], *parents, "-m", body["message"])}
    if found := re.fullmatch(f"{REPO}/git/commits/([0-9a-f]+)", path):
        parents = git("rev-list", "--parents", "-n", "1", found[1]).split()[1:]
        return 200, {"tree": {"sha": git("rev-parse", found[1] + "^{tree}")}, "parents": [{"sha": sha} for sha in parents]}
    if found := re.fullmatch(f"{REPO}/git/matching-refs/(.+)", path):
        lines = git("for-each-ref", "--format=%(refname) %(objectname)").splitlines()
        return 200, [{"ref": line.split()[0], "object": {"sha": line.split()[1]}} for line in lines if line.startswith("refs/" + found[1])]
    if found := re.fullmatch(f"{REPO}/git/ref/(.+)", path):
        return 200, {"object": {"sha": git("rev-parse", "refs/" + found[1])}}
    if path == f"{REPO}/git/refs" and method == "POST":
        git("update-ref", body["ref"], body["sha"], "0" * 40)
        return 201, {}
    if (found := re.fullmatch(f"{REPO}/git/refs/(.+)", path)) and method == "PATCH":
        assert body["force"] is True
        git("update-ref", "refs/" + found[1], body["sha"])
        return 200, {}
    if (found := re.fullmatch(f"{REPO}/git/refs/(.+)", path)) and method == "DELETE":
        git("update-ref", "-d", "refs/" + found[1])
        return 204, None
    if path == f"{REPO}/pulls" and method == "GET":
        pulls = [p for p in state["pulls"] if p["state"] == "open" and f"{p['owner']}:{p['head']}" == query["head"] and p["base"] == query["base"]]
        return 200, pulls
    if path == f"{REPO}/pulls" and method == "POST":
        if state.get("forbid_pulls"):
            return 403, {"message": "GitHub Actions is not permitted to create or approve pull requests."}
        if any(p["state"] == "open" and p["owner"] == "me" and p["head"] == body["head"] for p in state["pulls"]):
            return 422, {"message": "A pull request already exists."}
        pull = {"number": number(), "state": "open", "owner": "me", **body}
        state["pulls"].append(pull)
        return 201, pull
    if (found := re.fullmatch(f"{REPO}/pulls/(\\d+)", path)) and method == "PATCH":
        pull = next(p for p in state["pulls"] if p["number"] == int(found[1]))
        pull.update(body)
        return 200, pull
    if found := re.fullmatch(f"{REPO}/releases/tags/(.+)", path):
        for release in state["releases"]:
            if release["tag_name"] == found[1] and not release["draft"]:
                return 200, release
        return 404, {"message": "Not Found"}
    if path == f"{REPO}/releases" and method == "GET":
        return 200, state["releases"]
    if path == f"{REPO}/releases" and method == "POST":
        if workflows(body["target_commitish"]) != workflows("main"):
            return 404, {"message": "Not Found"}
        key = number()
        release = {"id": key, "draft": False, "prerelease": False, "assets": [], "author": BOT, **body}
        release["url"] = f"http://api.github.localhost{REPO}/releases/{key}"
        release["html_url"] = f"http://github.localhost/me/demo/releases/{body['tag_name']}"
        release["upload_url"] = f"http://api.github.localhost{REPO}/upload/{key}{{?name,label}}"
        state["releases"].append(release)
        publish(release)
        return 201, release
    if found := re.fullmatch(f"{REPO}/upload/(\\d+)", path):
        release = next(r for r in state["releases"] if r["id"] == int(found[1]))
        assert release["draft"], "a public release got a file"
        release["assets"].append({"name": query["name"], "size": len(body), "state": "uploaded"})
        return 201, release["assets"][-1]
    if found := re.fullmatch(f"{REPO}/releases/(\\d+)", path):
        release = next(r for r in state["releases"] if r["id"] == int(found[1]))
        if method == "DELETE":
            state["releases"].remove(release)
            return 204, None
        release.update(body)
        publish(release)
        return 200, release
    if path == "/graphql":
        return 200, {"data": {"repository": {"ref": {"id": "x"} if git("tag", "--list", body["variables"].get("tagName", "?").replace("refs/tags/", "")) else None}}}
    return 404, {"message": f"the test does not know {method} {path}"}


def workflows(commit):
    """GitHub refuses a release for the token of a workflow if these files differ."""
    return git("ls-tree", "-r", commit, ".github/workflows")


def publish(release):
    """A public release creates its tag, if it is missing."""
    name = release["tag_name"]
    if not release["draft"] and not git("tag", "--list", name):
        git("update-ref", f"refs/tags/{name}", release["target_commitish"])


class Handler(http.server.BaseHTTPRequestHandler):
    def do(self):
        url = urllib.parse.urlsplit(self.path)
        data = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if self.headers.get("Transfer-Encoding") == "chunked":
            data = b""
            while size := int(self.rfile.readline(), 16):
                data += self.rfile.read(size)
                self.rfile.readline()
        body = json.loads(data) if data and "/upload/" not in url.path else data
        line = f"{self.command} {url.path}"
        with open(STATE + ".log", "a") as log:
            log.write(f"{line}\n")
        state = load()
        try:
            assert self.headers.get("Authorization") == "token secret", "no token"
            fail = open(STATE + ".fail").read().strip() if os.path.exists(STATE + ".fail") else None
            if fail and " ".join(fail.split()[:2]) in line:
                os.remove(STATE + ".fail")
                code, reply = int(fail.split()[2]), {"message": "Resource not accessible by integration" if fail.endswith("403") else "Failed"}
            else:
                code, reply = answer("GET" if self.command == "HEAD" else self.command, url.path, dict(urllib.parse.parse_qsl(url.query)), body, state)
        except Refused as error:
            code, reply = error.args[0], {"message": error.args[1]}
        except Exception as error:
            code, reply = 500, {"message": f"the test server failed: {error!r}"}
        with open(STATE, "w") as file:
            json.dump(state, file, indent=1)
        text = b"" if reply is None else json.dumps(reply).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(text)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(text)

    do_GET = do_HEAD = do_POST = do_PATCH = do_DELETE = do

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
print(server.server_port, flush=True)
server.serve_forever()
