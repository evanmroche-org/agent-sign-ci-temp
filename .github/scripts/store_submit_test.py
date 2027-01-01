"""The tests of store-submit.py. store_submit_test.sh runs them with the path of the script and a temporary folder."""
import base64
import contextlib
import importlib.util
import io
import json
import os
import re
import subprocess
import sys
import unittest
from urllib.parse import parse_qsl, urlsplit

SCRIPT, FOLDER = sys.argv.pop(1), sys.argv.pop(1)
spec = importlib.util.spec_from_file_location("store_submit", SCRIPT)
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)
APP, KEY = "6853362989", os.path.join(FOLDER, "key.p8")


class Apple(tool.Api):
    """A small App Store Connect in memory."""

    def __init__(self):
        super().__init__(KEY, "KEY123", "issuer")
        self.builds = [{"id": "b1", "attributes": {"processingState": "VALID", "expired": False}}]
        self.versions = {"old": ["1.0", "READY_FOR_DISTRIBUTION", "b0"]}     # ID: version, state, build
        self.release = {}       # ID: release type
        self.texts, self.drafts, self.submitted, self.calls, self.faults = {}, {}, [], [], []
        self.refused, self.before_submit = [], None

    def send(self, method, target, body):
        parts = urlsplit(target)
        query, data = dict(parse_qsl(parts.query)), json.loads(body)["data"] if body else None
        self.calls.append((method, parts.path, query, data))
        for fault in self.faults:
            if fault[0] == method and re.fullmatch(fault[1], parts.path):
                self.faults.remove(fault)
                if isinstance(fault[2], Exception):
                    raise fault[2]
                return fault[2], json.dumps(fault[3]).encode()
        status, answer = self.answer(method, parts.path, query, data)
        return status, json.dumps({"data": answer}).encode()

    def answer(self, method, path, query, data):
        part = path.split("/")[2:]
        if method == "GET" and part == ["builds"]:
            assert query["filter[app]"] == APP and query["filter[version]"] == "800.0", query
            assert query["filter[preReleaseVersion.version]"] == "1.1.0", query
            return 200, self.builds[:1] if len(self.builds) == 1 else [self.builds.pop(0)]
        if method == "GET" and part == ["apps", APP, "appStoreVersions"]:
            return 200, [{"id": i, "attributes": {"versionString": v[0], "appVersionState": v[1]}} for i, v in self.versions.items()]
        if method == "GET" and part[0] == "appStoreVersions" and len(part) == 2:
            if self.before_submit:
                self.before_submit()
            return 200, {"attributes": {"versionString": self.versions[part[1]][0], "releaseType": self.release.get(part[1])}}
        if method == "GET" and part[0] == "appStoreVersions" and part[2] == "build":
            return 200, {"id": self.versions[part[1]][2]}
        if method == "GET" and part[0] == "appStoreVersions" and part[2] == "appStoreVersionLocalizations":
            return 200, [{"id": "l-" + part[1], "attributes": dict(self.texts.get("l-" + part[1], {}), locale="en-US")}]
        if method in ("POST", "PATCH") and part[0] == "appStoreVersions":
            item = part[1] if method == "PATCH" else "new"
            self.release[item] = data["attributes"]["releaseType"]
            self.versions[item] = [data["attributes"]["versionString"], "PREPARE_FOR_SUBMISSION", data["relationships"]["build"]["data"]["id"]]
            return 200, {"id": item}
        if method == "PATCH" and part[0] == "appStoreVersionLocalizations":
            self.texts.setdefault(part[1], {}).update(data["attributes"])
            return 200, {}
        if method == "GET" and part == ["reviewSubmissions"]:
            assert query["filter[app]"] == APP and query["filter[platform]"] == "IOS", query
            if query["filter[state]"] == "UNRESOLVED_ISSUES":
                return 200, [{"id": i} for i in self.refused]
            assert query["filter[state]"] == "READY_FOR_REVIEW", query
            return 200, [{"id": i} for i in self.drafts]
        if method == "GET" and part[0] == "reviewSubmissions" and part[2] == "items":
            return 200, [{"id": "i", "relationships": {"appStoreVersion": {"data": {"id": v}}}} for v in self.drafts[part[1]]]
        if method == "POST" and part == ["reviewSubmissions"]:
            self.drafts["s1"] = []
            return 201, {"id": "s1"}
        if method == "POST" and part == ["reviewSubmissionItems"]:
            related = data["relationships"]
            version = related["appStoreVersion"]["data"]["id"]
            self.drafts[related["reviewSubmission"]["data"]["id"]].append(version)
            self.versions[version][1] = "READY_FOR_REVIEW"
            return 201, {}
        if method == "PATCH" and part[0] == "reviewSubmissions":
            assert data["attributes"] == {"submitted": True}
            for version in self.drafts.pop(part[1]):
                self.versions[version][1] = "WAITING_FOR_REVIEW"
                self.submitted.append(version)
            return 200, {}
        raise AssertionError(f"an unexpected call: {method} {path}")


class Tests(unittest.TestCase):
    def setUp(self):
        self.apple, self.slept = Apple(), 0
        tool.sleep = lambda seconds: None
        self.page = os.path.join(FOLDER, "page.json")
        self.write({"whats_new": "New things."})

    def write(self, page):
        with open(self.page, "w", encoding="utf-8") as f:
            f.write(page if isinstance(page, str) else json.dumps(page))

    def submit(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            tool.submit(self.apple, self.page, APP, "1.1.0", "800.0")
        return out.getvalue()

    def stops(self, text):
        with self.assertRaisesRegex(tool.Stop, text):
            self.submit()
        self.assertEqual(self.apple.submitted, [])

    def changes(self):
        return [c[:2] for c in self.apple.calls if c[0] != "GET"]

    def test_a_normal_release(self):
        self.write({"whats_new": " New things. ", "keywords": "ssh"})
        self.assertIn("submitted version 1.1.0 (800.0)", self.submit())
        self.assertEqual(self.apple.versions["new"], ["1.1.0", "WAITING_FOR_REVIEW", "b1"])
        self.assertEqual(self.apple.texts, {"l-new": {"whatsNew": "New things.", "keywords": "ssh"}})
        self.assertEqual(self.apple.submitted, ["new"])
        self.assertEqual(self.apple.release["new"], "AFTER_APPROVAL")
        if os.environ.get("STORE_CALLS"):       # to compare the calls with the OpenAPI file of Apple
            with open(os.environ["STORE_CALLS"], "w", encoding="utf-8") as f:
                json.dump(self.apple.calls, f)

    def test_a_second_run_changes_nothing(self):
        self.submit()
        before = len(self.apple.calls)
        self.assertIn("Nothing to do", self.submit())
        self.assertEqual({c[0] for c in self.apple.calls[before:]}, {"GET"})

    def test_it_goes_on_after_each_failure(self):
        for method, path in (("POST", "/v1/appStoreVersions"), ("PATCH", "/v1/appStoreVersionLocalizations/.*"),
                             ("POST", "/v1/reviewSubmissions"), ("POST", "/v1/reviewSubmissionItems"),
                             ("PATCH", "/v1/reviewSubmissions/.*")):
            with self.subTest(path):
                self.apple = Apple()
                self.apple.faults = [(method, path, 500, {})]
                self.stops("Apple answers 500")
                self.submit()
                self.assertEqual(self.apple.submitted, ["new"])

    def test_a_lost_answer_to_a_change_is_not_sent_again(self):
        self.apple.faults = [("POST", "/v1/appStoreVersions", OSError())]
        self.stops("no answer from Apple")
        self.assertEqual([c[0] for c in self.apple.calls].count("POST"), 1)

    def test_a_read_and_a_429_are_sent_again(self):
        self.apple.faults = [("GET", "/v1/builds", OSError()), ("GET", "/v1/builds", 503, {}), ("POST", "/v1/reviewSubmissions", 429, {})]
        self.submit()

    def test_it_waits_for_the_build(self):
        self.apple.builds = [{"id": "b1", "attributes": {"processingState": s}} for s in ("PROCESSING", "PROCESSING", "VALID")]
        self.assertEqual(self.submit().count("wait for Apple"), 2)

    def test_a_bad_build(self):
        self.apple.builds = [{"id": "b1", "attributes": {"processingState": "INVALID"}}]
        self.stops("Apple refused the build")
        self.apple.builds = [{"id": "b1", "attributes": {"processingState": "VALID", "expired": True}}]
        self.stops("expired")
        self.apple.builds = [{"id": "b1", "attributes": {"processingState": "PROCESSING"}}]
        wait, tool.BUILD_WAIT = tool.BUILD_WAIT, -1
        self.addCleanup(setattr, tool, "BUILD_WAIT", wait)
        self.stops("did not process")

    def test_the_open_version_is_used(self):
        self.apple.versions["open"] = ["1.0.9", "DEVELOPER_REJECTED", "b0"]
        self.submit()
        self.assertEqual(self.apple.versions["open"], ["1.1.0", "WAITING_FOR_REVIEW", "b1"])
        self.assertNotIn("new", self.apple.versions)

    def test_another_version_on_the_way(self):
        self.apple.versions["other"] = ["1.0.9", "IN_REVIEW", "b0"]
        self.stops("1.0.9 is not out yet")

    def test_the_same_version_with_another_build(self):
        self.apple.versions["same"] = ["1.1.0", "WAITING_FOR_REVIEW", "b0"]
        self.stops("with another build")

    def test_another_run_takes_the_version(self):
        def other():
            self.apple.versions["new"][0] = "1.2.0"
        self.apple.before_submit = other
        self.stops("not as this job prepared it: the version number")
        def other():
            self.apple.versions["new"][2] = "b9"
        self.apple = Apple()
        self.apple.before_submit = other
        self.stops("not as this job prepared it: the build")
        def other():
            self.apple.texts["l-new"]["whatsNew"] = "The texts of another version."
        self.apple = Apple()
        self.apple.before_submit = other
        self.stops("not as this job prepared it: whatsNew")

    def test_an_old_answer_right_after_a_change(self):
        old = ["MANUAL", "MANUAL"]
        def late():
            self.apple.release["new"] = old.pop() if old else "AFTER_APPROVAL"
        self.apple.before_submit = late
        self.submit()
        self.assertEqual(self.apple.submitted, ["new"])

    def test_the_texts_come_back_with_other_line_ends(self):
        self.write({"whats_new": "One.\nTwo."})
        def other():
            self.apple.texts["l-new"]["whatsNew"] = "One.\r\nTwo.\r\n"
        self.apple.before_submit = other
        self.submit()

    def test_a_new_build_after_a_stop_at_the_last_step(self):
        self.apple.faults = [("PATCH", "/v1/reviewSubmissions/.*", 409, {})]
        self.stops("409")
        self.apple.builds = [{"id": "b2", "attributes": {"processingState": "VALID"}}]
        self.stops("remove the version from its submission")
        self.apple.versions["new"][1] = "PREPARE_FOR_SUBMISSION"    # the owner removed it
        self.apple.drafts.clear()
        self.submit()
        self.assertEqual(self.apple.versions["new"], ["1.1.0", "WAITING_FOR_REVIEW", "b2"])

    def test_the_version_is_out_already(self):
        self.apple.versions["out"] = ["1.1.0", "READY_FOR_DISTRIBUTION", "b0"]
        self.stops("is out already, with another build")

    def test_a_draft_by_hand_with_a_manual_release(self):
        self.apple.versions["hand"] = ["1.1.0", "READY_FOR_REVIEW", "b1"]
        self.apple.release["hand"] = "MANUAL"
        self.apple.drafts["d"] = ["hand"]
        self.stops("the release after the approval .MANUAL.")

    def test_an_old_run_does_not_touch_a_newer_version(self):
        for state in ("PREPARE_FOR_SUBMISSION", "READY_FOR_DISTRIBUTION"):
            self.apple = Apple()
            self.apple.versions["newer"] = ["1.10", state, "b9"]
            self.stops("newer version 1.10")
            self.assertEqual(self.changes(), [])

    def test_a_refused_submission_stops_before_a_change(self):
        self.apple.versions["open"] = ["1.0.9", "REJECTED", "b0"]
        self.apple.refused = ["s0"]
        self.stops("App Review refused a submission")
        self.assertEqual(self.changes(), [])

    def test_an_open_step_by_hand_stops_the_submission_too(self):
        self.write({"whats_new": "x", "by_hand": ["Change the privacy label"]})
        self.stops("Change the privacy label")
        self.assertEqual(self.apple.calls, [])
        tool.submit(self.apple, self.page, APP, "1.1.0", "800.0", by_hand_done=True)
        self.assertEqual(self.apple.submitted, ["new"])

    def test_a_draft_with_something_else(self):
        self.apple.drafts["d"] = ["old"]
        self.stops("something else")

    def test_the_reasons_of_apple(self):
        self.apple.faults = [("PATCH", "/v1/reviewSubmissions/.*", 409, {"errors": [{"code": "STATE_ERROR", "detail": "Not ready.", "meta": {
            "associatedErrors": {"/v1/apps/1": [{"code": "PRIVACY", "detail": "Publish\n:::set-env ##[group]the label."}]}}}]})]
        with self.assertRaises(tool.ApiError) as caught:
            self.submit()
        self.assertIn("PRIVACY: Publish : : :set-env ## [group]the label.", str(caught.exception))

    def test_the_page_file(self):
        for page, text in (("{", "not correct JSON"), ([], "not a JSON object"), ({}, "no whats_new"), ({"whats_new": "x", "title": "y"}, "unknown fields: title"),
                           ({"whats_new": 7}, "not a text"), ({"whats_new": "x" * 4001}, "at most 4000"),
                           ({"whats_new": "x", "keywords": "é" * 51}, "at most 100"), ({"whats_new": "x", "by_hand": "y"}, "not a list")):
            with self.subTest(text):
                self.write(page)
                with self.assertRaisesRegex(tool.Stop, text):
                    tool.load_page(self.page)
        with self.assertRaisesRegex(tool.Stop, "Add the texts"):
            tool.load_page(self.page + "none")
        self.write({"whats_new": "x", "by_hand": ["Change the privacy label"]})
        with self.assertRaisesRegex(tool.Stop, "Change the privacy label"):
            tool.load_page(self.page, by_hand_done=False)
        self.assertEqual(tool.load_page(self.page, by_hand_done=True), {"whatsNew": "x"})

    def test_the_token(self):
        for _ in range(20):     # the numbers in a signature have different sizes
            self.apple.token = ""
            text, _, signature = self.apple.bearer().rpartition(".")
            raw = base64.urlsafe_b64decode(signature + "==")
            self.assertEqual(len(raw), 64)
            der = b""
            for number in (raw[:32], raw[32:]):
                number = number.lstrip(b"\0")
                number = b"\0" + number if number[0] > 127 else number
                der += bytes((2, len(number))) + number
            path = os.path.join(FOLDER, "signature")
            with open(path, "wb") as f:
                f.write(bytes((0x30, len(der))) + der)
            public = subprocess.run(["openssl", "pkey", "-in", KEY, "-pubout"], stdout=subprocess.PIPE, check=True).stdout
            with open(path + ".pub", "wb") as f:
                f.write(public)
            subprocess.run(["openssl", "dgst", "-sha256", "-verify", path + ".pub", "-signature", path], input=text.encode(),
                           stdout=subprocess.DEVNULL, check=True)


unittest.main()
