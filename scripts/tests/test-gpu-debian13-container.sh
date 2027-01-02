#!/usr/bin/env bash
# Run only in the disposable Debian ARM64 container from distribute-mesa.yml.
set -euo pipefail
[[ -f /.dockerenv && -f /assets/mali-kbase-distribution-manifest && -f /assets/mesa-distribution-manifest ]]
[[ $(dpkg --print-architecture) == arm64 && $(cat /etc/debian_version) == 13.* ]]
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends python3 binutils xz-utils zstd diffutils file

# Serve only this run's unpublished files. Keep the installer's online manifest,
# package selection, checksum and media code paths intact.
mkdir -p /tmp/gpu-download
cat >/tmp/gpu-download/curl <<'CURL'
#!/usr/bin/env bash
set -euo pipefail
url=${@: -3:1}
name=${url##*/}
[[ ${@: -2:1} == -o && $name =~ ^[a-zA-Z0-9_.+-]+$ ]]
[[ $url == "https://github.com/Goldzxcbug/droidspaces-package/releases/download/mesa-for-android-container/$name" ]]
cp -- "/assets/$name" "${!#}"
CURL
chmod +x /tmp/gpu-download/curl
export PATH="/tmp/gpu-download:$PATH"
export DESKTOP=niri DISPLAY_BACKEND=anland-wayland ENABLE_mesa_ARG=true ENABLE_UNIVERSAL_GPU_ARG=true
export INSTALL_ADRENO_DRIVER_ARG=true INSTALL_MALI_DRIVERS_ARG=true
export INSTALL_MESA_BIN=/scripts/tui/install-mesa.sh VERIFY_GPU_MANIFESTS_BIN=/builder/verify-gpu-manifests.sh
bash /builder/install-rootfs-gpu-drivers.sh init-universal-state
bash /builder/install-rootfs-gpu-drivers.sh install
for provider in adreno mali-lfdevs mali-alhkxsj software; do
    manifest="/usr/share/droidspaces/gpu/$provider.manifest"
    grep -Fx "DRIVER_ID=$provider" "$manifest"
    grep -E '^DRIVER_VERSION=.+$' "$manifest"
    grep -E '^ICD_PATH=.+$' "$manifest"
done
[[ ! -e /var/lib/droidspaces-gpu/selected.conf ]]
apt-get update
apt-get install -y --no-remove --no-install-recommends libgbm-dev mesa-va-drivers
apt-get check
dpkg-query -W -f='${Provides}\n' mesa-vulkan-drivers | grep -w vulkan-icd
changes=$(dpkg -V libegl-mesa0 libgbm1 libgl1-mesa-dri libglx-mesa0 mesa-vulkan-drivers mesa-libgallium)
[[ -z $changes ]] || { printf '%s\n' "$changes" >&2; exit 1; }
