#!/usr/bin/env bash
set -euo pipefail

bundle=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
mkdir -p "${1:?Usage: bash prepare-sources.sh BUILD_WORKSPACE}"
workspace=$(cd "$1" && pwd)
core="$workspace/UniXNU"
device="$workspace/UniXNU-sheng"
uefi="$workspace/uefi-sheng"

checkout() {
    local path=$1 name=$2 revision=$3
    if [[ ! -e "$path/.git" ]]; then
        if [[ -e "$path" ]]; then
            printf 'Expected a dedicated Git checkout at %s\n' "$path" >&2
            exit 1
        fi
        git init -q "$path"
        git -C "$path" remote add origin "https://github.com/UniXNU/$name.git"
        git -C "$path" fetch --depth 1 origin "$revision"
        git -C "$path" switch --detach FETCH_HEAD
    fi
    if [[ $(git -C "$path" rev-parse HEAD) != "$revision" ]]; then
        printf 'Expected %s at %s\n' "$revision" "$path" >&2
        exit 1
    fi
}

checkout "$core" UniXNU 24d4779e28a6536f18d42bdcb1ea5ce8f5a09009
checkout "$device" UniXNU-sheng 57c106525f340cb869d4f6f98501bc7a1fcbc054
checkout "$uefi" uefi-sheng f8cd5789f33614fabee0901fbb512b050efbaa58
checkout "$workspace/NativeMetal" NativeMetal 13fdbead63070f54d7f0a95dfbbac80874fc1c81
for repo in "$core" "$device"; do
    git -C "$repo" submodule update --init --recursive --depth 1
done
ufs="$device/drivers/ShengUfs"
test "$(git -C "$ufs" rev-parse HEAD)" = "$(git -C "$device" rev-parse HEAD:drivers/ShengUfs)"

# Use the release's own board settings, not the older porting record or board hunk.
apply_profile() {
    local repo=$1 file="$bundle/patches/$2"
    shift 2
    if git -C "$repo" apply --reverse --check "$@" "$file" 2>/dev/null; then return; fi
    git -C "$repo" apply --check "$@" "$file"
    git -C "$repo" apply "$@" "$file"
}
apply_profile "$core" core.patch --include='scripts/*'
apply_profile "$device" device.patch --include=package/SourceStorage.cpp
# Only the GPT parser changes. Keep the release's driver diagnostics intact.
apply_profile "$ufs" sheng-ufs.patch --include=RootLayout.h
grep -Fq 'kRootPartitionName[] = UNIXNU_SHENG_ROOT_PARTITION' "$ufs/RootLayout.h"
python3 - "$device/board.toml" <<'PY'
import sys, tomllib
from pathlib import Path
p = Path(sys.argv[1])
text = p.read_text()
key = 'macos-27.3-26C5035r'
marker = '["os_overrides"."' + key + '"."payload"]'
head, tail = text.split(marker)
if 'gpu-owned-coherent=1' not in tail:
    for old, new in [
        ('"data_gib" = 210', '"data_gib" = 120'),
        ('"max_image_bytes" = 202375168', '"max_image_bytes" = 201326592'),
        ('"gpu-metal=1"', '"gpu-metal=1", "gpu-owned-coherent=1"'),
    ]:
        if tail.count(old) != 1:
            raise SystemExit('Unexpected macOS board settings')
        tail = tail.replace(old, new)
    tail += '\n["os_overrides"."' + key + '"."userdata"]\n"target_partition" = "linux"\n"capacity_bytes" = 161061273600\n'
    text = head + marker + tail
board = tomllib.loads(text)
profile = board['os_overrides'][key]
image = board['bootimg']['image']
if not (profile['userdata']['target_partition'] == 'linux'
        and profile['userdata']['capacity_bytes'] == 150 * 2**30
        and profile['payload']['runtime']['data_gib'] == 120
        and 'gpu-owned-coherent=1' in profile['payload']['kernel_args']
        and profile['bootimg']['max_image_bytes'] == 192 * 2**20
        and image['header_version'] == 4 and image['embed_ramdisk_in_kernel']):
    raise SystemExit('Unexpected sheng boot or storage profile')
p.write_text(text)
PY
