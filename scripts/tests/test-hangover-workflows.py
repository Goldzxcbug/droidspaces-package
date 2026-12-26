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
RELEASE = WORKFLOWS / "build-wine-release.yml"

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


for path in (PRODUCTION, TEST, CORE, RELEASE):
    check(path.is_file(), f"missing workflow: {path.name}")
if failures:
    print("\n".join(failures), file=sys.stderr)
    raise SystemExit(1)

production = load(PRODUCTION)
test = load(TEST)
core = load(CORE)
release_wf = load(RELEASE)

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
build_call = production["jobs"]["build"]
check(
    build_call.get("permissions", {}).get("contents") == "read",
    "production build job must stay read-only",
)
check(
    "secrets" not in build_call,
    "production build job must not receive publish secrets",
)
check(
    set(build_call.get("with", {})) == {"build_target", "hangover_ref", "hangover_repo"},
    "production build job must only pass build inputs to read-only core",
)
release_call = production["jobs"].get("release", {})
check(
    release_call.get("needs") == "build"
    and release_call.get("uses") == "./.github/workflows/build-wine-release.yml",
    "production release job must run after build via the release workflow",
)
check(
    release_call.get("permissions", {}).get("contents") == "write",
    "production release job must request write permission explicitly",
)
release_if = release_call.get("if", "")
check(
    "always()" not in release_if
    and "needs.build.result == 'success'" in release_if,
    "production release job must require a successful build without always()",
)
check(
    "secrets" in release_call and "CNB_TOKEN" in release_call["secrets"],
    "production caller must pass CNB_TOKEN explicitly to release",
)
check(
    "publish_cnb" in release_call.get("with", {}),
    "production caller must pass publish_cnb to release",
)
for key in (
    "hangover_commit",
    "hangover_version",
    "deb_version",
    "rpm_version",
    "arch_version",
    "droidspaces_revision",
    "dxvk_repo",
    "dxvk_commit",
):
    check(
        f"needs.build.outputs.{key}" in str(release_call.get("with", {}).get(key, "")),
        f"production release job must pass {key} from core outputs",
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
    set(test_call.get("with", {}))
    == {"build_target", "hangover_ref", "hangover_repo"},
    "test workflow must only pass build inputs to read-only core",
)
test_text = TEST.read_text()
check(
    "inputs.build_target || 'all'" in test_text
    and "inputs.hangover_ref || 'dev'" in test_text
    and "https://github.com/Goldzxcbug/hangover.git" in test_text,
    "test workflow push trigger must provide defaults when inputs are empty",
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
core_call = triggers(core)["workflow_call"]
check(
    "secrets" not in core_call,
    "core workflow must not declare publish secrets",
)
check(
    "release" not in core["jobs"],
    "write-scoped release job must not live in read-only core",
)
for job_name, job in core["jobs"].items():
    job_permissions = job.get("permissions")
    if job_permissions is not None:
        check(
            job_permissions.get("contents") == "read",
            f"core job {job_name} must stay read-only",
        )
for key in (
    "hangover_commit",
    "hangover_version",
    "deb_version",
    "rpm_version",
    "arch_version",
    "droidspaces_revision",
    "dxvk_repo",
    "dxvk_commit",
):
    check(
        key in core_call.get("outputs", {}),
        f"core workflow must expose output {key}",
    )
check(
    "CNB_TOKEN" not in CORE.read_text(),
    "read-only core workflow must not reference CNB_TOKEN",
)

release_triggers = triggers(release_wf)
check(
    list(release_triggers.keys()) == ["workflow_call"],
    "release workflow must only be triggered via workflow_call",
)
check(
    release_wf.get("permissions", {}).get("contents") == "write",
    "release workflow top-level permissions must allow publishing",
)
release_inputs = release_triggers["workflow_call"].get("inputs", {})
for key in (
    "build_target",
    "hangover_repo",
    "hangover_ref",
    "hangover_commit",
    "hangover_version",
    "deb_version",
    "rpm_version",
    "arch_version",
    "droidspaces_revision",
    "dxvk_repo",
    "dxvk_commit",
    "publish_cnb",
):
    check(key in release_inputs, f"release workflow must declare input {key}")
release = release_wf["jobs"]["release"]
check(
    release.get("permissions", {}).get("contents") == "write",
    "release job must request write permission explicitly",
)
check(
    release.get("concurrency", {}).get("group") == "hangover-wine-package-release",
    "release job must preserve its serialization group",
)
check(
    "needs" not in release and "if" not in release,
    "release workflow job should not depend on caller-specific needs/if",
)
check(
    "CNB_TOKEN" in release_triggers["workflow_call"].get("secrets", {}),
    "release workflow must declare optional CNB_TOKEN secret",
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
    "persist-credentials: false" in RELEASE.read_text(),
    "release installer checkout should not persist credentials",
)

# Every embedded shell block must parse with bash -n after neutralizing
# GitHub expression substitutions.
for workflow_name, data in (
    ("build-wine.yml", production),
    ("build-wine-test.yml", test),
    ("build-wine-core.yml", core),
    ("build-wine-release.yml", release_wf),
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
