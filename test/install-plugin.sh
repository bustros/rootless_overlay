#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
mkdir -p "$scratch/bin" "$scratch/bundle/rootfs/usr/local/bin" "$scratch/home"
printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000\076\000' \
    >"$scratch/bundle/rootfs/usr/local/bin/rootless-overlay"
printf '{}\n' >"$scratch/bundle/config.json"
tar -czf "$scratch/bundle.tar.gz" -C "$scratch/bundle" .

cat >"$scratch/bin/id" <<'EOF'
#!/usr/bin/env bash
echo 1001
EOF
cat >"$scratch/bin/uname" <<'EOF'
#!/usr/bin/env bash
echo "${TEST_ARCH:-x86_64}"
EOF
cat >"$scratch/bin/pasta" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat >"$scratch/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >>"$TEST_LOG"
if [[ $* == *--property=Environment* ]]; then
    printf 'DOCKERD_ROOTLESS_ROOTLESSKIT_NET=%s DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER=implicit DOCKERD_ROOTLESS_ROOTLESSKIT_MTU=1500 DOCKERD_ROOTLESS_ROOTLESSKIT_DETACH_NETNS=false' "${TEST_NETWORK:-pasta}"
    dropin="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/docker.service.d/90-rootless-overlay.conf"
    if [[ -v TEST_FLAGS ]]; then
        printf ' %s' "$TEST_FLAGS"
    elif [[ -f $dropin ]]; then
        printf ' %s' "$(sed -n 's/^Environment="\(DOCKERD_ROOTLESS_ROOTLESSKIT_FLAGS=.*\)"$/\1/p' "$dropin")"
    fi
    printf '\n'
fi
EOF
cat >"$scratch/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >>"$TEST_LOG"
shift 2
case "$*" in
    'info --format {{json .SecurityOptions}}')
        [[ ${TEST_INFO_FAIL:-0} == 0 ]] || exit 1
        echo "${TEST_SECURITY:-[\"name=rootless\"]}" ;;
    'info --format {{.Swarm.LocalNodeState}}') echo "${TEST_SWARM:-inactive}" ;;
    'info --format {{.DockerRootDir}}') echo "$TEST_DOCKER_ROOT" ;;
    'plugin inspect rootless-overlay:local --format {{.Id}}') echo "${TEST_INSTANCE_ID:-$TEST_FIRST_ID}" ;;
    'plugin ls --format {{.Name}}') [[ ${TEST_EXISTING:-0} == 0 ]] || echo rootless-overlay:local ;;
    'plugin inspect rootless-overlay:local --format {{.Enabled}}') echo true ;;
    'plugin disable rootless-overlay:local') [[ ${TEST_DISABLE_FAIL:-0} == 0 ]] ;;
esac
EOF
cat >"$scratch/bin/ssh" <<'EOF'
#!/usr/bin/env bash
echo "ssh $*" >>"$TEST_LOG"
shift 2
if (($# == 1)); then
    bash -c "$1"
else
    "$@"
fi
EOF
cat >"$scratch/bin/sudo" <<'EOF'
#!/usr/bin/env bash
set -eu
echo "sudo $*" >>"$TEST_LOG"
[[ $1 == -H && $2 == -u && $3 == dockeruser && $4 == -- ]]
shift 4
HOME="$TEST_TARGET_HOME" "$@"
EOF
chmod +x "$scratch/bin/"*
export PATH="$scratch/bin:$PATH" HOME="$scratch/home" XDG_CONFIG_HOME="$scratch/home/config"
export XDG_RUNTIME_DIR="$scratch/runtime" TEST_LOG="$scratch/log"
export TEST_TARGET_HOME="$scratch/dockeruser" TEST_DOCKER_ROOT="$scratch/docker-data"
printf -v TEST_FIRST_ID '%064d' 1
printf -v second_id '%064d' 2
export TEST_FIRST_ID
state_dir="$TEST_DOCKER_ROOT/rootless-overlay-state/rootless-overlay:local"
installer="$repo_dir/scripts/install-plugin.sh"

run_install() {
    bash "$installer" --bundle "$scratch/bundle.tar.gz" --advertise-ip 192.0.2.11 "$@"
}

mkdir -p "$scratch/dist"
cp "$scratch/bundle.tar.gz" "$scratch/dist/rootless-overlay-linux-amd64.tar.gz"
(
    cd "$scratch"
    bash "$installer" --advertise-ip 192.0.2.11
) >"$scratch/output" 2>&1
grep -Fq 'docker --host unix://'"$XDG_RUNTIME_DIR"'/docker.sock plugin enable rootless-overlay:local' "$TEST_LOG"
grep -Fxq 'Environment="DOCKERD_ROOTLESS_ROOTLESSKIT_NET=pasta"' \
    "$XDG_CONFIG_HOME/systemd/user/docker.service.d/90-rootless-overlay.conf"
grep -Fxq 'Environment="DOCKERD_ROOTLESS_ROOTLESSKIT_FLAGS=--cidr=192.168.254.0/24"' \
    "$XDG_CONFIG_HOME/systemd/user/docker.service.d/90-rootless-overlay.conf"
new_bind='plugin set rootless-overlay:local OVERLAY_BIND=192.168.254.100:51820'
grep -Fq "$new_bind" "$TEST_LOG"

: >"$TEST_LOG"
dropin="$XDG_CONFIG_HOME/systemd/user/docker.service.d/90-rootless-overlay.conf"
sed -i 's/--cidr=192\.168\.254\.0\/24/--cidr=10.0.2.0\/24/' "$dropin"
run_install >"$scratch/output" 2>&1
grep -Fxq 'Environment="DOCKERD_ROOTLESS_ROOTLESSKIT_FLAGS=--cidr=192.168.254.0/24"' "$dropin"
grep -Fq "$new_bind" "$TEST_LOG"

: >"$TEST_LOG"
if TEST_INFO_FAIL=1 run_install >"$scratch/output" 2>&1; then
    echo "Expected failure when the current user's Docker socket is unavailable" >&2
    exit 1
fi
grep -Fq 'use --user USER for a local install via sudo' "$scratch/output"
if grep -Eq '^systemctl | plugin create ' "$TEST_LOG"; then
    echo "Installation proceeded without access to the target Docker daemon" >&2
    exit 1
fi

: >"$TEST_LOG"
chmod 600 "$scratch/dist/rootless-overlay-linux-amd64.tar.gz"
(
    cd "$scratch"
    bash "$installer" --user dockeruser --advertise-ip 192.0.2.11
) >"$scratch/output" 2>&1
grep -Fxq 'docker --host unix:///run/user/1001/docker.sock plugin enable rootless-overlay:local' "$TEST_LOG"
[[ -f $TEST_TARGET_HOME/.config/systemd/user/docker.service.d/90-rootless-overlay.conf ]]
staged_dir=$(sed -n 's/^sudo .* rmdir -- \(\/tmp\/rootless-overlay\.[a-zA-Z0-9]\{8\}\)$/\1/p' "$TEST_LOG")
[[ -n $staged_dir && ! -e $staged_dir ]]
[[ $(stat -c '%a' "$scratch/dist/rootless-overlay-linux-amd64.tar.gz") == 600 ]]

: >"$TEST_LOG"
if run_install --user dockeruser --rootful >"$scratch/output" 2>&1; then
    echo "Expected --user to reject rootful mode" >&2
    exit 1
fi
grep -Fq -- '--user cannot be combined with --host or --rootful' "$scratch/output"
[[ ! -s $TEST_LOG ]]

: >"$TEST_LOG"
if TEST_FLAGS='DOCKERD_ROOTLESS_ROOTLESSKIT_FLAGS=--cidr=10.0.2.0/24' \
    run_install >"$scratch/output" 2>&1; then
    echo "Expected existing custom RootlessKit flags to be preserved" >&2
    exit 1
fi
grep -Fq 'already sets custom RootlessKit flags' "$scratch/output"
if grep -Eq 'daemon-reload|restart docker.service' "$TEST_LOG"; then
    echo "Changed the running service despite custom RootlessKit flags" >&2
    exit 1
fi

: >"$TEST_LOG"
printf 'saved checkpoint\n' >"$state_dir/state.json"
TEST_EXISTING=1 TEST_SWARM=active TEST_INSTANCE_ID="$second_id" run_install >"$scratch/output" 2>&1
grep -Fq "state.source=$state_dir OVERLAY_INSTANCE_ID=$second_id" "$TEST_LOG"
grep -Fxq 'saved checkpoint' "$state_dir/state.json"
if grep -Fq 'restart docker.service' "$TEST_LOG"; then
    echo "Restarted Docker even though RootlessKit was already configured" >&2
    exit 1
fi
grep -Fq 'active Swarm is unsupported' "$scratch/output"
grep -Fq 'plugin disable rootless-overlay:local' "$TEST_LOG"
grep -Fq 'plugin rm rootless-overlay:local' "$TEST_LOG"
grep -Fq 'plugin enable rootless-overlay:local' "$TEST_LOG"

: >"$TEST_LOG"
if TEST_EXISTING=1 TEST_DISABLE_FAIL=1 run_install >"$scratch/output" 2>&1; then
    echo "Expected plugin disable failure" >&2
    exit 1
fi
if grep -Fq 'plugin rm ' "$TEST_LOG"; then
    echo "Removed plugin after disable failure" >&2
    exit 1
fi

: >"$TEST_LOG"
if TEST_ARCH=aarch64 run_install >"$scratch/output" 2>&1; then
    echo "Expected architecture mismatch" >&2
    exit 1
fi
grep -Fq 'does not match target architecture arm64' "$scratch/output"
if grep -Fq 'restart docker.service' "$TEST_LOG"; then
    echo "Restarted Docker before validating the bundle" >&2
    exit 1
fi

: >"$TEST_LOG"
if TEST_NETWORK=slirp4netns run_install >"$scratch/output" 2>&1; then
    echo "Expected a service configuration conflict" >&2
    exit 1
fi
grep -Fq 'resolve conflicting drop-ins' "$scratch/output"
if grep -Fq 'restart docker.service' "$TEST_LOG"; then
    echo "Restarted Docker despite a service configuration conflict" >&2
    exit 1
fi

: >"$TEST_LOG"
if bash "$installer" --bundle "$scratch/bundle.tar.gz" --advertise-ip 192.168.01.1 >"$scratch/output" 2>&1; then
    echo "Expected an invalid IPv4 address to be rejected" >&2
    exit 1
fi
[[ ! -s $TEST_LOG ]]

: >"$TEST_LOG"
run_install --host user@example >"$scratch/output" 2>&1
grep -Fq 'ssh -- user@example uname -m' "$TEST_LOG"
grep -Fq 'ssh -- user@example bash -s -- --apply' "$TEST_LOG"
grep -Fq 'plugin enable rootless-overlay:local' "$TEST_LOG"

: >"$TEST_LOG"
TEST_SECURITY='[]' run_install --rootful >"$scratch/output" 2>&1
grep -Fxq "docker --host unix:///var/run/docker.sock plugin set rootless-overlay:local OVERLAY_BIND=192.0.2.11:51820 OVERLAY_ADVERTISE_IP=192.0.2.11 state.source=$state_dir OVERLAY_INSTANCE_ID=$TEST_FIRST_ID" "$TEST_LOG"
grep -Fxq 'docker --host unix:///var/run/docker.sock plugin enable rootless-overlay:local' "$TEST_LOG"

TEST_SECURITY='[]' run_install --rootful --host user@example --bind 192.0.2.11:4789 \
    --iptables-backend legacy >"$scratch/output" 2>&1
grep -Fq 'ssh -- user@example bash -s -- --apply --rootful' "$TEST_LOG"
grep -Fxq "docker --host unix:///var/run/docker.sock plugin set rootless-overlay:local OVERLAY_BIND=192.0.2.11:4789 OVERLAY_ADVERTISE_IP=192.0.2.11 state.source=$state_dir OVERLAY_INSTANCE_ID=$TEST_FIRST_ID OVERLAY_IPTABLES_BACKEND=legacy" "$TEST_LOG"
if grep -q '^systemctl ' "$TEST_LOG"; then
    echo "Rootful installation touched the Docker service" >&2
    exit 1
fi

: >"$TEST_LOG"
if run_install --rootful >"$scratch/output" 2>&1; then
    echo "Expected rootful installation to reject a rootless socket" >&2
    exit 1
fi
grep -Fq 'system Docker socket points to a rootless daemon' "$scratch/output"
if grep -Fq 'plugin create' "$TEST_LOG"; then
    echo "Installed a plugin despite a daemon mode mismatch" >&2
    exit 1
fi
echo "Installer tests passed"
