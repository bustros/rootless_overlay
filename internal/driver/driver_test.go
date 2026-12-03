package driver

import (
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestCheckpointScopedToNetworkNamespace(t *testing.T) {
	cfg, err := parseConfig("10.0.2.100:51820", "192.0.2.1")
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "state.json")
	pool := netip.MustParsePrefix("10.221.0.0/24")
	address := netip.MustParseAddr("10.221.0.2")
	peer := netip.MustParseAddr("192.0.2.2")
	d := &driver{
		config: cfg, namespace: "boot/net:[42]", peers: map[netip.Addr]bool{peer: true},
		networks: map[string]*overlay{"network": {pool: pool, internetEgress: true, endpoints: make(map[string]endpoint)}},
	}
	o := d.networks["network"]
	if err := o.create("endpoint", netip.PrefixFrom(address, pool.Bits()), "02:00:00:00:00:02"); err != nil {
		t.Fatal(err)
	}
	e := o.endpoints["endpoint"]
	e.joined = true
	o.endpoints["endpoint"] = e
	if err := writeCheckpoint(path, d.snapshot()); err != nil {
		t.Fatal(err)
	}
	s, err := readCheckpoint(path, d.namespace, d.instanceID, cfg)
	if err != nil || s == nil {
		t.Fatalf("read checkpoint: %v, %v", s, err)
	}
	if n := s.Networks["network"]; !s.Peers[peer] || n.Pool != pool || !n.InternetEgress ||
		n.Endpoints["endpoint"] != (savedEndpoint{Address: address, MAC: e.mac.String(), Joined: true}) {
		t.Fatalf("checkpoint did not preserve the joined endpoint and peer: %+v", s)
	}
	if s, err := readCheckpoint(path, "boot/net:[43]", d.instanceID, cfg); err != nil || s != nil {
		t.Fatalf("read checkpoint in a new namespace: %v, %v", s, err)
	}
	changed := cfg
	changed.advertise = peer
	if _, err := readCheckpoint(path, d.namespace, d.instanceID, changed); err == nil {
		t.Fatal("accepted a different configuration for the live namespace")
	}
	changed = cfg
	changed.backend = "legacy"
	if _, err := readCheckpoint(path, d.namespace, d.instanceID, changed); err == nil {
		t.Fatal("accepted a firewall backend change in the live namespace")
	}
	if err := os.WriteFile(path, []byte(`{"Namespace":`), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := readCheckpoint(path, d.namespace, d.instanceID, cfg); err == nil {
		t.Fatal("accepted a truncated checkpoint")
	}
}

func TestReplacementRetiresPreviousInstanceCheckpoint(t *testing.T) {
	old, err := parseConfig("10.0.2.100:51820", "192.0.2.1")
	if err != nil {
		t.Fatal(err)
	}
	old.backend = "legacy"
	current := old
	current.backend = ""
	path := filepath.Join(t.TempDir(), "state.json")
	s := checkpoint{Namespace: "original", InstanceID: "old-id", Bind: old.bind, Advertise: old.advertise, Backend: old.backend}
	if err := writeCheckpoint(path, s); err != nil {
		t.Fatal(err)
	}
	if saved, err := readCheckpoint(path, s.Namespace, s.InstanceID, old); err != nil || saved == nil || saved.Stopping {
		t.Fatalf("same plugin must restore its live checkpoint: %+v, %v", saved, err)
	}
	if _, err := readCheckpoint(path, s.Namespace, s.InstanceID, current); err == nil {
		t.Fatal("same plugin accepted new settings without a clean shutdown")
	}
	if saved, err := readCheckpoint(path, s.Namespace, "new-id", current); err != nil || saved == nil || !saved.Stopping || saved.Backend != old.backend {
		t.Fatalf("replacement must clean up with the old settings: %+v, %v", saved, err)
	}
	if saved, err := readCheckpoint(path, "new-namespace", "new-id", current); err != nil || saved != nil {
		t.Fatalf("replacement must ignore state from a different namespace: %+v, %v", saved, err)
	}
}

func TestResumeShutdownCheckpoint(t *testing.T) {
	cfg, err := parseConfig("10.0.2.100:51820", "192.0.2.1")
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	path := filepath.Join(dir, "state.json")
	pool := netip.MustParsePrefix("10.221.0.0/24")
	s := checkpoint{
		Namespace: "test", Bind: cfg.bind, Advertise: cfg.advertise, Stopping: true,
		Networks: map[string]savedNetwork{"net": {Pool: pool, Endpoints: map[string]savedEndpoint{
			"gone": {Address: netip.MustParseAddr("10.221.0.2"), Joined: true},
		}}},
	}
	if err := writeCheckpoint(path, s); err != nil {
		t.Fatal(err)
	}
	changed := cfg
	changed.backend = "legacy"
	saved, err := readCheckpoint(path, s.Namespace, s.InstanceID, changed)
	if err != nil || saved == nil || !saved.Stopping {
		t.Fatalf("read shutdown checkpoint with new settings: %+v, %v", saved, err)
	}
	const tool = `#!/bin/sh
printf '%s %s\n' "${0##*/}" "$*" >> "$RULE_LOG"
case "$3 $4" in
  '-S ROOTLESS_OVERLAY_PEERS')
    echo 'iptables: No chain/target/match by that name.' >&2
    exit 1 ;;
  '-D INPUT'|'-D FORWARD')
    if [ "$FAIL_DELETE" = 1 ]; then
      echo 'iptables: Permission denied' >&2
    else
      echo 'iptables: Bad rule (does a matching rule exist in that chain?).' >&2
    fi
    exit 1 ;;
  *) exit 99 ;;
esac
`
	for _, name := range []string{"iptables-nft", "ip6tables-nft"} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(tool), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", dir)
	logPath := filepath.Join(dir, "rules.log")
	t.Setenv("RULE_LOG", logPath)
	t.Setenv("FAIL_DELETE", "1")
	if err := saved.finishShutdown(); err == nil || !strings.Contains(err.Error(), "Permission denied") {
		t.Fatalf("real firewall failures must stop recovery: %v", err)
	}
	log, err := os.ReadFile(logPath)
	if err != nil || strings.Contains(string(log), "ROOTLESS_OVERLAY_PEERS") {
		t.Fatalf("peer firewall touched before overlay cleanup succeeded: %s, %v", log, err)
	}
	t.Setenv("FAIL_DELETE", "0")
	if err := saved.finishShutdown(); err != nil {
		t.Fatalf("retry should tolerate already removed links, rules, and chain: %v", err)
	}
}

func TestAllocateNetworkInternetEgress(t *testing.T) {
	d := &driver{}
	for _, options := range []string{`{"internet-egress":"true"}`, `{"internet-egress":"false"}`, `{"other":"value"}`} {
		got, err := d.dispatch("/NetworkDriver.AllocateNetwork", request{Options: json.RawMessage(options)})
		if err != nil {
			t.Fatal(err)
		}
		if data, err := json.Marshal(got); err != nil || string(data) != `{"Options":`+options+`}` {
			t.Errorf("allocate with %s: got %s, %v", options, data, err)
		}
	}
	for _, options := range []string{`{"internet-egress":"yes"}`, `{"internet-egress":null}`, `{"internet-egress":true}`} {
		if _, err := d.dispatch("/NetworkDriver.AllocateNetwork", request{Options: json.RawMessage(options)}); err == nil {
			t.Errorf("allocate accepted %s", options)
		}
	}
}

func TestFirewallBackendSelection(t *testing.T) {
	for _, tc := range []struct{ value, suffix string }{
		{"", "-nft"},
		{"nft", "-nft"},
		{"legacy", "-legacy"},
	} {
		backend, err := parseFirewallBackend(tc.value)
		if err != nil {
			t.Fatal(err)
		}
		if got := backend.tool("iptables") + "-restore"; got != "iptables"+tc.suffix+"-restore" {
			t.Errorf("backend %q selected %q for peer rule restore", tc.value, got)
		}
	}
	if _, err := parseFirewallBackend("auto"); err == nil {
		t.Fatal("accepted an unsupported backend")
	}
}

func TestConfigBindAddress(t *testing.T) {
	for _, bind := range []string{"192.0.2.1", "192.0.2.1:0", "0.0.0.0:51820", "[::1]:51820"} {
		if _, err := parseConfig(bind, "192.0.2.1"); err == nil {
			t.Errorf("accepted invalid bind address %s", bind)
		}
	}
	c, err := parseConfig("192.168.1.1:51820", "192.0.2.1")
	if err != nil {
		t.Fatal(err)
	}
	if err := c.validatePool(netip.MustParsePrefix("192.168.1.0/24")); err == nil {
		t.Error("accepted a pool overlapping the underlay")
	}
}

func TestConfigAdvertisedAddress(t *testing.T) {
	for _, invalid := range []string{"", "224.1.2.3", "::1", "0.0.0.0"} {
		if _, err := parseConfig("10.0.2.100:51820", invalid); err == nil {
			t.Errorf("accepted invalid advertised address %q", invalid)
		}
	}
	c, err := parseConfig("10.0.2.100:51820", "192.168.2.2")
	if err != nil {
		t.Fatal(err)
	}
	if err := c.validatePool(netip.MustParsePrefix("192.168.2.0/24")); err == nil {
		t.Error("accepted a pool overlapping the advertised address")
	}
}

func TestDiscoveryVNIsAreDistinctForDisjointPools(t *testing.T) {
	seen := map[uint32]string{}
	for _, subnet := range []string{
		"10.0.0.0/29", "10.0.0.8/29", "10.255.255.248/29",
		"172.16.0.0/29", "172.31.255.248/29",
		"192.168.0.0/29", "192.168.255.248/29",
	} {
		id := discoveryVNI(netip.MustParsePrefix(subnet))
		if id == 0 || id >= 1<<24 {
			t.Errorf("%s generated invalid VNI %d", subnet, id)
		}
		if other := seen[id]; other != "" {
			t.Errorf("%s and %s generated the same VNI %d", subnet, other, id)
		}
		seen[id] = subnet
	}
}

func TestDiscoveryRejectsOverlappingPool(t *testing.T) {
	d := &driver{networks: map[string]*overlay{"existing": {pool: netip.MustParsePrefix("10.221.0.0/24")}}}
	req := request{NetworkID: "different"}
	req.IPv4Data = append(req.IPv4Data, struct{ Pool netip.Prefix }{netip.MustParsePrefix("10.221.0.128/25")})
	if _, err := d.dispatch("/NetworkDriver.CreateNetwork", req); err == nil || !strings.Contains(err.Error(), "overlaps") {
		t.Fatalf("expected overlapping pool to be rejected, got %v", err)
	}
}

func TestSwarmDiscoveryValidatesPeerNotifications(t *testing.T) {
	cfg, err := parseConfig("10.0.2.100:51820", "192.0.2.1")
	if err != nil {
		t.Fatal(err)
	}
	d := &driver{config: cfg}
	for _, step := range []struct {
		method, body string
		wantErr      bool
	}{
		{"DiscoverNew", `{"DiscoveryType":1,"DiscoveryData":{"Self":true}}`, false},
		{"DiscoverNew", `{"DiscoveryType":1,"DiscoveryData":{"Address":"192.0.2.1"}}`, false},
		{"DiscoverNew", `{"DiscoveryType":1,"DiscoveryData":{"Address":"10.0.2.100"}}`, true},
		{"DiscoverNew", `{"DiscoveryType":1,"DiscoveryData":{"Address":"224.0.0.1"}}`, true},
		{"DiscoverDelete", `{"DiscoveryType":1,"DiscoveryData":{"Address":"192.0.2.2"}}`, false},
	} {
		rec := httptest.NewRecorder()
		d.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/NetworkDriver."+step.method, strings.NewReader(step.body)))
		var response struct{ Err string }
		if err := json.Unmarshal(rec.Body.Bytes(), &response); err != nil || (response.Err != "") != step.wantErr {
			t.Fatalf("%s %s: unexpected response %s", step.method, step.body, rec.Body.String())
		}
	}
}

func TestEndpointRegistration(t *testing.T) {
	o := &overlay{
		pool:      netip.MustParsePrefix("10.221.0.0/24"),
		endpoints: make(map[string]endpoint),
	}
	for _, addr := range []string{"10.221.0.0/24", "10.221.0.255/24", "10.221.1.2/24"} {
		if err := o.create("test", netip.MustParsePrefix(addr), ""); err == nil {
			t.Errorf("accepted unusable endpoint address %s", addr)
		}
	}
	valid := netip.MustParsePrefix("10.221.0.2/24")
	for _, invalidMAC := range []string{"01:00:5e:00:00:01", "00:00:00:00:00:00"} {
		if err := o.create("test", valid, invalidMAC); err == nil {
			t.Errorf("accepted invalid MAC %s", invalidMAC)
		}
	}
	for i := 0; i < 2; i++ {
		if err := o.create("test", valid, ""); err != nil {
			t.Fatal(err)
		}
	}
	if err := o.create("test", netip.MustParsePrefix("10.221.0.3/24"), ""); err == nil {
		t.Error("allowed a retry to replace the endpoint address")
	}
}

func TestDriverReportsProtocolErrors(t *testing.T) {
	d := &driver{}
	for _, test := range []struct{ path, body string }{
		{"/NetworkDriver.Join", `{"NetworkID":"missing","EndpointID":"test"}`},
		{"/NetworkDriver.GetCapabilities", `{} {}`},
		{"/NetworkDriver.CreateNetwork", `{"NetworkID":"test"}`},
	} {
		w := httptest.NewRecorder()
		d.ServeHTTP(w, httptest.NewRequest(http.MethodPost, test.path, strings.NewReader(test.body)))
		var response struct{ Err string }
		if err := json.Unmarshal(w.Body.Bytes(), &response); err != nil || response.Err == "" {
			t.Errorf("%s: expected Docker Err response, got %s", test.path, w.Body.String())
		}
	}
}

func TestRestoreEndpointsHandlesMissingHostLink(t *testing.T) {
	pool := netip.MustParsePrefix("10.221.0.0/24")
	o := &overlay{pool: pool, endpoints: make(map[string]endpoint), active: make(map[string]netip.Addr)}
	saved := map[string]savedEndpoint{
		"alive": {Address: netip.MustParseAddr("10.221.0.2"), MAC: "02:00:00:00:00:02", Joined: true},
		"gone":  {Address: netip.MustParseAddr("10.221.0.3"), MAC: "02:00:00:00:00:03", Joined: true},
	}
	probe := &overlay{pool: pool, endpoints: make(map[string]endpoint)}
	if err := probe.create("alive", netip.MustParsePrefix("10.221.0.2/24"), "02:00:00:00:00:02"); err != nil {
		t.Fatal(err)
	}
	aliveHost := probe.endpoints["alive"].host

	if err := o.restoreEndpoints(saved, func(name string) (bool, error) {
		return name == aliveHost, nil
	}); err != nil {
		t.Fatalf("restoreEndpoints failed: %v", err)
	}
	if !o.endpoints["alive"].joined || o.active[aliveHost] != netip.MustParseAddr("10.221.0.2") {
		t.Fatalf("expected alive endpoint to remain joined: %+v", o.endpoints["alive"])
	}
	if o.endpoints["gone"].joined || len(o.active) != 1 {
		t.Fatalf("expected missing host link to restore as not joined: %+v, active=%v", o.endpoints["gone"], o.active)
	}
}

func TestRollbackRunsAllStepsOnError(t *testing.T) {
	var order []int
	errFirst := errors.New("first failure")
	errSecond := errors.New("second failure")
	fail := true
	r := rollback{
		func() error {
			order = append(order, 1)
			if fail {
				return errFirst
			}
			return nil
		},
		func() error {
			order = append(order, 2)
			if fail {
				return errSecond
			}
			return nil
		},
		func() error { order = append(order, 3); return nil },
	}
	err := r.run()
	if !errors.Is(err, errFirst) || !errors.Is(err, errSecond) {
		t.Fatalf("expected joined errors, got %v", err)
	}
	if !slices.Equal(order, []int{3, 2, 1}) {
		t.Fatalf("expected all steps to run in LIFO order, got %v", order)
	}
	fail = false
	if err := r.run(); err != nil || !slices.Equal(order, []int{3, 2, 1, 2, 1}) || len(r) != 0 {
		t.Fatalf("expected retry of only failed steps, got order=%v remaining=%d err=%v", order, len(r), err)
	}
}

func TestOverlayRetainsRulesUntilLinksAreRemoved(t *testing.T) {
	var order []string
	blocked := errors.New("VXLAN deletion failed")
	o := &overlay{
		links: rollback{
			func() error { order = append(order, "bridge"); return nil },
			func() error { order = append(order, "vxlan"); return blocked },
		},
		rules: rollback{func() error { order = append(order, "rules"); return nil }},
	}
	if err := o.close(); !errors.Is(err, blocked) || !slices.Equal(order, []string{"vxlan"}) {
		t.Fatalf("cleanup should stop at the live VXLAN device: order=%v err=%v", order, err)
	}
	blocked = nil
	if err := o.close(); err != nil || !slices.Equal(order, []string{"vxlan", "vxlan", "bridge", "rules"}) {
		t.Fatalf("cleanup should retry the VXLAN device before removing the rules: order=%v err=%v", order, err)
	}
}

func TestDeleteNetworkRetryWritesPendingCheckpoint(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "state.json")
	d := &driver{
		namespace: "test",
		statePath: path,
		networks:  map[string]*overlay{"net": {pool: netip.MustParsePrefix("10.221.0.0/24")}},
	}
	if err := writeCheckpoint(path, d.snapshot()); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(path, path+".old"); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(path, 0o700); err != nil {
		t.Fatal(err)
	}
	req := request{NetworkID: "net"}
	for range 2 {
		if _, err := d.dispatch("/NetworkDriver.DeleteNetwork", req); err == nil {
			t.Fatal("delete must report the checkpoint failure, including on retry")
		}
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(path+".old", path); err != nil {
		t.Fatal(err)
	}
	if _, err := d.dispatch("/NetworkDriver.DeleteNetwork", req); err != nil {
		t.Fatal(err)
	}
	s, err := readCheckpoint(path, d.namespace, d.instanceID, d.config)
	if err != nil || s == nil || len(s.Networks) != 0 {
		t.Fatalf("expected the retry to persist the deletion: checkpoint=%+v err=%v", s, err)
	}
}

func TestDispatchRollsBackAndSkipsNoOpCheckpoints(t *testing.T) {
	blocker := filepath.Join(t.TempDir(), "not-a-dir")
	if err := os.WriteFile(blocker, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, err := parseConfig("10.0.2.100:51820", "192.0.2.1")
	if err != nil {
		t.Fatal(err)
	}
	pool := netip.MustParsePrefix("10.221.0.0/24")
	d := &driver{
		config:    cfg,
		statePath: filepath.Join(blocker, "state.json"),
		networks:  map[string]*overlay{"net": {pool: pool, endpoints: make(map[string]endpoint)}},
	}

	// No-op discovery should not attempt to write a checkpoint.
	var noopReq request
	noopReq.DiscoveryType = nodeDiscovery
	noopReq.DiscoveryData.Self = true
	if _, err := d.dispatch("/NetworkDriver.DiscoverNew", noopReq); err != nil {
		t.Fatalf("no-op DiscoverNew should not write checkpoint: %v", err)
	}

	// Failed checkpoint on CreateEndpoint should roll back the endpoint registration.
	var epReq request
	epReq.NetworkID = "net"
	epReq.EndpointID = "ep1"
	epReq.Interface.Address = netip.MustParsePrefix("10.221.0.2/24")
	if _, err := d.dispatch("/NetworkDriver.CreateEndpoint", epReq); err == nil {
		t.Fatal("expected checkpoint failure on CreateEndpoint")
	}
	if _, exists := d.networks["net"].endpoints["ep1"]; exists {
		t.Fatal("endpoint remained registered after checkpoint failure")
	}
}
