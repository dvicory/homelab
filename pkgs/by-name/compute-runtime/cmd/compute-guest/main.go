//go:build linux

package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"

	incus "github.com/lxc/incus/v7/client"
	"github.com/lxc/incus/v7/shared/api"

	"github.com/dvicory/homelab/compute-runtime/internal/adoption"
	"github.com/dvicory/homelab/compute-runtime/internal/bootstrap"
	"github.com/dvicory/homelab/compute-runtime/internal/incusops"
)

const (
	incusSocket       = "/var/lib/incus/unix.socket"
	defaultSpec       = "/etc/homelab/compute.json"
	lifecycleLockDir  = "/run/lock"
	readinessBudget   = 240 * time.Second
	operationTimeout  = 180 * time.Second
	imageTimeout      = 1800 * time.Second
	nativeCommandTime = 180 * time.Second
)

var (
	validName    = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)
	validUUID    = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)
	errHelp      = errors.New("help")
	errVMSecrets = errors.New("VM runtime Secret preflight failed")
)

const usage = "usage: compute-guest [--spec PATH] [--bundle PATH] [--confirm NAME] [--lock-fd FD] adopt|inspect|create|replace"

type cliArgs struct {
	spec      string
	operation string
	bundle    string
	confirm   string
	lockFD    *int
}

type descriptor struct {
	VMState        *vmState              `json:"vmState"`
	SecretPath     string                `json:"secretPath"`
	Backend        api.InstanceType      `json:"backend"`
	Project        string                `json:"project"`
	Instance       string                `json:"instance"`
	Profile        string                `json:"profile"`
	Pool           string                `json:"pool"`
	Network        string                `json:"network"`
	Address        string                `json:"address"`
	ProjectConfig  api.ConfigMap         `json:"projectConfig"`
	PoolPath       string                `json:"poolPath"`
	NetworkConfig  api.ConfigMap         `json:"networkConfig"`
	Config         api.ConfigMap         `json:"config"`
	Devices        api.DevicesMap        `json:"devices"`
	RequiredPaths  []requiredPath        `json:"requiredPaths"`
	IdentityPath   string                `json:"identityPath"`
	PublicKey      string                `json:"publicKey"`
	RuntimeSecrets json.RawMessage       `json:"runtimeSecrets"`
	IDMapBase      int64                 `json:"idmapBase"`
	IDMapSize      int64                 `json:"idmapSize"`
	IDMap          map[string][]idMapRow `json:"idmap"`
}

type vmState struct {
	Volume         string `json:"volume"`
	FilesystemUUID string `json:"filesystemUUID"`
}

type requiredPath struct {
	Path     string  `json:"path"`
	UID      *int64  `json:"uid"`
	GID      *int64  `json:"gid"`
	Mode     *string `json:"mode"`
	ReadOnly *bool   `json:"readOnly"`
	FSType   string  `json:"fsType"`
}

type idMapRow struct {
	NSID   int64 `json:"nsid"`
	HostID int64 `json:"hostid"`
	Range  int64 `json:"range"`
}

type idRange struct {
	nsid   int64
	hostid int64
	rangeN int64
}

type subordinateAllocation struct {
	owner string
	base  int64
	count int64
}

type descriptorData struct {
	spec descriptor
	raw  map[string]any
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		if errors.Is(err, errHelp) {
			fmt.Fprintln(os.Stdout, usage)
			return
		}
		fmt.Fprintf(os.Stderr, "compute-guest: %v\n", err)
		if errors.Is(err, errVMSecrets) {
			os.Exit(bootstrap.VMSecretsUnavailable)
		}
		os.Exit(1)
	}
}

func run(argv []string) error {
	args, err := parseArgs(argv)
	if err != nil {
		return err
	}
	if os.Geteuid() != 0 {
		return errors.New("run on the physical host as root; do not run against a remote Incus context")
	}

	descriptorData, err := loadDescriptor(args.spec)
	if err != nil {
		return err
	}
	spec := descriptorData.spec
	if !validName.MatchString(spec.Project) || !validName.MatchString(spec.Instance) {
		return errors.New("descriptor has an invalid project or instance name")
	}

	lockPath := filepath.Join(lifecycleLockDir, "compute-"+spec.Project+"-"+spec.Instance+".lock")
	lock, err := openLifecycleLock(lockPath, args.lockFD)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return fmt.Errorf("cannot acquire lifecycle lock: %w", err)
	}
	if args.lockFD == nil {
		defer syscall.Flock(int(lock.Fd()), syscall.LOCK_UN)
	}
	socket := strings.TrimSpace(os.Getenv("INCUS_SOCKET"))
	if socket == "" {
		socket = incusSocket
	}
	server, err := incus.ConnectIncusUnixWithContext(context.Background(), socket, &incus.ConnectionArgs{
		HTTPClient:    &http.Client{Timeout: 30 * time.Minute},
		SkipGetEvents: true,
	})
	if err != nil {
		return fmt.Errorf("connect to local Incus: %w", err)
	}
	defer server.Disconnect()

	projectServer := server.UseProject(spec.Project)
	if args.operation == "adopt" {
		decision, err := checkAdoption(server, spec)
		if err != nil {
			return err
		}
		fmt.Printf("declared Incus envelope adoption check: %s", decision.Outcome)
		if len(decision.Missing) != 0 {
			fmt.Printf(" (missing %s)", strings.Join(decision.Missing, ", "))
		}
		if len(decision.Drift) != 0 {
			fmt.Printf(" (applying %s)", strings.Join(decision.Drift, "; "))
		}
		fmt.Println()
		return nil
	}
	// Keep the staged generation stable through preflight and replacement.
	// The staging service takes this same lock exclusively.
	secretLock, err := openLifecycleLock(filepath.Join(lifecycleLockDir, "compute-"+spec.Project+"-"+spec.Instance+"-secrets.lock"), nil)
	if err != nil {
		return err
	}
	defer secretLock.Close()
	if err := syscall.Flock(int(secretLock.Fd()), syscall.LOCK_SH|syscall.LOCK_NB); err != nil {
		return fmt.Errorf("cannot acquire runtime Secret publication lock: %w", err)
	}
	instance, err := inspectEnvelope(server, projectServer, spec, args.operation)
	if err != nil {
		return err
	}
	if args.operation == "inspect" {
		output := map[string]any{"desired": descriptorData.raw, "instance": instance}
		encoded, err := json.MarshalIndent(output, "", "  ")
		if err != nil {
			return fmt.Errorf("encode inspection result: %w", err)
		}
		fmt.Println(string(encoded))
		return nil
	}
	if args.bundle == "" {
		return errors.New("--bundle is required")
	}
	selected, err := validateBundle(args.bundle, spec.Backend)
	if err != nil {
		return err
	}
	if spec.Backend == api.InstanceTypeVM {
		if err := checkBundleState(selected, spec.VMState); err != nil {
			return err
		}
	}
	if args.operation == "replace" && args.confirm != spec.Instance {
		return fmt.Errorf("explicit acknowledgment required: --confirm %s", spec.Instance)
	}
	if args.operation == "replace" && instance == nil {
		return errors.New("instance is absent; use create with a declared bundle")
	}
	if args.operation == "create" && instance != nil {
		if err := checkExistingCreate(instance, selected); err != nil {
			return err
		}
		if instance.Status == "Running" {
			if err := waitReady(projectServer, spec); err != nil {
				return err
			}
			fmt.Printf("%s/%s already exists and conforms; its root was preserved.\n", spec.Project, spec.Instance)
			return nil
		}
		err = startInstance(projectServer, spec)
	} else {
		if err := retainBundle(spec, selected); err != nil {
			return err
		}
		var fingerprint string
		fingerprint, err = importImage(projectServer, selected, spec.Backend)
		if err != nil {
			return err
		}
		err = lifecycle(projectServer, spec, instance, selected, fingerprint)
	}
	if err != nil {
		if !errors.Is(err, incusops.ErrUnknownOutcome) {
			if cleanupErr := stopIfRunning(projectServer, spec.Instance); cleanupErr != nil {
				fmt.Fprintf(os.Stderr, "compute-guest: failed to stop guest after lifecycle error: %v\n", cleanupErr)
			}
		}
		return err
	}
	return nil
}

func parseArgs(argv []string) (cliArgs, error) {
	args := cliArgs{spec: defaultSpec}
	var positional []string
	options := true
	for i := 0; i < len(argv); i++ {
		arg := argv[i]
		if options && (arg == "-h" || arg == "--help") {
			return cliArgs{}, errHelp
		}
		if options && arg == "--" {
			options = false
			continue
		}
		if options && strings.HasPrefix(arg, "--") {
			name, value, hasValue := strings.Cut(arg, "=")
			if name == "--help" && !hasValue {
				return cliArgs{}, errHelp
			}
			if !hasValue {
				if i+1 >= len(argv) {
					return cliArgs{}, fmt.Errorf("option %s requires a value", name)
				}
				value = argv[i+1]
				i++
			}
			switch name {
			case "--spec":
				args.spec = value
			case "--bundle":
				args.bundle = value
			case "--confirm":
				args.confirm = value
			case "--lock-fd":
				fd, err := strconv.Atoi(value)
				if err != nil || fd < 0 {
					return cliArgs{}, fmt.Errorf("invalid --lock-fd %q", value)
				}
				args.lockFD = &fd
			case "--help":
				return cliArgs{}, errHelp
			default:
				return cliArgs{}, fmt.Errorf("unknown option %s", name)
			}
			continue
		}
		if options && strings.HasPrefix(arg, "-") {
			return cliArgs{}, fmt.Errorf("unknown option %s", arg)
		}
		positional = append(positional, arg)
	}
	if len(positional) != 1 || (positional[0] != "adopt" && positional[0] != "inspect" && positional[0] != "create" && positional[0] != "replace") {
		return cliArgs{}, errors.New("operation must be one of adopt, inspect, create, replace")
	}
	args.operation = positional[0]
	return args, nil
}

func loadDescriptor(path string) (descriptorData, error) {
	absolute, err := filepath.Abs(path)
	if err != nil {
		return descriptorData{}, fmt.Errorf("cannot resolve descriptor: %s: %w", path, err)
	}
	resolved, err := filepath.EvalSymlinks(absolute)
	if err != nil {
		return descriptorData{}, fmt.Errorf("cannot resolve descriptor: %s: %w", path, err)
	}
	info, err := os.Stat(resolved)
	if err != nil {
		return descriptorData{}, fmt.Errorf("cannot stat descriptor: %w", err)
	}
	if !info.Mode().IsRegular() {
		return descriptorData{}, errors.New("descriptor is not a regular file")
	}
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok || st.Uid != 0 {
		return descriptorData{}, errors.New("descriptor must be root-owned")
	}
	if st.Mode&0o22 != 0 {
		return descriptorData{}, errors.New("descriptor must not be writable by group or other users")
	}
	content, err := os.ReadFile(resolved)
	if err != nil {
		return descriptorData{}, fmt.Errorf("read descriptor: %w", err)
	}
	var raw map[string]any
	if err := json.Unmarshal(content, &raw); err != nil {
		return descriptorData{}, fmt.Errorf("descriptor is not a JSON object: %w", err)
	}
	if raw == nil {
		return descriptorData{}, errors.New("descriptor must be a JSON object")
	}
	var spec descriptor
	if err := json.Unmarshal(content, &spec); err != nil {
		return descriptorData{}, fmt.Errorf("decode descriptor: %w", err)
	}
	if _, err := imageRootfs(spec.Backend); err != nil {
		return descriptorData{}, err
	}
	if err := checkVMDescriptor(spec); err != nil {
		return descriptorData{}, err
	}
	return descriptorData{spec: spec, raw: raw}, nil
}

func inspectEnvelope(server, projectServer incus.InstanceServer, spec descriptor, operation string) (*api.Instance, error) {
	missing, err := checkPreseed(server, spec)
	if err != nil {
		return nil, err
	}
	if len(missing) != 0 {
		return nil, fmt.Errorf("declared Incus envelope is incomplete: %s", strings.Join(missing, ", "))
	}
	instance, err := currentInstance(projectServer, spec.Instance)
	if err != nil {
		return nil, err
	}
	if err := checkInstance(spec, instance); err != nil {
		return nil, err
	}
	if err := checkVolume(projectServer, spec, instance); err != nil {
		return nil, err
	}
	if err := checkIDMap(server, spec, instance, operation == "create"); err != nil {
		return nil, err
	}
	// Keep inspect fail-closed, but distinguish a payload failure only after
	// the running VM and its SSH pair have passed all other envelope checks.
	inspectVM := operation == "inspect" && spec.VMState != nil && instance != nil && instance.Status == "Running"
	if err := checkRequiredPaths(spec, false); err != nil {
		return nil, err
	}
	if inspectVM {
		if err := checkIdentity(spec); err != nil {
			return nil, err
		}
	}
	if err := checkRuntimeSecrets(spec, operation != "inspect"); err != nil {
		if inspectVM {
			return nil, fmt.Errorf("%w: %w", errVMSecrets, err)
		}
		return nil, err
	}
	if !inspectVM {
		if err := checkIdentity(spec); err != nil {
			return nil, err
		}
	}
	return instance, nil
}

func checkAdoption(server incus.InstanceServer, spec descriptor) (adoption.Decision, error) {
	return adoption.Gate(adoption.NewReader(server), adoption.Envelope{
		Project:        spec.Project,
		ProjectConfig:  spec.ProjectConfig,
		Pool:           spec.Pool,
		PoolPath:       spec.PoolPath,
		Network:        spec.Network,
		NetworkConfig:  spec.NetworkConfig,
		Profile:        spec.Profile,
		ProfileConfig:  spec.Config,
		ProfileDevices: spec.Devices,
	})
}

func checkPreseed(server incus.InstanceServer, spec descriptor) ([]string, error) {
	decision, err := checkAdoption(server, spec)
	if err != nil {
		return nil, err
	}
	if len(decision.Drift) != 0 {
		return nil, fmt.Errorf("declared Incus envelope is not applied (%s); start incus-preseed.service", strings.Join(decision.Drift, "; "))
	}
	return decision.Missing, nil
}

func projectConfigMatches(actual, desired api.ConfigMap) bool {
	return adoption.ProjectConfigMatches(actual, desired)
}

func currentInstance(server incus.InstanceServer, name string) (*api.Instance, error) {
	instances, err := server.GetInstances(api.InstanceTypeAny)
	if err != nil {
		return nil, fmt.Errorf("inspect instance %s: %w", name, err)
	}
	for i := range instances {
		if instances[i].Name == name {
			return &instances[i], nil
		}
	}
	return nil, nil
}

func checkVMDescriptor(spec descriptor) error {
	if spec.VMState != nil {
		if spec.Backend != api.InstanceTypeVM || !validName.MatchString(spec.VMState.Volume) ||
			!validUUID.MatchString(spec.VMState.FilesystemUUID) {
			return errors.New("invalid VM state volume or filesystem UUID")
		}
	}
	if spec.Backend == api.InstanceTypeVM {
		if spec.VMState == nil {
			return errors.New("VM requires a state volume and filesystem UUID")
		}
		if spec.ProjectConfig["features.storage.volumes"] != "true" || spec.ProjectConfig["restricted.devices.disk"] != "managed" || spec.Config["raw.idmap"] != "" {
			return errors.New("VM requires project-local managed disks without host ID mappings")
		}
		for name, device := range spec.Devices {
			if name == "state" || (device["type"] == "disk" && (device["path"] != "/" || device["pool"] != spec.Pool || device["source"] != "")) {
				return errors.New("only the managed root disk may be supplied by the VM profile")
			}
		}
	}
	return nil
}

func (spec descriptor) localDevices() api.DevicesMap {
	if spec.VMState == nil {
		return nil
	}
	return api.DevicesMap{
		"state": {"type": "disk", "pool": spec.Pool, "source": spec.VMState.Volume, "readonly": "false"},
	}
}

func checkVolume(server incus.InstanceServer, spec descriptor, instance *api.Instance) error {
	if spec.VMState == nil {
		return nil
	}
	volume, _, err := server.GetStoragePoolVolume(spec.Pool, "custom", spec.VMState.Volume)
	if err != nil {
		return fmt.Errorf("inspect existing VM state volume: %w", err)
	}
	return checkStateVolume(spec, volume, instance != nil)
}

func checkStateVolume(spec descriptor, volume *api.StorageVolume, attached bool) error {
	if volume.Name != spec.VMState.Volume || volume.Type != "custom" || volume.ContentType != "block" || volume.Config["security.shared"] != "false" {
		return errors.New("VM state requires an explicitly nonshared custom block volume")
	}
	// No other instance (even stopped) or profile may hold a reference.
	owner := "/1.0/instances/" + spec.Instance
	if spec.Project != "default" {
		owner += "?project=" + spec.Project
	}
	if (!attached && len(volume.UsedBy) != 0) || (attached && (len(volume.UsedBy) != 1 || volume.UsedBy[0] != owner)) {
		return errors.New("VM state volume has unexpected references")
	}
	return nil
}

func checkInstance(spec descriptor, instance *api.Instance) error {
	if instance == nil {
		return nil
	}
	actual := make(api.ConfigMap)
	for key, value := range instance.ExpandedConfig {
		if strings.HasPrefix(key, "volatile.") || strings.HasPrefix(key, "image.") || key == "user.homelab.bundle" {
			continue
		}
		actual[key] = value
	}
	expected := spec.Devices
	if spec.Backend == api.InstanceTypeVM {
		local := spec.localDevices()
		if len(instance.Devices) != len(local) || (len(local) != 0 && !reflect.DeepEqual(instance.Devices, local)) {
			return errors.New("existing VM has incompatible instance-local disks; refusing mutation")
		}
		if len(local) != 0 {
			expected = maps.Clone(spec.Devices)
			maps.Copy(expected, local)
		}
	}
	if instance.Type != string(spec.Backend) || !reflect.DeepEqual(instance.Profiles, []string{spec.Profile}) || !reflect.DeepEqual(actual, spec.Config) || !reflect.DeepEqual(instance.ExpandedDevices, expected) {
		return errors.New("existing instance has incompatible effective configuration; refusing mutation")
	}
	return nil
}

func checkRequiredPaths(spec descriptor, secretsOnly bool) error {
	if len(spec.RequiredPaths) == 0 {
		return errors.New("Nix descriptor has no required host paths")
	}
	for _, entry := range spec.RequiredPaths {
		payload := spec.VMState != nil && entry.Path == spec.SecretPath && entry.Path != spec.IdentityPath
		if payload != secretsOnly {
			continue
		}
		if entry.UID == nil || entry.GID == nil || entry.Mode == nil {
			return errors.New("malformed required host path metadata")
		}
		mode, err := strconv.ParseUint(*entry.Mode, 8, 32)
		if err != nil || mode > 0o7777 {
			return errors.New("malformed required host path metadata")
		}
		if !filepath.IsAbs(entry.Path) {
			return fmt.Errorf("required host path is not an existing directory: %s", entry.Path)
		}
		info, err := os.Stat(entry.Path)
		if err != nil || !info.IsDir() {
			return fmt.Errorf("required host path is not an existing directory: %s", entry.Path)
		}
		st, ok := info.Sys().(*syscall.Stat_t)
		if !ok {
			return fmt.Errorf("cannot inspect required host path: %s", entry.Path)
		}
		if int64(st.Uid) != *entry.UID || int64(st.Gid) != *entry.GID {
			return fmt.Errorf("unexpected required path identity: %s; never repair by recursive chown", entry.Path)
		}
		if uint64(st.Mode&0o7777) != mode {
			return fmt.Errorf("unexpected required path mode: %s; never repair permissions", entry.Path)
		}
		if entry.FSType != "" {
			output, err := runNative(context.Background(), nativeCommandTime, "findmnt", "-n", "-o", "FSTYPE", "-M", entry.Path)
			if err != nil {
				return err
			}
			if strings.TrimSpace(output) != entry.FSType {
				return fmt.Errorf("required host path is not mounted as %s: %s", entry.FSType, entry.Path)
			}
		}
		if entry.ReadOnly != nil {
			output, err := runNative(context.Background(), nativeCommandTime, "findmnt", "-n", "-o", "VFS-OPTIONS", "-M", entry.Path)
			if err != nil {
				return err
			}
			readOnly := false
			for _, option := range strings.Split(strings.TrimSpace(output), ",") {
				if option == "ro" {
					readOnly = true
					break
				}
			}
			if readOnly != *entry.ReadOnly {
				state := "writable"
				if *entry.ReadOnly {
					state = "read-only"
				}
				return fmt.Errorf("required host path is not mounted %s: %s", state, entry.Path)
			}
		}
	}
	return nil
}

func checkStagedFile(path string, rootID int64, mode uint32) error {
	info, err := os.Lstat(path)
	if err != nil {
		return fmt.Errorf("inspect staged file %s: %w", path, err)
	}
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok || !info.Mode().IsRegular() || st.Mode&0o7777 != mode ||
		int64(st.Uid) != rootID || int64(st.Gid) != rootID {
		return fmt.Errorf("unexpected staged file identity or mode: %s", path)
	}
	return nil
}

func checkRuntimeSecrets(spec descriptor, requireCurrent bool) error {
	if spec.VMState != nil {
		if err := checkRequiredPaths(spec, true); err != nil {
			return err
		}
	}
	root := spec.Devices["secrets"]["source"]
	if spec.Backend == api.InstanceTypeVM {
		root = spec.SecretPath
	}
	if !filepath.IsAbs(root) {
		return errors.New("runtime Secret source is not an absolute path")
	}
	for _, member := range []string{"runtime-secrets.commit", "runtime-secrets.yaml", "runtime-secrets.names"} {
		if err := checkStagedFile(filepath.Join(root, member), spec.IDMapBase, 0o400); err != nil {
			return err
		}
	}
	_, inventory, err := bootstrap.ReadRuntimeSecretGeneration(root)
	if err != nil {
		return err
	}
	if requireCurrent {
		return bootstrap.VerifyRuntimeSecretDeclaration(spec.RuntimeSecrets, inventory)
	}
	return nil
}

func checkIdentity(spec descriptor) error {
	if strings.TrimSpace(spec.PublicKey) == "" {
		return errors.New("guest public identity is not provisioned in the host declaration")
	}
	privatePath := filepath.Join(spec.IdentityPath, "ssh_host_ed25519_key")
	publicPath := privatePath + ".pub"
	if err := checkStagedFile(privatePath, spec.IDMapBase, 0o400); err != nil {
		return err
	}
	if err := checkStagedFile(publicPath, spec.IDMapBase, 0o444); err != nil {
		return err
	}
	staged, err := os.ReadFile(publicPath)
	if err != nil {
		return fmt.Errorf("read staged guest public key: %w", err)
	}
	public, err := runNative(context.Background(), nativeCommandTime, "ssh-keygen", "-y", "-f", privatePath)
	if err != nil {
		return err
	}
	actualFields := strings.Fields(public)
	expectedFields := strings.Fields(spec.PublicKey)
	stagedFields := bytes.Fields(staged)
	if len(actualFields) < 2 || len(expectedFields) < 2 || len(stagedFields) < 2 ||
		actualFields[0] != expectedFields[0] || actualFields[1] != expectedFields[1] ||
		!bytes.Equal(stagedFields[0], []byte(expectedFields[0])) ||
		!bytes.Equal(stagedFields[1], []byte(expectedFields[1])) {
		return errors.New("staged guest key pair does not match the declared public identity")
	}
	return nil
}

func checkExistingCreate(instance *api.Instance, selected string) error {
	oldReference := instance.Config["user.homelab.bundle"]
	if oldReference == "" {
		return errors.New("existing instance has unknown image provenance; use replace")
	}
	if selected != oldReference {
		return errors.New("creation cannot update an existing instance; use replace")
	}
	if instance.Status == "Running" {
		return nil
	}
	if !pendingFirstStart(instance) {
		return fmt.Errorf("existing instance is %s; create will not start a previously used guest", instance.Status)
	}
	rootfsName, err := imageRootfs(api.InstanceType(instance.Type))
	if err != nil {
		return err
	}
	fingerprint, err := imageFingerprint(selected, rootfsName)
	if err != nil {
		return err
	}
	if instance.Config["volatile.base_image"] != fingerprint {
		return errors.New("initialized instance has a different base image; refusing first start")
	}
	return nil
}

func pendingFirstStart(instance *api.Instance) bool {
	// Incus initializes last_use_date to the Unix epoch, not Go's zero time.
	if instance.Status != "Stopped" || !instance.LastUsedAt.Equal(time.Unix(0, 0)) {
		return false
	}
	switch api.InstanceType(instance.Type) {
	case api.InstanceTypeContainer:
		_, local := instance.Config["volatile.idmap.current"]
		_, expanded := instance.ExpandedConfig["volatile.idmap.current"]
		return !local && !expanded
	case api.InstanceTypeVM:
		// Incus 7.4 QEMU clears the image's create trigger and persists the
		// vsock ID before boot, but records last use only after boot.
		id := instance.Config["volatile.uuid"]
		if instance.Stateful || !validUUID.MatchString(id) {
			return false
		}
		for _, config := range []api.ConfigMap{instance.Config, instance.ExpandedConfig} {
			_, started := config["volatile.vsock_id"]
			if started || config["volatile.apply_template"] != "create" ||
				config["volatile.uuid"] != id || config["volatile.uuid.generation"] != id {
				return false
			}
		}
		return true
	default:
		return false
	}
}

func checkInstanceIDMap(instance *api.Instance, required string, expectedUID, expectedGID []idRange) error {
	for _, key := range []string{"volatile.idmap.current", "volatile.idmap.next"} {
		raw, local := instance.Config[key]
		expanded, present := instance.ExpandedConfig[key]
		if !local && !present && key != required {
			continue
		}
		if local && present && raw != expanded {
			return fmt.Errorf("conflicting %s; refusing mutation", key)
		}
		if !local {
			// Incus reads next from local config, not the profile, at start.
			if key == "volatile.idmap.next" {
				return fmt.Errorf("missing local %s; refusing mutation", key)
			}
			raw = expanded
		}
		uid, gid, err := parseEffectiveIDMap(raw)
		if err != nil {
			return fmt.Errorf("instance has no valid effective ID map; refusing mutation (%s): %w", key, err)
		}
		if !reflect.DeepEqual(uid, expectedUID) || !reflect.DeepEqual(gid, expectedGID) {
			return fmt.Errorf("instance has incompatible effective ID map; refusing mutation (%s)", key)
		}
	}
	return nil
}

func checkIsolatedRange(allocations []subordinateAllocation, spec descriptor, desired []idRange) error {
	// Incus reserves the first 65536 IDs of its first POSIX-sized range.
	const reserved = 65536
	found := false
	for _, allocation := range allocations {
		if allocation.owner != "root" {
			candidate := idRange{hostid: allocation.base, rangeN: allocation.count}
			if overlapsAnyHostRange(candidate, desired) ||
				(allocation.base < spec.IDMapBase+spec.IDMapSize && allocation.base+allocation.count > spec.IDMapBase-reserved) {
				return errors.New("declared ID map overlaps another owner")
			}
			continue
		}
		if !found && allocation.count >= reserved {
			if allocation.base != spec.IDMapBase-reserved || allocation.count-reserved < spec.IDMapSize {
				return errors.New("first root subordinate range cannot allocate the declared isolated ID map")
			}
			found = true
		}
	}
	if !found {
		return errors.New("no POSIX-sized root subordinate range")
	}
	return nil
}

func checkIDMap(server incus.InstanceServer, spec descriptor, instance *api.Instance, creating bool) error {
	if spec.Backend == api.InstanceTypeVM {
		// checkVMDescriptor disallows host filesystem devices and ID maps.
		return nil
	}
	if spec.IDMapBase <= 0 || spec.IDMapSize <= 0 || spec.IDMapBase > int64(^uint64(0)>>1)-spec.IDMapSize {
		return errors.New("Nix descriptor has an invalid ID map")
	}
	expectedUID, expectedGID := desiredIDMap(spec, "uid"), desiredIDMap(spec, "gid")
	if len(expectedUID) == 0 || len(expectedGID) == 0 {
		return errors.New("Nix descriptor carries no expected ID map")
	}
	if instance != nil {
		required := "volatile.idmap.current"
		if creating && pendingFirstStart(instance) {
			required = "volatile.idmap.next"
		}
		if err := checkInstanceIDMap(instance, required, expectedUID, expectedGID); err != nil {
			return err
		}
	}

	desiredByPath := map[string][]idRange{
		"/etc/subuid": expectedUID,
		"/etc/subgid": expectedGID,
	}
	for allocationPath, desired := range desiredByPath {
		allocations, err := readSubordinateAllocations(allocationPath)
		if err != nil {
			return err
		}
		for _, row := range desired {
			covered := false
			for _, allocation := range allocations {
				if allocation.owner == "root" && allocationCovers(allocation, row) {
					covered = true
					break
				}
			}
			if !covered {
				return fmt.Errorf("root lacks subordinate coverage for host IDs %d-%d in %s", row.hostid, row.hostid+row.rangeN-1, allocationPath)
			}
		}
		if err := checkIsolatedRange(allocations, spec, desired); err != nil {
			return fmt.Errorf("%s: %w", allocationPath, err)
		}
	}

	allInstances, err := server.GetInstancesAllProjects(api.InstanceTypeAny)
	if err != nil {
		return fmt.Errorf("inspect all Incus instances for ID-map collisions: %w", err)
	}
	for _, other := range allInstances {
		if other.Project == spec.Project && other.Name == spec.Instance {
			continue
		}
		raw, comparable, err := collisionIDMap(other)
		if err != nil {
			return fmt.Errorf("inspect effective ID map for %s/%s: %w", other.Project, other.Name, err)
		}
		if !comparable {
			continue
		}
		var otherUID, otherGID []idRange
		if other.Type == string(api.InstanceTypeVM) {
			otherUID, otherGID, err = parseRawIDMap(raw)
		} else {
			otherUID, otherGID, err = parseEffectiveIDMap(raw)
		}
		if err != nil {
			return fmt.Errorf("inspect effective ID map for %s/%s: %w", other.Project, other.Name, err)
		}
		for _, row := range otherUID {
			if overlapsAnyHostRange(row, expectedUID) {
				return fmt.Errorf("UID map overlaps %s/%s", other.Project, other.Name)
			}
		}
		for _, row := range otherGID {
			if overlapsAnyHostRange(row, expectedGID) {
				return fmt.Errorf("GID map overlaps %s/%s", other.Project, other.Name)
			}
		}
	}
	return nil
}

func collisionIDMap(instance api.Instance) (string, bool, error) {
	if instance.Type == string(api.InstanceTypeVM) {
		raw := instance.ExpandedConfig["raw.idmap"]
		if raw == "" {
			raw = instance.Config["raw.idmap"]
		}
		return raw, raw != "", nil
	}
	if instance.Config["security.privileged"] == "true" || instance.ExpandedConfig["security.privileged"] == "true" {
		return "", false, nil
	}
	for _, key := range []string{"volatile.idmap.current", "volatile.idmap.next"} {
		if raw := instance.Config[key]; raw != "" {
			return raw, true, nil
		}
		if raw := instance.ExpandedConfig[key]; raw != "" {
			return raw, true, nil
		}
	}
	if instance.Status == "Stopped" {
		return "", false, nil
	}
	return "", false, errors.New("missing ID map on active unprivileged instance")
}

func allocationCovers(allocation subordinateAllocation, row idRange) bool {
	return allocation.base <= row.hostid && allocation.base+allocation.count >= row.hostid+row.rangeN
}

func overlapsAnyHostRange(candidate idRange, desired []idRange) bool {
	for _, row := range desired {
		if candidate.hostid < row.hostid+row.rangeN && row.hostid < candidate.hostid+candidate.rangeN {
			return true
		}
	}
	return false
}

// parseRawIDMap reads Incus host-range/guest-range rows for VM filesystem maps.
// The upstream idmap package adds cgo/libacl; keep collision parsing data-only.
func parseRawIDMap(raw string) ([]idRange, []idRange, error) {
	span := func(value string) (int64, int64, error) {
		first, last, ranged := strings.Cut(value, "-")
		start, err := strconv.ParseUint(first, 10, 32)
		if err != nil {
			return 0, 0, err
		}
		end := start
		if ranged {
			end, err = strconv.ParseUint(last, 10, 32)
			if err != nil || end < start {
				return 0, 0, errors.New("invalid ID range")
			}
		}
		return int64(start), int64(end - start + 1), nil
	}
	var uid, gid []idRange
	for _, line := range strings.Split(raw, "\n") {
		fields := strings.Fields(line)
		if len(fields) == 0 {
			continue
		}
		if len(fields) != 3 || (fields[0] != "uid" && fields[0] != "gid" && fields[0] != "both") {
			return nil, nil, errors.New("invalid raw.idmap row")
		}
		host, count, err := span(fields[1])
		if err != nil {
			return nil, nil, err
		}
		guest, guestCount, err := span(fields[2])
		if err != nil || count != guestCount {
			return nil, nil, errors.New("invalid raw.idmap guest range")
		}
		row := idRange{nsid: guest, hostid: host, rangeN: count}
		if fields[0] != "gid" {
			uid = append(uid, row)
		}
		if fields[0] != "uid" {
			gid = append(gid, row)
		}
	}
	if len(uid) == 0 && len(gid) == 0 {
		return nil, nil, errors.New("raw.idmap has no UID or GID rows")
	}
	sort.Slice(uid, func(i, j int) bool { return lessIDRange(uid[i], uid[j]) })
	sort.Slice(gid, func(i, j int) bool { return lessIDRange(gid[i], gid[j]) })
	return uid, gid, nil
}

func parseEffectiveIDMap(raw string) ([]idRange, []idRange, error) {
	rows, err := parseAllIDMapRows(raw)
	if err != nil {
		return nil, nil, err
	}
	var uidRanges, gidRanges []idRange
	var encoded []map[string]json.RawMessage
	if err := json.Unmarshal([]byte(raw), &encoded); err != nil {
		return nil, nil, err
	}
	for index, entry := range encoded {
		isUID, err := rawBool(entry["Isuid"])
		if err != nil {
			return nil, nil, fmt.Errorf("row %d Isuid: %w", index, err)
		}
		isGID, err := rawBool(entry["Isgid"])
		if err != nil {
			return nil, nil, fmt.Errorf("row %d Isgid: %w", index, err)
		}
		row := rows[index]
		if isUID {
			uidRanges = append(uidRanges, row)
		}
		if isGID {
			gidRanges = append(gidRanges, row)
		}
	}
	if len(uidRanges) == 0 || len(gidRanges) == 0 {
		return nil, nil, errors.New("ID map has no UID or GID rows")
	}
	sort.Slice(uidRanges, func(i, j int) bool { return lessIDRange(uidRanges[i], uidRanges[j]) })
	sort.Slice(gidRanges, func(i, j int) bool { return lessIDRange(gidRanges[i], gidRanges[j]) })
	return uidRanges, gidRanges, nil
}

func parseAllIDMapRows(raw string) ([]idRange, error) {
	var encoded []map[string]json.RawMessage
	if err := json.Unmarshal([]byte(raw), &encoded); err != nil {
		return nil, err
	}
	rows := make([]idRange, 0, len(encoded))
	maxInt64 := int64(^uint64(0) >> 1)
	for index, entry := range encoded {
		isUID, err := rawBool(entry["Isuid"])
		if err != nil {
			return nil, fmt.Errorf("row %d Isuid: %w", index, err)
		}
		isGID, err := rawBool(entry["Isgid"])
		if err != nil {
			return nil, fmt.Errorf("row %d Isgid: %w", index, err)
		}
		if !isUID && !isGID {
			return nil, fmt.Errorf("row %d maps neither UID nor GID", index)
		}
		nsid, err := rawInt(entry["Nsid"])
		if err != nil {
			return nil, fmt.Errorf("row %d Nsid: %w", index, err)
		}
		hostid, err := rawInt(entry["Hostid"])
		if err != nil {
			return nil, fmt.Errorf("row %d Hostid: %w", index, err)
		}
		rangeN, err := rawInt(entry["Maprange"])
		if err != nil {
			return nil, fmt.Errorf("row %d Maprange: %w", index, err)
		}
		if nsid < 0 || hostid < 0 || rangeN <= 0 || nsid > maxInt64-rangeN || hostid > maxInt64-rangeN {
			return nil, fmt.Errorf("row %d has invalid ID range", index)
		}
		rows = append(rows, idRange{nsid: nsid, hostid: hostid, rangeN: rangeN})
	}
	return rows, nil
}

func desiredIDMap(spec descriptor, kind string) []idRange {
	rows := spec.IDMap[kind]
	result := make([]idRange, 0, len(rows))
	for _, row := range rows {
		result = append(result, idRange{nsid: row.NSID, hostid: row.HostID, rangeN: row.Range})
	}
	sort.Slice(result, func(i, j int) bool { return lessIDRange(result[i], result[j]) })
	return result
}

func lessIDRange(left, right idRange) bool {
	if left.nsid != right.nsid {
		return left.nsid < right.nsid
	}
	if left.hostid != right.hostid {
		return left.hostid < right.hostid
	}
	return left.rangeN < right.rangeN
}

func rawBool(raw json.RawMessage) (bool, error) {
	if len(raw) == 0 || bytes.Equal(bytes.TrimSpace(raw), []byte("null")) {
		return false, errors.New("missing boolean")
	}
	var value bool
	if err := json.Unmarshal(raw, &value); err != nil {
		return false, err
	}
	return value, nil
}

func rawInt(raw json.RawMessage) (int64, error) {
	if len(raw) == 0 || bytes.Equal(bytes.TrimSpace(raw), []byte("null")) {
		return 0, errors.New("missing integer")
	}
	var value int64
	if err := json.Unmarshal(raw, &value); err != nil {
		return 0, err
	}
	return value, nil
}

func readSubordinateAllocations(path string) ([]subordinateAllocation, error) {
	content, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", path, err)
	}
	var allocations []subordinateAllocation
	for lineNumber, line := range strings.Split(string(content), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		fields := strings.Split(line, ":")
		if len(fields) != 3 {
			return nil, fmt.Errorf("malformed subordinate allocation at %s:%d", path, lineNumber+1)
		}
		base, err := strconv.ParseInt(fields[1], 10, 64)
		if err != nil || base < 0 {
			return nil, fmt.Errorf("malformed subordinate allocation at %s:%d", path, lineNumber+1)
		}
		count, err := strconv.ParseInt(fields[2], 10, 64)
		if err != nil || count < 0 || base > int64(^uint64(0)>>1)-count {
			return nil, fmt.Errorf("malformed subordinate allocation at %s:%d", path, lineNumber+1)
		}
		allocations = append(allocations, subordinateAllocation{owner: fields[0], base: base, count: count})
	}
	return allocations, nil
}

func openLifecycleLock(path string, inheritedFD *int) (*os.File, error) {
	if inheritedFD == nil {
		file, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY, 0o600)
		if err != nil {
			return nil, fmt.Errorf("open lifecycle lock: %w", err)
		}
		if err := file.Chmod(0o600); err != nil {
			file.Close()
			return nil, fmt.Errorf("secure lifecycle lock: %w", err)
		}
		return file, nil
	}
	var inherited syscall.Stat_t
	if err := syscall.Fstat(*inheritedFD, &inherited); err != nil {
		return nil, fmt.Errorf("invalid inherited lifecycle lock: %w", err)
	}
	expectedInfo, err := os.Stat(path)
	if err != nil {
		return nil, fmt.Errorf("invalid inherited lifecycle lock: %w", err)
	}
	expected, ok := expectedInfo.Sys().(*syscall.Stat_t)
	if !ok || inherited.Dev != expected.Dev || inherited.Ino != expected.Ino {
		return nil, errors.New("inherited descriptor is not the selected lifecycle lock")
	}
	dup, err := syscall.Dup(*inheritedFD)
	if err != nil {
		return nil, fmt.Errorf("invalid inherited lifecycle lock: %w", err)
	}
	file := os.NewFile(uintptr(dup), path)
	if err := file.Chmod(0o600); err != nil {
		file.Close()
		return nil, fmt.Errorf("secure inherited lifecycle lock: %w", err)
	}
	return file, nil
}

func validateBundle(path string, backend api.InstanceType) (string, error) {
	absolute, err := filepath.Abs(path)
	if err != nil {
		return "", fmt.Errorf("cannot resolve bundle: %w", err)
	}
	resolved, err := filepath.EvalSymlinks(absolute)
	if err != nil {
		return "", fmt.Errorf("cannot resolve bundle: %w", err)
	}
	info, err := os.Stat(resolved)
	if err != nil {
		return "", fmt.Errorf("cannot stat bundle: %w", err)
	}
	if !info.IsDir() {
		return "", errors.New("bundle must be an immutable Nix store output")
	}
	relative, err := filepath.Rel("/nix/store", resolved)
	if err != nil || relative == "." || relative == ".." || strings.HasPrefix(relative, ".."+string(os.PathSeparator)) {
		return "", errors.New("bundle must be an immutable Nix store output")
	}
	rootfs, err := imageRootfs(backend)
	if err != nil {
		return "", err
	}
	if err := checkBundleBackend(resolved, backend); err != nil {
		return "", err
	}
	for _, member := range []string{"metadata.tar.xz", rootfs, "system"} {
		if _, err := os.Stat(filepath.Join(resolved, member)); err != nil {
			return "", fmt.Errorf("incomplete bundle: %s", member)
		}
	}
	return resolved, nil
}

func imageRootfs(backend api.InstanceType) (string, error) {
	switch backend {
	case api.InstanceTypeContainer:
		return "rootfs.tar.xz", nil
	case api.InstanceTypeVM:
		return "rootfs.qcow2", nil
	default:
		return "", fmt.Errorf("unsupported compute backend %q", backend)
	}
}

func checkBundleBackend(bundle string, backend api.InstanceType) error {
	content, err := os.ReadFile(filepath.Join(bundle, "backend"))
	if err != nil {
		return fmt.Errorf("read bundle backend: %w", err)
	}
	if strings.TrimSpace(string(content)) != string(backend) {
		return errors.New("bundle backend does not match the declared instance type; refusing mutation")
	}
	return nil
}

func checkBundleState(bundle string, expected *vmState) error {
	content, err := os.ReadFile(filepath.Join(bundle, "vm-state.json"))
	if err != nil {
		return fmt.Errorf("read VM bundle state: %w", err)
	}
	var actual *vmState
	if err := json.Unmarshal(content, &actual); err != nil || !reflect.DeepEqual(actual, expected) {
		return errors.New("VM bundle does not match declared state volume and UUID; refusing mutation")
	}
	return nil
}

func retainBundle(spec descriptor, bundle string) error {
	roots := "/nix/var/nix/gcroots/homelab-compute"
	if err := os.MkdirAll(roots, 0o700); err != nil {
		return fmt.Errorf("create bundle GC-root directory: %w", err)
	}
	digest := sha256.Sum256([]byte(bundle))
	root := filepath.Join(roots, spec.Project+"-"+spec.Instance+"-"+hex.EncodeToString(digest[:]))
	_, err := runNative(context.Background(), 180*time.Second, "nix-store", "--add-root", root, "--realise", bundle)
	return err
}

func imageFingerprint(bundle, rootfsName string) (string, error) {
	digest := sha256.New()
	for _, member := range []string{"metadata.tar.xz", rootfsName} {
		file, err := os.Open(filepath.Join(bundle, member))
		if err != nil {
			return "", fmt.Errorf("open image member %s: %w", member, err)
		}
		_, copyErr := io.CopyBuffer(digest, file, make([]byte, 1024*1024))
		closeErr := file.Close()
		if copyErr != nil {
			return "", fmt.Errorf("hash image member %s: %w", member, copyErr)
		}
		if closeErr != nil {
			return "", fmt.Errorf("close image member %s: %w", member, closeErr)
		}
	}
	return hex.EncodeToString(digest.Sum(nil)), nil
}

func importImage(server incus.InstanceServer, bundle string, backend api.InstanceType) (string, error) {
	rootfsName, err := imageRootfs(backend)
	if err != nil {
		return "", err
	}
	fingerprint, err := imageFingerprint(bundle, rootfsName)
	if err != nil {
		return "", err
	}
	images, err := server.GetImages()
	if err != nil {
		return "", fmt.Errorf("inspect Incus images: %w", err)
	}
	for _, image := range images {
		if image.Fingerprint == fingerprint {
			if image.Type != string(backend) {
				return "", errors.New("existing image has an incompatible instance type")
			}
			return fingerprint, nil
		}
	}

	metadata, err := os.Open(filepath.Join(bundle, "metadata.tar.xz"))
	if err != nil {
		return "", fmt.Errorf("open image metadata: %w", err)
	}
	defer metadata.Close()
	rootfs, err := os.Open(filepath.Join(bundle, rootfsName))
	if err != nil {
		return "", fmt.Errorf("open image rootfs: %w", err)
	}
	defer rootfs.Close()
	op, err := server.CreateImage(api.ImagesPost{Filename: "metadata.tar.xz"}, &incus.ImageCreateArgs{
		MetaFile:   metadata,
		MetaName:   "metadata.tar.xz",
		RootfsFile: rootfs,
		RootfsName: rootfsName,
		Type:       string(backend),
	})
	if err != nil {
		return "", fmt.Errorf("import image: %w", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), imageTimeout)
	defer cancel()
	if _, err := incusops.Wait(ctx, server, op); err != nil {
		return "", fmt.Errorf("import image: %w", err)
	}
	return fingerprint, nil
}

func lifecycle(projectServer incus.InstanceServer, spec descriptor, instance *api.Instance, bundle, fingerprint string) error {
	if instance != nil {
		if err := stopIfRunning(projectServer, spec.Instance); err != nil {
			return err
		}
		current, err := currentInstance(projectServer, spec.Instance)
		if err != nil {
			return err
		}
		if spec.Backend == api.InstanceTypeVM {
			if current == nil || current.Status != "Stopped" {
				return errors.New("expected a stopped VM before replacement")
			}
			if err := checkInstance(spec, current); err != nil {
				return err
			}
			if err := checkVolume(projectServer, spec, current); err != nil {
				return err
			}
		}
		if current != nil && current.Status == "Running" {
			return errors.New("instance is still running; refusing deletion")
		}
		op, err := projectServer.DeleteInstance(spec.Instance)
		if err != nil {
			return fmt.Errorf("delete instance: %w", err)
		}
		if err := waitOperation(projectServer, op, operationTimeout, "delete instance"); err != nil {
			return err
		}
	}

	op, err := projectServer.CreateInstance(api.InstancesPost{
		InstancePut: api.InstancePut{
			Config:   api.ConfigMap{"user.homelab.bundle": bundle},
			Profiles: []string{spec.Profile},
			Devices:  spec.localDevices(),
		},
		Name: spec.Instance,
		Source: api.InstanceSource{
			Type:        "image",
			Fingerprint: fingerprint,
		},
		Type:  spec.Backend,
		Start: false,
	})
	if err != nil {
		return fmt.Errorf("initialize instance: %w", err)
	}
	if err := waitOperation(projectServer, op, imageTimeout, "initialize instance"); err != nil {
		return err
	}

	created, _, err := projectServer.GetInstance(spec.Instance)
	if err != nil {
		return fmt.Errorf("inspect initialized instance: %w; retry create with the same bundle", err)
	}
	if spec.Backend == api.InstanceTypeVM {
		if err := checkInstance(spec, created); err != nil {
			return err
		}
		if err := checkVolume(projectServer, spec, created); err != nil {
			return err
		}
	} else if err := checkInstanceIDMap(created, "volatile.idmap.next", desiredIDMap(spec, "uid"), desiredIDMap(spec, "gid")); err != nil {
		return err
	}
	return startInstance(projectServer, spec)
}

func startInstance(projectServer incus.InstanceServer, spec descriptor) error {
	op, err := projectServer.UpdateInstanceState(spec.Instance, api.InstanceStatePut{Action: "start"}, "")
	if err != nil {
		return fmt.Errorf("start instance: %w", err)
	}
	if err := waitOperation(projectServer, op, operationTimeout, "start instance"); err != nil {
		return err
	}
	if err := waitReady(projectServer, spec); err != nil {
		return err
	}

	fmt.Printf("%s/%s: guest management and K3s are ready.\n", spec.Project, spec.Instance)
	return nil
}

func stopIfRunning(server incus.InstanceServer, name string) error {
	instance, err := currentInstance(server, name)
	if err != nil {
		return err
	}
	if instance == nil || instance.Status != "Running" {
		return nil
	}
	op, err := server.UpdateInstanceState(name, api.InstanceStatePut{Action: "stop", Timeout: 120}, "")
	if err != nil {
		return fmt.Errorf("stop instance: %w", err)
	}
	if err := waitOperation(server, op, operationTimeout, "stop instance"); err != nil {
		return err
	}
	instance, err = currentInstance(server, name)
	if err != nil {
		return err
	}
	if instance != nil && instance.Status == "Running" {
		return errors.New("instance remained running after graceful stop; refusing deletion")
	}
	return nil
}

func waitOperation(server incus.InstanceServer, op incus.Operation, timeout time.Duration, action string) error {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	if _, err := incusops.Wait(ctx, server, op); err != nil {
		return fmt.Errorf("%s: %w", action, err)
	}
	return nil
}

func waitReady(server incus.InstanceServer, spec descriptor) error {
	name := spec.Instance
	deliverIdentity := spec.Backend == api.InstanceTypeVM
	deadline := time.Now().Add(readinessBudget)
	layer := "guest management"
	var lastErr error
	for time.Now().Before(deadline) {
		if deliverIdentity {
			layer = "Incus agent"
			ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
			err := incusops.Exec(ctx, server, name, []string{"true"}, strings.NewReader(""), io.Discard, io.Discard)
			cancel()
			if err != nil {
				lastErr = err
				sleepReadiness(deadline)
				continue
			}
			ctx, cancel = context.WithDeadline(context.Background(), deadline)
			err = bootstrap.DeliverVMIdentity(ctx, server, name, spec.IdentityPath)
			cancel()
			if err != nil {
				return fmt.Errorf("deliver VM SSH identity: %w", err)
			}
			deliverIdentity = false
		}
		layer = "guest management and K3s service"
		var managementOutput, managementError bytes.Buffer
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		err := incusops.Exec(ctx, server, name, []string{"systemctl", "is-active", "sshd", "k3s"}, strings.NewReader(""), &managementOutput, &managementError)
		cancel()
		if err != nil {
			lastErr = err
			sleepReadiness(deadline)
			continue
		}

		// systemctl is-active succeeds if *any* requested unit is active.
		if spec.Backend == api.InstanceTypeVM && strings.TrimSpace(managementOutput.String()) != "active\nactive" {
			lastErr = errors.New("expected both sshd and k3s to be active")
			sleepReadiness(deadline)
			continue
		}

		layer = "Kubernetes node readiness"
		var nodeOutput, nodeError bytes.Buffer
		ctx, cancel = context.WithTimeout(context.Background(), 20*time.Second)
		err = incusops.Exec(ctx, server, name, []string{"k3s", "kubectl", "--request-timeout=15s", "get", "nodes", "-o", "json"}, strings.NewReader(""), &nodeOutput, &nodeError)
		cancel()
		if err != nil {
			lastErr = err
			sleepReadiness(deadline)
			continue
		}
		ready, err := nodesReady(nodeOutput.Bytes())
		if err != nil {
			lastErr = err
			sleepReadiness(deadline)
			continue
		}
		if ready {
			return nil
		}
		lastErr = errors.New("Kubernetes node list has no all-Ready nodes")
		sleepReadiness(deadline)
	}
	if lastErr == nil {
		lastErr = errors.New("readiness probes did not complete")
	}
	return fmt.Errorf("readiness failed at %s: %w", layer, lastErr)
}

func sleepReadiness(deadline time.Time) {
	remaining := time.Until(deadline)
	if remaining <= 0 {
		return
	}
	if remaining > 2*time.Second {
		remaining = 2 * time.Second
	}
	time.Sleep(remaining)
}

func nodesReady(content []byte) (bool, error) {
	var response struct {
		Items []struct {
			Status struct {
				Conditions []struct {
					Type   string `json:"type"`
					Status string `json:"status"`
				} `json:"conditions"`
			} `json:"status"`
		} `json:"items"`
	}
	if err := json.Unmarshal(content, &response); err != nil {
		return false, fmt.Errorf("decode Kubernetes node list: %w", err)
	}
	if len(response.Items) == 0 {
		return false, nil
	}
	for _, item := range response.Items {
		found := false
		for _, condition := range item.Status.Conditions {
			if condition.Type == "Ready" && condition.Status == "True" {
				found = true
				break
			}
		}
		if !found {
			return false, nil
		}
	}
	return true, nil
}

func runNative(parent context.Context, timeout time.Duration, name string, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(parent, timeout)
	defer cancel()
	command := exec.CommandContext(ctx, name, args...)
	var stdout, stderr bytes.Buffer
	command.Stdout = &stdout
	command.Stderr = &stderr
	if err := command.Run(); err != nil {
		detail := strings.TrimSpace(stderr.String())
		if detail != "" {
			return "", fmt.Errorf("%s failed: %w: %s", name, err, detail)
		}
		return "", fmt.Errorf("%s failed: %w", name, err)
	}
	return strings.TrimSpace(stdout.String()), nil
}
