//go:build linux

package main

import (
	"os"
	"path/filepath"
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
	if !pendingFirstStart(&api.Instance{Status: "Stopped", LastUsedAt: epoch}) {
		t.Fatal("initialized instance cannot resume")
	}
	for _, instance := range []api.Instance{
		{Status: "Running", LastUsedAt: epoch},
		{Status: "Stopped", LastUsedAt: time.Unix(1, 0)},
		{Status: "Stopped"},
		{Status: "Stopped", LastUsedAt: epoch, InstancePut: api.InstancePut{Config: api.ConfigMap{"volatile.idmap.current": ""}}},
		{Status: "Stopped", LastUsedAt: epoch, ExpandedConfig: api.ConfigMap{"volatile.idmap.current": "[]"}},
	} {
		if pendingFirstStart(&instance) {
			t.Fatalf("unsafe first start accepted: %+v", instance)
		}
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
