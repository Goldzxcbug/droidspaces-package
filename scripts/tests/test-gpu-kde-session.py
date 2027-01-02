#!/usr/bin/env python3
"""Run the rootfs command against a staged TUI and Debian 13 package payload.

Run with a temporary root populated by install-rootfs-tools.sh plus the
extracted libkwin6, kwin-wayland and xwayland runtime packages. Only shell
helpers are run. For example, python3 test-gpu-kde-session.py /tmp/staged.
The desktop process, driver archives, device nodes and hardware probes are fixtures.
"""
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
def run(args, env):
    p = subprocess.run(args, env=env, capture_output=True, text=True, timeout=30)
    if p.returncode:
        raise RuntimeError(f'{args[0]} exit {p.returncode}: {p.stderr}')
    return p.stdout


def main():
    if len(sys.argv) != 2 or not __debug__:
        sys.exit('Usage: python3 test-gpu-kde-session.py STAGED_ROOT')
    payload = Path(sys.argv[1]).resolve()
    if payload == Path('/') or not (payload/'usr/local/bin/start-desktop-session').is_file():
        sys.exit('Use a temporary staging root')
    package = Path(__file__).resolve().parents[2]
    spec = importlib.util.spec_from_file_location('fixtures', package / 'scripts/tests/test-gpu-three-driver.py')
    f = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(f)
    tui = payload / 'usr/local'
    f.INSTALL_MESA = tui / 'sbin/install-mesa'
    f.GPU_CLI = tui / 'bin/droidspaces-gpu'

    with tempfile.TemporaryDirectory(prefix='phase-d-session-') as td:
        tmp = Path(td)
        env = f.setup_env(tmp)
        (tmp/'dev/mali0').rename(tmp/'dev/mali1')
        log = tmp/'probe.log'
        probe = tmp/'bin/probe'
        mode = tmp/'probe.mode'
        f.create_probe(probe, log, mode)
        mode.write_text('ok')
        cfg = tmp/'desktop.conf'
        lib = tmp/'anland'
        shutil.copytree(payload/'usr/lib/anland', lib)
        kwin = lib/'kwin'
        xmarker = lib/'xwayland-surfaceless'
        marker = kwin/'no-drm'
        assert marker.read_text().strip() == xmarker.read_text().strip() == '1'
        env.pop('ANLAND_GPU_PROFILE_SCRIPT', None)
        env.update(DROIDSPACES_GPU_LIB_DIR=str(tui/'lib/droidspaces/tui'),
                   DROIDSPACES_GPU_PROBE_BIN=str(probe), DROIDSPACES_GPU_INIT_BIN=str(tui/'libexec/droidspaces/gpu-init'),
                   DROIDSPACES_GPU_SESSION_EXEC=str(tui/'libexec/droidspaces/gpu-session-exec'), ANLAND_KWIN_GPU_DIR=str(kwin),
                   ANLAND_XWAYLAND_SURFACELESS_MARKER=str(xmarker), DROIDSPACES_DESKTOP_CONFIG=str(cfg),
                   DROIDSPACES_SESSION_DRY_RUN='true')
        archive = tmp/'adreno.tar.gz'
        f.make_adreno_tarball(archive)
        f.install_adreno(tmp, env, archive)
        f.install_lfdevs(tmp, env)
        f.install_alhkxsj(tmp, env)
        f.write_software_fixture(tmp, env)
        session = tui/'bin/start-desktop-session'
        template = run(['bash', '-c', 'source "$1"; zg_start_desktop_session_content', 'test', str(tui/'bin/droidspaces-zygone')], env)
        assert template.strip() == session.read_text().strip(), 'Zygone template drifted from rootfs'
        if f.base.ANLAND_GPU_PROFILE.is_file():
            assert (kwin/'gpu-profile.sh').read_bytes() == f.base.ANLAND_GPU_PROFILE.read_bytes()
        for required in (f.INSTALL_MESA, f.GPU_CLI, env['DROIDSPACES_GPU_INIT_BIN'], env['DROIDSPACES_GPU_SESSION_EXEC']):
            assert os.access(required, os.X_OK), required
        count = 0
        for desktop, binary in [('kde','startplasma-wayland'), ('kde-mobile','startplasmamobile')]:
            cfg.write_text(f'DESKTOP={desktop}\nDISPLAY_BACKEND=anland-wayland\n')
            stub = tmp/'bin'/binary
            stub.write_text('#!/bin/bash\nexec /usr/bin/env\n')
            stub.chmod(0o755)
            for provider, renderer in [('mali-alhkxsj','zink'), ('mali-alhkxsj','panfrost'), ('mali-lfdevs','zink'), ('adreno','kgsl'), ('adreno','zink'), ('software','llvmpipe')]:
                run(['bash',str(f.GPU_CLI),'--set-profile',provider,renderer],env)
                probes = log.read_bytes()
                mali = provider.startswith('mali-')
                for core, xwl in [(True,True),(True,False),(False,True),(False,False)]:
                    for path, present in [(marker,core),(xmarker,xwl)]:
                        if present:
                            shutil.copyfile(payload/'usr/lib/anland'/path.relative_to(lib),path)
                        else:
                            path.unlink(missing_ok=True)
                    dirty = dict(env, ANLAND_NO_DRM_DEVICE='1', XWAYLAND_FORCE_SURFACELESS='1',
                                 XWAYLAND_SURFACELESS_DEVICE='/dev/mali9', FD_FORCE_KGSL='1',
                                 ANLAND_DRM_DEVICE='/dev/dri/renderD128', PANVK_KBASE_DEVICE='/dev/mali9')
                    cmd = run(['bash',str(session)],dirty)
                    actual = f.parse_kv(run(['bash','-c',cmd],dirty))
                    context = (desktop,provider,renderer,core,xwl)
                    assert actual.get('ANLAND_NO_DRM_DEVICE') == ('1' if mali and core else None), context
                    assert actual.get('XWAYLAND_FORCE_SURFACELESS') == ('1' if mali and core and xwl else None), context
                    assert actual.get('XWAYLAND_SURFACELESS_DEVICE') == ('/dev/mali1' if mali and core and xwl else None), context
                    assert actual.get('ANLAND_GPU_PROFILE_SCRIPT') == str(kwin/'gpu-profile.sh'), context
                    if mali:
                        assert actual.get('ANLAND_SKIP_IMPLICIT_SYNC_WAIT')=='0', context
                        assert 'FD_FORCE_KGSL' not in actual and 'ANLAND_DRM_DEVICE' not in actual, context
                        assert actual.get('ANLAND_MALI_DEVICE') == '/dev/mali1', context
                    elif provider == 'adreno':
                        assert actual['MESA_LOADER_DRIVER_OVERRIDE'] == renderer, context
                        assert 'PANVK_KBASE_DEVICE' not in actual, context
                    else:
                        assert actual.get('LIBGL_ALWAYS_SOFTWARE')=='1' and 'PANVK_KBASE_DEVICE' not in actual, context
                    assert probes == log.read_bytes(), 'unexpected session probe'
                    count += 1
                print('PASS', desktop, provider, renderer, '4 marker combinations')
        print('PASS',count,'packaged sessions, no extra probes')


if __name__ == '__main__':
    main()
