#!/bin/sh
# Install a release archive, then offer optional agent integrations on a terminal.
set -eu

fail() { printf 'pai install: %s\n' "$*" >&2; exit 1; }
repo=phongndo/pai
version=${PAI_VERSION:-0.7.0}
tag=v${version#v}
dir=${PAI_INSTALL_DIR:-${XDG_BIN_HOME:-$HOME/.local/bin}}
case "$dir" in /*) ;; *) fail "PAI_INSTALL_DIR must be an absolute path" ;; esac
case "$tag" in v[0-9]*) ;; *) fail "expected a version like 0.7.0" ;; esac
case "${tag#v}" in *[!0-9.]*) fail "invalid version" ;; esac

case "$(uname -s)" in
  Darwin) os=apple-darwin ;;
  Linux) os=unknown-linux-gnu ;;
  *) fail "Pai runs on macOS and Linux" ;;
esac
case "$(uname -m)" in
  arm64|aarch64) arch=aarch64 ;;
  x86_64|amd64) arch=x86_64 ;;
  *) fail "Pai requires arm64 or x86_64" ;;
esac
if [ "$os" = apple-darwin ] && [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || true)" = 1 ]; then
  arch=aarch64
fi
name=pai-$tag-$arch-$os
base=${PAI_RELEASE_BASE_URL:-https://github.com/$repo/releases/download/$tag}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
printf 'Downloading %s\n' "$name"
for file in "$name.tar.gz" SHA256SUMS; do
  curl -fsSL --retry 3 "$base/$file" -o "$tmp/$file"
done
(
  cd "$tmp"
  awk -v name="$name.tar.gz" '$2 == name { print; count++ } END { exit count != 1 }' SHA256SUMS > selected || exit 1
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -c selected
  else
    shasum -a 256 -c selected
  fi
) || fail "archive checksum verification failed"
if [ -z "${PAI_RELEASE_BASE_URL:-}" ] && command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
  gh attestation verify "$tmp/$name.tar.gz" --repo "$repo" \
    --signer-workflow "$repo/.github/workflows/release.yml" --source-ref refs/heads/main ||
    fail "could not verify build provenance"
fi

tar -xzf "$tmp/$name.tar.gz" -C "$tmp" "$name/pai"
"$tmp/$name/pai" --version | grep -Fq "\"version\":\"${tag#v}\"" || fail "unexpected binary version"
mkdir -p "$dir"
[ ! -L "$dir/pai" ] && [ ! -d "$dir/pai" ] || fail "refusing to replace a link or directory at $dir/pai"
(
  staged=$(mktemp "$dir/.pai.XXXXXXXX")
  trap 'rm -f "$staged"' EXIT
  cp "$tmp/$name/pai" "$staged"
  chmod 755 "$staged"
  mv -f "$staged" "$dir/pai"
)
printf 'Installed Pai %s at %s/pai\n' "$tag" "$dir"
# shellcheck disable=SC2016
case ":$PATH:" in
  *":$dir:"*) ;;
  *) printf 'Add this to your shell profile\n  export PATH="%s:$PATH"\n' "$dir" ;;
esac
if [ -z "${PAI_NO_SETUP:-}" ] && [ -t 1 ] && ( : </dev/tty ) 2>/dev/null; then
  PATH="$dir:$PATH" "$dir/pai" install </dev/tty
else
  printf 'Optional agent setup: pai install\n'
fi
