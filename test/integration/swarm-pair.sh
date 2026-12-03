#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 4 ]]; then
    echo "Usage: bash $0 MANAGER_HOST WORKER_HOST PLUGIN TEST_SUBNET" >&2
    exit 2
fi

manager_host=$1
worker_host=$2
plugin=$3
subnet=$4
image=${SWARM_PAIR_IMAGE:-alpine:3.23}
udp_mbps=${SWARM_PAIR_UDP_MBPS:-}
if [[ -n $udp_mbps && ! $udp_mbps =~ ^[1-9][0-9]{0,3}$ ]]; then
    echo "SWARM_PAIR_UDP_MBPS must be an integer from 1 to 9999" >&2
    exit 2
fi

d() {
    local host=$1
    shift
    env -u DOCKER_CONTEXT docker --host "$host" "$@"
}

for host in "$manager_host" "$worker_host"; do
    security=$(d "$host" info --format '{{json .SecurityOptions}}')
    enabled=$(d "$host" plugin inspect "$plugin" --format '{{.Enabled}}')
    if [[ $security != *'"name=rootless"'* || $enabled != true ]]; then
        echo "$host must be rootless with $plugin enabled" >&2
        exit 1
    fi
    d "$host" image inspect "$image" >/dev/null
done

manager=$(d "$manager_host" info --format '{{.Swarm.NodeID}}')
worker=$(d "$worker_host" info --format '{{.Swarm.NodeID}}')
if [[ -z $manager || -z $worker || $manager == "$worker" ]]; then
    echo "Expected two distinct Swarm nodes" >&2
    exit 1
fi
for node in "$manager" "$worker"; do
    state=$(d "$manager_host" node inspect "$node" --format '{{.Status.State}} {{.Spec.Availability}}')
    if [[ $state != 'ready active' ]]; then
        echo "Expected node $node to be ready and active, got $state" >&2
        exit 1
    fi
done

name="rootless-pair-$(date +%s)-$$"
network=
services=()
cleanup() {
    local status=$? attempt
    if (( ${#services[@]} )); then
        if (( status != 0 )); then
            for service in "${services[@]}"; do
                d "$manager_host" service ps --no-trunc "$service" >&2 || true
            done
        fi
        d "$manager_host" service rm "${services[@]}" >/dev/null || status=1
    fi
    if [[ -n $network ]]; then
        for (( attempt = 0; attempt < 15; attempt++ )); do
            if d "$manager_host" network rm "$network" >/dev/null 2>&1; then
                network=
                break
            fi
            sleep 1
        done
        if [[ -n $network ]]; then
            echo "Could not remove test network $network" >&2
            status=1
        fi
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

network=$(d "$manager_host" network create --scope swarm --driver "$plugin" --subnet "$subnet" "$name")

create_service() {
    local suffix=$1 node=$2
    service_id=$(d "$manager_host" service create --detach --no-resolve-image \
        --name "$name-$suffix" --network "$network" --endpoint-mode dnsrr \
        --constraint "node.id==$node" --stop-grace-period 1s "$image" sleep 3600)
    services+=("$service_id")
}

wait_task() {
    local host=$1 service=$2 previous=${3:-} attempt cid ip
    for (( attempt = 0; attempt < 60; attempt++ )); do
        cid=$(d "$host" ps -q --no-trunc --filter "label=com.docker.swarm.service.id=$service")
        if [[ -n $cid && $cid != "$previous" && $cid != *$'\n'* ]]; then
            ip=$(d "$host" inspect --format "{{(index .NetworkSettings.Networks \"$name\").IPAddress}}" "$cid")
            if [[ -n $ip ]]; then
                printf '%s %s\n' "$cid" "$ip"
                return
            fi
        fi
        sleep 1
    done
    echo "Timed out waiting for service $service on $host" >&2
    return 1
}

create_service anchor "$manager"
anchor=$service_id
create_service moving "$worker"
moving=$service_id
task=$(wait_task "$manager_host" "$anchor")
read -r anchor_cid anchor_ip <<<"$task"
task=$(wait_task "$worker_host" "$moving")
read -r before_cid before_ip <<<"$task"

check_path() {
    local host=$1 container=$2 target=$3
    d "$host" exec "$container" ping -q -c 3 -w 8 -s 1372 "$target"
}

check_udp() {
    local from=$1 sender=$2 to=$3 receiver=$4 target=$5 attempt
    d "$to" exec -d "$receiver" iperf3 --server --one-off --idle-timeout 10 --version4 --bind "$target"
    for (( attempt = 0; attempt < 30; attempt++ )); do
        if d "$to" exec "$receiver" grep -qi ':1451 .* 0A ' /proc/net/tcp; then
            break
        fi
        sleep 0.1
    done
    if (( attempt == 30 )); then
        echo "UDP test server did not start in $receiver" >&2
        return 1
    fi
    timeout 20s env -u DOCKER_CONTEXT docker --host "$from" exec "$sender" iperf3 \
        --client "$target" --udp --bitrate "${udp_mbps}M" --length 1200 --time 5 \
        --connect-timeout 3000 --json |
        python3 -c '
import json
import sys

result = json.load(sys.stdin)
if "error" in result:
    sys.exit(result["error"])
received = result["end"]["sum_received"]
rate = received["bits_per_second"] / 1e6
loss = received["lost_percent"]
jitter = received["jitter_ms"]
target = int(sys.argv[1])
print(f"UDP received {rate:.2f} Mbit/s of {target} Mbit/s, {loss:.2f}% loss, "
      f"{jitter:.3f} ms jitter", flush=True)
if rate < 0.9 * target or loss > 1:
    sys.exit("UDP gate failed: require at least 90% of target bitrate and at most 1% packet loss")
' "$udp_mbps"
}

echo "Checking both directions across the tunnel"
# RootlessKit's implicit listener discovery may lag behind task startup.
for (( attempt = 0; attempt < 10; attempt++ )); do
    if d "$manager_host" exec "$anchor_cid" ping -q -c 1 -w 1 -s 1372 "$before_ip" >/dev/null; then
        break
    fi
done
check_path "$manager_host" "$anchor_cid" "$before_ip"
check_path "$worker_host" "$before_cid" "$anchor_ip"

echo "Moving the worker task to the manager"
d "$manager_host" service update --detach \
    --constraint-rm "node.id==$worker" --constraint-add "node.id==$manager" "$moving" >/dev/null
task=$(wait_task "$manager_host" "$moving")
read -r local_cid local_ip <<<"$task"
[[ $local_cid != "$before_cid" ]]
check_path "$manager_host" "$anchor_cid" "$local_ip"

echo "Moving the task back to the worker"
d "$manager_host" service update --detach \
    --constraint-rm "node.id==$manager" --constraint-add "node.id==$worker" "$moving" >/dev/null
task=$(wait_task "$worker_host" "$moving" "$before_cid")
read -r after_cid after_ip <<<"$task"
[[ $after_cid != "$local_cid" && $after_cid != "$before_cid" ]]
check_path "$manager_host" "$anchor_cid" "$after_ip"
check_path "$worker_host" "$after_cid" "$anchor_ip"
if [[ -n $udp_mbps ]]; then
    echo "Checking sustained UDP across the tunnel in both directions after relocation"
    check_udp "$manager_host" "$anchor_cid" "$worker_host" "$after_cid" "$after_ip"
    check_udp "$worker_host" "$after_cid" "$manager_host" "$anchor_cid" "$anchor_ip"
fi
echo "PASS: rootless Swarm traffic followed the task across nodes and back"
