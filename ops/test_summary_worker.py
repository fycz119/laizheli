#!/usr/bin/env python3
import io
import json
import os
import sys
import tempfile
import threading
import unittest
from contextlib import contextmanager, redirect_stdout
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import summary_worker as worker  # noqa: E402


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):  # noqa: N802
        if self.path == "/ok":
            body = b"<html><body>hello</body></html>"
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif self.path == "/redirect-ok":
            self.send_response(302)
            self.send_header("Location", "/ok")
            self.end_headers()
        elif self.path == "/redirect-private":
            self.send_response(302)
            self.send_header("Location", "http://169.254.169.254/latest/meta-data/")
            self.end_headers()
        elif self.path == "/redirect-loop":
            self.send_response(302)
            self.send_header("Location", "/redirect-loop")
            self.end_headers()
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, *args):
        pass


class UrlPolicyTest(unittest.TestCase):
    def assertRejected(self, url, reason=None, **kwargs):
        with self.assertRaises(worker.UrlRejected) as cm:
            worker.validate_url(url, **kwargs)
        if reason:
            self.assertEqual(cm.exception.reason, reason)
        return cm.exception

    def test_default_registry_paths_include_production_shared(self):
        with patch.dict(os.environ, {"SUMMARY_SOURCES_JSON": ""}):
            paths = worker._registry_paths()
        self.assertIn("/opt/newsnow/shared/sources.json", paths)
        self.assertIn("/opt/newsnow/shared/pre-sources.ts", paths)

    def test_parse_summary_ignores_trailing_data(self):
        text = '{"tldr":"x","points":["a"],"impact":"i","deepdive":[{"point":"p","detail":"d"}]}\n{"extra":1}'
        tldr, points, impact, deepdive = worker.parse_summary(text)
        self.assertEqual(tldr, "x")
        self.assertEqual(points, ["a"])
        self.assertEqual(impact, "i")
        self.assertEqual(len(deepdive), 1)

    def test_parse_summary_skips_preamble_json(self):
        text = '{"note":"preamble"}\n```json\n{"tldr":"y","points":["b"],"impact":"j","deepdive":[]}\n```'
        tldr, points, impact, deepdive = worker.parse_summary(text)
        self.assertEqual(tldr, "y")
        self.assertEqual(points, ["b"])
        self.assertEqual(impact, "j")
        self.assertEqual(deepdive, [])

    @contextmanager
    def resolve_to(self, *addresses):
        with patch.object(worker, "_resolve", return_value=list(addresses)):
            yield

    def test_allows_known_source_hosts(self):
        for url in [
            "https://techcrunch.com/2025/01/01/ai/",
            "https://www.theverge.com/ai/1",
            "https://www.qbitai.com/2025/01/1.html",
            "http://36kr.com/p/1",
            "https://www.reddit.com/r/LocalLLaMA/comments/1/x/",
            "https://news.ycombinator.com/item?id=1",
        ]:
            with self.subTest(url=url), self.resolve_to("93.184.216.34"):
                validated = worker.validate_url(url)
                self.assertEqual(validated.host, worker.urlsplit(url).hostname)

    def test_rejects_unknown_domain_by_default(self):
        with patch.object(worker, "_resolve") as resolve:
            self.assertRejected("https://example.com/a", "host_not_allowed")
            resolve.assert_not_called()

    def test_extra_allowed_hosts_env(self):
        with patch.dict(os.environ, {"SUMMARY_ALLOWED_HOSTS": "example.com"}), self.resolve_to("93.184.216.34"):
            validated = worker.validate_url("https://sub.example.com/a")
            self.assertEqual(validated.host, "sub.example.com")

    def test_rejects_non_http_schemes(self):
        for url in ["file:///etc/passwd", "gopher://techcrunch.com/_x", "ftp://techcrunch.com/a", "javascript:alert(1)"]:
            with self.subTest(url=url):
                self.assertRejected(url, "scheme")

    def test_rejects_userinfo_and_overlong_and_port(self):
        self.assertRejected("https://user:pass@techcrunch.com/a", "userinfo")
        self.assertRejected("https://techcrunch.com@evil.com/a", "userinfo")
        self.assertRejected("https://techcrunch.com/" + "a" * 2100, "too_long")
        self.assertRejected("https://techcrunch.com:8443/a", "port")

    def test_rejects_blocked_ip_literals_even_with_allow_any(self):
        with patch.dict(os.environ, {"SUMMARY_ALLOW_ANY_PUBLIC_URL": "1"}):
            for url in [
                "http://127.0.0.1/",
                "http://10.0.0.1/",
                "http://172.16.0.1/",
                "http://172.31.255.255/",
                "http://192.168.1.1/",
                "http://169.254.169.254/latest/meta-data/",
                "http://0.0.0.0/",
                "http://100.64.0.1/",
                "http://224.0.0.1/",
                "http://[::1]/",
                "http://[fc00::1]/",
                "http://[fe80::1]/",
                "http://[::ffff:127.0.0.1]/",
                "http://[64:ff9b::a9fe:a9fe]/",
            ]:
                with self.subTest(url=url):
                    self.assertRejected(url, "blocked_ip")

    def test_public_ip_only_with_allow_any(self):
        self.assertRejected("http://8.8.8.8/", "host_not_allowed")
        with patch.dict(os.environ, {"SUMMARY_ALLOW_ANY_PUBLIC_URL": "1"}):
            self.assertEqual(worker.validate_url("http://8.8.8.8/").ip, "8.8.8.8")

    def test_rejects_hostname_resolving_to_private_or_mixed(self):
        for addrs in (["10.1.2.3"], ["::1"], ["fc00::1"], ["fe80::1"], ["93.184.216.34", "127.0.0.1"]):
            with self.subTest(addrs=addrs), self.resolve_to(*addrs):
                self.assertRejected("https://techcrunch.com/a", "blocked_ip")

    def test_rejects_dns_failure(self):
        with patch.object(worker, "_resolve", side_effect=worker.UrlRejected("dns_lookup_failed", "x")):
            self.assertRejected("https://techcrunch.com/a", "dns_lookup_failed")

    def test_is_safe_ip(self):
        for addr in ["8.8.8.8", "93.184.216.34", "2606:4700:4700::1111"]:
            self.assertTrue(worker.is_safe_ip(addr), addr)
        for addr in ["127.0.0.1", "10.0.0.1", "169.254.169.254", "100.64.0.1", "224.0.0.1", "0.0.0.0", "::1", "::", "fc00::1", "fe80::1", "ff02::1", "::ffff:127.0.0.1", "64:ff9b::7f00:1"]:
            self.assertFalse(worker.is_safe_ip(addr), addr)

    def test_reject_log_and_result_do_not_store_secret_url(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(worker, "SUMMARIES", tmp):
            out = io.StringIO()
            secret_url = "https://techcrunch.com/a?token=SECRET"
            with redirect_stdout(out):
                worker._reject_result("k", secret_url, worker.UrlRejected("blocked_ip", "techcrunch.com"))
            text = out.getvalue()
            self.assertNotIn("SECRET", text)
            self.assertNotIn(secret_url, text)
            self.assertIn("hash=", text)
            with open(os.path.join(tmp, "k.json"), encoding="utf-8") as f:
                stored = json.load(f)
            self.assertEqual(stored["error"], "url rejected")
            self.assertNotIn("url", stored)


class SafeFetchIntegrationTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        cls.port = cls.server.server_address[1]
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join(timeout=2)

    @contextmanager
    def local_policy(self):
        original = worker.is_safe_ip

        def allow_loopback_only(ip):
            if ip == "127.0.0.1":
                return True
            return original(ip)

        env = {"SUMMARY_ALLOW_ANY_PUBLIC_URL": "1", "SUMMARY_ALLOWED_PORTS": f"80,443,{self.port}"}
        with patch.dict(os.environ, env), \
                patch.object(worker, "is_safe_ip", side_effect=allow_loopback_only):
            yield

    def test_fetches_ok_and_follows_safe_redirect(self):
        with self.local_policy():
            html = worker.safe_fetch(f"http://127.0.0.1:{self.port}/redirect-ok")
        self.assertIn("hello", html)

    def test_rejects_redirect_to_metadata_ip(self):
        with self.local_policy():
            with self.assertRaises(worker.UrlRejected) as cm:
                worker.safe_fetch(f"http://127.0.0.1:{self.port}/redirect-private")
        self.assertEqual(cm.exception.reason, "blocked_ip")

    def test_limits_redirect_count(self):
        with self.local_policy():
            with self.assertRaises(worker.UrlRejected) as cm:
                worker.safe_fetch(f"http://127.0.0.1:{self.port}/redirect-loop")
        self.assertEqual(cm.exception.reason, "too_many_redirects")

    def test_normal_policy_still_rejects_loopback_fetch(self):
        env = {"SUMMARY_ALLOW_ANY_PUBLIC_URL": "1", "SUMMARY_ALLOWED_PORTS": f"80,443,{self.port}"}
        with patch.dict(os.environ, env):
            with self.assertRaises(worker.UrlRejected) as cm:
                worker.safe_fetch(f"http://127.0.0.1:{self.port}/ok")
        self.assertEqual(cm.exception.reason, "blocked_ip")


if __name__ == "__main__":
    unittest.main()
