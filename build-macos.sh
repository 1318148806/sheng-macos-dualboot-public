#!/usr/bin/env bash
set -euo pipefail

if [[ $(uname -s) != Darwin ]]; then
    printf 'The macOS build requires Xcode, hdiutil, diskutil and aea on macOS.\n' >&2
    exit 1
fi
bundle=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
workspace=${1:?Usage: bash build-macos.sh BUILD_WORKSPACE}
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode_26.6.app/Contents/Developer}
python3 -c 'import sys; sys.exit(sys.version_info < (3, 11))'
xcodebuild -version
for tool in aea hdiutil diskutil dtc fdtget fdtput mformat mcopy ipsw; do
    command -v "$tool" >/dev/null || { printf 'Missing build tool: %s\n' "$tool" >&2; exit 1; }
done

if [[ -z ${UNIXNU_UNIQUE_CHIP_ID:-} ]]; then
    read -rsp 'Platform seed (16 hex digits from fastboot getvar cpuid): ' UNIXNU_UNIQUE_CHIP_ID
    printf '\n'
fi
if [[ ! $UNIXNU_UNIQUE_CHIP_ID =~ ^[a-fA-F0-9]{16}$ || $UNIXNU_UNIQUE_CHIP_ID == 0000000000000000 ]]; then
    printf 'Platform seed must contain the complete nonzero 16-digit CPUID.\n' >&2
    exit 1
fi
export UNIXNU_UNIQUE_CHIP_ID

bash "$bundle/prepare-sources.sh" "$workspace"
cd "$workspace/UniXNU"
target=out/sheng/macos-27.3-26C5035r/sheng_macos
if [[ ! -f $target/runtime/data.dbr && -z ${UNIXNU_LAB_PASSWORD:-} ]]; then
    read -rsp 'Initial macOS administrator password: ' UNIXNU_LAB_PASSWORD
    printf '\n'
    export UNIXNU_LAB_PASSWORD
fi

if [[ -z ${CLANG_BIN:-} ]]; then
    llvm=$(brew --prefix llvm@22)
    lld=$(brew --prefix lld@22)
    mkdir -p .cache/edk2-llvm22
    for tool in clang llvm-lib llvm-rc llvm-nm llvm-objcopy; do
        ln -sfn "$llvm/bin/$tool" ".cache/edk2-llvm22/$tool"
    done
    ln -sfn "$lld/bin/lld-link" .cache/edk2-llvm22/lld-link
    export CLANG_BIN="$PWD/.cache/edk2-llvm22/"
fi

export UNIXNU_ROOT="$PWD"
export NATIVE_METAL_DIR="$PWD/../NativeMetal" UNIXNU_NATIVEMETAL_DIR="$PWD/../NativeMetal"
export UNIXNU_DATA_GIB=120
export PATH="$PATH:$CLANG_BIN"
channel=$(python3 - <<'PY'
import tomllib
from pathlib import Path
path = Path('../NativeMetal/rust-toolchain.toml')
print(tomllib.loads(path.read_text())['toolchain']['channel'] if path.exists() else '1.98.0')
PY
)
rustup toolchain install "$channel" --profile minimal --component rust-src
export RUSTUP_TOOLCHAIN="$channel"
./unixnu defconfig sheng_macos_defconfig -D ../UniXNU-sheng --os macos-27
./unixnu fetch -D ../UniXNU-sheng --os macos-27
python3 "$bundle/pin-wifi-freebsd.py" ../UniXNU-sheng/drivers/Ath12kWifi
python3 ../UniXNU-sheng/scripts/prepare-macos-install.py
../UniXNU-sheng/scripts/package.sh --os macos-27 --page-size 16k --ram 12gb --gpu-backend native --unixnu "$PWD" --uefi "$PWD/../uefi-sheng"
python3 - "$target" <<'PY'
import json
import sys
from pathlib import Path

target = Path(sys.argv[1])
import struct, hashlib, zlib
for name in ('NativeUfs', 'SourceStorage'):
    record = target / ('tree/build/sheng-source-storage/' + name + '.command.json')
    command = json.loads(record.read_text())
    if '-DUNIXNU_SHENG_ROOT_PARTITION="linux"' not in command:
        raise SystemExit('Missing linux target for ' + name)
manifest = json.loads((target/'package.manifest.json').read_text())
args = manifest['kernel_command_line'].split()
if not {'gpu-owned-coherent=1', 'data-persist=2', 'uefi-watchdog=1'} <= set(args):
    raise SystemExit('Unexpected kernel parameters')
with (target/'runtime/data.dbr').open('rb') as f:
    seed = f.read(24)
if seed[:8] != b'DBRDISK1' or struct.unpack_from('<Q', seed, 16)[0] != 120*2**30:
    raise SystemExit('Wrong Data seed')
defs = json.loads(Path('../uefi-sheng/Build/shengPkg/DEBUG_CLANGPDB/.unixnu-defines.json').read_text())
img = (target/'boot/boot.img').read_bytes()
if not (str(defs['SHENG_RAM_GB']) == '12' and 4096 < len(img) <= 192*2**20
        and img[:8] == b'ANDROID!' and struct.unpack_from('<I',img,40)[0] == 4
        and struct.unpack_from('<I',img,12)[0] == 0
        and hashlib.sha256(img).hexdigest() == manifest['outputs']['boot.img']['sha256']):
    raise SystemExit('Unexpected 12 GB v4 image')
info = json.loads((target/'boot/boot.json').read_text())
raw = zlib.decompress(img[4096:],31)
offset = info['shim_bytes'] + 0x300000
if raw[offset:offset+8] != b'UNXNFAT1' or struct.unpack_from('<Q',raw,16)[0] != len(raw):
    raise SystemExit('Missing embedded payload')
PY
objects=()
for window in OS SystemOS App; do
    objects+=(--object "$window.vroot=$target/tree/build/verified-root-$window/hashes.bin")
done
./unixnu build userdata -D ../UniXNU-sheng --os macos-27 "${objects[@]}"
printf 'Boot image: %s/%s/boot/boot.img\n' "$PWD" "$target"
printf 'Root image: %s/%s/userdata/unixnu-root.img\n' "$PWD" "$target"
