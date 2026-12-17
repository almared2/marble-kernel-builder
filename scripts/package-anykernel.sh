#!/usr/bin/env bash
set -euo pipefail

_caller_source="${KERNEL_SOURCE:-}"
_caller_rom="${ROM_FAMILY:-}"
_caller_pkg="${PACKAGE_FAMILY:-}"

source config/marble.env

if [[ -f release/resolved-refs.env ]]; then
  # shellcheck disable=SC1091
  source release/resolved-refs.env
fi
if [[ -f release/kernel-source.env ]]; then
  # shellcheck disable=SC1091
  source release/kernel-source.env
fi

KERNEL_SOURCE="${_caller_source:-${KERNEL_SOURCE:-melt}}"
ROM_FAMILY="${_caller_rom:-${ROM_FAMILY:-}}"
KERNEL_DIR="${KERNEL_DIR:-kernel-source}"
release_dir="${KERNEL_DIR}/${RELEASE_DIR}"
MANAGER="${MANAGER:-none}"
ENABLE_SUSFS="${ENABLE_SUSFS:-false}"
BUILD_SCOPE="${BUILD_SCOPE:-image-only}"
run_number="${GITHUB_RUN_NUMBER:-local}"
LTO="${LTO:-thin}"
SUPPORTED_ROM_LABEL="${SUPPORTED_ROM_LABEL:-HyperOS}"
sanitize_token() {
  printf '%s' "$1" | sed -E 's/[^A-Za-z0-9._-]+/-/g; s/^-+//; s/-+$//'
}

case "${PACKAGE_FAMILY:-${ROM_FAMILY:-${KERNEL_SOURCE}}}" in
  LOS|los|lineageos|evolution-x|aosp-pablo|pa-gr) PACKAGE_FAMILY="LOS" ;;
  *) PACKAGE_FAMILY="MELT" ;;
esac
source_token="$(sanitize_token "${KERNEL_SOURCE:-melt}")"
[[ -n "${source_token}" ]] || source_token="melt"

case "${MANAGER}" in
  none)          manager_token="noroot" ;;
  kernelsu)      manager_token="kernelsu" ;;
  kernelsu-next) manager_token="ksunext" ;;
  sukisu-ultra)  manager_token="sukisu" ;;
  resukisu)      manager_token="resukisu" ;;
  *)             manager_token="$(sanitize_token "${MANAGER}")" ;;
esac

# Prefer the version printed by the manager build, then its resolved tag, then commit.
manager_version="${manager_build_version_name:-${manager_build_tag:-${manager_tag:-}}}"
manager_version="${manager_version%%@*}"
if [[ -z "${manager_version}" && -n "${manager_commit:-}" ]]; then
  manager_version="${manager_commit:0:7}"
fi
manager_version="$(sanitize_token "${manager_version}")"

manager_code="${manager_build_version_code:-${manager_version_code:-}}"
if [[ ! "${manager_code}" =~ ^[0-9]+$ ]]; then
  manager_code=""
fi

if [[ "${MANAGER}" == "none" ]]; then
  manager_identity="noroot"
else
  manager_identity="${manager_token}"
  if [[ -n "${manager_version}" ]]; then
    manager_identity+="-${manager_version}"
  fi
  if [[ -n "${manager_code}" ]]; then
    manager_identity+="-code${manager_code}"
  fi
fi

susfs_segment=""
if [[ "${ENABLE_SUSFS}" == "true" ]]; then
  susfs_ver="$(sanitize_token "${susfs_reported_version:-${SUSFS_VERSION:-unknown}}")"
  susfs_segment="_susfs-${susfs_ver}"
fi

# Locked format:
# AK3_marble_<FAMILY>_<source>_<manager>[-version][-codeN][_susfs-vX.Y.Z]_rN.zip
zip_name="AK3_marble_${PACKAGE_FAMILY}_${source_token}_${manager_identity}${susfs_segment}_r${run_number}.zip"

generate_banner_text() {
  local family source_line manager_line susfs_line lto_line
  family="${PACKAGE_FAMILY}"
  source_line="${KERNEL_SOURCE:-melt}"
  lto_line="${LTO:-thin}"

  if [[ "${MANAGER}" == "none" ]]; then
    manager_line="noroot"
  else
    manager_line="${manager_token}"
    if [[ -n "${manager_version}" ]]; then
      manager_line+=" ${manager_version}"
    fi
    if [[ -n "${manager_code}" ]]; then
      manager_line+=" (code ${manager_code})"
    fi
  fi

  if [[ "${ENABLE_SUSFS}" == "true" ]]; then
    susfs_line="${susfs_reported_version:-${SUSFS_VERSION:-enabled}}"
  else
    susfs_line="disabled"
  fi

  cat <<EOF
Marble Kernel
────────────────────────────────────────
Device   : Poco F5 / Redmi Note 12 Turbo
Codename : marble | marblein
Family   : ${family}
Source   : ${source_line}
Manager  : ${manager_line}
SUSFS    : ${susfs_line}
LTO      : ${lto_line}
Run      : r${run_number}
────────────────────────────────────────
Flash only matching ROM family.
Backup boot is created before flash.
EOF
}

if [[ "${PACKAGE_NAME_ONLY:-false}" == "true" ]]; then
  printf '%s\n' "${zip_name}"
  exit 0
fi

if [[ "${PACKAGE_BANNER_ONLY:-false}" == "true" ]]; then
  generate_banner_text
  exit 0
fi

image_path="${release_dir}/Image"
if [[ ! -s "${image_path}" ]]; then
  echo "::error::Cannot package without ${image_path}"
  exit 1
fi

work_dir="$(mktemp -d)"
git init -q "${work_dir}/ak3"
git -C "${work_dir}/ak3" remote add origin "${ANYKERNEL3_REPO}"
git -C "${work_dir}/ak3" fetch --depth=1 origin "${ANYKERNEL3_REF}"
git -C "${work_dir}/ak3" checkout -q --detach FETCH_HEAD
anykernel3_commit="$(git -C "${work_dir}/ak3" rev-parse HEAD)"
echo "anykernel3_commit=${anykernel3_commit}" >> release/resolved-refs.env
rsync -a ak3/ "${work_dir}/ak3/"
generate_banner_text > "${work_dir}/ak3/banner"
cp "${image_path}" "${work_dir}/ak3/Image"

pushd "${work_dir}/ak3" >/dev/null
zip -r9 "${OLDPWD}/${release_dir}/${zip_name}" . -x ".git/*" "README.md" "*placeholder*"
popd >/dev/null

pushd "${release_dir}" >/dev/null
sha256sum "${zip_name}" > "${zip_name}.sha256"
printf 'zip_name=%s\n' "${zip_name}" > zip-name.env
printf 'zip_sha256=%s\n' "$(sha256sum "${zip_name}" | awk '{print $1}')" >> zip-name.env
printf 'package_family=%s\n' "${PACKAGE_FAMILY}" >> zip-name.env
popd >/dev/null

rm -rf "${work_dir}"
echo "Packaged ${release_dir}/${zip_name}"

# ---------------------------------------------------------------------------
# KernelSU-Next module package for the MT7921U USB Wi-Fi driver.
# Runs only when the build produced the five mt76/mt7921 modules. Refuses to
# package anything whose vermagic does not match the kernel that is running on
# the phone, so a mismatched build can never be shipped by accident.
# ---------------------------------------------------------------------------
package_mt7921u_module() {
  local out="${KERNEL_DIR}/${OUT_DIR}"
  local names=(mt76 mt76-connac-lib mt76-usb mt7921-common mt7921u)
  local expected_version="${MT7921U_EXPECTED_VERSION:-5.10.269-gki-g658b84f13496-dirty}"
  local -a found_paths=()
  local name path vermagic

  for name in "${names[@]}"; do
    path="$(find "${out}" -type f -name "${name}.ko" -print -quit 2>/dev/null || true)"
    if [[ -z "${path}" ]]; then
      echo "mt7921u module: ${name}.ko not built, skipping KernelSU module package"
      return 0
    fi
    found_paths+=("${path}")
  done

  for name in "${names[@]}"; do
    path="$(find "${out}" -type f -name "${name}.ko" -print -quit 2>/dev/null || true)"
    vermagic="$(tr '\000' '\n' < "${path}" | grep -m1 '^vermagic=' || true)"
    if [[ "${vermagic}" != "vermagic=${expected_version} "* ]]; then
      echo "::error::${name}.ko vermagic '${vermagic}' does not match expected ${expected_version}"
      return 1
    fi
    case "${vermagic}" in
      *modversions*) ;;
      *) echo "::error::${name}.ko vermagic lacks modversions: ${vermagic}"; return 1 ;;
    esac
    echo "vermagic ${name}.ko: ${vermagic}"
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
      echo "- \`${name}.ko\`: \`${vermagic}\`" >> "${GITHUB_STEP_SUMMARY}"
    fi
  done

  local stage module_zip
  stage="$(mktemp -d)"
  module_zip="mt7921u-kernelsu-next-r16.zip"
  mkdir -p "${stage}/system/lib/modules"
  for path in "${found_paths[@]}"; do
    cp "${path}" "${stage}/system/lib/modules/"
  done

  cat > "${stage}/module.prop" <<'PROP'
id=mt7921u
name=MT7921U USB Wi-Fi Driver
version=r16
versionCode=16
author=almared2
description=Loads the MT7921U USB Wi-Fi driver (mt76 + mt7921u) built against the running 5.10.269-gki-g658b84f13496-dirty kernel. No reflash, no boot image change.
PROP

  cat > "${stage}/service.sh" <<'SERVICE'
#!/system/bin/sh
# Late-boot loader for the MT7921U USB Wi-Fi stack (KernelSU-Next module).
MODDIR="${0%/*}"
TAG="mt7921u-module"
KO_DIR="${MODDIR}/system/lib/modules"
FW_DIR="/vendor/firmware/mediatek"
LOG="/data/local/tmp/mt7921u-module.log"

say() {
  echo "$1"
  log -t "$TAG" "$1" 2>/dev/null
  echo "$(date '+%H:%M:%S') $1" >> "$LOG" 2>/dev/null
}

say "start: kernel $(uname -r)"

i=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ "$i" -lt 150 ]; do
  sleep 2
  i=$((i + 1))
done

missing_fw=0
for fw in WIFI_RAM_CODE_MT7961_1.bin WIFI_MT7961_patch_mcu_1_2_hdr.bin; do
  if [ -f "${FW_DIR}/${fw}" ]; then
    say "firmware ok: ${fw}"
  else
    say "WARNING: missing ${FW_DIR}/${fw} - the adapter will not come up"
    missing_fw=1
  fi
done
[ "$missing_fw" -eq 1 ] && say "install the MT7961 firmware files, then reboot"

for mod in mt76 mt76-connac-lib mt76-usb mt7921-common mt7921u; do
  ko="${KO_DIR}/${mod}.ko"
  if [ ! -f "$ko" ]; then
    say "missing ${ko}"
    continue
  fi
  if insmod "$ko" 2>>"$LOG"; then
    say "insmod ok: ${mod}"
  else
    say "insmod FAILED: ${mod}"
    say "$(dmesg | tail -n 12)"
  fi
done

say "loaded: $(lsmod | grep -E '^(mt76|mt7921)' | awk '{print $1}' | tr '\n' ' ')"
exit 0
SERVICE

  chmod 0755 "${stage}/service.sh"
  ( cd "${stage}" && zip -qr "${OLDPWD}/${release_dir}/${module_zip}" . )
  ( cd "${release_dir}" && sha256sum "${module_zip}" > "${module_zip}.sha256" )
  rm -rf "${stage}"
  echo "Packaged ${release_dir}/${module_zip}"
}

package_mt7921u_module
