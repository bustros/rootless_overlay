# Rootless Overlay

A Docker managed network plugin for IPv4 Swarm overlays over VXLAN. Install it on each node that will use the overlay. VXLAN is not encrypted or authenticated; use a trusted underlay and restrict access to the VXLAN UDP port.

## Build the bundle and enable the plugin

For rootless Docker, run the installer as the Docker user. It configures RootlessKit with pasta and restarts the user Docker service only if settings need to change.

For a Linux amd64 node, for example:

```sh
bash scripts/build-plugin.sh --platform linux/amd64
bash scripts/install-plugin.sh --advertise-ip 192.0.2.10
```

Use an advertised IPv4 address reachable by the other Swarm nodes. Build with `linux/arm64` for arm64 nodes. Use `--rootful` for system Docker; the plugin then manages links and firewall rules in the host network namespace.

## Reinstall and recovery

Remove dependent workloads and networks before replacing the plugin. The installer keeps recovery state under `<DockerRootDir>/rootless-overlay-state/`; do not delete it to clear startup errors. If a live checkpoint reports different settings, restore the reported settings and disable the plugin cleanly before changing them.

If an older install left resources but no checkpoint, stop the plugin and inspect the Docker daemon’s network namespace. Remove only confirmed plugin links, then their firewall rules and the jump to `ROOTLESS_OVERLAY_PEERS` before deleting the chain. For rootless Docker, restarting RootlessKit can also clear leftovers if the old network namespace is released.

See [integration tests](test/integration/README.md) for disposable test Swarm setups.
