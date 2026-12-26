#!/usr/bin/env python3
"""Static checks for the Hangover Wine workflow migration."""

from __future__ import annotations

import pathlib
import re
import subprocess
import sys
import tempfile

import yaml


ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOWS = ROOT / ".github" / "workflows"
PRODUCTION = WORKFLOWS / "build-wine.yml"
TEST = WORKFLOWS / "build-wine-test.yml"
CORE = WORKFLOWS / "build-wine-core.yml"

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


for path in (PRODUCTION, TEST, CORE):
    check(path.is_file(), f"missing workflow: {path.name}")
if failures:
    print("\n".join(failures), file=sys.stderr)
    raise SystemExit(1)

production = load(PRODUCTION)
test = load(TEST)
core = load(CORE)

production_inputs = triggers(production)["workflow_dispatch"]["inputs"]
check(
    "Goldzxcbug/hangover.git" in production_inputs["hangover_repo"]["default"],
    "production workflow must default to Goldzxcbug/hangover",
)
check(
    "mikugirls" not in production_inputs["hangover_repo"]["default"],
    "production workflow still defaults to mikugirls/hangover",
)
check(
    production_inputs["hangover_ref"]["default"] == "droidspaces",
    "production workflow should default to the droidspaces branch",
)
check(
    "schedule" in triggers(production),
    "production workflow lost the weekly schedule",
)
check(
    production.get("permissions", {}).get("contents") == "read",
    "production caller top-level permissions should be read-only",
)
check(
    "check-main" in production["jobs"],
    "production workflow must keep the main-branch guard",
)
check(
    production["jobs"]["build"]["with"]["publish_release"] is True,
    "production caller must pass publish_release=true",
)
check(
    production["jobs"]["build"].get("permissions", {}).get("contents") == "write",
    "production build job must allow the called release job write permission",
)
check(
    "secrets" in production["jobs"]["build"]
    and "CNB_TOKEN" in production["jobs"]["build"]["secrets"],
    "production caller must pass CNB_TOKEN explicitly",
)
check(
    "publish_cnb" in production["jobs"]["build"]["with"],
    "production caller must pass publish_cnb",
)

test_inputs = triggers(test)["workflow_dispatch"]["inputs"]
check(
    test_inputs["hangover_ref"]["default"] == "dev",
    "test workflow should default to the dev candidate branch",
)
check(
    "mikugirls" not in test_inputs["hangover_repo"]["default"],
    "test workflow defaults to the old Hangover source",
)
check(
    test.get("permissions", {}).get("contents") == "read",
    "test workflow must be read-only",
)
test_call = test["jobs"]["test-build"]
check(
    test_call.get("permissions", {}).get("contents") == "read",
    "test build job must be read-only",
)
check(
    test_call["with"]["publish_release"] is False
    and test_call["with"]["publish_cnb"] is False,
    "test workflow must disable release and CNB",
)
check(
    "secrets" not in test_call,
    "test workflow must not receive publish secrets",
)
check(
    "CNB_TOKEN" not in TEST.read_text(),
    "test workflow must not reference CNB_TOKEN",
)

check(
    list(triggers(core).keys()) == ["workflow_call"],
    "core workflow must only be triggered via workflow_call",
)
check(
    core.get("permissions", {}).get("contents") == "read",
    "core workflow top-level permissions must be read-only",
)
release = core["jobs"]["release"]
check(
    release.get("permissions", {}).get("contents") == "write",
    "release job must request write permission explicitly",
)
release_if = release.get("if", "")
check(
    "always()" not in release_if,
    "release job must not use always()",
)
check(
    "inputs.publish_release" in release_if
    and "needs.build.result == 'success'" in release_if,
    "release job must require publish_release and successful build",
)
check(
    release["needs"] == ["prepare", "build"],
    "release job dependencies changed unexpectedly",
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

core_text = CORE.read_text()
check(
    "ref: main" not in core_text,
    "workflow still follows a floating main ref",
)
check(
    'git -C dxvk-source fetch --quiet --depth=1 origin "$DXVK_COMMIT"' in core_text,
    "DXVK checkout must use the pinned commit",
)
check(
    "commit=%s" in core_text,
    "DXVK version stamp must include the commit SHA",
)
check(
    "URL:            https://github.com/Goldzxcbug/hangover" in core_text
    and "url='https://github.com/Goldzxcbug/hangover'" in core_text,
    "RPM/Arch package source URLs were not updated",
)
check(
    "libarm64ecfex.so" in core_text and "libwow64fex.so" in core_text,
    "Fedora/Arch package logic must install both FEX UnixLibs",
)
check(
    "apply-wine-defaults.sh" in core_text
    and "apply-patches.sh" in core_text,
    "build job must call core patch and Wine-defaults scripts",
)
check(
    "persist-credentials: false" in core_text,
    "installer checkout should not persist credentials",
)

# Every embedded shell block must parse with bash -n after neutralizing
# GitHub expression substitutions.
for workflow_name, data in (
    ("build-wine.yml", production),
    ("build-wine-test.yml", test),
    ("build-wine-core.yml", core),
):
    for job_name, index, step_name, run in shell_runs(data):
        sanitized = re.sub(r"\$\{\{.*?\}\}", "PLACEHOLDER", run, flags=re.S)
        result = subprocess.run(
            ["bash", "-n"],
            input=sanitized,
            text=True,
            capture_output=True,
        )
        check(
            result.returncode == 0,
            f"{workflow_name}:{job_name} step {index} ({step_name}) bash -n failed: {result.stderr.strip()}",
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
