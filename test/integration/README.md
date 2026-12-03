# Integration tests

These tests exercise the managed-plugin bundle described in the
[project README](../../README.md#build-the-bundle-and-enable-the-plugin).
Run the commands below from the repository root.

## Local rootless daemons

```sh
bash test/integration/local-pair.sh
```

The local test installs the bundle and checks that traffic follows a Swarm
task as it moves between two nodes and back. It kills the worker's plugin
with `SIGKILL` and checks that Docker restarts it, existing containers can
still communicate, and new attachments and overlays work. It also verifies
isolation, third-node join and leave, and opt-in Internet egress (DNS and
HTTPS to `example.com` and new gateway attachments after plugin recovery).
It requires a rootless-ready Linux account, kernel VXLAN support, Internet
access, `curl`, and util-linux `unshare` with `--map-auto`. It runs against
disposable daemons rather than the active Docker context. Only those
disposable daemons are configured to tolerate a missing `br_netfilter`
sysctl when creating Docker's gateway bridge.

## Two-VM integration test

On an x86-64 Linux host with KVM access, use QEMU, `qemu-img`, and
`cloud-localds` with an [Ubuntu 24.04 minimal amd64 QCOW2 image](https://cloud-images.ubuntu.com/minimal/releases/noble/release/)
and matching [Docker and rootless-extras static archives](https://download.docker.com/linux/static/stable/x86_64/).

```sh
VM_PAIR_RESTART_EXISTING=1 \
  bash test/integration/vm-pair.sh ubuntu-24.04-minimal-cloudimg-amd64.img \
  docker-29.10.1.tgz docker-rootless-extras-29.10.1.tgz
```

The command above checks discovery and traffic on existing overlays before
and after a worker restart. The harness builds the bundle on the manager by
default or accepts a trusted prebuilt `.tar.gz` as its fourth argument.
Without `VM_PAIR_RESTART_EXISTING`, the harness checks task relocation; set
`SWARM_PAIR_UDP_MBPS=100` to also measure bidirectional UDP throughput in
that run.

## Check a test Swarm on two hosts

Preload `alpine:3.23` on both engines and supply their rootless Docker API
endpoints, the installed plugin name, and a free subnet. Run this on a test
Swarm where the plugin is not already serving another network:

```sh
bash test/integration/swarm-pair.sh \
  'ssh://user@manager/run/user/1000/docker.sock' \
  'ssh://user@worker/run/user/1000/docker.sock' \
  rootless-overlay:local 10.221.0.0/24
```
