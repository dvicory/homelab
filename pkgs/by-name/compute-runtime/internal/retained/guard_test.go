package retained

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const testUUID = "11111111-2222-3333-4444-555555555555"

func guardedFixture(t *testing.T) (guard, *binding, []string, []string) {
	t.Helper()
	root := stateRoot(t)
	live := &binding{Cluster: "cluster-a", ClaimUID: "uid-1"}
	g := guard{
		uid:     uint32(os.Getuid()),
		gid:     uint32(os.Getgid()),
		history: filepath.Join(root, historyDir, "demo"),
		lookup:  func(declaration) (binding, error) { return *live, nil },
		pin:     func(f *os.File, _ string, _ bool) (string, error) { return f.Name(), nil },
	}
	data, err := json.Marshal(map[string]declaration{
		"demo": {Entry: self("0700"), Namespace: "media", Claim: "data", PV: "media-data"},
	})
	if err != nil {
		t.Fatal(err)
	}
	return g, live, []string{"guard", testUUID, root, marker, string(data)}, []string{"verify", testUUID, filepath.Join(root, "demo"), string(data)}
}

func TestGuardRequiresExplicitRotation(t *testing.T) {
	g, live, allocate, verify := guardedFixture(t)
	for _, args := range [][]string{allocate, verify, allocate} {
		if err := g.run(args); err != nil {
			t.Fatal(err)
		}
	}
	path := filepath.Join(verify[2], receiptFile)
	old, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	approve := func(receipt, uid string) error {
		return g.run([]string{"approve", testUUID, allocate[2], marker, allocate[4], receipt, uid})
	}
	live.Cluster = "cluster-b"
	if g.run(allocate) == nil || g.run(verify) == nil {
		t.Fatal("accepted a different API trust domain")
	}
	live.Cluster = "cluster-a"
	live.ClaimUID = "uid-2"
	if g.run(allocate) == nil || g.run(verify) == nil {
		t.Fatal("accepted a rebound claim")
	}
	if approve(strings.Replace(string(old), "uid-1", "uid-x", 1), live.ClaimUID) == nil || approve(string(old), "uid-x") == nil {
		t.Fatal("approved without exact old and new identities")
	}
	if err := approve(string(old), live.ClaimUID); err != nil {
		t.Fatal(err)
	}
	for _, args := range [][]string{verify, allocate} {
		if err := g.run(args); err != nil {
			t.Fatal(err)
		}
	}
	if approve(string(old), live.ClaimUID) == nil {
		t.Fatal("accepted replayed approval")
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, old, 0o444); err != nil {
		t.Fatal(err)
	}
	if g.run(verify) == nil || g.run(allocate) == nil {
		t.Fatal("replayed receipt accepted on new claim")
	}
	if approve(string(old), live.ClaimUID) == nil {
		t.Fatal("replayed approval after restoring old payload receipt")
	}
}

func TestGuardNeverRecreatesOrAdopts(t *testing.T) {
	g, _, allocate, verify := guardedFixture(t)
	dir := verify[2]
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if g.run(allocate) == nil || g.run(verify) == nil {
		t.Fatal("adopted existing empty directory")
	}
	if err := os.Remove(dir); err != nil {
		t.Fatal(err)
	}
	if err := g.run(allocate); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(dir, dir+".saved"); err != nil {
		t.Fatal(err)
	}
	if g.run(allocate) == nil {
		t.Fatal("reallocated an established directory")
	}
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	old, err := os.ReadFile(filepath.Join(dir+".saved", receiptFile))
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, receiptFile)
	if err := os.WriteFile(path, old, 0o444); err != nil {
		t.Fatal(err)
	}
	if g.run(verify) == nil || g.run(allocate) == nil {
		t.Fatal("accepted copied receipt on replacement directory")
	}
	verify[2] = dir + ".saved"
	path = filepath.Join(verify[2], receiptFile)
	if err := os.Rename(path, path+".real"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(path+".real", path); err != nil {
		t.Fatal(err)
	}
	if g.run(verify) == nil {
		t.Fatal("followed receipt symlink")
	}
}

func TestApprovalRequiresIntactProtectedHistory(t *testing.T) {
	g, live, allocate, verify := guardedFixture(t)
	if err := g.run(allocate); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(verify[2], receiptFile)
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	forged := strings.Replace(string(data), `"payloadID":"`, `"payloadID":"different-`, 1)
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(forged), 0o444); err != nil {
		t.Fatal(err)
	}
	if g.run(allocate) == nil || g.run(verify) == nil {
		t.Fatal("accepted a payload not recorded in history")
	}
	live.ClaimUID = "uid-2"
	for _, old := range []string{forged, string(data)} {
		if g.run([]string{"approve", testUUID, allocate[2], marker, allocate[4], old, live.ClaimUID}) == nil {
			t.Fatal("approved when receipt and history disagree")
		}
	}
}

func TestGuardRefusesRenamedClaimOrPV(t *testing.T) {
	g, live, args, _ := guardedFixture(t)
	if err := g.run(args); err != nil {
		t.Fatal(err)
	}
	live.ClaimUID = "replacement"
	renamed := strings.Replace(args[4], `"demo"`, `"renamed"`, 1)
	for _, declaration := range []string{
		strings.Replace(renamed, `"media-data"`, `"new-pv"`, 1),
		strings.Replace(renamed, `"data"`, `"new-claim"`, 1),
	} {
		args[4] = declaration
		if g.run(args) == nil {
			t.Fatal("renamed directory allocated for an established claim or PV")
		}
	}
	if _, err := os.Lstat(filepath.Join(args[2], "renamed")); !os.IsNotExist(err) {
		t.Fatal("created a replacement directory")
	}
}

func TestGuardResumesBeforeLedgerPublication(t *testing.T) {
	g, live, args, verify := guardedFixture(t)
	// Under the allocator's Linux capabilities (CHOWN and DAC_OVERRIDE),
	// repeating chmod after handing off to the workload would fail.
	if os.Getuid() == 0 {
		args[4] = strings.Replace(args[4], `"uid":0`, `"uid":751`, 1)
		verify[3] = args[4]
	}
	if err := g.run(args); err != nil {
		t.Fatal(err)
	}
	stage := filepath.Join(args[2], historyDir, ".allocating-demo")
	if err := os.Rename(verify[2], stage); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(g.history); err != nil {
		t.Fatal(err)
	}
	live.ClaimUID = "replacement"
	if g.run(args) == nil {
		t.Fatal("adopted staged payload for a different claim")
	}
	live.ClaimUID = "uid-1"
	if err := g.run(args); err != nil {
		t.Fatal(err)
	}
	if err := g.run(verify); err != nil {
		t.Fatal(err)
	}
}

func TestGuardResumesCommittedStage(t *testing.T) {
	g, live, args, verify := guardedFixture(t)
	if err := g.run(args); err != nil {
		t.Fatal(err)
	}
	stage := filepath.Join(args[2], historyDir, ".allocating-demo")
	if err := os.Rename(verify[2], stage); err != nil {
		t.Fatal(err)
	}
	live.ClaimUID = "replacement"
	if g.run(args) == nil {
		t.Fatal("published stage for a different binding")
	}
	live.ClaimUID = "uid-1"
	if err := g.run(args); err != nil {
		t.Fatal(err)
	}
	if err := g.run(verify); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(g.history); err != nil {
		t.Fatal(err)
	}
	if g.run(verify) == nil {
		t.Fatal("verified without protected history")
	}
}

func TestGuardResumesInterruptedApproval(t *testing.T) {
	g, live, args, verify := guardedFixture(t)
	if err := g.run(args); err != nil {
		t.Fatal(err)
	}
	old, err := os.ReadFile(g.history)
	if err != nil {
		t.Fatal(err)
	}
	var next receipt
	if err := json.Unmarshal(old, &next); err != nil {
		t.Fatal(err)
	}
	live.ClaimUID = "replacement"
	next.binding = *live
	history := filepath.Dir(g.history)
	for _, path := range []string{filepath.Join(history, ".approving-demo"), g.history} {
		if err := publish(history, path, next); err != nil {
			t.Fatal(err)
		}
	}
	if g.run(verify) == nil || g.run(args) == nil {
		t.Fatal("accepted half-approved binding")
	}
	approval := []string{"approve", testUUID, args[2], marker, args[4], string(old), live.ClaimUID}
	if err := g.run(approval); err != nil {
		t.Fatal(err)
	}
	if err := g.run(verify); err != nil {
		t.Fatal(err)
	}
	if g.run(approval) == nil {
		t.Fatal("replayed resumed approval")
	}
}

func TestGuardConcurrentClaims(t *testing.T) {
	g, _, allocate, verify := guardedFixture(t)
	other := g
	other.lookup = func(declaration) (binding, error) { return binding{"cluster-a", "uid-2"}, nil }
	result := make(chan error, 2)
	for _, candidate := range []guard{g, other} {
		go func() { result <- candidate.run(allocate) }()
	}
	if a, b := <-result, <-result; (a == nil) == (b == nil) {
		t.Fatalf("expected one winning allocation: %v, %v", a, b)
	}
	if (g.run(verify) == nil) == (other.run(verify) == nil) {
		t.Fatal("expected exactly one authorized claim")
	}
}

type claimTransport func(*http.Request) (*http.Response, error)

func (f claimTransport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestNamedClaimOnly(t *testing.T) {
	entry := declaration{Namespace: "media", Claim: "data", PV: "media-data"}
	const good = `{"kind":"PersistentVolumeClaim","metadata":{"namespace":"media","name":"data","uid":"uid-1"},"spec":{"volumeName":"media-data"},"status":{"phase":"Bound"}}`
	for _, tc := range []struct {
		code int
		body string
	}{
		{200, good},
		{200, strings.Replace(good, "Bound", "Pending", 1)},
		{200, strings.Replace(good, "media-data", "other", 1)},
		{200, strings.Replace(good, `"data"`, `"other"`, 1)},
		{200, strings.Replace(good, `"uid":`, `"deletionTimestamp":"now","uid":`, 1)},
		{200, strings.Replace(good, "uid-1", "", 1)},
		{200, good + "?"},
		{403, good}, {404, good}, {500, good}, {0, ""},
	} {
		transport := claimTransport(func(r *http.Request) (*http.Response, error) {
			if r.Method != "GET" || r.URL.String() != "https://api/api/v1/namespaces/media/persistentvolumeclaims/data" || r.Header.Get("Authorization") != "Bearer projected" {
				t.Fatalf("unexpected request: %s %s", r.Method, r.URL)
			}
			if tc.code == 0 {
				return nil, errors.New("unreachable")
			}
			return &http.Response{StatusCode: tc.code, Body: io.NopCloser(strings.NewReader(tc.body))}, nil
		})
		uid, err := getClaim(transport, "api", "projected", entry)
		if tc.code == 200 && tc.body == good {
			if err != nil || uid != "uid-1" {
				t.Fatalf("live claim: %q, %v", uid, err)
			}
		} else if err == nil {
			t.Fatalf("accepted HTTP %d: %s", tc.code, tc.body)
		}
	}
}
