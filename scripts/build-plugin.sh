#!/usr/bin/env bash
set -euo pipefail

usage() {
    printf 'Usage: bash %s [--platform linux/amd64|linux/arm64] [OUTPUT.tar.gz]\n' "$0"
}

platform=()
default_archive=dist/rootless-overlay.tar.gz
if [[ $# == 1 && ( $1 == -h || $1 == --help ) ]]; then
    usage
    exit 0
fi
if [[ ${1:-} == --platform ]]; then
    case ${2:-} in
        linux/amd64|linux/arm64) ;;
        *)
            echo "Platform must be linux/amd64 or linux/arm64" >&2
            usage >&2
            exit 2
            ;;
    esac
    platform=(--platform "$2")
    default_archive="dist/rootless-overlay-linux-${2#linux/}.tar.gz"
    shift 2
fi
if [[ $# -gt 1 ]]; then
    usage >&2
    exit 2
fi

archive=${1-$default_archive}
if [[ $archive != *.tar.gz ]]; then
    echo "Output path must end in .tar.gz" >&2
    exit 2
fi

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
mkdir -p -- "$(dirname -- "$archive")"
temp_archive=$(mktemp -- "$archive.tmp.XXXXXXXX")
trap 'rm -f -- "$temp_archive"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

docker build "${platform[@]}" --target plugin-bundle --output type=tar,dest=- "$repo_dir" |
    gzip -n >"$temp_archive"
mv -fT -- "$temp_archive" "$archive"
printf 'Built plugin bundle: %s\n' "$archive"
