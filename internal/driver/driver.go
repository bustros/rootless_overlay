package driver

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"sync"
	"syscall"
	"time"
)

type request struct {
	NetworkID     string
	EndpointID    string
	Options       json.RawMessage
	IPv4Data      []struct{ Pool netip.Prefix }
	IPv6Data      []json.RawMessage
	DiscoveryType int
	DiscoveryData struct {
		Address string
		Self    bool
	}
	Interface struct {
		Address     netip.Prefix
		AddressIPv6 string
		MacAddress  string
	}
}

type driver struct {
	mu                sync.Mutex
	config            config
	networks          map[string]*overlay
	peers             map[netip.Addr]bool
	namespace         string
	instanceID        string
	statePath         string
	checkpointPending bool
}

const (
	nodeDiscovery        = 1
	internetEgressOption = "internet-egress"
)

func parseInternetEgress(options json.RawMessage) (bool, error) {
	var opts map[string]json.RawMessage
	if len(options) != 0 {
		if err := json.Unmarshal(options, &opts); err != nil {
			return false, fmt.Errorf("decode network options: %w", err)
		}
	}
	value, ok := opts[internetEgressOption]
	if !ok {
		return false, nil
	}
	var text string
	if err := json.Unmarshal(value, &text); err == nil && (text == "true" || text == "false") {
		return text == "true", nil
	}
	return false, fmt.Errorf("%s must be true or false", internetEgressOption)
}

func (d *driver) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	w.Header().Set("Content-Type", "application/vnd.docker.plugins.v1.1+json")
	body := http.MaxBytesReader(w, r.Body, 1<<20)
	decoder := json.NewDecoder(body)
	var req request
	err := decoder.Decode(&req)
	if errors.Is(err, io.EOF) {
		err = nil
	} else if err == nil && !errors.Is(decoder.Decode(new(json.RawMessage)), io.EOF) {
		err = errors.New("expected a single JSON request")
	}
	var response map[string]any
	if err == nil {
		response, err = d.dispatch(r.URL.Path, req)
	}
	if err != nil {
		log.Printf("%s: %v", r.URL.Path, err)
		response = map[string]any{"Err": err.Error()}
	}
	if response == nil {
		response = map[string]any{}
	}
	if err := json.NewEncoder(w).Encode(response); err != nil {
		log.Printf("%s: write response: %v", r.URL.Path, err)
	}
}

func (d *driver) dispatch(path string, req request) (response map[string]any, err error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var changed bool
	var undo rollback
	retryCheckpoint := path == "/NetworkDriver.DeleteNetwork" ||
		path == "/NetworkDriver.Leave" || path == "/NetworkDriver.DeleteEndpoint"
	defer func() {
		if err != nil || d.statePath == "" || (!changed && !(retryCheckpoint && d.checkpointPending)) {
			return
		}
		saveErr := writeCheckpoint(d.statePath, d.snapshot())
		if saveErr == nil {
			d.checkpointPending = false
			return
		}
		response = nil
		err = fmt.Errorf("save overlay checkpoint: %w", saveErr)
		var syncErr *checkpointSyncError
		if errors.As(saveErr, &syncErr) {
			// Undo would leave the already published checkpoint out of date.
			d.checkpointPending = true
			return
		}
		d.checkpointPending = d.checkpointPending || (changed && retryCheckpoint)
		err = errors.Join(err, undo.run())
	}()
	network := d.networks[req.NetworkID]
	switch path {
	case "/NetworkDriver.GetCapabilities":
		return map[string]any{"Scope": "global", "ConnectivityScope": "global"}, nil
	case "/NetworkDriver.AllocateNetwork":
		if _, err := parseInternetEgress(req.Options); err != nil {
			return nil, err
		}
		return map[string]any{"Options": req.Options}, nil
	case "/NetworkDriver.EndpointOperInfo":
		return map[string]any{"Value": map[string]string{}}, nil
	case "/NetworkDriver.CreateNetwork":
		if req.NetworkID == "" {
			return nil, errors.New("missing network ID")
		}
		if network != nil {
			return nil, nil
		}
		if len(req.IPv4Data) != 1 || len(req.IPv6Data) != 0 {
			return nil, errors.New("expected one IPv4 pool and no IPv6 pools")
		}
		var options struct {
			Generic json.RawMessage `json:"com.docker.network.generic"`
		}
		if len(req.Options) != 0 {
			if err := json.Unmarshal(req.Options, &options); err != nil {
				return nil, fmt.Errorf("decode create network options: %w", err)
			}
		}
		internetEgress, err := parseInternetEgress(options.Generic)
		if err != nil {
			return nil, err
		}
		pool := req.IPv4Data[0].Pool
		for _, other := range d.networks {
			if other.pool.Overlaps(pool) {
				return nil, fmt.Errorf("overlay subnet %s overlaps %s", pool, other.pool)
			}
		}
		network, err := newOverlay(d.config, pool, d.peers)
		if err != nil {
			return nil, err
		}
		network.internetEgress = internetEgress
		if d.networks == nil {
			d.networks = make(map[string]*overlay)
		}
		d.networks[req.NetworkID] = network
		changed = true
		undo = append(undo, func() error {
			delete(d.networks, req.NetworkID)
			return network.close()
		})
	case "/NetworkDriver.DeleteNetwork":
		if network != nil {
			if err := network.close(); err != nil {
				return nil, err
			}
			delete(d.networks, req.NetworkID)
			changed = true
		}
	case "/NetworkDriver.CreateEndpoint", "/NetworkDriver.Join":
		if req.EndpointID == "" {
			return nil, errors.New("missing endpoint ID")
		}
		if network == nil {
			return nil, errors.New("overlay network is not configured on this node")
		}
		if path == "/NetworkDriver.CreateEndpoint" {
			if req.Interface.AddressIPv6 != "" {
				return nil, errors.New("IPv6 endpoints are not supported")
			}
			_, existed := network.endpoints[req.EndpointID]
			if err := network.create(req.EndpointID, req.Interface.Address, req.Interface.MacAddress); err != nil {
				return nil, err
			}
			if !existed {
				changed = true
				undo = append(undo, func() error {
					delete(network.endpoints, req.EndpointID)
					return nil
				})
			}
			return nil, nil
		}
		task, err := network.join(req.EndpointID)
		if err != nil {
			return nil, err
		}
		changed = true
		undo = append(undo, func() error { return network.leave(req.EndpointID) })
		return map[string]any{
			"InterfaceName":         map[string]string{"SrcName": task, "DstPrefix": "eth"},
			"DisableGatewayService": !network.internetEgress,
		}, nil
	case "/NetworkDriver.Leave", "/NetworkDriver.DeleteEndpoint":
		if network != nil {
			current, existed := network.endpoints[req.EndpointID]
			if err := network.leave(req.EndpointID); err != nil {
				return nil, err
			}
			if path == "/NetworkDriver.DeleteEndpoint" {
				delete(network.endpoints, req.EndpointID)
				changed = existed
			} else {
				changed = current.joined
			}
		}
	case "/NetworkDriver.DiscoverNew", "/NetworkDriver.DiscoverDelete":
		if req.DiscoveryType != nodeDiscovery || req.DiscoveryData.Self {
			break
		}
		peer, err := parseUnderlayIP(req.DiscoveryData.Address)
		if err != nil {
			return nil, err
		}
		if peer == d.config.advertise {
			break
		}
		add := path == "/NetworkDriver.DiscoverNew"
		if d.peers[peer] == add {
			break
		}
		if err := d.updatePeer(peer, add); err != nil {
			return nil, err
		}
		changed = true
		undo = append(undo, func() error { return d.updatePeer(peer, !add) })
	case "/NetworkDriver.FreeNetwork":
	default:
		return nil, fmt.Errorf("unsupported driver method: %s", path)
	}
	return nil, nil
}

func Run(ctx context.Context) error {
	cfg, err := parseConfig(os.Getenv("OVERLAY_BIND"), os.Getenv("OVERLAY_ADVERTISE_IP"))
	if err != nil {
		return err
	}
	cfg.backend, err = parseFirewallBackend(os.Getenv("OVERLAY_IPTABLES_BACKEND"))
	if err != nil {
		return err
	}
	ns, err := namespaceID()
	if err != nil {
		return fmt.Errorf("identify network namespace: %w", err)
	}
	instanceID := os.Getenv("OVERLAY_INSTANCE_ID")
	if instanceID == "" {
		return errors.New("OVERLAY_INSTANCE_ID is required; set the plugin ID and persistent state mount before enabling")
	}
	lock, err := os.OpenFile(statePath+".lock", os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return fmt.Errorf("open persistent overlay state lock: %w", err)
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return fmt.Errorf("lock persistent overlay state (another plugin may be using this directory): %w", err)
	}
	d := &driver{config: cfg, namespace: ns, instanceID: instanceID, statePath: statePath}
	saved, err := readCheckpoint(d.statePath, ns, instanceID, cfg)
	if err != nil {
		return fmt.Errorf("read overlay checkpoint: %w", err)
	}
	if saved != nil && saved.Stopping {
		if err := saved.finishShutdown(); err != nil {
			return fmt.Errorf("resume interrupted shutdown (keeping checkpoint %s): %w", d.statePath, err)
		}
		if err := removeCheckpoint(d.statePath); err != nil {
			return fmt.Errorf("remove completed shutdown checkpoint: %w", err)
		}
		saved = nil
	}
	if saved != nil {
		if err := d.restore(saved); err != nil {
			return err
		}
	}
	guard, err := cfg.backend.setupPeerFirewall(cfg.bind, d.peers, saved != nil)
	if err != nil {
		return fmt.Errorf("set up discovery peer filter: %w", err)
	}
	listener, err := listen()
	if err != nil {
		if saved == nil {
			return errors.Join(err, guard.runOrdered())
		}
		return err
	}
	defer listener.Close()
	if err := writeCheckpoint(d.statePath, d.snapshot()); err != nil {
		err = fmt.Errorf("save overlay checkpoint: %w", err)
		var syncErr *checkpointSyncError
		if saved == nil && !errors.As(err, &syncErr) {
			return errors.Join(err, guard.runOrdered())
		}
		return err
	}
	server := &http.Server{Handler: d, ReadTimeout: 5 * time.Second, IdleTimeout: 30 * time.Second}
	done := make(chan error, 1)
	go func() { done <- server.Serve(listener) }()
	select {
	case <-ctx.Done():
		shutdown, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		if err := server.Shutdown(shutdown); err != nil {
			return err
		}
		stopping := d.snapshot()
		stopping.Stopping = true
		if err := writeCheckpoint(d.statePath, stopping); err != nil {
			return fmt.Errorf("record shutdown before removing overlay resources: %w", err)
		}
		var cleanupErr error
		for id, network := range d.networks {
			if err := network.close(); err != nil {
				cleanupErr = errors.Join(cleanupErr, fmt.Errorf("close overlay %s: %w", id, err))
			}
		}
		if cleanupErr != nil {
			return cleanupErr
		}
		if err := guard.runOrdered(); err != nil {
			return err
		}
		return removeCheckpoint(d.statePath)
	case err := <-done:
		return err
	}
}

func listen() (net.Listener, error) {
	const path = "/run/docker/plugins/rootless-overlay.sock"
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	return net.Listen("unix", path)
}
