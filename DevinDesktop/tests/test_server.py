from __future__ import annotations

import http.client
import json
import os
import tempfile
import threading
import unittest
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, urlsplit

from server.app import Application, Server, strict_json
from server.types import APIError, Result

TOKEN_A = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhIn0.signature_a"
TOKEN_B = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJiIn0.signature_b"


class FakeClient:
  calls: list[str] = []
  failure: APIError | None = None

  def __init__(self, *args: Any) -> None:
    pass

  def complete(self, req: Any, token: str) -> Result:
    self.calls.append(token)
    if self.failure:
      raise self.failure
    result = Result("mock hello")
    result.usage.update(input_tokens=12, output_tokens=3, cache_read_tokens=0)
    return result


class ServerTests(unittest.TestCase):
  def setUp(self) -> None:
    self.temp = tempfile.TemporaryDirectory()
    root = Path(self.temp.name)
    self.frontend = root / "frontend"
    self.frontend.mkdir()
    (self.frontend / "index.html").write_text("<html>mock frontend</html>")
    self.app = Application(root / "data", frontend=self.frontend)
    self.app.client_factory = FakeClient
    FakeClient.calls = []
    FakeClient.failure = None
    self.server = Server(("127.0.0.1", 0), self.app)
    self.worker = threading.Thread(target=self.server.serve_forever, daemon=True)
    self.worker.start()

  def tearDown(self) -> None:
    self.server.shutdown()
    self.server.server_close()
    self.worker.join()
    self.temp.cleanup()

  def call(self, method: str, path: str, body: Any = None, authenticated: bool = True, headers: dict[str, str] | None = None, raw: bytes | None = None) -> tuple[int, dict[str, str], bytes]:
    conn = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
    options = {"Authorization": "Bearer " + self.app.auth.key} if authenticated else {}
    if body is not None:
      raw = json.dumps(body).encode()
      options["Content-Type"] = "application/json"
    if headers:
      options.update(headers)
    try:
      conn.request(method, path, raw, options)
      response = conn.getresponse()
      return response.status, dict(response.getheaders()), response.read()
    finally:
      conn.close()

  def add(self, token: str = TOKEN_A) -> str:
    status, _, raw = self.call("POST", "/api/accounts/import", {"token": token})
    self.assertEqual(status, 201)
    self.assertNotIn(token.encode(), raw)
    return json.loads(raw)["account"]["id"]

  def test_public_health_and_sensitive_reads(self) -> None:
    self.assertEqual(self.call("GET", "/health", authenticated=False)[0], 200)
    for path in ("/api/status", "/api/accounts", "/api/usage", "/api/settings", "/v1/models"):
      self.assertEqual(self.call("GET", path, authenticated=False)[0], 401)
    self.assertEqual(json.loads(self.call("GET", "/api/session", authenticated=False)[2]), {"authenticated": False})
    status, _, raw = self.call("GET", "/api/status")
    self.assertEqual(status, 200)
    self.assertEqual(json.loads(raw)["web_sessions_created"], 0)
    self.assertEqual(FakeClient.calls, [])

  def test_login_cookie_origin_and_logout(self) -> None:
    origin = self.server.origin
    self.assertEqual(self.call("POST", "/api/login", {"key": self.app.auth.key}, False)[0], 403)
    self.assertEqual(self.call("POST", "/api/login", {"key": self.app.auth.key}, False, {"Origin": "https://evil.invalid"})[0], 403)
    status, headers, raw = self.call("POST", "/api/login", {"key": self.app.auth.key}, False, {"Origin": origin})
    self.assertEqual(status, 200)
    self.assertNotIn(self.app.auth.key.encode(), raw)
    cookie = headers["Set-Cookie"].split(";", 1)[0]
    self.assertIn("HttpOnly", headers["Set-Cookie"])
    self.assertIn("SameSite=Strict", headers["Set-Cookie"])
    self.assertEqual(self.call("GET", "/api/accounts", authenticated=False, headers={"Cookie": cookie})[0], 200)
    self.assertEqual(self.call("PATCH", "/api/settings", {"timeout": 10}, False, {"Cookie": cookie})[0], 403)
    self.assertEqual(self.call("PATCH", "/api/settings", {"timeout": 10}, False, {"Cookie": cookie, "Origin": origin})[0], 200)
    self.assertEqual(self.call("POST", "/api/logout", {}, False, {"Cookie": cookie, "Origin": origin})[0], 200)
    self.assertEqual(self.call("GET", "/api/accounts", authenticated=False, headers={"Cookie": cookie})[0], 401)

  def test_host_and_origin_rebinding_rejected(self) -> None:
    for headers in ({"Host": "evil.invalid"}, {"Origin": "null"}, {"Origin": self.server.origin + ".evil"}, {"Sec-Fetch-Site": "cross-site"}):
      self.assertEqual(self.call("GET", "/api/accounts", headers=headers)[0], 403)

  def test_account_management_and_local_permissions(self) -> None:
    aid = self.add()
    self.assertEqual(self.call("POST", "/api/accounts/import", {"token": TOKEN_A})[0], 409)
    status, _, raw = self.call("POST", f"/api/accounts/{aid}/toggle", {"enabled": False})
    self.assertEqual(status, 200)
    self.assertEqual(json.loads(raw)["account"]["status"], "disabled")
    self.assertEqual(self.call("POST", "/api/test", {"protocol": "chat"})[0], 503)
    self.assertEqual(self.call("DELETE", f"/api/accounts/{aid}")[0], 200)
    self.assertEqual(self.call("DELETE", f"/api/accounts/{aid}")[0], 404)
    self.assertFalse((self.app.directory / "accounts.enc").exists())
    if os.name != "nt":
      self.assertEqual((self.app.directory / "local.key").stat().st_mode & 0o777, 0o600)

  def test_rotation_and_no_retry_after_failure(self) -> None:
    self.add(TOKEN_A)
    self.add(TOKEN_B)
    payload = {"messages": [{"role": "user", "content": "secret prompt"}]}
    for _ in range(2):
      self.assertEqual(self.call("POST", "/v1/chat/completions", payload)[0], 200)
    self.assertTrue(FakeClient.calls[0].endswith(TOKEN_A))
    self.assertTrue(FakeClient.calls[1].endswith(TOKEN_B))
    FakeClient.failure = APIError("Upstream Connect error", 403, "permission_denied", "upstream_error")
    self.assertEqual(self.call("POST", "/v1/chat/completions", payload)[0], 403)
    self.assertEqual(len(FakeClient.calls), 3)
    FakeClient.failure = None
    self.assertEqual(self.call("POST", "/v1/chat/completions", payload)[0], 200)
    self.assertTrue(FakeClient.calls[-1].endswith(TOKEN_B))
    _, _, raw = self.call("GET", "/api/usage")
    value = json.loads(raw)
    self.assertEqual(value["totals"]["requests"], 4)
    self.assertEqual(value["totals"]["failed"], 1)
    self.assertEqual(value["totals"]["input_tokens"], 36)
    self.assertEqual(value["totals"]["unknown_usage_requests"], 1)
    self.assertNotIn(b"secret prompt", raw)
    self.assertNotIn(b"mock hello", raw)
    self.assertNotIn(TOKEN_A.encode(), raw)

  def test_all_public_protocol_endpoints_and_sse(self) -> None:
    self.add()
    paths = [("/v1/chat/completions", {"messages": [{"role": "user", "content": "hi"}]}),
      ("/v1/responses", {"input": "hi", "store": False}),
      ("/v1/messages", {"messages": [{"role": "user", "content": "hi"}], "max_tokens": 32})]
    for path, body in paths:
      for streaming in (False, True):
        status, headers, raw = self.call("POST", path, {**body, "stream": streaming})
        self.assertEqual(status, 200)
        self.assertIn(b"mock hello", raw)
        self.assertIn("text/event-stream" if streaming else "application/json", headers["Content-Type"])
    status, _, raw = self.call("POST", "/v1/messages", {"max_tokens": 2, "messages": [{"role": "user", "content": "hi"}]}, False, {"x-api-key": self.app.auth.key})
    self.assertEqual(status, 200)
    self.assertEqual(self.call("POST", "/api/test", {"protocol": "responses"})[0], 200)

  def test_body_limit_json_and_unsupported_fields(self) -> None:
    self.assertEqual(self.call("POST", "/api/test", raw=b"", headers={"Content-Type": "application/json", "Content-Length": str(2 * 1024 * 1024 + 1)})[0], 413)
    for raw in (b'{"x":1,"x":2}', b'{"x":NaN}', b'[]', b'{bad'):
      self.assertEqual(self.call("POST", "/api/test", raw=raw, headers={"Content-Type": "application/json"})[0], 400)
    self.assertEqual(self.call("PATCH", "/api/settings", {"mode": "bridge"})[0], 400)
    self.assertEqual(self.call("POST", "/v1/responses", {"input": "hi", "metadata": {}})[0], 400)
    self.assertEqual(FakeClient.calls, [])

  def test_static_files_never_expose_data_or_traverse(self) -> None:
    self.assertEqual(self.call("GET", "/", authenticated=False)[0], 200)
    for path in ("/../data/local.key", "/%2e%2e/data/local.key", "/.hidden", "/server/app.py"):
      self.assertEqual(self.call("GET", path, authenticated=False)[0], 404)

  def test_pkce_callback_requires_state_and_auth_to_complete(self) -> None:
    status, _, raw = self.call("POST", "/api/auth/start", {"label": "Browser account"})
    self.assertEqual(status, 200)
    value = json.loads(raw)
    self.assertFalse(value["verified_live"])
    query = parse_qs(urlsplit(value["authorize_url"]).query)
    self.assertEqual(query["code_challenge_method"], ["S256"])
    self.assertNotIn(b"verifier", raw)
    self.assertEqual(self.call("GET", "/api/auth/callback?state=wrong&code=code", authenticated=False)[0], 400)
    callback = "/api/auth/callback?state=" + query["state"][0] + "&code=fake_code"
    self.assertEqual(self.call("GET", callback, authenticated=False)[0], 200)
    self.assertEqual(self.call("GET", callback, authenticated=False)[0], 400)
    status, _, pending = self.call("GET", "/api/auth/pending/" + value["login_id"])
    self.assertEqual(json.loads(pending)["status"], "code_received")
    self.assertEqual(self.app.pool.public(), [])
    self.assertEqual(FakeClient.calls, [])


if __name__ == "__main__":
  unittest.main()
