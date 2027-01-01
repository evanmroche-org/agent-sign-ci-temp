#!/usr/bin/env python3
"""Submits an uploaded build of the iPhone app to App Review. Only the workflow app-store uses it.

  store-submit.py check <page file> [--by-hand-done]
      Checks the texts of the version, and that no step by hand is open. It needs no key and no network.
  store-submit.py submit <page file> <app ID> <version> <build number> [--by-hand-done]
      Waits until Apple has processed the build, makes the version, puts the build and the texts in it, and submits
      it to App Review. After the approval, Apple releases it. A second run goes on where the first one stopped.
      The key: $STORE_SUBMIT_KEY_FILE, $STORE_SUBMIT_KEY_ID, and $STORE_SUBMIT_ISSUER.

The page file has the texts of one version. Apple keeps each other text and the pictures of the last version:
  {"whats_new": "...", "description": "...", "keywords": "...", "promotional_text": "...", "by_hand": ["..."]}
Only whats_new is required. by_hand names what the API of Apple cannot do, for example the privacy label.
Standard library only. API facts: the OpenAPI file 4.6.1 of Apple, read on 2027-01-01.
"""
import base64
import http.client
import json
import os
import re
import ssl
import subprocess
import sys
import time
from urllib.parse import urlencode

HOST = "api.appstoreconnect.apple.com"
LOCALE = "en-US"
TOKEN_LIFE = 540
BUILD_WAIT = 3600       # seconds for Apple to process the build
sleep = time.sleep      # the tests replace it

TEXTS = {  # name in the page file: (name at Apple, largest size, how to count)
    "whats_new": ("whatsNew", 4000, lambda t: len(t.encode("utf-16-le")) // 2),
    "description": ("description", 4000, lambda t: len(t.encode("utf-16-le")) // 2),
    "promotional_text": ("promotionalText", 170, lambda t: len(t.encode("utf-16-le")) // 2),
    "keywords": ("keywords", 100, lambda t: len(t.encode())),
}
EDITABLE = {"PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED", "INVALID_BINARY"}
# Apple has the version, and it is not out yet.
ON_THE_WAY = {"WAITING_FOR_REVIEW", "IN_REVIEW", "READY_FOR_REVIEW", "ACCEPTED", "PENDING_APPLE_RELEASE",
              "PENDING_DEVELOPER_RELEASE", "PROCESSING_FOR_DISTRIBUTION", "WAITING_FOR_EXPORT_COMPLIANCE"}


class Stop(Exception):
    """An error with a text that is safe to show."""


class ApiError(Stop):
    def __init__(self, status, text):
        super().__init__(text)
        self.status = status


def load_page(path, by_hand_done=False):
    """Return the attributes for Apple."""
    try:
        with open(path, encoding="utf-8") as f:
            page = json.load(f)
    except FileNotFoundError:
        raise Stop(f"there is no {path} on main. Add the texts of this version, then start the workflow again") from None
    except ValueError:
        raise Stop(f"{path} is not correct JSON") from None
    if not isinstance(page, dict):
        raise Stop(f"{path} is not a JSON object")
    unknown = sorted(set(page) - set(TEXTS) - {"by_hand"})
    if unknown:
        raise Stop(f"{path} has unknown fields: {', '.join(unknown)}")
    if not page.get("whats_new"):
        raise Stop(f"{path} has no whats_new")
    result = {}
    for name, (apple, largest, count) in TEXTS.items():
        text = page.get(name)
        if text is None:
            continue
        if not isinstance(text, str) or not text.strip():
            raise Stop(f"{name} in {path} is not a text")
        if count(text.strip()) > largest:
            raise Stop(f"{name} in {path} has the size {count(text.strip())}. Apple takes at most {largest}")
        result[apple] = text.strip()
    steps = page.get("by_hand", [])
    if not isinstance(steps, list) or not all(isinstance(s, str) and s.strip() for s in steps):
        raise Stop(f"by_hand in {path} is not a list of texts")
    if steps and not by_hand_done:
        raise Stop("these steps by hand are open. Do them at https://appstoreconnect.apple.com/apps , then start the "
                   "workflow by hand with by_hand_done: " + "; ".join(steps))
    return result


def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def raw_signature(der):
    """The 64 bytes r||s of an ECDSA signature for P-256, which a JWT needs."""
    at, out = 2, b""
    try:
        if der[0] != 0x30 or der[1] != len(der) - 2:
            raise ValueError
        for _ in range(2):
            size = der[at + 1]
            if der[at] != 0x02 or at + 2 + size > len(der):
                raise ValueError
            out += der[at + 2:at + 2 + size].lstrip(b"\0").rjust(32, b"\0")
            at += 2 + size
        if at != len(der) or len(out) != 64:
            raise ValueError
    except (IndexError, ValueError):
        raise Stop("the key does not give an ES256 signature. Use the .p8 file from App Store Connect") from None
    return out


class Api:
    def __init__(self, key_file, key_id, issuer):
        self.key_file, self.key_id, self.issuer = key_file, key_id, issuer
        self.token, self.made = "", 0.0

    def bearer(self):
        now = int(time.time())
        if not self.token or not 0 <= now - self.made < TOKEN_LIFE - 120:
            parts = ({"alg": "ES256", "kid": self.key_id, "typ": "JWT"},
                     {"iss": self.issuer, "iat": now, "exp": now + TOKEN_LIFE, "aud": "appstoreconnect-v1"})
            text = ".".join(b64(json.dumps(p).encode()) for p in parts)
            done = subprocess.run(["openssl", "dgst", "-sha256", "-sign", self.key_file], input=text.encode(),
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False)
            if done.returncode:
                raise Stop("openssl cannot use the key. Use the .p8 file from App Store Connect")
            self.token, self.made = text + "." + b64(raw_signature(done.stdout)), now
        return self.token

    def send(self, method, target, body):
        """One request. http.client never follows a redirect."""
        link = http.client.HTTPSConnection(HOST, timeout=60, context=ssl.create_default_context())
        try:
            headers = {"Authorization": "Bearer " + self.bearer(), "Accept": "application/json"}
            if body is not None:
                headers["Content-Type"] = "application/json"
            link.request(method, target, body, headers)
            answer = link.getresponse()
            return answer.status, answer.read()
        finally:
            link.close()

    def call(self, method, path, query=None, body=None):
        target = path + ("?" + urlencode(query) if query else "")
        data = None if body is None else json.dumps({"data": body}).encode()
        for attempt in range(5):
            last = attempt == 4
            try:
                status, raw = self.send(method, target, data)
            except (OSError, http.client.HTTPException):
                # A change may have arrived, so only a read is safe to send again.
                if method == "GET" and not last:
                    sleep(2 ** attempt)
                    continue
                raise Stop(f"no answer from Apple for {method} {path}. Run the job again") from None
            if not last and (status == 429 or (status >= 500 and method == "GET")):
                sleep(15 * 2 ** attempt)
                continue
            break
        try:
            answer = json.loads(raw) if raw else {}
        except ValueError:
            answer = {}
        if 200 <= status < 300:
            return answer
        hint = {401: " Apple does not accept the key.",
                403: " The key needs the role App Manager, and the Account Holder must accept all agreements."}.get(status, "")
        raise ApiError(status, f"{method} {path}: Apple answers {status}.{hint}{reasons(answer)}")

    def get(self, path, query=None):
        return self.call("GET", path, query)


def reasons(answer):
    """The errors of Apple, with the errors below them. Those name what is missing on the page."""
    lines = []
    errors = answer.get("errors") if isinstance(answer, dict) else None
    for error in errors if isinstance(errors, list) else []:
        lines.append(f"{error.get('code', '')}: {error.get('detail') or error.get('title')}")
        for where, below in ((error.get("meta") or {}).get("associatedErrors") or {}).items():
            lines += [f"{where}: {e.get('code', '')}: {e.get('detail') or e.get('title')}" for e in below]
    return "".join("\n  " + clean(line) for line in lines)


def clean(text):
    """No control characters, and no line that GitHub reads as a command."""
    return re.sub(r":(?=:)", ": ", re.sub(r"[\x00-\x1f\x7f-\x9f]+", " ", str(text))).replace("##[", "## [")


def link(kind, item_id):
    return {"data": {"type": kind, "id": item_id}}


def number(version):
    """1.2 and 1.2.0 are the same. None for a text that is no version number."""
    if not re.fullmatch(r"\d+(\.\d+){0,2}", version or ""):
        return None
    parts = [int(p) for p in version.split(".")]
    return parts + [0] * (3 - len(parts))


def attached_build(api, version_id):
    return (api.get(f"/v1/appStoreVersions/{version_id}/build").get("data") or {}).get("id")


def submissions(api, app, state):
    return api.get("/v1/reviewSubmissions", {"filter[app]": app, "filter[platform]": "IOS", "filter[state]": state,
                                             "limit": 200})["data"]


def state_of(version):
    a = version["attributes"]
    return a.get("appVersionState") or a.get("appStoreState") or "unknown"


def wait_for_build(api, app, version, build):
    until = time.monotonic() + BUILD_WAIT
    while True:
        found = api.get("/v1/builds", {"filter[app]": app, "filter[version]": build,
                                       "filter[preReleaseVersion.version]": version, "limit": 2})["data"]
        if len(found) > 1:
            raise Stop(f"Apple has more than one build {version} ({build})")
        state = found[0]["attributes"].get("processingState") if found else "not there yet"
        if state == "VALID":
            if found[0]["attributes"].get("expired"):
                raise Stop(f"the build {version} ({build}) is expired. Upload a new one")
            return found[0]["id"]
        if state in ("FAILED", "INVALID"):
            raise Stop(f"Apple refused the build {version} ({build}) after the upload: {state}. Apple sends the reason by email")
        if time.monotonic() > until:
            raise Stop(f"Apple did not process the build {version} ({build}) in {BUILD_WAIT // 60} minutes: {state}. "
                       "Run this job again later")
        print(f"wait for Apple to process the build: {state}", flush=True)
        sleep(30)


def prepare_version(api, app, version, build_id):
    """Make the version, or take the one that is open. Return its ID, and True when it still needs its texts.
    The ID is None when Apple already has the version."""
    versions = api.get(f"/v1/apps/{app}/appStoreVersions", {"filter[platform]": "IOS", "limit": 200})["data"]
    for one in versions:    # a run can wait for weeks, and then it must not touch a newer version
        name = one["attributes"].get("versionString")
        if number(name) and number(name) > number(version):
            raise Stop(f"App Store Connect already has the newer version {name}, so this run is too old. "
                       f"If {name} is only a draft, you can delete it there")
    for one in versions:
        name, state = one["attributes"].get("versionString"), state_of(one)
        if name == version and state not in EDITABLE:
            attached = attached_build(api, one["id"])
            if attached == build_id and state == "READY_FOR_REVIEW":
                return one["id"], False     # an earlier run stopped just before the end
            if attached != build_id and state not in ON_THE_WAY:
                raise Stop(f"version {version} is out already, with another build: {state}. Make a release with a new number")
            if attached != build_id:
                raise Stop(f"Apple already has version {version} with another build: {state}. To use the new build, remove "
                           "the version from its submission in App Store Connect, then run this job again")
            print(f"Apple already has version {version}: {state}. Nothing to do")
            return None, False
        if state in ON_THE_WAY:
            raise Stop(f"version {name} is not out yet: {state}. Apple takes one version at a time")
    # A version that App Review refused stays in its submission, and Apple takes it in no other one.
    if submissions(api, app, "UNRESOLVED_ISSUES"):
        raise Stop("App Review refused a submission, and it is still open. Resolve it in App Store Connect, or remove the "
                   "version from it. Then run this job again")
    opened = [v for v in versions if state_of(v) in EDITABLE]
    wanted = {"versionString": version, "releaseType": "AFTER_APPROVAL"}
    if opened:
        version_id = opened[0]["id"]
        print(f"use the open version {opened[0]['attributes'].get('versionString')}")
        api.call("PATCH", f"/v1/appStoreVersions/{version_id}", body={
            "type": "appStoreVersions", "id": version_id, "attributes": wanted,
            "relationships": {"build": link("builds", build_id)}})
        return version_id, True
    print(f"make version {version}")
    return api.call("POST", "/v1/appStoreVersions", body={
        "type": "appStoreVersions", "attributes": dict(wanted, platform="IOS"),
        "relationships": {"app": link("apps", app), "build": link("builds", build_id)}})["data"]["id"], True


def localization(api, version_id):
    found = []
    for _ in range(10):     # the languages of a new version can come some seconds later
        found = api.get(f"/v1/appStoreVersions/{version_id}/appStoreVersionLocalizations", {"limit": 200})["data"]
        if found:
            break
        sleep(3)
    if [x["attributes"].get("locale") for x in found] != [LOCALE]:
        raise Stop(f"the version does not have exactly the language {LOCALE}")
    return found[0]


def write_texts(api, version_id, texts):
    item = localization(api, version_id)["id"]
    api.call("PATCH", f"/v1/appStoreVersionLocalizations/{item}", body={
        "type": "appStoreVersionLocalizations", "id": item, "attributes": texts})


def same_text(one, other):
    return (one or "").replace("\r\n", "\n").strip() == other.replace("\r\n", "\n").strip()


def differs(api, version_id, version, build_id, texts):
    """What at Apple is not as this run prepared it, or an empty text."""
    now = api.get(f"/v1/appStoreVersions/{version_id}")["data"]["attributes"]
    if now.get("versionString") != version:
        return "the version number"
    if attached_build(api, version_id) != build_id:
        return "the build"
    if now.get("releaseType") != "AFTER_APPROVAL":
        return f"the release after the approval ({now.get('releaseType')})"
    page = localization(api, version_id)["attributes"]
    return ", ".join(name for name, text in texts.items() if not same_text(page.get(name), text))


def check_version(api, version_id, version, build_id, texts):
    """The last look: another run, or a person, can have changed the version since this run prepared it."""
    for _ in range(5):      # Apple can answer with an old state right after a change
        wrong = differs(api, version_id, version, build_id, texts)
        if not wrong:
            return
        sleep(3)
    raise Stop(f"version {version} is not as this job prepared it: {wrong}. Nothing was submitted. Look at it in App Store "
               "Connect, and remove the draft submission there. Then run this job again")


def submit_version(api, app, version_id, version, build_id, texts):
    drafts = submissions(api, app, "READY_FOR_REVIEW")
    if len(drafts) > 1:
        raise Stop("App Store Connect has more than one draft submission. Delete them there, then run this job again")
    there = False
    if drafts:
        draft = drafts[0]["id"]
        items = api.get(f"/v1/reviewSubmissions/{draft}/items", {"include": "appStoreVersion", "limit": 200})["data"]
        for one in items:
            attached = ((one.get("relationships") or {}).get("appStoreVersion") or {}).get("data") or {}
            if attached.get("id") != version_id:
                raise Stop("the draft submission in App Store Connect has something else in it. Delete it there")
            there = True
    else:
        draft = api.call("POST", "/v1/reviewSubmissions", body={
            "type": "reviewSubmissions", "attributes": {"platform": "IOS"},
            "relationships": {"app": link("apps", app)}})["data"]["id"]
    if not there:
        api.call("POST", "/v1/reviewSubmissionItems", body={
            "type": "reviewSubmissionItems", "relationships": {
                "reviewSubmission": link("reviewSubmissions", draft), "appStoreVersion": link("appStoreVersions", version_id)}})
    check_version(api, version_id, version, build_id, texts)
    api.call("PATCH", f"/v1/reviewSubmissions/{draft}", body={
        "type": "reviewSubmissions", "id": draft, "attributes": {"submitted": True}})


def submit(api, page, app, version, build, by_hand_done=False):
    texts = load_page(page, by_hand_done)
    if not number(version):
        raise Stop("the version is not 1 to 3 numbers")
    build_id = wait_for_build(api, app, version, build)
    version_id, needs_texts = prepare_version(api, app, version, build_id)
    if version_id:
        if needs_texts:
            write_texts(api, version_id, texts)
        submit_version(api, app, version_id, version, build_id, texts)
        print(f"submitted version {version} ({build}) to App Review. Apple releases it after the approval")


def main(args):
    done = args[-1:] == ["--by-hand-done"]
    if done:
        args = args[:-1]
    if args[:1] == ["check"] and len(args) == 2:
        load_page(args[1], done)
        print("the texts are good")
    elif args[:1] == ["submit"] and len(args) == 5:
        values = [os.environ.get("STORE_SUBMIT_" + n) for n in ("KEY_FILE", "KEY_ID", "ISSUER")]
        if not all(values):
            raise Stop("no key. Run store-secrets.sh submit-key")
        submit(Api(*values), *args[1:], by_hand_done=done)
    else:
        raise Stop("usage: store-submit.py check <page file> [--by-hand-done], or submit <page file> <app ID> <version> <build> [--by-hand-done]")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except Stop as error:
        first, _, more = str(error).partition("\n")
        print(f"::error::{first}" + (f"\n{more}" if more else ""), flush=True)
        sys.exit(1)
