//go:build linux

package main

import (
	"maps"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"

	"github.com/lxc/incus/v7/shared/api"
)

func TestEffectiveIDMap(t *testing.T) {
	uid, gid, err := parseEffectiveIDMap(`[{"Isuid":true,"Isgid":true,"Nsid":0,"Hostid":1000000,"Maprange":65536}]`)
	if err != nil || len(uid) != 1 || len(gid) != 1 || uid[0] != (idRange{nsid: 0, hostid: 1000000, rangeN: 65536}) || gid[0] != uid[0] {
		t.Fatalf("valid combined UID/GID allocation: uid=%v gid=%v err=%v", uid, gid, err)
	}
	for name, raw := range map[string]string{
		"null identity":           `[{"Isuid":true,"Isgid":true,"Nsid":null,"Hostid":1000000,"Maprange":65536}]`,
		"null type":               `[{"Isuid":null,"Isgid":true,"Nsid":0,"Hostid":1000000,"Maprange":65536},{"Isuid":true,"Isgid":false,"Nsid":0,"Hostid":1000000,"Maprange":65536}]`,
		"overflowing host range":  `[{"Isuid":true,"Isgid":true,"Nsid":0,"Hostid":9223372036854775807,"Maprange":2}]`,
		"overflowing guest range": `[{"Isuid":true,"Isgid":true,"Nsid":9223372036854775807,"Hostid":1000000,"Maprange":2}]`,
		"missing GID allocation":  `[{"Isuid":true,"Isgid":false,"Nsid":0,"Hostid":1000000,"Maprange":65536}]`,
	} {
		t.Run(name, func(t *testing.T) {
			if _, _, err := parseEffectiveIDMap(raw); err == nil {
				t.Fatal("invalid effective mapping must refuse lifecycle mutation")
			}
		})
	}
}

func TestInstanceIDMap(t *testing.T) {
	const current, next = "volatile.idmap.current", "volatile.idmap.next"
	const exact = `[
		{"Isuid":true,"Isgid":false,"Nsid":0,"Hostid":1000000,"Maprange":65536},
		{"Isuid":false,"Isgid":true,"Nsid":505,"Hostid":505,"Maprange":1},
		{"Isuid":false,"Isgid":true,"Nsid":0,"Hostid":1000000,"Maprange":505},
		{"Isuid":false,"Isgid":true,"Nsid":506,"Hostid":1000506,"Maprange":65030}]`
	const contiguous = `[{"Isuid":true,"Isgid":true,"Nsid":0,"Hostid":1000000,"Maprange":65536}]`
	uid := []idRange{{0, 1000000, 65536}}
	gid := []idRange{{0, 1000000, 505}, {505, 505, 1}, {506, 1000506, 65030}}
	for _, tc := range []struct {
		name, required  string
		local, expanded api.ConfigMap
		valid           bool
	}{
		{"initialized", next, api.ConfigMap{next: exact}, api.ConfigMap{next: exact}, true},
		{"current cannot substitute", next, api.ConfigMap{current: exact}, nil, false},
		{"expanded only", next, nil, api.ConfigMap{next: exact}, false},
		{"malformed", next, api.ConfigMap{next: "{"}, nil, false},
		{"missing capability", next, api.ConfigMap{next: contiguous}, nil, false},
		{"conflicting next", next, api.ConfigMap{next: exact}, api.ConfigMap{next: contiguous}, false},
		{"conflicting current", next, api.ConfigMap{next: exact, current: contiguous}, nil, false},
		{"existing", current, nil, api.ConfigMap{current: exact}, true},
		{"next cannot substitute", current, api.ConfigMap{next: exact}, nil, false},
		{"pending drift", current, api.ConfigMap{current: exact, next: contiguous}, nil, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			instance := &api.Instance{InstancePut: api.InstancePut{Config: tc.local}, ExpandedConfig: tc.expanded}
			if err := checkInstanceIDMap(instance, tc.required, uid, gid); (err == nil) != tc.valid {
				t.Fatalf("valid=%v err=%v", tc.valid, err)
			}
		})
	}
}

func TestPendingFirstStart(t *testing.T) {
	epoch := time.Unix(0, 0)
	const container = string(api.InstanceTypeContainer)
	if !pendingFirstStart(&api.Instance{Type: container, Status: "Stopped", LastUsedAt: epoch}) {
		t.Fatal("initialized instance cannot resume")
	}
	for _, instance := range []api.Instance{
		{Type: string(api.InstanceTypeVM), Status: "Stopped", LastUsedAt: epoch},
		{Type: container, Status: "Running", LastUsedAt: epoch},
		{Type: container, Status: "Stopped", LastUsedAt: time.Unix(1, 0)},
		{Type: container, Status: "Stopped"},
		{Type: container, Status: "Stopped", LastUsedAt: epoch, InstancePut: api.InstancePut{Config: api.ConfigMap{"volatile.idmap.current": ""}}},
		{Type: container, Status: "Stopped", LastUsedAt: epoch, ExpandedConfig: api.ConfigMap{"volatile.idmap.current": "[]"}},
	} {
		if pendingFirstStart(&instance) {
			t.Fatalf("unsafe first start accepted: %+v", instance)
		}
	}
}

func TestInterruptedVMCreate(t *testing.T) {
	bundle := t.TempDir()
	for _, name := range []string{"metadata.tar.xz", "rootfs.qcow2"} {
		if err := os.WriteFile(filepath.Join(bundle, name), []byte(name), 0o400); err != nil {
			t.Fatal(err)
		}
	}
	fingerprint, err := imageFingerprint(bundle, "rootfs.qcow2")
	if err != nil {
		t.Fatal(err)
	}
	const id = "12345678-1234-4234-8234-123456789abc"
	config := api.ConfigMap{
		"user.homelab.bundle": bundle, "volatile.base_image": fingerprint,
		"volatile.apply_template": "create", "volatile.uuid": id, "volatile.uuid.generation": id,
	}
	vm := api.Instance{
		Type: string(api.InstanceTypeVM), Status: "Stopped", LastUsedAt: time.Unix(0, 0),
		InstancePut: api.InstancePut{Config: config}, ExpandedConfig: maps.Clone(config),
	}
	if err := checkExistingCreate(&vm, bundle); err != nil {
		t.Fatalf("initialized VM cannot resume: %v", err)
	}
	for name, change := range map[string]func(*api.Instance){
		"unknown bundle":    func(v *api.Instance) { delete(v.Config, "user.homelab.bundle") },
		"different bundle":  func(v *api.Instance) { v.Config["user.homelab.bundle"] = "other" },
		"different image":   func(v *api.Instance) { v.Config["volatile.base_image"] = "other" },
		"used":              func(v *api.Instance) { v.LastUsedAt = time.Unix(1, 0) },
		"unknown last use":  func(v *api.Instance) { v.LastUsedAt = time.Time{} },
		"saved state":       func(v *api.Instance) { v.Stateful = true },
		"copy":              func(v *api.Instance) { v.Config["volatile.apply_template"] = "copy" },
		"consumed trigger":  func(v *api.Instance) { delete(v.ExpandedConfig, "volatile.apply_template") },
		"started":           func(v *api.Instance) { v.Config["volatile.vsock_id"] = "42" },
		"expanded vsock":    func(v *api.Instance) { v.ExpandedConfig["volatile.vsock_id"] = "" },
		"missing identity":  func(v *api.Instance) { delete(v.Config, "volatile.uuid") },
		"restored snapshot": func(v *api.Instance) { v.Config["volatile.uuid.generation"] = "12345678-1234-4234-8234-123456789abd" },
	} {
		t.Run(name, func(t *testing.T) {
			other := vm
			other.Config, other.ExpandedConfig = maps.Clone(config), maps.Clone(config)
			change(&other)
			if checkExistingCreate(&other, bundle) == nil {
				t.Fatal("unsafe VM resume accepted")
			}
		})
	}
}

func TestIsolatedRange(t *testing.T) {
	spec := descriptor{IDMapBase: 1000000, IDMapSize: 65536}
	root := subordinateAllocation{"root", 934464, 131072}
	group := subordinateAllocation{"root", 505, 1}
	desired := []idRange{{505, 505, 1}}
	if err := checkIsolatedRange([]subordinateAllocation{group, root}, spec, desired); err != nil {
		t.Fatal(err)
	}
	for name, rows := range map[string][]subordinateAllocation{
		"singleton only":     {group},
		"wrong first range":  {{"root", 100000, 65536}, root},
		"no reserved space":  {{"root", 1000000, 65536}},
		"too small":          {{"root", 934464, 131071}},
		"reserved overlap":   {root, {"other", 934464, 1}},
		"mapped overlap":     {root, {"other", 1000000, 1}},
		"capability overlap": {root, group, {"other", 505, 1}},
	} {
		t.Run(name, func(t *testing.T) {
			if err := checkIsolatedRange(rows, spec, desired); err == nil {
				t.Fatal("unsafe allocation allowed before replacement")
			}
		})
	}
}

func TestProjectConfigMatches(t *testing.T) {
	desired := map[string]string{
		"features.images":               "true",
		"restricted":                    "true",
		"restricted.devices.gpu":        "block",
		"restricted.devices.disk.paths": "/srv/identity",
	}
	actual := map[string]string{
		"features.images":               "true",
		"features.profiles":             "true",
		"restricted":                    "true",
		"restricted.devices.gpu":        "block",
		"restricted.devices.disk.paths": "/srv/identity",
	}
	if !projectConfigMatches(actual, desired) {
		t.Fatal("non-security project defaults should be accepted")
	}
	actual["restricted.devices.proxy"] = "allow"
	if projectConfigMatches(actual, desired) {
		t.Fatal("undeclared project permissions must be rejected")
	}
	delete(actual, "restricted.devices.proxy")
	actual["restricted.devices.gpu"] = "allow"
	if projectConfigMatches(actual, desired) {
		t.Fatal("changed project restrictions must be rejected")
	}
}

func TestIDMapOverlapIncludesIdentityRows(t *testing.T) {
	desired := []idRange{
		{hostid: 505, rangeN: 1},
		{hostid: 1000000, rangeN: 65536},
	}
	if !overlapsAnyHostRange(idRange{hostid: 505, rangeN: 1}, desired) {
		t.Fatal("identity-mapped capability collision was missed")
	}
	if overlapsAnyHostRange(idRange{hostid: 600, rangeN: 1}, desired) {
		t.Fatal("unrelated host ID was reported as overlapping")
	}
	if !allocationCovers(subordinateAllocation{owner: "root", base: 500, count: 10}, desired[0]) {
		t.Fatal("covering subordinate allocation was rejected")
	}
}

func TestCollisionIDMap(t *testing.T) {
	current := `[{"Isuid":true,"Isgid":true,"Nsid":0,"Hostid":1000000,"Maprange":65536}]`
	for _, tc := range []struct {
		name       string
		instance   api.Instance
		comparable bool
		fails      bool
	}{
		{"current map", api.Instance{InstancePut: api.InstancePut{Config: map[string]string{"volatile.idmap.current": current}}}, true, false},
		{"next map", api.Instance{InstancePut: api.InstancePut{Config: map[string]string{"volatile.idmap.next": current}}}, true, false},
		{"privileged", api.Instance{ExpandedConfig: map[string]string{"security.privileged": "true"}, Status: "Running"}, false, false},
		{"never started", api.Instance{Status: "Stopped"}, false, false},
		{"active without map", api.Instance{Status: "Running"}, false, true},
		{"VM filesystem map", api.Instance{Type: string(api.InstanceTypeVM), ExpandedConfig: map[string]string{"raw.idmap": "both 1000000-1065535 0-65535"}}, true, false},
		{"VM without filesystem map", api.Instance{Type: string(api.InstanceTypeVM), Status: "Running"}, false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			_, comparable, err := collisionIDMap(tc.instance)
			if comparable != tc.comparable || (err != nil) != tc.fails {
				t.Fatalf("comparable=%v err=%v", comparable, err)
			}
		})
	}
}

func TestLifecycleLockIsPrivate(t *testing.T) {
	path := filepath.Join(t.TempDir(), "compute.lock")
	if err := os.WriteFile(path, nil, 0o666); err != nil {
		t.Fatal(err)
	}
	lock, err := openLifecycleLock(path, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer lock.Close()
	info, err := lock.Stat()
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("lock mode=%#o", info.Mode().Perm())
	}
}

func TestNodesReady(t *testing.T) {
	for _, tc := range []struct {
		name  string
		input string
		ready bool
	}{
		{"empty cluster", `{"items":[]}`, false},
		{"ready node", `{"items":[{"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}`, true},
		{"one unready node", `{"items":[{"status":{"conditions":[{"type":"Ready","status":"True"}]}},{"status":{"conditions":[{"type":"Ready","status":"False"}]}}]}`, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ready, err := nodesReady([]byte(tc.input))
			if err != nil || ready != tc.ready {
				t.Fatalf("ready=%v err=%v; want ready=%v", ready, err, tc.ready)
			}
		})
	}
}

func TestBackendBoundary(t *testing.T) {
	for _, backend := range []api.InstanceType{api.InstanceTypeContainer, api.InstanceTypeVM} {
		t.Run(string(backend), func(t *testing.T) {
			spec := descriptor{Backend: backend, Profile: "compute", Config: api.ConfigMap{}, Devices: api.DevicesMap{}}
			instance := &api.Instance{Type: string(backend), InstancePut: api.InstancePut{Profiles: []string{"compute"}}, ExpandedDevices: api.DevicesMap{}}
			if err := checkInstance(spec, instance); err != nil {
				t.Fatal(err)
			}
			if backend == api.InstanceTypeContainer {
				instance.Type = string(api.InstanceTypeVM)
			} else {
				instance.Type = string(api.InstanceTypeContainer)
			}
			if err := checkInstance(spec, instance); err == nil {
				t.Fatal("cross-backend instance must refuse mutation")
			}
			bundle := t.TempDir()
			if err := os.WriteFile(filepath.Join(bundle, "backend"), []byte(backend), 0o400); err != nil {
				t.Fatal(err)
			}
			if err := checkBundleBackend(bundle, backend); err != nil {
				t.Fatal(err)
			}
			if err := checkBundleBackend(bundle, api.InstanceType(instance.Type)); err == nil {
				t.Fatal("cross-backend bundle must refuse mutation before deletion")
			}
		})
	}
	if _, err := imageRootfs(""); err == nil {
		t.Fatal("missing backend must not silently choose a guest type")
	}
}

func TestVMStateAttachment(t *testing.T) {
	spec := descriptor{
		Backend: api.InstanceTypeVM, Profile: "compute", Pool: "pool", Project: "compute", Instance: "node",
		Config: api.ConfigMap{}, ProjectConfig: api.ConfigMap{"features.storage.volumes": "true", "restricted.devices.disk": "managed"},
		Devices: api.DevicesMap{"root": {"type": "disk", "path": "/", "pool": "pool"}},
		VMState: &vmState{Volume: "data", FilesystemUUID: "12345678-1234-1234-1234-123456789abc"},
	}
	if err := checkVMDescriptor(spec); err != nil {
		t.Fatal(err)
	}
	withoutState := spec
	withoutState.VMState = nil
	if checkVMDescriptor(withoutState) == nil {
		t.Fatal("VM without a state volume accepted")
	}
	vm := &api.Instance{
		Type:        string(api.InstanceTypeVM),
		InstancePut: api.InstancePut{Profiles: []string{"compute"}, Devices: spec.localDevices()},
		ExpandedDevices: api.DevicesMap{
			"root":  spec.Devices["root"],
			"state": {"type": "disk", "pool": "pool", "source": "data", "readonly": "false"},
		},
	}
	if err := checkInstance(spec, vm); err != nil {
		t.Fatal(err)
	}
	vm.Devices = nil
	if checkInstance(spec, vm) == nil {
		t.Fatal("inherited state disk accepted")
	}
	vm.Devices = spec.localDevices()
	vm.Devices["state"]["source"] = "other"
	if checkInstance(spec, vm) == nil {
		t.Fatal("different local volume accepted")
	}
	vm.Devices = spec.localDevices()
	vm.ExpandedDevices["state"]["path"] = "/srv/state"
	if checkInstance(spec, vm) == nil {
		t.Fatal("filesystem share accepted instead of block disk")
	}
	spec.Devices["state"] = vm.ExpandedDevices["state"]
	if checkVMDescriptor(spec) == nil {
		t.Fatal("state in profile accepted")
	}
	delete(spec.Devices, "state")
	spec.Backend = api.InstanceTypeContainer
	if checkVMDescriptor(spec) == nil {
		t.Fatal("container accepted a VM block disk")
	}
}

func TestExclusiveStateVolume(t *testing.T) {
	spec := descriptor{Project: "compute", Instance: "node", VMState: &vmState{Volume: "data"}}
	var volume api.StorageVolume
	volume.Name, volume.Type, volume.ContentType = "data", "custom", "block"
	volume.Config = api.ConfigMap{"security.shared": "false"}
	if err := checkStateVolume(spec, &volume, false); err != nil {
		t.Fatal(err)
	}
	volume.UsedBy = []string{"/1.0/instances/node?project=compute"}
	if err := checkStateVolume(spec, &volume, true); err != nil {
		t.Fatal(err)
	}
	if checkStateVolume(spec, &volume, false) == nil {
		t.Fatal("create accepted an attached volume")
	}
	volume.UsedBy[0] = "/1.0/instances/other?project=compute"
	if checkStateVolume(spec, &volume, true) == nil {
		t.Fatal("replace accepted another owner's volume")
	}
	volume.UsedBy = nil
	volume.Config["security.shared"] = "true"
	if checkStateVolume(spec, &volume, false) == nil {
		t.Fatal("shared volume accepted")
	}
	volume.Config["security.shared"] = "false"
	volume.ContentType = "filesystem"
	if checkStateVolume(spec, &volume, false) == nil {
		t.Fatal("filesystem volume accepted")
	}
}

func TestVMStateBundle(t *testing.T) {
	bundle := t.TempDir()
	if err := os.WriteFile(filepath.Join(bundle, "vm-state.json"), []byte(`{"volume":"data","filesystemUUID":"12345678-1234-1234-1234-123456789abc"}`), 0o400); err != nil {
		t.Fatal(err)
	}
	state := vmState{Volume: "data", FilesystemUUID: "12345678-1234-1234-1234-123456789abc"}
	if err := checkBundleState(bundle, &state); err != nil {
		t.Fatal(err)
	}
	other := state
	other.Volume = "other"
	if checkBundleState(bundle, &other) == nil {
		t.Fatal("a stale bundle can select a different volume")
	}
	state.FilesystemUUID = "12345678-1234-1234-1234-123456789abd"
	if checkBundleState(bundle, &state) == nil {
		t.Fatal("a stale bundle can select a different filesystem")
	}
}

func TestVMFilesystemIDMap(t *testing.T) {
	uid, gid, err := parseRawIDMap("uid 1000000-1065535 0-65535\ngid 1000000-1000504 0-504\ngid 505 505\ngid 1000506-1065535 506-65535")
	if err != nil || !reflect.DeepEqual(uid, []idRange{{nsid: 0, hostid: 1000000, rangeN: 65536}}) || !reflect.DeepEqual(gid, []idRange{
		{nsid: 0, hostid: 1000000, rangeN: 505},
		{nsid: 505, hostid: 505, rangeN: 1},
		{nsid: 506, hostid: 1000506, rangeN: 65030},
	}) {
		t.Fatalf("VM map lost the media capability hole: uid=%v gid=%v err=%v", uid, gid, err)
	}
	vm := descriptor{
		Backend: api.InstanceTypeVM, Config: api.ConfigMap{},
		ProjectConfig: api.ConfigMap{"features.storage.volumes": "true", "restricted.devices.disk": "managed"},
		VMState:       &vmState{Volume: "data", FilesystemUUID: "12345678-1234-1234-1234-123456789abc"},
	}
	if err := checkVMDescriptor(vm); err != nil {
		t.Fatal(err)
	}
	vm.Config["raw.idmap"] = "gid 505 505"
	if err := checkVMDescriptor(vm); err == nil {
		t.Fatal("a storage grant alone must not authorize VM root access")
	}
	for _, raw := range []string{"", "both 100-101 0", "both 4294967296 0", "both 10-9 0-1", "other 1 1"} {
		if _, _, err := parseRawIDMap(raw); err == nil {
			t.Fatalf("invalid VM map accepted: %q", raw)
		}
	}
}

func TestCombinedVMFilesystemIDMap(t *testing.T) {
	uid, gid, err := parseRawIDMap("both 1000000-1065535 0-65535")
	if err != nil || len(uid) != 1 || !reflect.DeepEqual(uid, gid) || uid[0] != (idRange{nsid: 0, hostid: 1000000, rangeN: 65536}) {
		t.Fatalf("combined VM filesystem map: uid=%v gid=%v err=%v", uid, gid, err)
	}
}

func TestSingleKindVMFilesystemCollision(t *testing.T) {
	for _, tc := range []struct {
		raw     string
		overlap bool
	}{
		{"uid 2000000 1000", false},
		{"uid 2000000-2000000 1000-1000", false},
		{"uid 1000000 1000", true},
		{"gid 2000000 1000", false},
		{"gid 505 1000", true},
	} {
		uid, gid, err := parseRawIDMap(tc.raw)
		if err != nil || len(uid)+len(gid) != 1 {
			t.Fatalf("valid single-kind map %q rejected: %v", tc.raw, err)
		}
		desired := []idRange{{hostid: 1000000, rangeN: 65536}}
		ranges := uid
		if len(gid) != 0 {
			ranges = gid
			desired = append(desired, idRange{hostid: 505, rangeN: 1})
		}
		if overlapsAnyHostRange(ranges[0], desired) != tc.overlap {
			t.Fatalf("wrong collision decision for %q", tc.raw)
		}
	}
}
