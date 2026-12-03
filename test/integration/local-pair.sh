#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo_dir=$(cd -- "$script_dir/../.." && pwd)
image=alpine:3.23
plugin=rootless-overlay:local
manager_ip=192.0.2.1
worker_ip=192.0.2.2
third_ip=192.0.2.3

if [[ $# == 0 ]]; then
    scratch=$(mktemp -d /tmp/rootless-overlay.XXXXXXXX)
    if rootlesskit --state-dir "$scratch/rootlesskit" --net=gvisor-tap-vsock \
        --disable-host-loopback --copy-up=/etc --propagation=rprivate \
        bash "$script_dir/local-pair.sh" "$scratch"; then
        unshare --user --map-root-user --map-auto rm -rf -- "$scratch"
    else
        echo "Pair failed; disposable daemon logs and data: $scratch" >&2
        exit 1
    fi
    exit
fi

if [[ $# != 1 ]]; then
    echo "Usage: bash $0" >&2
    exit 2
fi
scratch=$1
if [[ $(id -u) != 0 || ${ROOTLESSKIT_STATE_DIR:-} != "$scratch/rootlesskit" ||
    $(readlink /proc/self/ns/user) == "$(readlink /proc/1/ns/user)" ||
    $(readlink /proc/self/ns/mnt) == "$(readlink /proc/1/ns/mnt)" ||
    $(readlink /proc/self/ns/net) == "$(readlink /proc/1/ns/net)" ]]; then
    echo "Expected isolated RootlessKit user and network namespaces" >&2
    exit 1
fi

export XDG_RUNTIME_DIR="$scratch"
export XDG_CONFIG_HOME="$scratch/config"
mkdir -p "$scratch"/{manager,worker,bundle}
daemons=()
cleanup() {
    local node pid
    for node in third worker manager; do
        if [[ -s $scratch/$node/docker.pid ]]; then
            pid=$(<"$scratch/$node/docker.pid")
            if kill -0 "$pid" 2>/dev/null; then
                kill -TERM "$pid"
            fi
        fi
    done
    for pid in "${daemons[@]}"; do
        wait "$pid" || true
    done
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mount -t tmpfs tmpfs /run
link_node() {
    local node=$1 addr=$2
    ip netns add "$node"
    ip link add "lab-$node" type veth peer name node-link netns "$node"
    ip link set "lab-$node" master lab up
    ip -n "$node" addr add "$addr/29" dev node-link
    ip -n "$node" link set node-link up
    ip -n "$node" link set lo up
}
ip link add lab type bridge
ip addr add "$manager_ip/29" dev lab
ip link set lab up
link_node worker "$worker_ip"

start_engine() {
    local node=$1 dir
    shift
    dir="$scratch/$node"
    "$@" unshare --mount --propagation private bash -euc '
        mount -t tmpfs tmpfs /run
        sysctl -qw net.ipv4.ip_forward=1
        DOCKER_IGNORE_BR_NETFILTER_ERROR=1 exec dockerd --rootless --host "unix://$1/docker.sock" --data-root "$1/data" \
            --exec-root "$1/exec" --pidfile "$1/docker.pid"
    ' bash "$dir" >"$dir/daemon.log" 2>&1 &
    daemons+=("$!")
}

d() {
    local node=$1
    shift
    env -u DOCKER_CONTEXT docker --host "unix://$scratch/$node/docker.sock" "$@"
}

wait_engine() {
    local node=$1 attempt
    for (( attempt = 0; attempt < 30; attempt++ )); do
        if d "$node" info --format '{{json .SecurityOptions}}' 2>/dev/null | grep -q '"name=rootless"'; then
            return
        fi
        sleep 1
    done
    tail -30 "$scratch/$node/daemon.log" >&2
    return 1
}

start_engine manager
start_engine worker nsenter --net=/run/netns/worker
wait_engine manager
wait_engine worker

d manager pull "$image"
d manager image save "$image" | d worker image load
env -u DOCKER_CONTEXT DOCKER_HOST="unix://$scratch/manager/docker.sock" \
    bash "$repo_dir/scripts/build-plugin.sh" "$scratch/plugin.tar.gz"
tar --no-same-owner -xzf "$scratch/plugin.tar.gz" -C "$scratch/bundle"

install_plugin() {
    local node=$1 bind=$2
    local state_dir="$scratch/$node/overlay-state" instance_id
    mkdir -m 700 -p "$state_dir"
    d "$node" plugin create "$plugin" "$scratch/bundle"
    instance_id=$(d "$node" plugin inspect "$plugin" --format '{{.Id}}')
    d "$node" plugin set "$plugin" "OVERLAY_BIND=$bind:51820" "OVERLAY_ADVERTISE_IP=$bind" \
        "state.source=$state_dir" "OVERLAY_INSTANCE_ID=$instance_id"
    if ! d "$node" plugin enable "$plugin"; then
        tail -30 "$scratch/$node/daemon.log" >&2
        return 1
    fi
}
install_plugin manager "$manager_ip"
install_plugin worker "$worker_ip"

# Reproduce a replacement after the old plugin left its live checkpoint and peer filter behind.
state="$scratch/manager/overlay-state/state.json"
cp "$state" "$scratch/old-state.json"
d manager plugin disable "$plugin"
d manager plugin rm "$plugin"
cp "$scratch/old-state.json" "$state"
iptables-nft -N ROOTLESS_OVERLAY_PEERS
iptables-nft -A ROOTLESS_OVERLAY_PEERS -j DROP
iptables-nft -I INPUT -d "$manager_ip/32" -p udp --dport 51820 -j ROOTLESS_OVERLAY_PEERS
manager_daemon_pid=$(<"$scratch/manager/docker.pid")
install_plugin manager "$manager_ip"
[[ $(<"$scratch/manager/docker.pid") == "$manager_daemon_pid" ]]
new_plugin_id=$(d manager plugin inspect "$plugin" --format '{{.Id}}')
grep -Fq "\"InstanceID\":\"$new_plugin_id\"" "$state"
echo "PASS: reinstall recovered the previous plugin's peer filter without restarting Docker"

d manager swarm init --listen-addr "$manager_ip:2377" --advertise-addr "$manager_ip" \
    --data-path-addr "$manager_ip" >/dev/null
d worker swarm join --listen-addr "$worker_ip:2377" --advertise-addr "$worker_ip" \
    --data-path-addr "$worker_ip" --token "$(d manager swarm join-token -q worker)" "$manager_ip:2377"

SWARM_PAIR_IMAGE="$image" SWARM_PAIR_UDP_MBPS= \
    bash "$script_dir/swarm-pair.sh" "unix://$scratch/manager/docker.sock" \
        "unix://$scratch/worker/docker.sock" "$plugin" 10.221.0.0/24

d manager network create --scope swarm --attachable --driver "$plugin" --subnet 10.222.0.0/24 discovery
d manager network create --scope swarm --attachable --driver "$plugin" --subnet 10.223.0.0/24 discovery-alt
d manager network create --scope swarm --attachable --driver "$plugin" --subnet 10.225.0.0/24 \
    --opt internet-egress=true online
attach_containers() {
    local node=$1
    d "$node" run -d --cap-add NET_ADMIN --name "discovery-$node" --network discovery "$image" sleep 600
    d "$node" run -d --name "discovery-alt-$node" --network discovery-alt "$image" sleep 600
}
task_ip() {
    local node=$1 net=$2
    d "$node" inspect -f "{{(index .NetworkSettings.Networks \"$net\").IPAddress}}" "$net-$node"
}
check_path() {
    local src=$1 dst=$2 net=$3 target
    target=$(task_ip "$dst" "$net")
    d "$src" exec "$net-$src" ping -q -c 3 -w 10 -s 1372 "$target"
}
attach_containers manager
attach_containers worker
check_path manager worker discovery
check_path manager worker discovery-alt
default_route=$(d manager exec discovery-manager ip -4 route show default)
if [[ -n $default_route ]]; then
    echo "Unexpected default route on the isolated overlay: $default_route" >&2
    exit 1
fi

d manager service create --detach --no-resolve-image --name online-check --network online \
    --endpoint-mode dnsrr --constraint 'node.role==manager' "$image" sleep 600
online_task=
for (( attempt = 0; attempt < 30; attempt++ )); do
    online_task=$(d manager ps -q --filter label=com.docker.swarm.service.name=online-check)
    if [[ -n $online_task ]]; then
        break
    fi
    sleep 1
done
if [[ -z $online_task ]]; then
    d manager service ps --no-trunc online-check >&2
    exit 1
fi
d manager exec "$online_task" ip -4 route show default | grep '^default via '
d manager exec "$online_task" wget -T 10 -O /dev/null https://example.com/
echo "PASS: opt-in Swarm task has DNS and HTTPS egress; the default overlay has no default route"
d worker run -d --name online-worker --network online "$image" sleep 600
d worker exec online-worker ip -4 route show default | grep '^default via '

crash_worker_plugin() {
    local daemon_pid plugin_id socket worker_ns proc exe attempt current_pid
    local -a pids=()
    daemon_pid=$(<"$scratch/worker/docker.pid")
    plugin_id=$(d worker plugin inspect --format '{{.Id}}' "$plugin")
    socket="/run/docker/plugins/$plugin_id/rootless-overlay.sock"
    worker_ns=$(readlink "/proc/$daemon_pid/ns/net")
    for proc in /proc/[0-9]*; do
        exe=$(readlink "$proc/exe") || continue
        if [[ $exe == */usr/local/bin/rootless-overlay &&
            $(readlink "$proc/ns/net") == "$worker_ns" ]]; then
            pids+=("${proc##*/}")
        fi
    done 2>/dev/null
    if (( ${#pids[@]} != 1 )); then
        echo "Expected exactly one worker plugin process, found ${#pids[@]}" >&2
        return 1
    fi
    nsenter --mount="/proc/$daemon_pid/ns/mnt" -- test -S "$socket" || {
        echo "Expected the worker plugin socket at $socket" >&2
        return 1
    }
    kill -KILL "${pids[0]}"
    for (( attempt = 0; attempt < 30; attempt++ )); do
        if [[ ! -e /proc/${pids[0]}/exe ]] &&
            nsenter --mount="/proc/$daemon_pid/ns/mnt" -- \
                curl --fail --silent --max-time 1 --unix-socket "$socket" \
                -X POST http://localhost/NetworkDriver.GetCapabilities >/dev/null; then
            current_pid=$(<"$scratch/worker/docker.pid")
            if [[ $current_pid != "$daemon_pid" ]]; then
                echo "Worker daemon restarted during the plugin crash test" >&2
                return 1
            fi
            return 0
        fi
        sleep 1
    done
    echo "Worker plugin did not restart after SIGKILL" >&2
    tail -30 "$scratch/worker/daemon.log" >&2
    return 1
}

original_worker=$(d worker inspect --format '{{.Id}}' discovery-worker)
crash_worker_plugin
[[ $(d worker inspect --format '{{.Id}}' discovery-worker) == "$original_worker" ]]
check_path manager worker discovery
check_path worker manager discovery-alt
d worker run --rm --network online "$image" ip -4 route show default | grep '^default via '
echo "PASS: new attachments still get an opt-in gateway after plugin recovery"
d worker run --rm --network discovery-alt "$image" ping -q -c 3 -w 10 "$(task_ip manager discovery-alt)"
d manager network create --scope swarm --attachable --driver "$plugin" --subnet 10.224.0.0/24 recovered
d manager run -d --name recovered-manager --network recovered "$image" sleep 600
d worker run --rm --network recovered "$image" ping -q -c 3 -w 10 "$(task_ip manager recovered)"
d manager rm -f recovered-manager
d manager network rm recovered
echo "PASS: worker plugin recovered after SIGKILL and handled new attachments and overlays without restarting Docker"

alt_ip=$(task_ip worker discovery-alt)
d manager exec discovery-manager ip route add "$alt_ip/32" dev eth0
if d manager exec discovery-manager ping -q -c 1 -w 3 "$alt_ip"; then
    echo "Traffic crossed between the two overlays" >&2
    exit 1
fi

mkdir "$scratch/third"
link_node third "$third_ip"
start_engine third nsenter --net=/run/netns/third
wait_engine third
d manager image save "$image" | d third image load
install_plugin third "$third_ip"
d third swarm join --listen-addr "$third_ip:2377" --advertise-addr "$third_ip" \
    --data-path-addr "$third_ip" --token "$(d manager swarm join-token -q worker)" "$manager_ip:2377"
attach_containers third
for net in discovery discovery-alt; do
    for node in manager worker; do
        check_path third "$node" "$net"
        check_path "$node" third "$net"
    done
done
d third rm -f discovery-third discovery-alt-third
d third swarm leave
for (( attempt = 0; attempt < 30; attempt++ )); do
    manager_entries=$(bridge fdb show | awk '/ dev ro-vx[0-9a-f]+ /')
    worker_entries=$(ip netns exec worker bridge fdb show | awk '/ dev ro-vx[0-9a-f]+ /')
    if [[ $manager_entries != *"dst $third_ip "* && $worker_entries != *"dst $third_ip "* ]]; then
        break
    fi
    sleep 1
done
if (( attempt == 30 )); then
    echo "A surviving node still has a VXLAN forwarding entry for the departed node" >&2
    exit 1
fi
check_path manager worker discovery
d manager rm -f discovery-manager
d worker rm -f discovery-worker
d manager network rm discovery
check_path manager worker discovery-alt
check_path worker manager discovery-alt
echo "PASS: isolated simultaneous overlays followed Swarm membership and survived independent deletion"
