#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:-1.0.0}"
if [[ ! "$VERSION" =~ ^[0-9A-Za-z][0-9A-Za-z.+-]*$ ]]; then
  echo "Invalid release version: $VERSION" >&2
  exit 2
fi

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
cd "$repo_root"
out_dir="$repo_root/build/packages"
package_name="farmpal-$VERSION"
tarball="$package_name.tar.gz"
work_dir="$(mktemp -d)"
trap 'rm -rf -- "$work_dir"' EXIT
export_dir="$work_dir/$package_name"
mkdir "$export_dir"

if git archive HEAD > "$work_dir/head.tar"; then
  tar -xf "$work_dir/head.tar" -C "$export_dir"
else
  echo "git archive failed. Copying tracked files from a fresh HEAD checkout." >&2
  mkdir "$work_dir/checkout"
  export_index="$work_dir/index"
  GIT_INDEX_FILE="$export_index" git read-tree HEAD
  GIT_INDEX_FILE="$export_index" git checkout-index --all --prefix="$work_dir/checkout/"
  rsync -a "$work_dir/checkout/" "$export_dir/"
fi

find "$export_dir" -mindepth 1 \
  \( -name .git -o -name node_modules -o -name dist -o -name data -o -name logs \) \
  -prune -exec rm -rf -- {} +

(
  cd "$export_dir"
  # The scanner reads Git's index and, when installed, gitleaks reads commit history.
  git init -q
  git add -f -- .
  git -c user.name='FarmPal Packaging' -c user.email='packaging@example.invalid' \
    -c core.hooksPath=/dev/null -c commit.gpgSign=false commit -qm 'Snapshot for secret scan'
  npm run secret-scan
  rm -rf -- .git

  for script in scripts/*.sh; do
    bash -n "$script"
  done
)

(
  cd "$work_dir"
  tar -czf "$tarball" -- "$package_name"
  sha256sum "$tarball" > CHECKSUMS.sha256
)

mkdir -p "$out_dir"
mv -f -- "$work_dir/$tarball" "$out_dir/$tarball"
mv -f -- "$work_dir/CHECKSUMS.sha256" "$out_dir/CHECKSUMS.sha256"
ls -lh -- "$out_dir/$tarball" "$out_dir/CHECKSUMS.sha256"
