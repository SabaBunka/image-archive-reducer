#!/bin/bash
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
destination="$project_root/.build/sevenzip"
checksum=bee04358cbcbc7106273cee0e8d72916db2696c48067a3538c34d8cd6fd16578
if [[ -x "$destination/7zz" && -f "$destination/ready-$checksum" ]]; then exit 0; fi
mkdir -p "$destination"
archive="$destination/7z2604-mac.tar.xz"
if [[ ! -f "$archive" ]]; then
  curl --fail --location --retry 3 https://github.com/ip7z/7zip/releases/download/26.04/7z2604-mac.tar.xz -o "$archive.download"
  mv "$archive.download" "$archive"
fi
echo "$checksum  $archive" | shasum -a 256 --check
tar -xf "$archive" -C "$destination" 7zz License.txt
chmod +x "$destination/7zz"
touch "$destination/ready-$checksum"
