package driver

import (
	"errors"
	"fmt"
	"maps"
	"net"
	"net/netip"
	"os"
	"slices"
	"strconv"
	"strings"
)

const floodMAC = "00:00:00:00:00:00"

func (d *driver) updatePeer(peer netip.Addr, add bool) (err error) {
	if add {
		if peer == d.config.bind.Addr() {
			return fmt.Errorf("discovered peer %s conflicts with the bind address", peer)
		}
		for _, network := range d.networks {
			if network.pool.Contains(peer) {
				return fmt.Errorf("discovered peer %s conflicts with overlay subnet %s", peer, network.pool)
			}
		}
		if err := ip("route", "get", peer.String(), "from", d.config.bind.Addr().String()); err != nil {
			return err
		}
	}
	var undo rollback
	defer func() {
		if err != nil {
			err = errors.Join(err, undo.run())
		}
	}()
	for _, network := range d.networks {
		if err := network.updatePeer(peer, add); err != nil {
			return err
		}
		undo = append(undo, func() error { return network.updatePeer(peer, !add) })
	}
	peers := maps.Clone(d.peers)
	if add {
		if peers == nil {
			peers = make(map[netip.Addr]bool)
		}
		peers[peer] = true
	} else {
		delete(peers, peer)
	}
	if err := d.config.backend.filterPeers(peers); err != nil {
		return err
	}
	d.peers = peers
	return nil
}

// Each block occupies a disjoint range, with one slot per aligned /29.
func discoveryVNI(pool netip.Prefix) uint32 {
	offset := uint32(4096)
	for _, block := range privatePools {
		if block.Contains(pool.Addr()) {
			return offset + (ipv4Word(pool.Addr().As4())-ipv4Word(block.Addr().As4()))/8
		}
		offset += 1 << (29 - block.Bits())
	}
	panic("discovery VNI requires a validated private pool")
}

func peerInputRule(bind netip.AddrPort) []string {
	return []string{"INPUT", "-d", bind.Addr().String() + "/32", "-p", "udp", "--dport", strconv.Itoa(int(bind.Port())), "-j", peerChain}
}

func (b firewallBackend) setupPeerFirewall(bind netip.AddrPort, peers map[netip.Addr]bool, restore bool) (cleanup rollback, err error) {
	tool := b.tool("iptables")
	rule := peerInputRule(bind)
	if restore {
		if err := firewall(tool, "-C", rule...); err != nil {
			return nil, err
		}
	} else {
		if err := firewall(tool, "-N", peerChain); err != nil {
			return nil, fmt.Errorf("create peer chain %s without a matching checkpoint (if it already exists, see the recovery procedure): %w", peerChain, err)
		}
	}
	cleanup = append(cleanup, func() error { return firewall(tool, "-X", peerChain) },
		func() error { return firewall(tool, "-F", peerChain) })
	defer func() {
		if err != nil && !restore {
			err = errors.Join(err, cleanup.runOrdered())
		}
	}()
	if err = b.filterPeers(peers); err != nil {
		return
	}
	if !restore {
		if err = firewall(tool, "-I", rule...); err != nil {
			return
		}
	}
	cleanup = append(cleanup, func() error { return firewall(tool, "-D", rule...) })
	return
}

func (o *overlay) nameLinks() uint32 {
	id := discoveryVNI(o.pool)
	o.bridge, o.device = fmt.Sprintf("ro-br%06x", id), fmt.Sprintf("ro-vx%06x", id)
	return id
}

func (o *overlay) overlayRules(b firewallBackend, rule func(string, ...string) error) error {
	br := o.bridge
	tools := []string{b.tool("iptables")}
	if _, err := os.Stat("/proc/net/if_inet6"); err == nil {
		tools = append(tools, b.tool("ip6tables"))
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	for _, tool := range tools {
		for _, args := range [][]string{
			{"INPUT", "-i", br, "-j", "DROP"},
			{"FORWARD", "-i", br, "-o", br, "-j", "ACCEPT"},
			{"FORWARD", "-i", br, "!", "-o", br, "-j", "DROP"},
			{"FORWARD", "!", "-i", br, "-o", br, "-j", "DROP"},
		} {
			if err := rule(tool, args...); err != nil {
				return err
			}
		}
	}
	return nil
}

func (o *overlay) setupVXLAN(c config, peers map[netip.Addr]bool, restore bool) error {
	for peer := range peers {
		if o.pool.Contains(peer) {
			return fmt.Errorf("overlay subnet %s includes discovered peer %s", o.pool, peer)
		}
	}
	id := o.nameLinks()
	br, dev := o.bridge, o.device
	if !restore {
		for _, name := range []string{br, dev} {
			exists, err := linkExists(name)
			if err != nil {
				return err
			}
			if exists {
				return fmt.Errorf("overlay link %s already exists without a matching live network; see the recovery procedure", name)
			}
		}
	}
	action := "-I"
	if restore {
		action = "-C"
	}
	if err := o.overlayRules(c.backend, func(tool string, rule ...string) error {
		if err := firewall(tool, action, rule...); err != nil {
			return err
		}
		o.rules = append(o.rules, func() error { return firewall(tool, "-D", rule...) })
		return nil
	}); err != nil {
		return err
	}
	if restore {
		for _, name := range []string{br, dev} {
			if _, err := net.InterfaceByName(name); err != nil {
				return err
			}
			o.links = append(o.links, func() error { return deleteLink(name) })
		}
		return nil
	}
	if err := ip("link", "add", br, "type", "bridge", "mcast_snooping", "0"); err != nil {
		return err
	}
	o.links = append(o.links, func() error { return deleteLink(br) })
	if err := ip("link", "add", dev, "type", "vxlan", "id", strconv.FormatUint(uint64(id), 10), "local", c.bind.Addr().String(),
		"dstport", strconv.Itoa(int(c.bind.Port()))); err != nil {
		return err
	}
	o.links = append(o.links, func() error { return deleteLink(dev) })
	if err := ipBatch(
		"link set "+br+" mtu "+mtu+" addrgenmode none up",
		"link set "+dev+" mtu "+mtu+" addrgenmode none master "+br+" up",
	); err != nil {
		return err
	}
	for _, peer := range slices.SortedFunc(maps.Keys(peers), netip.Addr.Compare) {
		if err := o.updatePeer(peer, true); err != nil {
			return err
		}
	}
	return nil
}

func (b firewallBackend) filterPeers(peers map[netip.Addr]bool) error {
	var rules strings.Builder
	rules.WriteString("*filter\n-F " + peerChain + "\n")
	for _, peer := range slices.SortedFunc(maps.Keys(peers), netip.Addr.Compare) {
		fmt.Fprintf(&rules, "-A %s -s %s/32 -j RETURN\n", peerChain, peer)
	}
	rules.WriteString("-A " + peerChain + " -j DROP\nCOMMIT\n")
	return command(rules.String(), b.tool("iptables")+"-restore", "-w", "5", "--noflush")
}

func (o *overlay) updatePeer(peer netip.Addr, add bool) error {
	dev, action := o.device, "append"
	if !add {
		if err := command("", "bridge", "fdb", "flush", "dev", dev, "self", "dst", peer.String(), "dynamic"); err != nil {
			return err
		}
		action = "del"
	}
	return command("", "bridge", "fdb", action, floodMAC, "dev", dev, "dst", peer.String(), "self", "permanent")
}
