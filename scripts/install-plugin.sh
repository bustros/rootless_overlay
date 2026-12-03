#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: bash scripts/install-plugin.sh --advertise-ip IPV4 [options]

  --host USER@HOST     Install over SSH (default: current user; use the
                      daemon's account for rootless installs)
  --user USER          Install locally as this rootless Docker user via sudo
  --bundle FILE        Trusted plugin bundle (default: ./dist/rootless-overlay-linux-ARCH.tar.gz)
  --rootful           Use the system Docker socket without configuring pasta
  --iptables-backend nft|legacy
                      Plugin firewall backend (default: nft)
  --bind IPV4:PORT    VXLAN bind address (default: 192.168.254.100:51820 for
                     rootless, advertised IP on port 51820 for rootful)
  --plugin NAME:TAG    Plugin name (default: rootless-overlay:local)

Rootless mode requires systemd user services and pasta, pins the pasta subnet
to 192.168.254.0/24, and restarts Docker. Both modes replace an existing plugin
with the same name.
EOF
}

fail() {
    echo "Error: $*" >&2
    exit 1
}

valid_ipv4() {
    local ip=$1 octet
    local -a octets
    [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -r -a octets <<<"$ip"
    for octet in "${octets[@]}"; do
        [[ ${#octet} == 1 || $octet != 0* ]] || return 1
        (( 10#$octet <= 255 )) || return 1
    done
    (( 10#${octets[0]} > 0 && 10#${octets[0]} < 224 )) || return 1
}

host=
target_user=
bundle=
advertise=
unset bind
plugin=rootless-overlay:local
apply=0
rootful=()
backend_args=()
backend_env=()
while (($#)); do
    case $1 in
        --help|-h) usage; exit 0 ;;
        --rootful) rootful=(--rootful); shift ;;
        --iptables-backend)
            [[ ${2:-} == nft || ${2:-} == legacy ]] || fail "--iptables-backend must be nft or legacy"
            backend_args=(--iptables-backend "$2")
            backend_env=("OVERLAY_IPTABLES_BACKEND=$2")
            shift 2 ;;
        --host|--user|--bundle|--advertise-ip|--bind|--plugin)
            (($# >= 2)) || fail "Missing value for $1"
            case $1 in
                --host) host=$2 ;;
                --user) [[ -n $2 ]] || fail "Missing value for --user"; target_user=$2 ;;
                --bundle) bundle=$2 ;;
                --advertise-ip) advertise=$2 ;;
                --bind) bind=$2 ;;
                --plugin) plugin=$2 ;;
            esac
            shift 2 ;;
        --apply) apply=1; shift ;;
        *) fail "Unknown option: $1" ;;
    esac
done

valid_ipv4 "$advertise" || fail "--advertise-ip must be a unicast IPv4 address"
if ((${#rootful[@]})); then
    bind=${bind-"$advertise:51820"}
else
    bind=${bind-192.168.254.100:51820}
fi
[[ $bind =~ ^([0-9.]+):([0-9]{1,5})$ ]] || fail "--bind must be an IPv4 address and UDP port"
bind_ip=${BASH_REMATCH[1]}
bind_port=${BASH_REMATCH[2]}
valid_ipv4 "$bind_ip" || fail "--bind must use a unicast IPv4 address"
(( 10#$bind_port > 0 && 10#$bind_port <= 65535 )) || fail "--bind port must be between 1 and 65535"
[[ $plugin =~ ^[a-z0-9][a-z0-9._/-]*:[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]] ||
    fail "--plugin must be a plugin name with an explicit tag"
[[ -z $host || $host =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.@:-]*$ ]] || fail "Invalid SSH target"
if [[ -n $target_user ]]; then
    [[ $target_user =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*$ && $target_user != root ]] || fail "Invalid rootless user"
    [[ -z $host ]] && ((${#rootful[@]} == 0)) || fail "--user cannot be combined with --host or --rootful"
fi
(( ! apply )) || [[ -z $host && -z $target_user && -n $bundle ]] || fail "Invalid internal installation arguments"

run_target() {
    if [[ -n $host ]]; then
        ssh -- "$host" "$@"
    else
        sudo -H -u "$target_user" -- env -u XDG_RUNTIME_DIR -u DBUS_SESSION_BUS_ADDRESS -u XDG_CONFIG_HOME "$@"
    fi
}

architecture() {
    case $1 in
        x86_64|amd64) echo amd64 ;;
        aarch64|arm64) echo arm64 ;;
        *) fail "Unsupported target architecture: $1" ;;
    esac
}

if (( ! apply )); then
    if [[ -n $host ]]; then
        arch=$(architecture "$(ssh -- "$host" uname -m)")
    else
        arch=$(architecture "$(uname -m)")
    fi
    bundle=${bundle:-"./dist/rootless-overlay-linux-$arch.tar.gz"}
    [[ -f $bundle && -r $bundle ]] || fail "Cannot read bundle: $bundle"

    if [[ -n $host || -n $target_user ]]; then
        staging_dir=$(run_target mktemp -d /tmp/rootless-overlay.XXXXXXXX)
        [[ $staging_dir =~ ^/tmp/rootless-overlay\.[a-zA-Z0-9]{8}$ ]] ||
            fail "Unexpected temporary directory returned by target: $staging_dir"
        staged_bundle="$staging_dir/bundle.tar.gz"
        cleanup_staging() {
            if ! run_target rm -f -- "$staged_bundle" || ! run_target rmdir -- "$staging_dir"; then
                echo "Could not remove target temporary directory: $staging_dir" >&2
            fi
        }
        trap cleanup_staging EXIT
        run_target tee "$staged_bundle" <"$bundle" >/dev/null
        run_target bash -s -- --apply "${rootful[@]}" "${backend_args[@]}" --bundle "$staged_bundle" \
            --advertise-ip "$advertise" --bind "$bind" --plugin "$plugin" <"${BASH_SOURCE[0]}"
        exit
    fi
else
    arch=$(architecture "$(uname -m)")
fi

tools=(docker tar od)
if ((${#rootful[@]})); then
    socket=/var/run/docker.sock
else
    [[ $(id -u) != 0 ]] || fail "Run as the user running rootless Docker, not root"
    export XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
    export DBUS_SESSION_BUS_ADDRESS=${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}
    socket="$XDG_RUNTIME_DIR/docker.sock"
    tools+=(systemctl pasta)
fi
for tool in "${tools[@]}"; do
    command -v "$tool" >/dev/null || fail "Missing required tool: $tool"
done
docker_local() {
    env -u DOCKER_CONTEXT -u DOCKER_HOST docker --host "unix://$socket" "$@"
}
if ! security=$(docker_local info --format '{{json .SecurityOptions}}'); then
    if ((${#rootful[@]})); then
        fail "Cannot query system Docker at $socket; check that it is running and this account can access it"
    fi
    fail "Cannot query rootless Docker at $socket. Run as the daemon's user, or use --user USER for a local install via sudo. The installer does not use the CLI context."
fi
if ((${#rootful[@]})); then
    [[ $security != *'"name=rootless"'* ]] || fail "The system Docker socket points to a rootless daemon"
else
    [[ $security == *'"name=rootless"'* ]] || fail "The target Docker daemon is not rootless"
fi
swarm=$(docker_local info --format '{{.Swarm.LocalNodeState}}')
if [[ $swarm != inactive ]]; then
    echo "WARNING: Enabling the plugin on an active Swarm is unsupported; existing peers may not be discovered." >&2
fi

work_dir=$(mktemp -d "${TMPDIR:-/tmp}/rootless-overlay-install.XXXXXXXX")
cleanup_local() {
    rm -rf -- "$work_dir"
}
trap cleanup_local EXIT
tar --no-same-owner -xzf "$bundle" -C "$work_dir"
[[ -f $work_dir/config.json && -f $work_dir/rootfs/usr/local/bin/rootless-overlay ]] ||
    fail "Bundle is missing the plugin manifest or executable"
magic=$(od -An -tx1 -N6 "$work_dir/rootfs/usr/local/bin/rootless-overlay")
read -r m1 m2 m3 m4 class endian <<<"$magic"
[[ ${m1:-} == 7f && ${m2:-} == 45 && ${m3:-} == 4c && ${m4:-} == 46 &&
   ${class:-} == 02 && ${endian:-} == 01 ]] || fail "Bundle executable is not a 64-bit little-endian ELF"
machine=$(od -An -tu1 -j18 -N2 "$work_dir/rootfs/usr/local/bin/rootless-overlay")
read -r machine_low machine_high <<<"$machine"
case $arch:$machine_low:${machine_high:-} in
    amd64:62:0|arm64:183:0) ;;
    *) fail "Bundle executable does not match target architecture $arch" ;;
esac

docker_root=$(docker_local info --format '{{.DockerRootDir}}')
[[ $docker_root == /* && $docker_root != / ]] || fail "Docker did not report an absolute data root"
state_dir="${docker_root%/}/rootless-overlay-state/${plugin//\//@}"
(umask 077; mkdir -p -- "$state_dir")

settings_match() {
    local effective_env=$1 setting
    shift
    for setting in "$@"; do
        [[ " $effective_env " == *" $setting "* ]] || return 1
    done
}

configure_rootless() {
    local cidr_setting=DOCKERD_ROOTLESS_ROOTLESSKIT_FLAGS=--cidr=192.168.254.0/24
    local old_cidr_setting=DOCKERD_ROOTLESS_ROOTLESSKIT_FLAGS=--cidr=10.0.2.0/24
    local effective_env dropin_dir dropin
    dropin_dir=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/docker.service.d
    dropin="$dropin_dir/90-rootless-overlay.conf"
    local settings=(DOCKERD_ROOTLESS_ROOTLESSKIT_NET=pasta
        DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER=implicit
        DOCKERD_ROOTLESS_ROOTLESSKIT_MTU=1500
        DOCKERD_ROOTLESS_ROOTLESSKIT_DETACH_NETNS=false "$cidr_setting")
    effective_env=$(systemctl --user show docker.service --property=Environment --value)
    if [[ $effective_env =~ (^|[[:space:]])\"?DOCKERD_ROOTLESS_ROOTLESSKIT_FLAGS= &&
        " $effective_env " != *" $cidr_setting "* ]]; then
        if [[ " $effective_env " != *" $old_cidr_setting "* || ! -f $dropin ]] ||
            ! grep -Fxq -- "Environment=\"$old_cidr_setting\"" "$dropin"; then
            fail "Docker service already sets custom RootlessKit flags; review the service overrides before running the installer"
        fi
    fi
    settings_match "$effective_env" "${settings[@]}" && return 0
    echo "WARNING: Restarting the user's Docker service interrupts workloads." >&2
    mkdir -p -- "$dropin_dir"
    {
        printf '[Service]\n'
        printf 'Environment="%s"\n' "${settings[@]}"
    } >"$dropin"
    systemctl --user daemon-reload
    effective_env=$(systemctl --user show docker.service --property=Environment --value)
    settings_match "$effective_env" "${settings[@]}" ||
        fail "Docker service overrides required RootlessKit settings; resolve conflicting drop-ins before restarting"
    systemctl --user restart docker.service
    docker_local info >/dev/null
}

if ((${#rootful[@]})); then
    echo "WARNING: The rootful plugin manages interfaces and firewall rules in the host network namespace." >&2
else
    configure_rootless
fi

plugins=$(docker_local plugin ls --format '{{.Name}}')
if grep -Fxq -- "$plugin" <<<"$plugins"; then
    enabled=$(docker_local plugin inspect "$plugin" --format '{{.Enabled}}')
    if [[ $enabled == true ]]; then
        docker_local plugin disable "$plugin"
    fi
    docker_local plugin rm "$plugin"
fi
docker_local plugin create "$plugin" "$work_dir"
instance_id=$(docker_local plugin inspect "$plugin" --format '{{.Id}}')
[[ $instance_id =~ ^[a-f0-9]{64}$ ]] || fail "Docker did not report a valid plugin ID for $plugin"
docker_local plugin set "$plugin" "OVERLAY_BIND=$bind" "OVERLAY_ADVERTISE_IP=$advertise" \
    "state.source=$state_dir" "OVERLAY_INSTANCE_ID=$instance_id" "${backend_env[@]}"
docker_local plugin enable "$plugin"
echo "Installed $plugin for $arch with advertised address $advertise"
