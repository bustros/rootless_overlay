package driver

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"slices"
	"strings"
	"time"
)

const (
	mtu        = "1400"
	hostPrefix = "roph"
	peerChain  = "ROOTLESS_OVERLAY_PEERS"
)

var privatePools = [...]netip.Prefix{
	netip.MustParsePrefix("10.0.0.0/8"),
	netip.MustParsePrefix("172.16.0.0/12"),
	netip.MustParsePrefix("192.168.0.0/16"),
}

type config struct {
	bind      netip.AddrPort
	advertise netip.Addr
	backend   firewallBackend
}

type firewallBackend string

func parseFirewallBackend(value string) (firewallBackend, error) {
	switch value {
	case "", "nft":
		return "", nil
	case "legacy":
		return "legacy", nil
	default:
		return "", fmt.Errorf("OVERLAY_IPTABLES_BACKEND: expected nft or legacy, got %q", value)
	}
}

func (b firewallBackend) tool(name string) string {
	if b == "" {
		return name + "-nft"
	}
	return name + "-" + string(b)
}

func parseUnderlayIP(value string) (netip.Addr, error) {
	addr, err := netip.ParseAddr(value)
	if err != nil || !isUnderlayIP(addr) {
		return netip.Addr{}, fmt.Errorf("expected a unicast IPv4 address, got %q", value)
	}
	return addr, nil
}

func isUnderlayIP(addr netip.Addr) bool {
	return addr.Is4() && !addr.IsUnspecified() && !addr.IsMulticast() &&
		addr != netip.AddrFrom4([4]byte{255, 255, 255, 255})
}

func parseConfig(bind, advertise string) (config, error) {
	local, err := netip.ParseAddrPort(bind)
	if err != nil || local.Port() == 0 || !isUnderlayIP(local.Addr()) {
		return config{}, fmt.Errorf("OVERLAY_BIND: expected a unicast IPv4 address and UDP port, got %q", bind)
	}
	if advertise == "" {
		return config{}, errors.New("OVERLAY_ADVERTISE_IP is required for Swarm peer discovery")
	}
	public, err := parseUnderlayIP(advertise)
	if err != nil {
		return config{}, fmt.Errorf("OVERLAY_ADVERTISE_IP: %w", err)
	}
	return config{bind: local, advertise: public}, nil
}

func (c config) validatePool(pool netip.Prefix) error {
	if !pool.IsValid() || !pool.Addr().Is4() || pool != pool.Masked() || pool.Bits() > 29 {
		return errors.New("the overlay requires a canonical RFC 1918 IPv4 subnet of /29 or larger")
	}
	for _, block := range privatePools {
		if block.Bits() <= pool.Bits() && block.Contains(pool.Addr()) {
			if pool.Contains(c.bind.Addr()) || pool.Contains(c.advertise) {
				return errors.New("the overlay subnet must not include the underlay addresses")
			}
			return nil
		}
	}
	return errors.New("the overlay requires an RFC 1918 IPv4 subnet")
}

type endpoint struct {
	task, host string
	address    netip.Addr
	mac        net.HardwareAddr
	joined     bool
}

type rollback []func() error

func (r *rollback) run() error {
	var result error
	var failed rollback
	for i := len(*r) - 1; i >= 0; i-- {
		step := (*r)[i]
		if err := step(); err != nil {
			failed = append(failed, step)
			result = errors.Join(result, err)
		}
	}
	slices.Reverse(failed)
	*r = failed
	return result
}

func (r *rollback) runOrdered() error {
	for len(*r) != 0 {
		last := len(*r) - 1
		if err := (*r)[last](); err != nil {
			return err
		}
		*r = (*r)[:last]
	}
	return nil
}

type overlay struct {
	internetEgress bool
	pool           netip.Prefix
	endpoints      map[string]endpoint
	active         map[string]netip.Addr
	links          rollback
	rules          rollback
	bridge         string
	device         string
}

func command(input, name string, args ...string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Env = append(os.Environ(), "LC_ALL=C")
	if input != "" {
		cmd.Stdin = strings.NewReader(input)
	}
	output, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("%s %s: %w: %s", name, strings.Join(args, " "), errors.Join(err, ctx.Err()), strings.TrimSpace(string(output)))
	}
	return nil
}

func ip(args ...string) error { return command("", "ip", args...) }

func firewall(tool, action string, args ...string) error {
	return command("", tool, append([]string{"-w", "5", action}, args...)...)
}

func emptyOverlay(pool netip.Prefix) *overlay {
	return &overlay{pool: pool, endpoints: make(map[string]endpoint), active: make(map[string]netip.Addr)}
}

func newOverlay(c config, pool netip.Prefix, peers map[netip.Addr]bool) (_ *overlay, err error) {
	if err := c.validatePool(pool); err != nil {
		return nil, err
	}
	o := emptyOverlay(pool)
	defer func() {
		if err != nil {
			err = errors.Join(err, o.close())
		}
	}()
	if err := o.setupVXLAN(c, peers, false); err != nil {
		return nil, err
	}
	return o, nil
}

func ipBatch(lines ...string) error {
	return command(strings.Join(lines, "\n")+"\n", "ip", "-batch", "-")
}

func linkExists(name string) (bool, error) {
	interfaces, err := net.Interfaces()
	if err != nil {
		return false, err
	}
	return slices.ContainsFunc(interfaces, func(link net.Interface) bool { return link.Name == name }), nil
}

func deleteLink(name string) error {
	exists, err := linkExists(name)
	if err != nil {
		return err
	}
	if exists {
		return ip("link", "delete", name)
	}
	return nil
}

func (o *overlay) create(id string, addr netip.Prefix, rawMAC string) error {
	address := addr.Addr()
	if !o.pool.Contains(address) || address == o.pool.Addr() || addr.Bits() != o.pool.Bits() {
		return fmt.Errorf("endpoint address %s is not usable in %s", addr, o.pool)
	}
	value := address.As4()
	base := o.pool.Addr().As4()
	if ipv4Broadcast(value, base, o.pool.Bits()) {
		return fmt.Errorf("endpoint address %s is the broadcast address", address)
	}
	hash := sha256.Sum256([]byte(id))
	suffix := fmt.Sprintf("%x", hash[:6])[:11]
	mac := append(net.HardwareAddr{0x02}, hash[:5]...)
	if rawMAC != "" {
		parsed, err := net.ParseMAC(rawMAC)
		if err != nil || len(parsed) != 6 || parsed[0]&1 != 0 || slices.Equal(parsed, net.HardwareAddr{0, 0, 0, 0, 0, 0}) {
			return fmt.Errorf("invalid unicast Ethernet MAC address %q", rawMAC)
		}
		mac = parsed
	}
	if current, ok := o.endpoints[id]; ok {
		if current.address == address && slices.Equal(current.mac, mac) {
			return nil
		}
		return fmt.Errorf("endpoint %s already exists with different addressing", id)
	}
	o.endpoints[id] = endpoint{task: "ropt" + suffix, host: hostPrefix + suffix, address: address, mac: mac}
	return nil
}

func ipv4Broadcast(address, network [4]byte, bits int) bool {
	mask := ^uint32(0) >> bits
	return ipv4Word(address) == ipv4Word(network)|mask
}

func ipv4Word(address [4]byte) uint32 {
	return uint32(address[0])<<24 | uint32(address[1])<<16 | uint32(address[2])<<8 | uint32(address[3])
}

func (o *overlay) join(id string) (string, error) {
	e, ok := o.endpoints[id]
	if !ok {
		return "", fmt.Errorf("endpoint %s was not created", id)
	}
	if e.joined {
		return "", fmt.Errorf("endpoint %s is already attached", id)
	}
	for _, address := range o.active {
		if address == e.address {
			return "", fmt.Errorf("overlay address %s is already attached", address)
		}
	}
	if err := ip("link", "add", e.task, "mtu", mtu, "type", "veth", "peer", "name", e.host); err != nil {
		return "", err
	}
	if err := ipBatch(
		"link set "+e.task+" address "+e.mac.String(),
		"link set "+e.host+" mtu "+mtu+" addrgenmode none master "+o.bridge+" up",
	); err != nil {
		return "", errors.Join(err, deleteLink(e.host))
	}
	o.active[e.host] = e.address
	e.joined = true
	o.endpoints[id] = e
	return e.task, nil
}

func (o *overlay) leave(id string) error {
	e := o.endpoints[id]
	if !e.joined {
		return nil
	}
	if err := deleteLink(e.host); err != nil {
		return err
	}
	delete(o.active, e.host)
	e.joined = false
	o.endpoints[id] = e
	return nil
}

func (o *overlay) close() error {
	var cleanupErr error
	for id := range o.endpoints {
		cleanupErr = errors.Join(cleanupErr, o.leave(id))
	}
	if cleanupErr != nil {
		return cleanupErr
	}
	if err := o.links.runOrdered(); err != nil {
		return err
	}
	return o.rules.run()
}
