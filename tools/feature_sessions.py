#!/usr/bin/env python3
"""Compare local Claude Code sessions. Output aggregates only, never log bodies or IDs.

One observation includes each parent's and its children's requests in [start, end).
The native cohort requires an interactive dispatch and a recorded feature role.
Controls exclude observed skill, runner and automation signals. Matching uses
repository, most frequent parent model and distinct confirmed file edits. Shell
edits and task complexity are unobserved. A session may span multiple tasks.
"""

import argparse
import json
import os
import re
from collections import Counter, defaultdict
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path
from statistics import median


TOKEN_FIELDS = ("input_tokens", "cache_creation_input_tokens",
                "cache_read_input_tokens", "output_tokens")
ROLE = re.compile(r"feature-(worker|designer|reviewer|validator|fixer)(?:-[0-9a-f]+)?$")
INTERACTIVE = {"claude-desktop", "claude-vscode", "cli"}
BUILTINS = {"clear", "compact", "autocompact", "model", "advisor", "usage", "usage-credits", "mcp"}
EDIT_TOOLS = {"Edit", "Write", "MultiEdit", "NotebookEdit"}
# A launch signal alone cannot promote a session to the native cohort.
RUN = re.compile(r"""(?:feature-run\.sh|feature-skill["']?\s+run)["']?\s+[^\n]*--feature(?:=|\s)""")
IGNORED = {".git", ".agent-work", "node_modules", "target", ".venv", "venv"}


def instant(value):
    dt = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if dt.tzinfo is None:
        raise ValueError("include an explicit UTC offset")
    return dt


def repositories(root):
    """Stop at Git roots, excluding linked worktrees, fixture repos and archives."""
    result = {}
    for path, dirs, files in os.walk(root):
        if ".git" in dirs or ".git" in files:
            if ".git" in dirs and ".agent-work" in dirs:
                result[path] = str(Path(path).relative_to(root))
            dirs.clear()
        else:
            dirs[:] = [name for name in dirs if name not in IGNORED]
    return result


def locate(path, repos):
    """Map normal, deleted sibling feature and Claude worktree paths to one repo."""
    path = os.path.normpath(path)
    for root, repo in repos.items():
        if path == root or path.startswith((root + "/", root + "-feature-")):
            rel = path[len(root):].lstrip("/")
            if path.startswith(root + "-feature-"):
                rel = rel.partition("/")[2]
            rel = re.sub(r"^\.claude/worktrees/[^/]+/?", "", rel)
            return repo, rel
    return None, ""


def counts(usage, stats):
    """Top-level usage already includes iterations of type message."""
    tokens = Counter()
    if not isinstance(usage, dict):
        stats["missing_usage"] += 1
        return tokens
    parts = [usage]
    iterations = usage.get("iterations")
    if iterations is not None and not isinstance(iterations, list):
        stats["invalid_iterations"] += 1
        iterations = []
    for item in iterations or ():
        kind = item.get("type") if isinstance(item, dict) else None
        if kind == "advisor_message":
            parts.append(item)
            stats["advisor_iterations"] += 1
        elif kind != "message":
            stats["unknown_iterations"] += 1
    for part in parts:
        if not all(type(part.get(k)) is int and part[k] >= 0 for k in TOKEN_FIELDS):
            stats["incomplete_usage_parts"] += 1
            continue
        tokens.update({k: part[k] for k in TOKEN_FIELDS})
    return tokens


def parent_context(usage, parts):
    """Count requests by largest main iteration, never by a sum across calls."""
    if not parts:
        return Counter()
    unknown = Counter(context_unknown=1)
    if not isinstance(usage, dict) or not all(type(usage.get(k)) is int and usage[k] >= 0
                                            for k in TOKEN_FIELDS):
        return unknown
    iterations = usage.get("iterations")
    if iterations is not None and not isinstance(iterations, list):
        return unknown
    main = [it for it in iterations if isinstance(it, dict) and it.get("type") == "message"] if iterations else [usage]
    if (not main or not all(type(it.get(k)) is int and it[k] >= 0 for it in main for k in TOKEN_FIELDS)
            or any(sum(it[k] for it in main) != usage[k] for k in TOKEN_FIELDS)):
        return unknown
    peak = max(sum(it[k] for k in TOKEN_FIELDS[:-1]) for it in main)
    result = Counter()
    if peak >= 400000:
        result.update(wide_requests=1, wide_tokens=sum(parts.values()))
    if peak >= 200000 and parts["output_tokens"] <= 500:
        result.update(large_short_requests=1, large_short_tokens=sum(parts.values()))
    return result


@dataclass
class Session:
    parent: Counter = field(default_factory=Counter)
    children: Counter = field(default_factory=Counter)
    native: Counter = field(default_factory=Counter)
    models: Counter = field(default_factory=Counter)
    context: Counter = field(default_factory=Counter)
    entry: str = ""
    repo: str = ""
    targets: set = field(default_factory=set)
    edits: set = field(default_factory=set)
    flags: set = field(default_factory=set)

    def tool(self, block, cwd, pending, child):
        tool = block.get("name")
        args = block.get("input") or {}
        if not isinstance(tool, str) or not isinstance(args, dict):
            self.flags.add("invalid_tool")
            return
        path = args.get("file_path") or args.get("notebook_path") or ""
        if not isinstance(path, str):
            self.flags.add("invalid_path")
            return
        if tool in EDIT_TOOLS and path and isinstance(block.get("id"), str) and block["id"]:
            pending[block["id"]] = os.path.join(cwd, path)
        if tool == "Skill":
            self.flags.add("skill")
        if not child and tool in {"Task", "Agent"} and ROLE.fullmatch(str(args.get("subagent_type"))):
            self.flags.add("dispatch")
        if tool == "Bash":
            cmd = str(args.get("command") or "")
            if RUN.search(cmd):
                self.flags.add("runner")
                if not child and "--finalize" in cmd:
                    self.flags.add("finalize")
            if re.search(r"""feature-patch|feature-skill["']?\s+entry\b|couch[- ]toss|\.agent-work/""", cmd):
                self.flags.add("automation")
        if ".agent-work/" in path:
            self.flags.add("automation")


def read_log(path, start, end, root, repos, sessions, seen, roles, stats):
    child = path.parent.name == "subagents"
    sid = path.parent.parent.name if child else path.stem
    role = None
    meta = path.with_suffix(".meta.json")
    if child and meta.is_file():
        try:
            agent = json.loads(meta.read_bytes()).get("agentType")
            role = ROLE.fullmatch(agent or "")
        except (ValueError, OSError, AttributeError, TypeError):
            stats["invalid_metadata"] += 1

    # Streaming fragments share message.id. Keep all tool blocks and the final
    # usage, then deduplicate forked transcript copies across files as well.
    requests, pending = {}, {}
    session = sessions[sid]
    repo = None
    with path.open("rb") as stream:
        for line in stream:
            if b'"assistant"' not in line and b'"user"' not in line:
                continue
            try:
                row = json.loads(line)
            except ValueError:
                stats["malformed_candidates"] += 1
                continue
            if not isinstance(row, dict) or row.get("type") not in ("assistant", "user"):
                continue
            if row.get("sessionId") not in (None, "", sid) or (row.get("isSidechain") and not child):
                stats["foreign_rows"] += 1
                continue
            try:
                if not start <= instant(row["timestamp"]) < end:
                    continue
            except (KeyError, AttributeError, TypeError, ValueError):
                stats["invalid_timestamp"] += 1
                continue
            cwd = row.get("cwd") or ""
            if not isinstance(cwd, str) or not cwd.startswith(root + "/") or IGNORED.intersection(Path(cwd).parts):
                continue
            msg = row.get("message") or {}
            if not isinstance(msg, dict):
                stats["invalid_message"] += 1
                continue
            content = msg.get("content") or []
            if row["type"] == "user":
                if isinstance(content, str) and any(
                    name not in BUILTINS for name in re.findall(r"<command-name>/([^<]+)</command-name>", content)
                ):
                    session.flags.add("skill")
                if isinstance(content, list):
                    for b in content:
                        if isinstance(b, dict) and b.get("type") == "tool_result" and not b.get("is_error"):
                            edited = pending.pop(str(b.get("tool_use_id")), None)
                            if edited:
                                target, rel = locate(edited, repos)
                                if target and rel and not IGNORED.intersection(Path(rel).parts):
                                    session.edits.add((target, rel))
                continue
            if msg.get("model") == "<synthetic>" or row.get("isApiErrorMessage"):
                continue
            mid = msg.get("id")
            if not isinstance(mid, str) or not mid:
                stats["unidentified_rows"] += 1
                continue
            if mid in seen:
                stats["copied_rows"] += 1
                continue
            if repo is None:
                repo, _ = locate(cwd, repos)
            if not child:
                session.entry = str(row.get("entrypoint") or session.entry)
                session.repo = session.repo or repo
            requests[mid] = (str(msg.get("model") or ""), msg.get("usage"))
            if isinstance(content, list):
                for block in content:
                    if isinstance(block, dict) and block.get("type") == "tool_use":
                        session.tool(block, cwd, pending, child)
    seen.update(requests)
    tokens = Counter()
    for model, usage in requests.values():
        parts = counts(usage, stats)
        tokens.update(parts)
        if not child and parts:
            session.models[model] += 1
            session.context.update(parent_context(usage, parts))
    if not sum(tokens.values()):
        return
    stats["requests"] += len(requests)
    if child:
        session.children.update(tokens)
        if role:
            session.native.update(tokens)
            if repo:
                session.targets.add(repo)
            roles[repo][role[1]].update(tokens)
    else:
        session.parent.update(tokens)


def measurement(session):
    usage = session.parent + session.children
    total = sum(usage.values())
    requests = sum(session.models.values())
    return dict({k: usage[k] for k in TOKEN_FIELDS}, **{k: session.context[k] for k in CONTEXT_METRICS},
                total=total, without_cache_reads=total - usage["cache_read_input_tokens"],
                parent=sum(session.parent.values()), native=sum(session.native.values()),
                parent_requests=requests, parent_cache_reads=session.parent['cache_read_input_tokens'],
                parent_tokens_per_request=sum(session.parent.values()) / requests if requests else 0,
                other_children=sum(session.children.values()) - sum(session.native.values()),
                files=len(session.edits), finalize_command=int("finalize" in session.flags))


# Match individual metrics within each stratum. Medians of ratios do not
# generally factor into the product of the request and context medians.
PAIR_METRICS = ("total", "without_cache_reads", "parent", "parent_requests",
                "parent_tokens_per_request", "parent_cache_reads")
CONTEXT_METRICS = ("wide_requests", "wide_tokens", "large_short_requests",
                   "large_short_tokens", "context_unknown")


def summary(rows):
    if not rows:
        return {"n": 0}
    keys = (*TOKEN_FIELDS, *PAIR_METRICS, "native", "other_children", "files", *CONTEXT_METRICS)
    return {
        "n": len(rows),
        "sum": {k: sum(r[k] for r in rows) for k in (*keys, "finalize_command") if k != "parent_tokens_per_request"},
        "median": {k: median(r[k] for r in rows) for k in keys},
    }


def compare(sessions, repos, stats):
    groups = defaultdict(lambda: defaultdict(list))
    controls = defaultdict(list)
    features = []
    for session in sessions.values():
        if not session.parent:
            if session.native:
                stats["native_without_parent"] += 1
            continue
        repo = session.repo
        if session.native:
            if len(session.targets) > 1:
                stats["multi_repo_native"] += 1
                continue
            repo = next(iter(session.targets), repo)
        if session.entry not in INTERACTIVE:
            stats["non_interactive"] += 1
            if session.native and repo:
                groups[repo]["native_non_interactive"].append(measurement(session))
            continue
        if session.native and "dispatch" not in session.flags:
            stats["native_without_dispatch"] += 1
            continue
        if not session.native and session.flags:
            stats["other_skill_or_automation"] += 1
            continue
        if not session.native and not session.edits:
            stats["no_confirmed_edit"] += 1
            continue
        if not repo:
            stats["outside_repos"] += 1
            continue
        row = measurement(session)
        key = (repo, session.models.most_common(1)[0][0], row["files"])
        if session.native:
            groups[repo]["native_all"].append(row)
        if not row["files"] or any(r != repo for r, _ in session.edits):
            stats["no_single_repo_edit"] += 1
            continue
        if session.native:
            features.append((key, row))
            groups[repo]["native_edit"].append(row)
        else:
            controls[key].append(row)
            groups[repo]["vanilla_edit"].append(row)

    for key, row in features:
        if key not in controls:
            continue
        ratio = {}
        for k in PAIR_METRICS:
            base = median(r[k] for r in controls[key])
            if base:
                ratio[k] = row[k] / base
        groups[key[0]]["matched"].append(ratio)
    for key in set(k for k, _ in features):
        groups[key[0]]["controls"].extend(controls.get(key, ()))

    def report(group):
        out = {k: summary(group[k]) for k in ["native_all", "native_non_interactive", "native_edit", "vanilla_edit"]}
        matched = group["matched"]
        out["matched"] = {"n": len(matched), "vanilla_n": len(group["controls"])}
        if matched:
            for k in PAIR_METRICS:
                ratios = [r[k] for r in matched if k in r]
                if ratios:
                    out["matched"][k + "_median_ratio"] = round(median(ratios), 3)
        return out

    by_repo = {r: report(groups[r]) for r in sorted(repos.values())}
    combined = defaultdict(list)
    for group in groups.values():
        for key, values in group.items():
            combined[key].extend(values)
    return {"all": report(combined), "repos": by_repo}


def analyze(projects, logs, start, end):
    repos = repositories(projects)
    sessions, seen = defaultdict(Session), set()
    roles, stats = defaultdict(lambda: defaultdict(Counter)), Counter()
    # Earlier primary files take precedence over later copies of a conversation.
    paths = sorted(logs.rglob("*.jsonl"), key=lambda p: (p.stat().st_mtime_ns, str(p)))
    for path in paths:
        read_log(path, start, end, str(projects), repos, sessions, seen, roles, stats)
    out = compare(sessions, repos, stats)
    totals = Counter()
    for repo, entry in out["repos"].items():
        entry["native_including_unpaired"] = {k: sum(v.values()) for k, v in roles[repo].items()}
        totals.update(entry["native_including_unpaired"])
    out.update(start=start.isoformat(), end_exclusive=end.isoformat(), logs_scanned=len(paths),
               coverage=dict(stats), native_including_unpaired=dict(totals))
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--projects", type=Path, required=True, help="Directory containing Git repositories")
    parser.add_argument("--logs", type=Path, default=Path.home() / ".claude/projects")
    parser.add_argument("--start", type=instant, required=True)
    parser.add_argument("--end", type=instant, required=True)
    args = parser.parse_args()
    if args.end <= args.start or not args.projects.is_dir() or not args.logs.is_dir():
        parser.error("require existing directories and --start before --end")
    print(json.dumps(analyze(args.projects.resolve(), args.logs.resolve(), args.start, args.end),
                     indent=2, sort_keys=True, ensure_ascii=False))


if __name__ == "__main__":
    main()
