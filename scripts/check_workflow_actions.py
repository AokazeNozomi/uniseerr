#!/usr/bin/env python3
"""Verify GitHub Actions workflows use 40-char SHA pins and Node >= min_node."""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path

FULL_SHA_PATTERN = re.compile(r"^[0-9a-f]{40}$")
USES_LINE_PATTERN = re.compile(
    r"^(?!\s*#).*?\buses:\s*['\"]?([^'\"\s#]+)['\"]?(?:\s+#\s*(.*))?$"
)
USING_PATTERN = re.compile(r"^\s*using:\s*['\"]?([^'\"\r\n#]+)", re.MULTILINE)
NODE_RUNTIME_PATTERN = re.compile(r"^node(\d+)$")
VERSION_COMMENT_PATTERN = re.compile(r"^v\d+")


@dataclass(frozen=True)
class ActionReference:
    repo: str
    subpath: str
    ref: str

    @property
    def label(self) -> str:
        path_suffix = f"/{self.subpath}" if self.subpath else ""
        return f"{self.repo}{path_suffix}@{self.ref}"


def parse_action_reference(raw_spec: str) -> ActionReference | None:
    """Return an ActionReference for remote GitHub actions, else None."""
    if raw_spec.startswith("./") or raw_spec.startswith("docker://"):
        return None
    if "@" not in raw_spec:
        return None
    target, ref = raw_spec.rsplit("@", 1)
    parts = target.split("/")
    if len(parts) < 2:
        return None
    repo = f"{parts[0]}/{parts[1]}"
    subpath = "/".join(parts[2:])
    return ActionReference(repo=repo, subpath=subpath, ref=ref)


def extract_uses_lines(text: str) -> list[tuple[int, str, str]]:
    """Extract (line_number, raw_spec, trailing_comment) tuples from YAML text."""
    results: list[tuple[int, str, str]] = []
    for line_number, line in enumerate(text.splitlines(), start=1):
        match = USES_LINE_PATTERN.match(line)
        if not match:
            continue
        raw_spec = match.group(1).strip()
        comment = (match.group(2) or "").strip()
        results.append((line_number, raw_spec, comment))
    return results


def fetch_action_manifest(
    action: ActionReference,
    token: str | None,
    cache: dict[ActionReference, tuple[str, list[ActionReference]]],
) -> tuple[str, list[ActionReference]]:
    """Fetch and parse runs.using and nested composite uses for an action."""
    if action in cache:
        return cache[action]

    headers = {
        "Accept": "application/vnd.github+json",
        "User-Agent": "uniseerr-workflow-action-policy",
    }
    if token:
        headers["Authorization"] = f"Bearer {token}"

    last_error: Exception | None = None
    for manifest_name in ("action.yml", "action.yaml"):
        manifest_path = (
            f"{action.subpath}/{manifest_name}" if action.subpath else manifest_name
        )
        url = (
            f"https://api.github.com/repos/{action.repo}/contents/"
            f"{manifest_path}?ref={action.ref}"
        )
        for attempt in range(3):
            request = urllib.request.Request(url, headers=headers)
            try:
                with urllib.request.urlopen(request, timeout=20) as response:
                    payload = json.loads(response.read().decode("utf-8"))
                encoded = payload.get("content", "")
                text = base64.b64decode(encoded).decode("utf-8", "replace")
                using_match = USING_PATTERN.search(text)
                if not using_match:
                    raise RuntimeError(
                        f"Missing runs.using in {action.label} ({manifest_path})"
                    )
                runtime = using_match.group(1).strip()
                nested: list[ActionReference] = []
                if runtime == "composite":
                    for _, nested_spec, _ in extract_uses_lines(text):
                        parsed_nested = parse_action_reference(nested_spec)
                        if parsed_nested is not None:
                            nested.append(parsed_nested)
                result = (runtime, nested)
                cache[action] = result
                return result
            except urllib.error.HTTPError as error:
                if error.code == 404:
                    last_error = error
                    break
                last_error = error
                if error.code < 500 or attempt == 2:
                    raise RuntimeError(
                        f"GitHub API HTTP {error.code} fetching {action.label} "
                        f"({manifest_path})"
                    ) from error
                time.sleep(1.5 * (attempt + 1))
            except urllib.error.URLError as error:
                last_error = error
                if attempt == 2:
                    raise RuntimeError(
                        f"Network error fetching {action.label} ({manifest_path}): "
                        f"{error}"
                    ) from error
                time.sleep(1.5 * (attempt + 1))

    raise RuntimeError(
        f"Could not find action.yml or action.yaml for {action.label}: {last_error}"
    )


def inspect_runtime(
    action: ActionReference,
    min_node: int,
    token: str | None,
    cache: dict[ActionReference, tuple[str, list[ActionReference]]],
    summary: dict[ActionReference, str],
    visiting: set[ActionReference],
) -> list[str]:
    """Recursively validate action runtime and any nested composite actions."""
    if action in visiting:
        return []
    visiting.add(action)
    violations: list[str] = []
    try:
        runtime, nested_actions = fetch_action_manifest(action, token, cache)
        summary[action] = runtime
        node_match = NODE_RUNTIME_PATTERN.match(runtime)
        if node_match:
            version = int(node_match.group(1))
            if version < min_node:
                violations.append(
                    f"{action.label} uses {runtime} (minimum required: node{min_node})"
                )
        elif runtime == "composite":
            for nested in nested_actions:
                nested_violations = inspect_runtime(
                    nested, min_node, token, cache, summary, visiting
                )
                for violation in nested_violations:
                    violations.append(f"{action.label} -> {violation}")
        elif runtime != "docker":
            violations.append(
                f"{action.label} uses unsupported runtime '{runtime}'"
            )
    finally:
        visiting.discard(action)
    return violations


def check_workflows(workflow_dir: Path, min_node: int, token: str | None) -> int:
    """Validate all workflow YAML files in workflow_dir."""
    workflow_files = sorted(
        list(workflow_dir.glob("*.yml")) + list(workflow_dir.glob("*.yaml"))
    )
    if not workflow_files:
        print(f"No workflow files found in {workflow_dir}", file=sys.stderr)
        return 1

    cache: dict[ActionReference, tuple[str, list[ActionReference]]] = {}
    summary: dict[ActionReference, str] = {}
    violations: list[str] = []
    checked_actions: set[ActionReference] = set()

    for workflow_file in workflow_files:
        text = workflow_file.read_text(encoding="utf-8")
        for line_number, raw_spec, comment in extract_uses_lines(text):
            action = parse_action_reference(raw_spec)
            if action is None:
                continue
            location = f"{workflow_file.as_posix()}:{line_number}"
            if not FULL_SHA_PATTERN.match(action.ref):
                violations.append(
                    f"{location}: {raw_spec} is not pinned to a 40-char commit SHA"
                )
            if not VERSION_COMMENT_PATTERN.match(comment):
                violations.append(
                    f"{location}: {raw_spec} is missing a trailing '# vX.Y.Z' comment"
                )
            checked_actions.add(action)

    for action in sorted(checked_actions, key=lambda item: item.label):
        try:
            action_violations = inspect_runtime(
                action, min_node, token, cache, summary, set()
            )
            violations.extend(action_violations)
        except RuntimeError as error:
            violations.append(str(error))

    print(f"Checked {len(workflow_files)} workflow files (minimum runtime: node{min_node}):")
    for action in sorted(summary, key=lambda item: item.label):
        print(f"  {action.label:75} {summary[action]}")

    if violations:
        print("\nWorkflow action policy violations:", file=sys.stderr)
        for violation in violations:
            print(f"  - {violation}", file=sys.stderr)
        return 1

    print(
        f"\nAll {len(summary)} resolved actions satisfy SHA pinning and node{min_node}+ policy."
    )
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Verify GitHub Actions SHA pinning and minimum Node runtime."
    )
    parser.add_argument(
        "--workflows-dir",
        type=Path,
        default=Path(".github/workflows"),
        help="Path to GitHub Actions workflows directory.",
    )
    parser.add_argument(
        "--min-node",
        type=int,
        default=24,
        help="Minimum allowed Node runtime major version for actions.",
    )
    args = parser.parse_args()
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN") or None
    return check_workflows(args.workflows_dir, args.min_node, token)


if __name__ == "__main__":
    raise SystemExit(main())
