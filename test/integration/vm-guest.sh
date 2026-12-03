#!/usr/bin/env bash
set -euo pipefail

mkdir -p "$HOME/bin"
tar -xzf "$HOME/vm-dist/docker.tgz" -C "$HOME/bin" --strip-components=1
tar -xzf "$HOME/vm-dist/extras.tgz" -C "$HOME/bin" --strip-components=1

mkdir -p "$HOME/.config/systemd/user"
cat >"$HOME/.config/systemd/user/docker.service" <<'UNIT'
[Service]
Environment=PATH=/home/ubuntu/bin:/usr/sbin:/usr/bin
Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_NET=pasta
Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER=implicit
Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_MTU=1500
Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_DETACH_NETNS=false
Environment="DOCKERD_ROOTLESS_ROOTLESSKIT_FLAGS=--cidr=192.168.254.0/24"
Delegate=yes
Type=notify
NotifyAccess=all
KillMode=mixed
ExecStart=%h/bin/dockerd-rootless.sh
UNIT
systemctl --user daemon-reload
if ! systemctl --user start docker.service; then
    journalctl --user -u docker.service -n 40 --no-pager >&2
    exit 1
fi
for (( attempt = 0; attempt < 40; attempt++ )); do
    if "$HOME/bin/docker" --host "unix://$XDG_RUNTIME_DIR/docker.sock" info \
        --format '{{json .SecurityOptions}}' 2>/dev/null | grep -q '"name=rootless"'; then
        exit 0
    fi
    sleep 1
done
journalctl --user -u docker.service -n 40 --no-pager >&2
exit 1
