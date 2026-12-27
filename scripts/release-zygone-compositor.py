#!/usr/bin/env python3
"""Merge Zygone compositor builds into the shared rolling compositor Release.

Coexists safely with Anland assets inside `anland-<compositor>-packages`:
- Only reads/updates `zygone-<compositor>-*`, `zygone-<compositor>-manifest`,
  and `zygone-<compositor>-SHA256SUMS`.
- Preserves Anland assets and `<!-- BEGIN ANLAND SECTION -->` notes untouched.
"""

from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
from datetime import datetime, timezone


SUPPORTED_TARGETS: dict[str, list[str]] = {
    "niri": ["ubuntu2604", "debian13"],
    "hyprland": ["fedora43", "fedora44", "fedora45"],
    "mango": ["ubuntu2604", "debian13", "fedora43", "fedora44", "fedora45", "arch"],
    "denial": ["ubuntu2604", "debian13", "fedora43", "fedora44", "fedora45", "arch"],
}


def fail(message: str) -> None:
    raise SystemExit(message)


def load_merge_release_notes():
    helper_path = Path(__file__).resolve().parent / "merge-release-notes.py"
    spec = importlib.util.spec_from_file_location("merge_release_notes", helper_path)
    if spec is None or spec.loader is None:
        fail(f"Unable to load release notes merger: {helper_path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.merge_release_notes


def gh(*args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(["gh", *args], text=True, capture_output=True)
    if check and result.returncode:
        fail(result.stderr.strip() or f"gh failed: {args}")
    return result


def digest(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def read_manifest(path: Path) -> dict[str, str]:
    result: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line or line.startswith("#"):
            continue
        key, separator, value = line.partition("=")
        if not separator or key in result:
            fail(f"Invalid or duplicate manifest record: {line}")
        result[key] = value
    return result


def arch_for_target(target: str) -> str:
    return "arm64" if target in {"ubuntu2604", "debian13"} else "aarch64"


def asset_pattern(compositor: str, target: str) -> str:
    return f"zygone-{compositor}-{target}-*-{arch_for_target(target)}.tar.gz"


def native_package_version(archive: tarfile.TarFile, compositor: str, target: str) -> str:
    """Read the distribution revision from the single native package filename."""
    root = f"zygone-{compositor}-packages/{target}/zygone-{compositor}"
    if target in {"ubuntu2604", "debian13"}:
        pattern = rf"{root}_(.+)_arm64\.deb"
    elif target == "arch":
        pattern = rf"{root}-(.+)-aarch64\.pkg\.tar\.[a-z0-9]+"
    else:
        pattern = rf"{root}-(.+)\.aarch64\.rpm"
    versions = [
        match[1] for entry in archive.getmembers()
        if entry.isfile() and (match := re.fullmatch(pattern, entry.name))
    ]
    if len(versions) != 1 or not re.fullmatch(r"[0-9A-Za-z][0-9A-Za-z.+:~_-]{0,63}", versions[0]):
        return ""
    return versions[0]


def read_archive_metadata(
    path: Path, compositor: str, target: str, required: bool
) -> dict[str, str]:
    info_member = f"zygone-{compositor}-packages/{target}/.zygone-{compositor}-build-info"
    try:
        with tarfile.open(path, "r:gz") as archive:
            entry = archive.getmember(info_member)
            if not entry.isfile() or entry.size > 16384:
                fail(f"Invalid build metadata: {path.name}")
            stream = archive.extractfile(entry)
            if stream is None:
                fail(f"Unable to extract build metadata: {path.name}")
            records = dict(
                line.split("=", 1)
                for line in stream.read().decode("utf-8").splitlines()
                if "=" in line
            )
            records["package_version"] = native_package_version(archive, compositor, target)
    except (KeyError, tarfile.TarError, UnicodeError, ValueError):
        if required:
            fail(f"New archive lacks valid build metadata: {path.name}")
        return {
            "compositor": compositor,
            "target": target,
            "version": "unknown",
            "build_time": "unknown",
            "source_commit": "unknown",
        }
    if records.get("compositor") != compositor or records.get("target") != target:
        fail(f"Archive metadata mismatch: {path.name}")
    if required and (
        not records.get("version")
        or not records.get("package_version")
        or not records.get("build_time")
        or not records.get("source_commit")
    ):
        fail(f"New archive has incomplete build metadata: {path.name}")
    return records


def release_packages() -> None:
    compositor = os.environ["COMPOSITOR"]
    if compositor not in SUPPORTED_TARGETS:
        fail(f"Unsupported Zygone compositor: {compositor}")
    targets = SUPPORTED_TARGETS[compositor]
    selected = os.environ.get("BUILD_TARGET_INPUT", "all")
    if selected != "all" and selected not in targets:
        fail(f"Unsupported target for {compositor}: {selected}")

    repo = os.environ["GITHUB_REPOSITORY"]
    release_dir = Path(os.environ.get("RELEASE_DIR", "release-assets")).resolve()
    release_dir.mkdir(parents=True, exist_ok=True)
    tag = f"anland-{compositor}-packages"
    manifest_name = f"zygone-{compositor}-manifest"
    checksums_name = f"zygone-{compositor}-SHA256SUMS"
    server = os.environ.get("GITHUB_SERVER_URL", "https://github.com")
    merge_release_notes = load_merge_release_notes()

    assets: dict[str, str] = {}
    info: dict[str, dict[str, str]] = {}
    updated: list[str] = []
    reused: list[str] = []

    for target in targets:
        candidates = sorted(release_dir.glob(asset_pattern(compositor, target)))
        if len(candidates) > 1:
            fail(f"Multiple new Zygone assets for {target}")
        if candidates:
            if selected != "all" and target != selected:
                fail(f"Single-target run unexpectedly supplied {target}")
            path = candidates[0]
            info[target] = read_archive_metadata(path, compositor, target, required=True)
            assets[target] = path.name
            updated.append(target)

    if selected != "all" and selected not in updated:
        fail(
            f"Selected {selected} build produced no new Zygone asset; rolling release was not changed"
        )
    if not updated:
        fail("No successful Zygone build assets; rolling release was not changed")

    response = gh("api", f"repos/{repo}/releases/tags/{tag}", check=False)
    previous = None
    if response.returncode == 0:
        previous = json.loads(response.stdout)
        if previous.get("draft") or previous.get("prerelease"):
            fail("Refusing to reuse an unpublished or prerelease rolling release")
    elif "404" not in response.stderr and "Not Found" not in response.stderr:
        fail(response.stderr.strip() or "Unable to determine whether the rolling release exists")

    missing = [target for target in targets if target not in assets]
    if previous and missing:
        previous_assets = {entry["name"]: entry for entry in previous["assets"]}
        with tempfile.TemporaryDirectory(prefix=f"zygone-{compositor}-previous-") as temp:
            previous_dir = Path(temp)
            manifest: dict[str, str] = {}
            if manifest_name in previous_assets:
                gh(
                    "release",
                    "download",
                    tag,
                    "--repo",
                    repo,
                    "--pattern",
                    manifest_name,
                    "--dir",
                    temp,
                )
                manifest = read_manifest(previous_dir / manifest_name)
                if manifest.get("format") != "1" or manifest.get("release_tag") != tag:
                    fail("Previous Zygone manifest has an unsupported format/tag")
            for target in missing:
                asset = manifest.get(target)
                if not asset:
                    continue
                if (
                    Path(asset).name != asset
                    or not Path(asset).match(asset_pattern(compositor, target))
                    or asset not in previous_assets
                ):
                    fail(f"Invalid previous Zygone {target} asset: {asset}")
                gh(
                    "release",
                    "download",
                    tag,
                    "--repo",
                    repo,
                    "--pattern",
                    asset,
                    "--dir",
                    temp,
                )
                path = previous_dir / asset
                expected = manifest.get(f"{target}_sha256")
                api_digest = previous_assets[asset].get("digest") or ""
                if not expected and api_digest.startswith("sha256:"):
                    expected = api_digest.removeprefix("sha256:")
                if (
                    not expected
                    or not re.fullmatch(r"[0-9a-fA-F]{64}", expected)
                    or digest(path) != expected.lower()
                ):
                    fail(f"Previous Zygone {target} asset checksum unavailable or mismatched")
                shutil.copy2(path, release_dir / asset)
                info[target] = read_archive_metadata(path, compositor, target, required=False)
                if manifest.get(f"{target}_version") and info[target].get("version") == "unknown":
                    info[target]["version"] = manifest[f"{target}_version"]
                if (
                    manifest.get(f"{target}_source_commit")
                    and info[target].get("source_commit") == "unknown"
                ):
                    info[target]["source_commit"] = manifest[f"{target}_source_commit"]
                if not info[target].get("package_version"):
                    info[target]["package_version"] = manifest.get(f"{target}_package_version", "")
                assets[target] = asset
                reused.append(target)

    generated = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    run_id = os.environ.get("GITHUB_RUN_ID", "local")
    run_attempt = os.environ.get("GITHUB_RUN_ATTEMPT", "1")
    revision = f"run-{run_id}-{run_attempt}"
    if not re.fullmatch(r"[A-Za-z0-9._-]+", revision):
        fail(f"Invalid manifest revision: {revision}")

    records = [
        "format=1",
        f"release_tag={tag}",
        f"revision={revision}",
        f"generated_at={generated}",
    ]
    for target in targets:
        if target in assets:
            records.extend(
                [
                    f"{target}={assets[target]}",
                    f"{target}_sha256={digest(release_dir / assets[target])}",
                    f"{target}_version={info[target].get('version', 'unknown')}",
                    f"{target}_source_commit={info[target].get('source_commit', 'unknown')}",
                ]
            )
            if package_version := info[target].get("package_version"):
                records.append(f"{target}_package_version={package_version}")
    (release_dir / manifest_name).write_text("\n".join(records) + "\n", encoding="utf-8")

    files = [assets[target] for target in targets if target in assets] + [manifest_name]
    (release_dir / checksums_name).write_text(
        "".join(f"{digest(release_dir / name)}  {name}\n" for name in files),
        encoding="utf-8",
    )
    files.append(checksums_name)

    title = f"{compositor.title()} Wayland ARM64 预编译包"
    section_lines = [
        f"## Zygone 原版 {compositor.title()}（不替换系统 Xwayland）",
        "",
        f"上游原版 {compositor.title()} 预编译原生软件包（`zygone-{compositor}`），适用于 Zygone Wayland 显示后端。",
        f"归档内目录：`zygone-{compositor}-packages/<target>/`。",
        "",
        f"本次更新：{', '.join(updated)}。",
        f"沿用上次发布：{', '.join(reused) or '无'}。",
        f"暂缺平台：{', '.join(target for target in targets if target not in assets) or '无'}。",
        "",
        "| 平台 | 资产 | 版本 | 构建时间 | 来源提交 |",
        "| --- | --- | --- | --- | --- |",
    ]
    for target in targets:
        if target in assets:
            name = assets[target]
            section_lines.append(
                f"| {target} | [{name}]({server}/{repo}/releases/download/{tag}/{name}) "
                f"| {info[target].get('version', 'unknown')} "
                f"| {info[target].get('build_time', 'unknown')} "
                f"| {info[target].get('source_commit', 'unknown')} |"
            )
    section_lines.extend(
        [
            "",
            f"`{manifest_name}` 映射平台与资产并记录 SHA-256；`{checksums_name}` 校验上述归档与清单。",
            "通过 Droidspaces TUI 或 `install-zygone-compositor` 安装：",
            "",
            "```bash",
            f"sudo install-zygone-compositor {compositor} --1",
            "```",
            "卸载时将 `--1` 替换为 `--uninstall`。",
        ]
    )

    existing_body = previous.get("body") if previous else ""
    merged_notes = merge_release_notes(
        existing_body=existing_body,
        section_name="ZYGONE",
        section_content="\n".join(section_lines),
        title=title,
    )
    notes_path = release_dir / ".zygone-release-notes.md"
    notes_path.write_text(merged_notes, encoding="utf-8")

    if previous:
        previous_names = {entry["name"] for entry in previous["assets"]}
        uploads = [assets[target] for target in updated] + [manifest_name, checksums_name]
        with tempfile.TemporaryDirectory(prefix=f"zygone-{compositor}-rollback-") as temp:
            backup = Path(temp)
            overwritten = [name for name in uploads if name in previous_names]
            for name in overwritten:
                gh("release", "download", tag, "--repo", repo, "--pattern", name, "--dir", temp)
            old_notes = backup / ".previous-notes.md"
            old_notes.write_text(previous.get("body") or "", encoding="utf-8")
            try:
                gh(
                    "release",
                    "upload",
                    tag,
                    *(str(release_dir / assets[target]) for target in updated),
                    "--repo",
                    repo,
                    "--clobber",
                )
                gh(
                    "release",
                    "upload",
                    tag,
                    *(str(release_dir / name) for name in [manifest_name, checksums_name]),
                    "--repo",
                    repo,
                    "--clobber",
                )
                gh(
                    "release",
                    "edit",
                    tag,
                    "--repo",
                    repo,
                    "--title",
                    title,
                    "--notes-file",
                    str(notes_path),
                    "--draft=false",
                    "--latest=false",
                )
            except SystemExit as error:
                restoration_errors = []
                if overwritten:
                    result = gh(
                        "release",
                        "upload",
                        tag,
                        *(str(backup / name) for name in overwritten),
                        "--repo",
                        repo,
                        "--clobber",
                        check=False,
                    )
                    if result.returncode:
                        restoration_errors.append(result.stderr.strip())
                result = gh(
                    "release",
                    "edit",
                    tag,
                    "--repo",
                    repo,
                    "--title",
                    previous.get("name") or title,
                    "--notes-file",
                    str(old_notes),
                    "--draft=false",
                    "--latest=false",
                    check=False,
                )
                if result.returncode:
                    restoration_errors.append(result.stderr.strip())
                current = gh("api", f"repos/{repo}/releases/tags/{tag}", check=False)
                if current.returncode:
                    restoration_errors.append(current.stderr.strip())
                else:
                    for entry in json.loads(current.stdout)["assets"]:
                        if entry["name"] in uploads and entry["name"] not in previous_names:
                            result = gh(
                                "api",
                                "--method",
                                "DELETE",
                                f"repos/{repo}/releases/assets/{entry['id']}",
                                check=False,
                            )
                            if result.returncode:
                                restoration_errors.append(result.stderr.strip())
                if restoration_errors:
                    fail(
                        f"Release update failed: {error}. Rollback also failed: "
                        f"{'; '.join(restoration_errors)}"
                    )
                fail(f"Release update failed; previous assets and release notes restored: {error}")

        # Only remove stale zygone-<compositor>-* archives; never touch anland-* assets.
        for entry in previous["assets"]:
            name = entry["name"]
            if not name.startswith(f"zygone-{compositor}-"):
                continue
            if any(
                Path(name).match(asset_pattern(compositor, target)) and name != assets[target]
                for target in updated
            ):
                result = gh(
                    "api",
                    "--method",
                    "DELETE",
                    f"repos/{repo}/releases/assets/{entry['id']}",
                    check=False,
                )
                if result.returncode:
                    print(
                        f"Warning: unable to remove stale Zygone asset {name}: "
                        f"{result.stderr.strip()}"
                    )
    else:
        try:
            gh(
                "release",
                "create",
                tag,
                *(str(release_dir / name) for name in files),
                "--repo",
                repo,
                "--draft",
                "--latest=false",
                "--target",
                os.environ["GITHUB_SHA"],
                "--title",
                title,
                "--notes-file",
                str(notes_path),
            )
            gh(
                "release",
                "edit",
                tag,
                "--repo",
                repo,
                "--title",
                title,
                "--notes-file",
                str(notes_path),
                "--draft=false",
                "--latest=false",
            )
        except SystemExit:
            current = gh("api", f"repos/{repo}/releases/tags/{tag}", check=False)
            if current.returncode == 0 and json.loads(current.stdout).get("draft"):
                result = gh("release", "delete", tag, "--repo", repo, "--yes", check=False)
                if result.returncode:
                    fail(
                        f"Initial release failed and draft cleanup failed: {result.stderr.strip()}"
                    )
            raise

    print(
        f"Updated {server}/{repo}/releases/tag/{tag} (Zygone {compositor}): "
        f"{', '.join(updated)}; reused: {', '.join(reused) or 'none'}"
    )


if __name__ == "__main__":
    release_packages()
