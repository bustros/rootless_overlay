package driver

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

const statePath = "/var/lib/rootless-overlay/state.json"

type checkpoint struct {
	Namespace  string
	InstanceID string `json:",omitempty"`
	Bind       netip.AddrPort
	Advertise  netip.Addr
	Backend    firewallBackend `json:",omitempty"`
	Stopping   bool            `json:",omitempty"`
	Peers      map[netip.Addr]bool
	Networks   map[string]savedNetwork
}

type savedNetwork struct {
	InternetEgress bool `json:",omitempty"`
	Pool           netip.Prefix
	Endpoints      map[string]savedEndpoint
}

type savedEndpoint struct {
	Address netip.Addr
	MAC     string
	Joined  bool
}

func namespaceID() (string, error) {
	boot, err := os.ReadFile("/proc/sys/kernel/random/boot_id")
	if err != nil {
		return "", err
	}
	ns, err := os.Readlink("/proc/self/ns/net")
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(string(boot)) + "/" + ns, nil
}

func (d *driver) snapshot() checkpoint {
	s := checkpoint{
		Namespace: d.namespace, Bind: d.config.bind, Advertise: d.config.advertise, Backend: d.config.backend,
		InstanceID: d.instanceID, Peers: d.peers, Networks: make(map[string]savedNetwork, len(d.networks)),
	}
	for id, o := range d.networks {
		n := savedNetwork{Pool: o.pool, InternetEgress: o.internetEgress, Endpoints: make(map[string]savedEndpoint, len(o.endpoints))}
		for eid, e := range o.endpoints {
			n.Endpoints[eid] = savedEndpoint{Address: e.address, MAC: e.mac.String(), Joined: e.joined}
		}
		s.Networks[id] = n
	}
	return s
}

func readCheckpoint(path, namespace, instanceID string, c config) (*checkpoint, error) {
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var s checkpoint
	if err := json.Unmarshal(data, &s); err != nil {
		return nil, err
	}
	if s.Namespace == "" {
		return nil, errors.New("checkpoint is missing its network namespace")
	}
	if s.Namespace != namespace {
		return nil, nil
	}
	// A new Docker plugin instance must retire the previous instance's resources, not adopt its networks.
	if s.InstanceID != instanceID {
		if s.InstanceID == "" || instanceID == "" {
			return nil, fmt.Errorf("checkpoint %s is missing a plugin instance ID; see the recovery procedure", path)
		}
		s.Stopping = true
	}
	if !s.Stopping && (s.Bind != c.bind || s.Advertise != c.advertise || s.Backend != c.backend) {
		return nil, fmt.Errorf("live checkpoint %s uses bind=%s, advertise=%s, backend=%s; restore those settings and disable the plugin cleanly before changing them (do not delete the checkpoint)", path, s.Bind, s.Advertise, s.Backend.tool("iptables"))
	}
	if s.Stopping {
		if _, err := parseConfig(s.Bind.String(), s.Advertise.String()); err != nil {
			return nil, fmt.Errorf("invalid shutdown checkpoint: %w", err)
		}
		if _, err := parseFirewallBackend(string(s.Backend)); err != nil {
			return nil, fmt.Errorf("invalid shutdown checkpoint: %w", err)
		}
	}
	return &s, nil
}

func writeCheckpoint(path string, s checkpoint) error {
	dir := filepath.Dir(path)
	f, err := os.CreateTemp(dir, ".state-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if err := json.NewEncoder(f).Encode(s); err != nil {
		return errors.Join(err, f.Close())
	}
	if err := errors.Join(f.Sync(), f.Close()); err != nil {
		return err
	}
	if err := os.Rename(f.Name(), path); err != nil {
		return err
	}
	if err := syncDirectory(dir); err != nil {
		return &checkpointSyncError{err}
	}
	return nil
}

// The new checkpoint is already visible, but its durability is uncertain.
type checkpointSyncError struct{ err error }

func (e *checkpointSyncError) Error() string {
	return fmt.Sprintf("sync checkpoint directory: %v", e.err)
}
func (e *checkpointSyncError) Unwrap() error { return e.err }

func removeCheckpoint(path string) error {
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return syncDirectory(filepath.Dir(path))
}

func syncDirectory(path string) error {
	dir, err := os.Open(path)
	if err != nil {
		return err
	}
	defer dir.Close()
	return dir.Sync()
}

func firewallAbsent(err error, diagnostic string) bool {
	var exit *exec.ExitError
	return errors.As(err, &exit) && exit.ExitCode() == 1 && strings.Contains(err.Error(), diagnostic)
}

func deleteFirewallRuleIfPresent(tool string, rule ...string) error {
	err := firewall(tool, "-D", rule...)
	if firewallAbsent(err, "Bad rule (does a matching rule exist in that chain?)") {
		return nil
	}
	return err
}

func (s *checkpoint) finishShutdown() error {
	cfg := config{bind: s.Bind, advertise: s.Advertise, backend: s.Backend}
	var result error
	for id, n := range s.Networks {
		if err := n.finishShutdown(cfg); err != nil {
			result = errors.Join(result, fmt.Errorf("finish shutdown of overlay %s: %w", id, err))
		}
	}
	if result != nil {
		return result
	}
	tool := cfg.backend.tool("iptables")
	const missingChain = "No chain/target/match by that name"
	if err := firewall(tool, "-S", peerChain); err != nil {
		if firewallAbsent(err, missingChain) {
			return nil
		}
		return err
	}
	if err := deleteFirewallRuleIfPresent(tool, peerInputRule(cfg.bind)...); err != nil {
		return err
	}
	if err := firewall(tool, "-F", peerChain); err != nil {
		return err
	}
	return firewall(tool, "-X", peerChain)
}

func (n savedNetwork) finishShutdown(cfg config) error {
	if err := cfg.validatePool(n.Pool); err != nil {
		return err
	}
	o := emptyOverlay(n.Pool)
	o.nameLinks()
	if err := o.restoreEndpoints(n.Endpoints, linkExists); err != nil {
		return err
	}
	for _, name := range []string{o.bridge, o.device} {
		o.links = append(o.links, func() error { return deleteLink(name) })
	}
	if err := o.overlayRules(cfg.backend, func(tool string, rule ...string) error {
		o.rules = append(o.rules, func() error { return deleteFirewallRuleIfPresent(tool, rule...) })
		return nil
	}); err != nil {
		return err
	}
	return o.close()
}

func (d *driver) restore(s *checkpoint) error {
	d.peers = s.Peers
	d.networks = make(map[string]*overlay, len(s.Networks))
	for id, n := range s.Networks {
		if err := d.config.validatePool(n.Pool); err != nil {
			return fmt.Errorf("restore network %s: %w", id, err)
		}
		o := emptyOverlay(n.Pool)
		o.internetEgress = n.InternetEgress
		if err := o.setupVXLAN(d.config, d.peers, true); err != nil {
			return fmt.Errorf("restore network %s: %w", id, err)
		}
		if err := o.restoreEndpoints(n.Endpoints, linkExists); err != nil {
			return fmt.Errorf("restore network %s: %w", id, err)
		}
		d.networks[id] = o
	}
	return nil
}

func (o *overlay) restoreEndpoints(endpoints map[string]savedEndpoint, hasLink func(string) (bool, error)) error {
	for eid, se := range endpoints {
		if err := o.create(eid, netip.PrefixFrom(se.Address, o.pool.Bits()), se.MAC); err != nil {
			return fmt.Errorf("restore endpoint %s: %w", eid, err)
		}
		if se.Joined {
			e := o.endpoints[eid]
			exists, err := hasLink(e.host)
			if err != nil {
				return fmt.Errorf("restore joined endpoint %s: %w", eid, err)
			}
			if exists {
				e.joined = true
				o.endpoints[eid] = e
				o.active[e.host] = e.address
			}
		}
	}
	return nil
}
