#!/usr/bin/env bash
# Applies, tests and regenerates the patch against an upstream Tailscale
# release. AGENTS.md describes when to use which command.
#
#   hack/patch.sh checkout <tag>    clone upstream <tag> into ./upstream and apply the patch;
#                                   where upstream changed, merge and leave conflict markers
#   hack/patch.sh test              vet, test and compile the patched code in ./upstream
#   hack/patch.sh save              write the changes in ./upstream back to patches/
#   hack/patch.sh verify <tag>...   check the saved patch on each release, like the image build
#   hack/patch.sh apply <dir>       apply the patch to an upstream checkout (the image build)
#
# Environment: UPSTREAM_URL (repository to clone), UPSTREAM_DIR (instead of ./upstream).
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
patch_file="$root/patches/0001-api-proxy-serve-certificate-from-tls-secret.patch"
upstream_url="${UPSTREAM_URL:-https://github.com/tailscale/tailscale.git}"
src="${UPSTREAM_DIR:-$root/upstream}"
pkg=./k8s-operator/api-proxy/

die() {
  echo "patch.sh: $*" >&2
  exit 1
}

usage() {
  sed -n '2,/^set -/{/^set -/!s/^# \{0,1\}//p;}' "${BASH_SOURCE[0]}" >&2
  exit 2
}

check_tag() {
  [[ "${1:-}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || die "'${1:-}' is not an upstream release tag (expected e.g. v1.106.5)"
}

# The upstream release the patch was generated against, from its header.
base_tag() {
  sed -n 's/^Base: \(v[0-9][0-9.]*\)$/\1/p' "$patch_file" | head -n 1
}

clone() { # <tag> <dir>
  git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$1" "$upstream_url" "$2"
}

unmerged() { # <dir>
  git -C "$1" diff --name-only --diff-filter=U
}

# Applies the patch to the checkout in <dir>. If it does not apply as it is,
# merges it: what the patch changed since its base release is combined with
# what upstream changed since then. Returns non-zero when that leaves
# conflicts, with conflict markers in the files.
apply_patch() { # <dir>
  local dir="$1" base
  if git -C "$dir" apply --check "$patch_file" 2>/dev/null; then
    git -C "$dir" apply "$patch_file"
    echo "patch.sh: the patch applies as it is"
    return 0
  fi
  base="$(base_tag)"
  [ -n "$base" ] || die "the patch does not apply and has no 'Base:' line to merge from"
  echo "patch.sh: the patch does not apply as it is; merging it from its base release $base"
  git -C "$dir" fetch --quiet --depth 1 origin "refs/tags/$base:refs/tags/$base"
  if git -C "$dir" apply --3way "$patch_file"; then
    echo "patch.sh: merged without conflicts"
    return 0
  fi
  return 1
}

run_tests() { # <dir>
  (
    cd "$1"
    ./tool/go vet "$pkg"
    ./tool/go test -count=1 "$pkg"
    CGO_ENABLED=0 GOOS=linux ./tool/go build -tags ts_kube,ts_package_container -o /dev/null ./cmd/k8s-operator
  )
}

need_checkout() {
  [ -d "$src/.git" ] || die "no checkout at $src; run: hack/patch.sh checkout <tag>"
  [ -z "$(unmerged "$src")" ] || die "unresolved conflicts in: $(unmerged "$src" | tr '\n' ' ')"
}

case "${1:-}" in
  checkout)
    check_tag "${2:-}"
    [ ! -e "$src" ] || die "$src exists; delete it first if its changes are saved or not needed"
    clone "$2" "$src"
    if apply_patch "$src"; then
      echo "patch.sh: $2 with the patch is in $src; next: hack/patch.sh test"
    else
      echo "patch.sh: CONFLICTS in: $(unmerged "$src" | tr '\n' ' ')" >&2
      echo "patch.sh: resolve them in $src, then: hack/patch.sh test && hack/patch.sh save" >&2
      exit 1
    fi
    ;;

  test)
    need_checkout
    run_tests "$src"
    echo "patch.sh: ok"
    ;;

  save)
    need_checkout
    tag="$(git -C "$src" describe --tags --exact-match HEAD)"
    check_tag "$tag"
    git -C "$src" add -A
    ! git -C "$src" diff --cached --quiet HEAD || die "$src has no changes to save"
    {
      cat <<EOF
Serve the API server proxy's TLS certificate from a Kubernetes Secret named
by TS_APISERVER_PROXY_TLS_SECRET. Background: README.md and AGENTS.md.

Written by hack/patch.sh save; do not edit by hand.
Base: $tag

EOF
      git -C "$src" -c diff.noprefix=false -c diff.mnemonicPrefix=false \
        diff --cached --full-index --no-color --no-ext-diff HEAD
    } > "$patch_file.tmp"
    mv "$patch_file.tmp" "$patch_file"
    echo "patch.sh: wrote ${patch_file#"$root"/} against $tag:"
    git -C "$src" diff --cached --stat HEAD
    ;;

  verify)
    [ $# -ge 2 ] || usage
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    failed=""
    for tag in "${@:2}"; do
      check_tag "$tag"
      echo "patch.sh: == $tag"
      if clone "$tag" "$tmp/$tag" && apply_patch "$tmp/$tag" && run_tests "$tmp/$tag"; then
        echo "patch.sh: $tag ok"
      else
        echo "patch.sh: $tag FAILED" >&2
        failed="$failed $tag"
      fi
    done
    [ -z "$failed" ] || die "failed on:$failed"
    ;;

  apply)
    [ -d "${2:-}/.git" ] || usage
    apply_patch "$2" \
      || die "the patch conflicts with this release and has to be rebased by hand, see AGENTS.md"
    ;;

  *)
    usage
    ;;
esac
