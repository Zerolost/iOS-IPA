from __future__ import annotations

import json
import shutil
import subprocess
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import patch

from server.state import Ledger, private_write
from server.types import APIError, Result


def stamp(value: str) -> float:
  return datetime.fromisoformat(value).replace(tzinfo=timezone.utc).timestamp()


def measured(**overrides: int | None) -> Result:
  result = Result("Do not persist this answer")
  result.usage.update(input_tokens=11, output_tokens=7, cache_read_tokens=13, cache_write_tokens=5)
  result.usage.update(overrides)
  return result


class DailyUsageTests(unittest.TestCase):
  def record(self, ledger: Ledger, at: str, result: Result | None = None, error: APIError | None = None) -> None:
    with patch("server.state.time.time", return_value=stamp(at)):
      ledger.record("acc_test", "model", "chat", 0.25, result, error)

  def test_utc_boundary_sparse_days_and_snapshot_isolation(self) -> None:
    ledger = Ledger()
    self.record(ledger, "2024-02-28T23:59:59.999", measured())
    self.record(ledger, "2024-02-29T00:00:00", measured())
    self.record(ledger, "2024-02-29T18:00:00", None, APIError("error", 503))
    self.record(ledger, "2024-03-02T01:00:00", measured())
    with patch("server.state.time.time", return_value=stamp("2024-03-02T01:00:00")):
      value = ledger.public()
      self.assertEqual(value["day_timezone"], "UTC")
      self.assertEqual([row["date"] for row in value["daily"]], ["2024-02-28", "2024-02-29", "2024-03-02"])
      self.assertEqual([row["requests"] for row in value["daily"]], [1, 2, 1])
      self.assertEqual(value["daily"][1]["failed"], 1)
      self.assertEqual(value["daily"][1]["unknown_total_requests"], 1)
      self.assertEqual(value["totals"]["total_tokens"], 108)
      value["daily"][0]["requests"] = 999
      value["recent"][0]["usage"]["input_tokens"] = 999
      self.assertEqual(ledger.public()["daily"][0]["requests"], 1)
      self.assertEqual(ledger.public()["recent"][0]["usage"]["input_tokens"], 11)

  def test_cache_completeness_is_per_request_and_explicit_zero_is_observed(self) -> None:
    ledger = Ledger()
    self.assertIsNone(ledger.public()["totals"]["total_tokens"])
    self.assertEqual(ledger.public()["daily"], [])
    for result in (measured(cache_read_tokens=None), measured(cache_write_tokens=None), measured(input_tokens=None)):
      ledger.record("a", "m", "chat", 0, result, None)
    value = ledger.public()
    for row in (value["totals"], value["by_model"][0], value["by_account"][0], value["daily"][0]):
      self.assertIsNone(row["prompt_tokens"])
      self.assertIsNone(row["total_tokens"])
      self.assertEqual(row["unknown_prompt_requests"], 3)
      self.assertEqual(row["unknown_total_requests"], 3)
      self.assertEqual(row["unknown_usage_requests"], 1)
    ledger.record("a", "m", "chat", 0, measured(output_tokens=None), None)
    value = ledger.public()["totals"]
    self.assertEqual(value["prompt_tokens"], 29)
    self.assertIsNone(value["total_tokens"])
    ledger.record("a", "m", "chat", 0, measured(input_tokens=0, output_tokens=0, cache_read_tokens=0, cache_write_tokens=0), None)
    self.assertEqual(ledger.public()["totals"]["total_tokens"], 0)
    ledger.record("a", "m", "chat", 0, measured(), None)
    value = ledger.public()
    for row in (value["totals"], value["by_model"][0], value["by_account"][0], value["daily"][0]):
      self.assertEqual(row["prompt_tokens"], 58)
      self.assertEqual(row["total_tokens"], 36)
      self.assertEqual(row["unknown_total_requests"], 4)
    self.assertEqual(value["recent"][0]["usage"]["total_tokens"], 36)
    self.assertEqual(value["recent"][1]["usage"]["total_tokens"], 0)
    self.assertIsNone(value["recent"][2]["usage"]["total_tokens"])

  def test_retention_366_calendar_days_restart_and_idle_pruning(self) -> None:
    with tempfile.TemporaryDirectory() as folder:
      ledger = Ledger()
      start = stamp("2024-02-29T12:00:00")
      for index in range(367):
        with patch("server.state.time.time", return_value=start + index * 86400):
          ledger.record("a", "m", "chat", 0, measured(), None)
      path = Path(folder) / "usage.json"
      ledger.path = path
      ledger.persist()
      with patch("server.state.time.time", return_value=start + 366 * 86400):
        value = Ledger(path).public()
        self.assertEqual(len(value["daily"]), 366)
        self.assertEqual(value["daily"][0]["date"], "2024-03-01")
        self.assertEqual(value["totals"]["requests"], 367)
        self.assertEqual(value["totals"]["total_tokens"], 367 * 36)
        self.assertEqual(len(value["recent"]), 100)
        self.assertEqual(value, ledger.public())
      with patch("server.state.time.time", return_value=start + 732 * 86400):
        restored = Ledger(path)
        self.assertEqual(restored.public()["daily"], [])
        self.assertEqual(restored.public()["totals"]["requests"], 367)
      self.assertEqual(json.loads(path.read_text())["daily"], {})
      self.assertNotIn("Do not persist", path.read_text())
      self.assertEqual(path.stat().st_mode & 0o777, 0o600)

  def test_legacy_migration_preserves_counts_without_fabricating_history(self) -> None:
    with tempfile.TemporaryDirectory() as folder:
      path = Path(folder) / "usage.json"
      old = {"requests": 250, "succeeded": 249, "failed": 1, "input_tokens": 500,
        "output_tokens": 100, "cache_read_tokens": 20, "cache_write_tokens": 30, "unknown_usage_requests": 1}
      recent = {"id": "req_" + "a" * 32, "at": stamp("2024-01-01"), "account_id": "a", "model": "m",
        "protocol": "chat", "status": "ok", "duration_ms": 0, "error_code": None, "usage": measured().usage}
      private_write(path, json.dumps({"totals": old, "models": {"m": old}, "accounts": {"a": old}, "recent": [recent]}).encode())
      ledger = Ledger(path)
      value = ledger.public()
      self.assertEqual(value["daily"], [])
      for row in (value["totals"], value["by_model"][0], value["by_account"][0]):
        self.assertEqual({key: row[key] for key in old}, old)
        self.assertIsNone(row["prompt_tokens"])
        self.assertIsNone(row["total_tokens"])
        self.assertEqual(row["unknown_total_requests"], 250)
      self.assertEqual(value["recent"][0]["usage"]["total_tokens"], 36)
      ledger.record("a", "m", "chat", 0, measured(), None)
      value = Ledger(path).public()
      self.assertEqual(value["totals"]["total_tokens"], 36)
      self.assertEqual(value["totals"]["input_tokens"], 511)
      self.assertEqual(value["totals"]["unknown_total_requests"], 250)
      self.assertEqual(len(value["daily"]), 1)
      self.assertEqual(value["daily"][0]["requests"], 1)

  def test_daily_write_failure_still_returns_observation(self) -> None:
    with tempfile.TemporaryDirectory() as folder:
      ledger = Ledger(Path(folder) / "missing" / "usage.json")
      ledger.record("a", "m", "chat", 0, measured(), None)
      value = ledger.public()
      self.assertEqual(value["persistence"], "error")
      self.assertEqual(value["daily"][0]["total_tokens"], 36)
      self.assertEqual(value["totals"]["succeeded"], 1)

  @unittest.skipUnless(shutil.which("node"), "Node.js needed for compiled frontend regression")
  def test_compiled_frontend_nullable_totals_calendar_gaps_and_zero(self) -> None:
    script = r'''
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync('frontend/app.js', 'utf8').replace('void boot();', '');
const context = vm.createContext({
  URLSearchParams, location: { search: '', origin: 'http://localhost' },
  document: { addEventListener() {}, getElementById() { return { addEventListener() {} }; } },
  window: { addEventListener() {}, setInterval() {} },
});
vm.runInContext(source, context);
function run(code) { return vm.runInContext(code, context); }
assert.equal(run('recentTokens({usage:{input_tokens:11,output_tokens:7,cache_read_tokens:13,cache_write_tokens:5}})'), 36);
assert.equal(run('recentTokens({usage:{input_tokens:11,output_tokens:7,cache_read_tokens:13}})'), null);
assert.equal(run('recentTokens({usage:{input_tokens:11,output_tokens:7,cache_read_tokens:13,cache_write_tokens:5,total_tokens:null}})'), null);
assert.equal(run('recentTokens({usage:{total_tokens:0}})'), 0);
run('state.usage={totals:{input_tokens:11,output_tokens:7,cache_read_tokens:13,cache_write_tokens:5,prompt_tokens:null,total_tokens:null}}');
const cards = run('usageMetrics()');
assert.match(cards, /已报告 Token[^]*?metric-value">—<\/div>/);
assert.match(cards, /输入 Token（含缓存）[^]*?metric-value">—<\/div>/);
assert.match(run('usageTable([{input_tokens:11,prompt_tokens:null,requests:1}], "model")'), /<td>1<\/td><td>—<\/td>/);
run(`state.usage={daily:[{date:'2024-03-01',requests:1,prompt_tokens:0,output_tokens:null},{date:'2024-03-03',requests:1,prompt_tokens:29,output_tokens:7}]}`);
const days = JSON.parse(run('JSON.stringify(dailyWindow(new Date("2024-03-04T00:30:00Z")))'));
assert.equal(days.length, 7);
assert.equal(days[0].date, '2024-02-27');
assert.equal(days[6].date, '2024-03-04');
assert.equal(days[3].prompt_tokens, 0);
assert.deepEqual(days[4], {date:'2024-03-02'});
run('dailyWindow=()=>'+JSON.stringify(days));
const chart = run('chart()');
assert.equal((chart.match(/<circle /g)||[]).length, 3);
assert.equal((chart.match(/<polyline /g)||[]).length, 0);
assert.equal((chart.match(/<polygon /g)||[]).length, 0);
assert.match(chart, /cy="165.0"/);
assert.match(chart, /UTC · 未知留空/);
assert.match(chart, /输出 —/);
console.log('Compiled frontend: cards, recent cache totals, UTC gaps and zero passed');
'''
    completed = subprocess.run(["node", "-e", script], cwd=Path(__file__).resolve().parents[1], capture_output=True, text=True, timeout=30)
    self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)


if __name__ == "__main__":
  unittest.main()
