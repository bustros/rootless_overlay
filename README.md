# Rootless Overlay

A Docker managed network plugin for IPv4 Swarm overlays over VXLAN. It brings multi-host overlay networking to rootless Docker, where the built-in overlay driver isn’t supported. Containers and Swarm services can communicate across hosts without publishing ports, and Internet egress is opt-in per network (`--opt internet-egress=true`).

VXLAN is not encrypted or authenticated. Use a trusted underlay and allow the VXLAN UDP port (51820 by default) only between participating nodes.

## Build the bundle and enable the plugin

For rootless Docker, run the installer as the Docker user. It configures RootlessKit to use `pasta`, pins its subnet to `192.168.254.0/24`, and uses `192.168.254.100` as the default local VXLAN bind address. It restarts the user Docker service only if settings need to change.

For a Linux amd64 node, for example:

```sh
bash scripts/build-plugin.sh --platform linux/amd64
bash scripts/install-plugin.sh --advertise-ip 192.0.2.10
```

Build with `linux/arm64` for arm64 nodes.

### Installer options

Run `bash scripts/install-plugin.sh --advertise-ip IPV4 [options]` from the repository root. By default, the installer runs locally as the current user and targets that user’s rootless Docker daemon. It does not use the Docker CLI context or `DOCKER_HOST`.

| Option | Description |
| --- | --- |
| `--advertise-ip IPV4` | **Required.** This node’s unicast IPv4 address, reachable by the other Swarm nodes. |
| `--host [USER@]HOST` | Install over SSH. For a rootless install, connect as the account running Docker. If `USER` is omitted, SSH selects the login user. |
| `--user USER` | Install locally as the specified rootless Docker user via `sudo`. Cannot be combined with `--host` or `--rootful`. |
| `--bundle FILE` | Read a trusted plugin bundle from the machine running the script, even for SSH installs. Defaults to `./dist/rootless-overlay-linux-ARCH.tar.gz`, where `ARCH` is the target’s `amd64` or `arm64` architecture. |
| `--rootful` | Use system Docker at `/var/run/docker.sock` without configuring `pasta`. The plugin manages links and firewall rules in the host network namespace. |
| `--iptables-backend BACKEND` | Select `nft` (default, `iptables-nft`) or `legacy` (`iptables-legacy`) for the plugin’s firewall rules. |
| `--bind IPV4:PORT` | Set the local VXLAN bind address and UDP port. Defaults to `192.168.254.100:51820` in rootless mode or the advertised IPv4 address on port `51820` in rootful mode. Use the same VXLAN port on all participating nodes. |
| `--plugin NAME:TAG` | Set the plugin name, including an explicit tag. Defaults to `rootless-overlay:local`. Use the same name on all participating nodes. |
| `--help`, `-h` | Show usage and exit. |

## Example: Deploy a Compose file across two Swarm nodes

Start with a rootless Docker Swarm with one manager and one worker. Enable the plugin under the same name on both nodes **before** initializing or joining the Swarm, using each node’s own reachable IPv4 address for `--advertise-ip`.

Save this as `compose.yaml` on the manager. Pick a subnet that does not overlap with your existing networks. Swarm places the HTTP server on the worker and the client on the manager. The client reaches `web` by service name over the overlay, without publishing a host port.

```yaml
version: "3.8"

services:
  web:
    image: alpine:3.23
    command:
      - sh
      - -ec
      - |
        mkdir -p /www
        echo 'Hello from the worker' > /www/index.html
        exec busybox httpd -f -h /www
    deploy:
      endpoint_mode: dnsrr
      placement:
        constraints: [node.role == worker]
    networks: [demo]

  client:
    image: alpine:3.23
    command:
      - sh
      - -ec
      - |
        for attempt in 1 2 3 4 5 6 7 8 9 10; do
          if wget -T 5 -qO- http://web/; then exit 0; fi
          sleep 2
        done
        echo 'Could not reach web over the overlay' >&2
        exit 1
    deploy:
      endpoint_mode: dnsrr
      placement:
        constraints: [node.role == manager]
      restart_policy:
        condition: none
    networks: [demo]

networks:
  demo:
    driver: rootless-overlay:local
    ipam:
      config:
        - subnet: 10.221.0.0/24
```

Deploy from the manager with `docker stack deploy`, not `docker compose up`, so Swarm schedules the services across nodes:

```sh
docker stack deploy -c compose.yaml demo
docker service logs --follow demo_client
```

The client logs should show `Hello from the worker`. Press Ctrl+C to stop following the logs, then run `docker stack rm demo` to remove the services and network.

## Known limitations and missing features

- **IPv4 only.** Each overlay needs one RFC 1918 subnet, `/29` or larger (for example, `/24`). It must not overlap another overlay or include any node’s underlay address. IPv6 and dual-stack networks are not supported.
- **No built-in encryption or peer authentication.** Use a trusted underlay or a separate encrypted transport if you need confidentiality.
- **No built-in ingress or port publishing.** The plugin provides cross-node connectivity, not a Swarm routing mesh. The example uses DNS round-robin (`dnsrr`) and does not publish ports.
- **Install before joining Swarm.** Enabling the plugin on an already-active Swarm node is unsupported because it may miss discovery events for existing peers.
- **Firewall backends.** The plugin uses `iptables-nft` (the nftables-backed iptables interface) by default. If your kernel requires `iptables-legacy`, pass `--iptables-backend legacy` to the installer. This changes the plugin’s firewall backend, not Docker’s.
- **Rootless forwarding overhead.** Cross-node traffic in rootless mode takes an extra hop through `pasta`’s userspace forwarding. This can increase latency and reduce throughput compared with Docker’s built-in rootful overlay. No head-to-head benchmark has been run yet.
- **Fixed overlay MTU.** Overlay links use an MTU of 1400 bytes; the plugin does not expose an MTU setting.
- **Rootless installer requirements.** The installer requires a Linux amd64 or arm64 host with kernel VXLAN support, a systemd user service for Docker, and `pasta` as the RootlessKit network backend.

## Reinstall and recovery

Remove dependent workloads and networks before replacing the plugin. The installer keeps recovery state under `<DockerRootDir>/rootless-overlay-state/`; do not delete it to clear startup errors. If a live checkpoint reports different settings, restore the reported settings and disable the plugin cleanly before changing them.

If an older install left resources but no checkpoint, stop the plugin and inspect the Docker daemon’s network namespace. Remove only confirmed plugin links, then their firewall rules and the jump to `ROOTLESS_OVERLAY_PEERS` before deleting the chain. For rootless Docker, restarting RootlessKit can also clear leftovers if the old network namespace is released.

See [integration tests](test/integration/README.md) for disposable test Swarm setups.
