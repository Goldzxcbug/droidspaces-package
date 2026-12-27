#!/usr/bin/env python3
"""Static checks for the Hangover Wine workflow migration."""

from __future__ import annotations

import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile

import yaml


ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOWS = ROOT / ".github" / "workflows"
PRODUCTION = WORKFLOWS / "build-wine.yml"
failures: list[str] = []


def check(condition: bool, message: str) -> None:
    if not condition:
        failures.append(message)


def load(path: pathlib.Path):
    data = yaml.safe_load(path.read_text())
    assert isinstance(data, dict), path
    return data


def triggers(data):
    return data.get("on", data.get(True))


def job_steps(data, name: str):
    return data["jobs"][name].get("steps", [])


def shell_runs(data):
    for job_name, job in data["jobs"].items():
        for index, step in enumerate(job.get("steps", [])):
            run = step.get("run")
            if isinstance(run, str):
                yield job_name, index, step.get("name", ""), run


production = load(PRODUCTION)
jobs = production["jobs"]
events = triggers(production)
check(set(events) == {"schedule", "workflow_dispatch"}, "unexpected workflow triggers")
check(events["schedule"] == [{"cron": "0 2 * * 0"}], "weekly schedule changed")
inputs = events["workflow_dispatch"]["inputs"]
check(
    set(inputs) == {"build_target", "hangover_repo", "hangover_ref", "publish_cnb"},
    "unexpected manual inputs",
)
for key, default in {
    "build_target": "all",
    "hangover_repo": "https://github.com/Goldzxcbug/hangover.git",
    "hangover_ref": "droidspaces",
}.items():
    check(inputs[key]["default"] == default, f"unexpected default for {key}")
    env_key = "BUILD_TARGET_INPUT" if key == "build_target" else key.upper()
    check(
        f"inputs.{key} || '{default}'" in production["env"][env_key],
        f"scheduled runs must use the same default for {key}",
    )

check(production["permissions"] == {"contents": "read"}, "expected read-only default")
for name, job in jobs.items():
    if name != "release":
        check(
            job.get("permissions", production["permissions"]) == {"contents": "read"}
            and "secrets." not in str(job),
            f"{name} must stay read-only and receive no secrets",
        )
prepare_steps = job_steps(production, "prepare")
check(
    '"$GITHUB_REF" != refs/heads/main' in prepare_steps[0]["run"],
    "prepare must guard the main branch before building",
)
matrix = next(step for step in prepare_steps if step.get("id") == "targets")
options = inputs["build_target"]["options"]
for target in options:
    with tempfile.NamedTemporaryFile() as output:
        subprocess.run(
            ["bash", "-c", matrix["run"]],
            env={**os.environ, "BUILD_TARGET_INPUT": target, "GITHUB_OUTPUT": output.name},
            check=True,
            capture_output=True,
        )
        targets = json.loads(output.read().decode().removeprefix("targets="))
        expected = [item for item in options if item != "all"] if target == "all" else [target]
        check(targets == expected, f"incorrect matrix for {target}")

release = jobs["release"]
check(
    set(release["needs"]) == {"prepare", "build"}
    and "needs.build.result == 'success'" in release["if"]
    and "!cancelled()" in release["if"],
    "release must depend on successful builds",
)
check(
    release["permissions"] == {"contents": "write"},
    "only the release job should request write permission",
)
check(
    release["concurrency"]["group"] == "hangover-wine-package-release",
    "release job must preserve its serialization group",
)
sync = next(step for step in release["steps"] if "CNB_TOKEN" in step.get("env", {}))
check(
    "github.event_name != 'workflow_dispatch' || inputs.publish_cnb" in sync["if"]
    and sync["env"]["CNB_TOKEN"] == "${{ secrets.CNB_TOKEN }}",
    "scheduled sync and manual CNB control must be preserved",
)
for key in jobs["prepare"]["outputs"]:
    if key != "targets":
        check(
            f"needs.prepare.outputs.{key}" in str(release["steps"]),
            f"release must consume prepare output {key}",
        )

release_script = "\n".join(
    run for _, _, _, run in shell_runs({"jobs": {"release": release}})
)
check(
    'if [ "$BUILD_TARGET_INPUT" = all ]' in release_script,
    "release script must validate all-target completeness",
)
completeness_index = release_script.index('if [ "$BUILD_TARGET_INPUT" = all ]')
tag_call_index = release_script.index("\nensure_release_tag\n")
check(
    completeness_index < tag_call_index,
    "release tag creation must happen only after all validations pass",
)
check(
    release_script.index("ensure_release_tag()") < tag_call_index,
    "ensure_release_tag call ordering cannot be verified",
)
for key in ("hangover_version=", "format=1", "release_tag=$release_tag"):
    check(key in release_script, f"release manifest lost expected key: {key}")
check(
    'echo "${target}_${key}=${meta["$target:$key"]}"' in release_script,
    "release manifest must emit per-target metadata",
)
check(
    "old_manifest_field" in release_script,
    "release job must preserve reused target metadata from old manifest",
)
check(
    "gh release upload" in release_script and "gh release edit" in release_script,
    "release upload/edit logic is missing",
)

workflow_text = PRODUCTION.read_text()
check(
    "ref: main" not in workflow_text,
    "workflow still follows a floating main ref",
)
check(
    'git -C dxvk-source fetch --quiet --depth=1 origin "$DXVK_COMMIT"' in workflow_text,
    "DXVK checkout must use the pinned commit",
)
check(
    "commit=%s" in workflow_text,
    "DXVK version stamp must include the commit SHA",
)
check(
    "URL:            https://github.com/Goldzxcbug/hangover" in workflow_text
    and "url='https://github.com/Goldzxcbug/hangover'" in workflow_text,
    "RPM/Arch package source URLs were not updated",
)
check(
    "libarm64ecfex.so" in workflow_text and "libwow64fex.so" in workflow_text,
    "Fedora/Arch package logic must install both FEX UnixLibs",
)
check(
    "apply-wine-defaults.sh" in workflow_text
    and "apply-patches.sh" in workflow_text,
    "build job must call core patch and Wine-defaults scripts",
)
check(
    release["steps"][0]["with"]["persist-credentials"] is False,
    "release installer checkout should not persist credentials",
)

# Every embedded shell block must parse with bash -n after neutralizing
# GitHub expression substitutions.
for job_name, index, step_name, run in shell_runs(production):
    sanitized = re.sub(r"\$\{\{.*?\}\}", "PLACEHOLDER", run, flags=re.S)
    result = subprocess.run(
        ["bash", "-n"],
        input=sanitized,
        text=True,
        capture_output=True,
    )
    check(
        result.returncode == 0,
        f"{PRODUCTION.name}:{job_name} step {index} ({step_name}) bash -n failed: {result.stderr.strip()}",
    )

# Standalone installer must still render and parse.
installer = ROOT / "scripts" / "tui" / "install-hangover-wine.sh"
renderer = ROOT / "scripts" / "render-standalone-installer.sh"
with tempfile.TemporaryDirectory() as tmp:
    output = pathlib.Path(tmp) / "install-hangover-wine.sh"
    render = subprocess.run(
        ["bash", str(renderer), str(installer), str(output)],
        text=True,
        capture_output=True,
    )
    check(render.returncode == 0, f"installer render failed: {render.stderr}")
    if render.returncode == 0:
        syntax = subprocess.run(
            ["bash", "-n", str(output)], text=True, capture_output=True
        )
        check(syntax.returncode == 0, f"rendered installer bash -n failed: {syntax.stderr}")
        text = output.read_text()
        check(
            'selected="$(awk -F= -v key="$TARGET" \'$1 == key' in text,
            "installer manifest parsing changed",
        )

if failures:
    print("Hangover workflow checks failed:", file=sys.stderr)
    for failure in failures:
        print(f"  - {failure}", file=sys.stderr)
    raise SystemExit(1)

print("Hangover workflow checks passed")
