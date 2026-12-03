#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 3 && $# != 4 ]]; then
    echo "Usage: bash $0 UBUNTU_CLOUD_IMAGE DOCKER_ARCHIVE ROOTLESS_EXTRAS_ARCHIVE [TRUSTED_PLUGIN_BUNDLE]" >&2
    exit 2
fi

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo_dir=$(cd -- "$script_dir/../.." && pwd)
base=$(realpath -e -- "$1")
docker_archive=$(realpath -e -- "$2")
extras_archive=$(realpath -e -- "$3")
bundle=${4:-}
if [[ -n $bundle ]]; then
    bundle=$(realpath -e -- "$bundle")
fi
for tool in qemu-system-x86_64 qemu-img cloud-localds python3 ssh ssh-keygen tar docker; do
    command -v "$tool" >/dev/null || { echo "Missing required tool: $tool" >&2; exit 1; }
done
if [[ ! -r /dev/kvm || ! -w /dev/kvm ]]; then
    echo "The test needs read/write access to /dev/kvm" >&2
    exit 1
fi
scratch=$(mktemp -d /tmp/rootless-vm.XXXXXXXX)
pids=()
cleanup() {
    local status=$? pid
    for pid in "${pids[@]}"; do
        if kill -0 "$pid" 2>/dev/null; then
            kill -TERM "$pid"
        fi
        wait "$pid" || true
    done
    if (( status == 0 )); then
        rm -rf -- "$scratch"
    else
        echo "VM test failed; logs and guest disks: $scratch" >&2
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
ssh-keygen -q -t ed25519 -N '' -f "$scratch/key"
{
    echo '#cloud-config'
    echo 'ssh_authorized_keys:'
    printf '  - %s\n' "$(<"$scratch/key.pub")"
    cat <<'YAML'
package_update: true
packages: [uidmap, iptables, dbus-user-session, iputils-ping, passt, apparmor]
write_files:
  - path: /etc/apparmor.d/home.ubuntu.bin.rootlesskit
    content: |
      abi <abi/4.0>,
      include <tunables/global>
      /home/ubuntu/bin/rootlesskit flags=(unconfined) {
          userns,
      }
runcmd:
  - [apparmor_parser, -r, /etc/apparmor.d/home.ubuntu.bin.rootlesskit]
YAML
} >"$scratch/user-data"

ports=$(python3 - <<'PY'
import socket

with socket.socket() as first, socket.socket() as second:
    first.bind(("127.0.0.1", 0))
    second.bind(("127.0.0.1", 0))
    print(first.getsockname()[1], second.getsockname()[1])
PY
)
read -r manager_port worker_port <<<"$ports"

start_vm() {
    local node=$1 port=$2 mac=$3 address=$4
    shift 4
    printf 'instance-id: rootless-%s\nlocal-hostname: rootless-%s\n' "$node" "$node" >"$scratch/$node.metadata"
    cat >"$scratch/$node.network" <<YAML
version: 2
ethernets:
  mgmt:
    match: {macaddress: '52:54:00:20:00:01'}
    dhcp4: true
  lab:
    match: {macaddress: '$mac'}
    addresses: [$address/30]
YAML
    cloud-localds --network-config="$scratch/$node.network" \
        "$scratch/$node.seed" "$scratch/user-data" "$scratch/$node.metadata"
    qemu-img create -q -f qcow2 -F qcow2 -b "$base" "$scratch/$node.qcow2" 10G
    qemu-system-x86_64 -accel kvm -cpu host -smp 2 -m 2048 -display none -monitor none \
        -serial "file:$scratch/$node.console" \
        -drive "file=$scratch/$node.qcow2,if=virtio,format=qcow2" \
        -drive "file=$scratch/$node.seed,if=virtio,format=raw,readonly=on" \
        -netdev "user,id=mgmt,hostfwd=tcp:127.0.0.1:$port-:22" \
        -device virtio-net-pci,netdev=mgmt,mac=52:54:00:20:00:01 \
        -netdev "stream,id=lab,addr.type=unix,addr.path=$scratch/lan.sock,$1" \
        -device "virtio-net-pci,netdev=lab,mac=$mac" >"$scratch/$node.qemu.log" 2>&1 &
    pids+=("$!")
}

echo "Starting two KVM guests; work directory: $scratch"
start_vm manager "$manager_port" 52:54:00:20:01:01 192.0.2.1 server=on
for (( attempt = 0; attempt < 50; attempt++ )); do
    [[ -S $scratch/lan.sock ]] && break
    sleep 0.1
done
test -S "$scratch/lan.sock"
start_vm worker "$worker_port" 52:54:00:20:01:02 192.0.2.2 server=off

guest() {
    local port=$1
    shift
    ssh -p "$port" -i "$scratch/key" -o IdentitiesOnly=yes -o BatchMode=yes \
        -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$scratch/known_hosts" \
        -o ConnectTimeout=3 "$@"
}

run_guest() {
    local port=$1
    shift
    guest "$port" ubuntu@127.0.0.1 "$@"
}

prepare() {
    local port=$1 attempt
    for (( attempt = 0; attempt < 120; attempt++ )); do
        if run_guest "$port" true 2>/dev/null; then
            break
        fi
        sleep 1
    done
    run_guest "$port" 'cloud-init status --wait'
    run_guest "$port" 'mkdir -p ~/vm-dist'
    run_guest "$port" 'cat > ~/vm-dist/docker.tgz' <"$docker_archive"
    run_guest "$port" 'cat > ~/vm-dist/extras.tgz' <"$extras_archive"
    run_guest "$port" bash -se <"$script_dir/vm-guest.sh"
}

prepare "$manager_port" &
manager_setup=$!
prepare "$worker_port" &
worker_setup=$!
wait "$manager_setup"
wait "$worker_setup"

forward_docker() {
    local port=$1 node=$2 socket pid
    socket=$(run_guest "$port" 'printf "%s/docker.sock" "$XDG_RUNTIME_DIR"')
    guest "$port" -N -o ExitOnForwardFailure=yes -L "$scratch/$node.sock:$socket" ubuntu@127.0.0.1 &
    pid=$!
    pids+=("$pid")
    for (( attempt = 0; attempt < 30; attempt++ )); do
        if [[ -S $scratch/$node.sock ]]; then
            return
        fi
        sleep 0.2
    done
    echo "Could not forward the rootless Docker socket for $node" >&2
    return 1
}

d() {
    local node=$1
    shift
    env -u DOCKER_CONTEXT docker --host "unix://$scratch/$node.sock" "$@"
}

forward_docker "$manager_port" manager
forward_docker "$worker_port" worker

run_guest "$manager_port" 'ping -n -c 2 -W 2 192.0.2.2'
run_guest "$worker_port" 'ping -n -c 2 -W 2 192.0.2.1'

image=alpine:3.23
plugin=rootless-overlay:local
if [[ -n ${SWARM_PAIR_UDP_MBPS:-} ]]; then
    image=local/rootless-pair-traffic:dev
    d manager build -t "$image" - <<'DOCKERFILE'
FROM alpine:3.23
RUN apk add --no-cache iperf3
DOCKERFILE
else
    d manager pull "$image"
fi
d manager image save "$image" | d worker image load
mkdir -p "$scratch/bundle"
if [[ -n $bundle ]]; then
    sha256sum -- "$bundle"
else
    bundle="$scratch/plugin.tar.gz"
    env -u DOCKER_CONTEXT DOCKER_HOST="unix://$scratch/manager.sock" \
        bash "$repo_dir/scripts/build-plugin.sh" "$bundle"
fi
tar --no-same-owner -xzf "$bundle" -C "$scratch/bundle"

install_plugin() {
    local node=$1 advertise=$2 port=$3 instance_id
    local state_dir=/home/ubuntu/.local/share/rootless-overlay-state
    run_guest "$port" "mkdir -m 700 -p '$state_dir'"
    d "$node" plugin create "$plugin" "$scratch/bundle"
    instance_id=$(d "$node" plugin inspect "$plugin" --format '{{.Id}}')
    d "$node" plugin set "$plugin" OVERLAY_BIND=192.168.254.100:51820 \
        "OVERLAY_ADVERTISE_IP=$advertise" "state.source=$state_dir" "OVERLAY_INSTANCE_ID=$instance_id"
    d "$node" plugin enable "$plugin"
}
install_plugin manager 192.0.2.1 "$manager_port"
install_plugin worker 192.0.2.2 "$worker_port"

d manager swarm init --listen-addr 0.0.0.0:2377 --advertise-addr 192.0.2.1 \
    --data-path-addr 192.0.2.1 >/dev/null
run_guest "$manager_port" 'for (( i=0; i<20; i++ )); do
    [[ -n $(ss -Hln "sport = :2377") ]] && exit 0
    sleep 0.5
done
echo "pasta did not publish the manager TCP listener" >&2
exit 1'
d worker swarm join --listen-addr 0.0.0.0:2377 --advertise-addr 192.0.2.2 \
    --data-path-addr 192.0.2.2 --token "$(d manager swarm join-token -q worker)" 192.0.2.1:2377

test_overlay() {
    SWARM_PAIR_IMAGE="$image" bash "$script_dir/swarm-pair.sh" "unix://$scratch/manager.sock" \
        "unix://$scratch/worker.sock" "$plugin" "$1"
}
restart_worker() {
    local worker_id attempt status
    worker_id=$(d worker info --format '{{.Swarm.NodeID}}') || return 1
    run_guest "$worker_port" 'set -e
    pid_file="$XDG_RUNTIME_DIR/dockerd-rootless/child_pid"
    old_pid=$(cat "$pid_file")
    systemctl --user restart docker.service
    for (( i=0; i<60; i++ )); do
        if [[ -s $pid_file ]] && [[ $(<"$pid_file") != "$old_pid" ]] &&
           "$HOME/bin/docker" --host "unix://$XDG_RUNTIME_DIR/docker.sock" info >/dev/null 2>&1; then
            exit 0
        fi
        sleep 1
    done
    journalctl --user -u docker.service -n 40 --no-pager >&2
    exit 1' || return 1
    if [[ $(d worker info --format '{{.Swarm.NodeID}}') != "$worker_id" ]]; then
        echo "Worker did not retain its Swarm node ID after restart" >&2
        return 1
    fi
    for (( attempt = 0; attempt < 60; attempt++ )); do
        status=$(d manager node inspect "$worker_id" --format '{{.Status.State}}') || return 1
        [[ $status == ready ]] && return 0
        sleep 1
    done
    echo "Worker did not become ready after restart" >&2
    return 1
}

if [[ ${VM_PAIR_RESTART_EXISTING:-0} == 1 ]]; then
    overlay_id=$(d manager network create --scope swarm --attachable --driver "$plugin" \
        --subnet 10.221.0.0/24 restart-overlay)
    d manager run -d --name restart-manager --network restart-overlay "$image" sleep 600
    worker_container=$(d worker run -d --restart always --name restart-worker --network restart-overlay "$image" sleep 600)
    worker_node=$(d worker info --format '{{.Swarm.NodeID}}')
    service=$(d manager service create --detach --no-resolve-image --name restart-service \
        --network "$overlay_id" --endpoint-mode dnsrr --constraint "node.id==$worker_node" \
        --stop-grace-period 1s "$image" sleep 600)
    endpoint_info='{{with index .NetworkSettings.Networks "restart-overlay"}}{{.NetworkID}} {{.IPAddress}}{{end}}'
    read -r manager_overlay manager_ip < <(d manager inspect -f "$endpoint_info" restart-manager)
    read -r worker_overlay worker_ip < <(d worker inspect -f "$endpoint_info" "$worker_container")
    [[ $manager_overlay == "$overlay_id" && $worker_overlay == "$overlay_id" ]]
    second_overlay=$(d manager network create --scope swarm --attachable --driver "$plugin" \
        --subnet 10.222.0.0/24 restart-overlay-alt)
    d manager network connect restart-overlay-alt restart-manager
    d worker network connect restart-overlay-alt "$worker_container"
    second_info='{{with index .NetworkSettings.Networks "restart-overlay-alt"}}{{.NetworkID}} {{.IPAddress}}{{end}}'
    read -r second_manager_overlay second_manager_ip < <(d manager inspect -f "$second_info" restart-manager)
    [[ $second_manager_overlay == "$second_overlay" ]]
    wait_for_worker_path() {
        local type=$1 cid attempt
        for (( attempt = 0; attempt < 30; attempt++ )); do
            if [[ $type == service ]]; then
                cid=$(d worker ps -q --no-trunc --filter "label=com.docker.swarm.service.id=$service") || return 1
            else
                cid=$worker_container
            fi
            if [[ -n $cid && $cid != *$'\n'* ]] &&
                [[ $(d worker inspect -f '{{.State.Running}}' "$cid") == true ]] &&
                d worker exec "$cid" ping -q -c 1 -w 1 -s 1372 "$manager_ip" >/dev/null; then
                printf '%s\n' "$cid"
                return 0
            fi
            sleep 1
        done
        echo "Timed out waiting for $type traffic from the worker on overlay $overlay_id" >&2
        return 1
    }
    check_worker_path() {
        local cid=$1 format=${2:-$endpoint_info} network=${3:-$overlay_id} target=${4:-$manager_ip}
        local attachment attached_id ip
        attachment=$(d worker inspect -f "$format" "$cid") || return 1
        read -r attached_id ip <<<"$attachment"
        if [[ $attached_id != "$network" || -z $ip ]]; then
            echo "$cid is not attached to the original overlay $network" >&2
            return 1
        fi
        d manager exec restart-manager ping -q -c 3 -w 8 -s 1372 "$ip" || return 1
        d worker exec "$cid" ping -q -c 3 -w 8 -s 1372 "$target"
    }
    check_after_restart() {
        local cid recovered
        restart_worker || return 1
        wait_for_worker_path container >/dev/null || return 1
        check_worker_path "$worker_container" || return 1
        check_worker_path "$worker_container" "$second_info" "$second_overlay" "$second_manager_ip" || return 1
        recovered=$(d worker inspect -f "$endpoint_info" "$worker_container") || return 1
        if [[ $recovered != "$overlay_id $worker_ip" ]]; then
            echo "Docker assigned the restarted container a new overlay IP: $worker_ip -> ${recovered#* }"
        fi
        cid=$(wait_for_worker_path service) || return 1
        check_worker_path "$cid"
    }
    wait_for_worker_path container >/dev/null
    check_worker_path "$worker_container"
    check_worker_path "$worker_container" "$second_info" "$second_overlay" "$second_manager_ip"
    service_cid=$(wait_for_worker_path service)
    check_worker_path "$service_cid"
    echo "Restarting the worker with its existing overlay, standalone container, and Swarm service"
    if ! check_after_restart; then
        d manager service ps --no-trunc "$service" >&2
        run_guest "$worker_port" 'journalctl --user -u docker.service -n 60 --no-pager' >&2
        exit 1
    fi
    echo "PASS: existing overlay, standalone container, and Swarm service recovered after a worker Docker restart"
    echo "PASS: the same containers exchanged traffic on both overlays before and after restart"
    exit 0
fi

test_overlay 10.221.0.0/24
