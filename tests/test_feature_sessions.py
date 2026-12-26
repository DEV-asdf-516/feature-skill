import json
import os
from pathlib import Path
import tempfile
import unittest

from tools import feature_sessions as audit


START = "2026-11-26T14:18:00+09:00"
END = "2026-12-26T14:18:00+09:00"
USAGE = dict(zip(audit.TOKEN_FIELDS, (1, 2, 30, 4)))


def call(mid, name=None, *, usage=USAGE, model="claude-opus", **args):
    content = []
    if name:
        content.append(dict(type="tool_use", id=mid, name=name, input=args))
    return dict(type="assistant", message=dict(id=mid, model=model, content=content, usage=usage))


def result(mid, error=False):
    return dict(type="user", message=dict(content=[dict(type="tool_result", tool_use_id=mid,
                                                       is_error=error, content="secret output")]))


class ClaudeAuditTests(unittest.TestCase):
    def test_context_bins_use_main_iteration_peak_and_exclude_child(self):
        one = dict(USAGE, type="message", cache_read_input_tokens=220000)
        two = {k: 2 * one[k] for k in audit.TOKEN_FIELDS}
        two["iterations"] = [one, one]
        large = dict(USAGE, cache_read_input_tokens=400000, output_tokens=501)
        self.log("control", [call("edit", "Write", file_path="src", usage=two), result("edit"),
                             call("large", usage=large), call("conflict", usage=dict(two, input_tokens=0))])
        self.log("control", [call("child", usage=large)], agent="Explore")
        row = self.report()["all"]["vanilla_edit"]["sum"]
        self.assertEqual(row["wide_requests"], 1)
        self.assertEqual(row["large_short_requests"], 1)
        self.assertEqual(row["large_short_tokens"], 440014)
        self.assertEqual(row["context_unknown"], 1)

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        self.projects = root / "projects"
        self.repo = self.projects / "group/repo"
        self.logs = root / "logs"
        for path in [self.repo / ".git", self.repo / ".agent-work", self.logs]:
            path.mkdir(parents=True)

    def log(self, sid, rows, *, agent=None, cwd=None, entry="cli"):
        path = self.logs / (sid + ".jsonl")
        if agent:
            path = self.logs / sid / "subagents" / (agent + ".jsonl")
            path.parent.mkdir(parents=True, exist_ok=True)
            path.with_suffix(".meta.json").write_text(json.dumps({"agentType": agent}))
        with path.open("w") as stream:
            for row in rows:
                item = dict(sessionId=sid, cwd=str(cwd or self.repo), timestamp=START,
                            entrypoint=entry, isSidechain=bool(agent))
                item.update(row)
                print(json.dumps(item), file=stream)
        return path

    def report(self):
        return audit.analyze(self.projects, self.logs, audit.instant(START), audit.instant(END))

    def test_streaming_dedup_advisor_child_and_exact_match(self):
        self.log("private-session", [
            call("edit", "Write", file_path="source.py", usage=None),
            call("edit", usage=dict(USAGE, iterations=[
                dict(USAGE, type="message"), dict(USAGE, type="advisor_message")])),
            result("edit"), dict(type="user", message=dict(content="<command-name>/clear</command-name>")),
            dict(call("outside"), timestamp=END), dict(call("foreign"), sessionId="other"),
            dict(call("side"), isSidechain=True), call("error", model="<synthetic>"),
        ])
        self.log("feature", [
            call("agent", "Agent", subagent_type="feature-worker-abcd"),
            call("run", "Bash", command="bash feature-run.sh --feature X --finalize"),
        ], cwd=self.projects / "group")
        self.log("feature", [call("work", "Edit", file_path="source.py"), result("work")],
                 agent="feature-worker-abcd", cwd=str(self.repo) + "-feature-X")
        self.log("feature", [call("read")], agent="Explore")
        data = self.report()
        comp = data["repos"]["group/repo"]
        self.assertEqual(comp["vanilla_edit"]["sum"]["total"], 74)
        self.assertEqual(comp["vanilla_edit"]["sum"]["without_cache_reads"], 14)
        self.assertEqual(comp["native_edit"]["sum"]["native"], 37)
        self.assertEqual(comp["native_edit"]["sum"]["parent"], 74)
        self.assertEqual(comp["native_edit"]["sum"]["other_children"], 37)
        self.assertEqual(comp["native_edit"]["sum"]["finalize_command"], 1)
        self.assertEqual(comp["matched"]["total_median_ratio"], 2)
        self.assertEqual(comp["matched"]["n"], 1)
        self.assertEqual(comp["matched"]["parent_requests_median_ratio"], 2)
        self.assertEqual(comp["matched"]["parent_tokens_per_request_median_ratio"], 0.5)
        self.assertEqual(comp["matched"]["parent_median_ratio"], 1)
        self.assertNotIn("private-session", json.dumps(data))
        self.assertNotIn("secret output", json.dumps(data))

    def test_read_only_failed_edits_and_automation_are_not_controls(self):
        self.log("read", [call("read")])
        self.log("failed", [call("bad", "Edit", file_path="src"), result("bad", True)])
        self.log("artifact", [call("a", "Write", file_path=".agent-work/request.txt"), result("a")])
        self.log("skill", [call("s", "Skill", skill="couch-review"),
                           call("w", "Edit", file_path="src"), result("w")])
        self.log("couch", [call("c", "Write", file_path="src"), result("c")],
                 cwd=self.repo / ".git/couch/review")
        self.log("script", [call("k", "Write", file_path="src"), result("k")], entry="sdk-ts")
        self.log("orphan", [call("o")], agent="feature-fixer")
        data = self.report()
        self.assertEqual(data["all"]["vanilla_edit"]["n"], 0)
        self.assertEqual(data["all"]["native_all"]["n"], 0)
        self.assertEqual(data["coverage"]["native_without_parent"], 1)
        self.assertEqual(data["native_including_unpaired"]["fixer"], 37)

    def test_copied_ids_incomplete_usage_and_model_mismatch(self):
        original = self.log("v", [call("v", "Edit", file_path="a"), result("v"),
                                  call("missing", usage=None), call("short", usage={"input_tokens": 1})])
        os.utime(original, (1, 1))  # event timestamps control inclusion
        self.log("copy", [call("v", "Edit", file_path="a"), result("v")])
        self.log("h", [call("p", "Agent", model="other", subagent_type="feature-fixer")])
        self.log("h", [call("a", "Write", file_path="a"), result("a")], agent="feature-fixer")
        data = self.report()
        self.assertEqual(data["all"]["vanilla_edit"]["n"], 1)
        self.assertEqual(data["all"]["vanilla_edit"]["sum"]["total"], 37)
        self.assertEqual(data["all"]["matched"]["n"], 0)
        self.assertEqual(data["coverage"]["copied_rows"], 1)
        self.assertEqual(data["coverage"]["missing_usage"], 1)
        self.assertEqual(data["coverage"]["incomplete_usage_parts"], 1)

    def test_sdk_and_interactive_role_totals_keep_zero_cache_fields(self):
        cold = dict(USAGE, cache_read_input_tokens=0)
        for sid, entry in [("main", "cli"), ("sdk", "sdk-ts")]:
            self.log(sid, [call(sid, "Agent", usage=cold, subagent_type="feature-worker")], entry=entry)
            self.log(sid, [call(sid + "-w", usage=cold)], agent="feature-worker")
        data = self.report()["repos"]["group/repo"]
        self.assertEqual(data["native_all"]["n"], 1)
        self.assertEqual(data["native_all"]["sum"]["cache_read_input_tokens"], 0)
        self.assertEqual(data["native_non_interactive"]["sum"]["total"], 14)
        self.assertEqual(data["native_including_unpaired"]["worker"], 14)

    def test_reused_controls_and_different_edit_counts(self):
        for sid in ("a", "b"):
            self.log(sid, [call(sid, "Agent", subagent_type="feature-worker")])
            edit = sid + "-w"
            self.log(sid, [call(edit, "Write", file_path="src"), result(edit)], agent="feature-worker")
        self.log("single", [call("v", "Edit", file_path="src"), result("v")])
        self.log("two", [call("x", "Edit", file_path="src"), result("x"),
                         call("y", "Edit", file_path="src2"), result("y")])
        data = self.report()["all"]
        self.assertEqual(data["vanilla_edit"]["n"], 2)
        self.assertEqual(data["matched"]["n"], 2)
        self.assertEqual(data["matched"]["vanilla_n"], 1)
        self.assertEqual(data["matched"]["total_median_ratio"], 2)


if __name__ == "__main__":
    unittest.main()
