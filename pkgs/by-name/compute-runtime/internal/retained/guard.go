package retained

import (
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"syscall"
)

const (
	historyDir  = ".homelab-history"
	receiptFile = ".homelab-receipt.json"
)

type declaration struct {
	Entry
	Namespace string `json:"namespace,omitempty"`
	Claim     string `json:"claim,omitempty"`
	PV        string `json:"pv,omitempty"`
}

type receipt struct {
	declaration
	binding
	Name      string `json:"name"`
	PayloadID string `json:"payloadID"`
	Directory uint64 `json:"directoryInode"`
}

type guard struct {
	uid, gid uint32
	history  string
	lookup   func(declaration) (binding, error)
	pin      func(*os.File, string, bool) (string, error)
	device   uint64
}

// Guarded runs the VM protocol. Only the allocator and offline operator have
// the state root. The verifier gets read-only payload and history mounts.
func Guarded(args []string) error {
	return (guard{history: "/history", lookup: liveClaim, pin: pinVolume}).run(args)
}

func (g guard) run(args []string) error {
	var root, marker, raw, nextUID string
	var previous *receipt
	switch {
	case len(args) == 4 && args[0] == "verify":
		root, raw = args[2], args[3]
	case len(args) == 5 && args[0] == "guard":
		root, marker, raw = args[2], args[3], args[4]
	case len(args) == 7 && args[0] == "approve" && args[6] != "":
		root, marker, raw, nextUID = args[2], args[3], args[4], args[6]
		previous = new(receipt)
		if err := json.Unmarshal([]byte(args[5]), previous); err != nil {
			return fmt.Errorf("old receipt: %w", err)
		}
	default:
		return errors.New("usage: guard UUID ROOT MARKER ENTRIES_JSON | verify UUID MOUNT ENTRY_MAP_JSON | approve UUID ROOT MARKER ENTRY_MAP_JSON OLD_RECEIPT_JSON NEW_CLAIM_UID")
	}
	var entries map[string]declaration
	if err := json.Unmarshal([]byte(raw), &entries); err != nil {
		return err
	}
	if len(entries) == 0 || (args[0] != "guard" && len(entries) != 1) {
		return errors.New("expected a nonempty declaration map, exactly one entry for verify or approve")
	}
	mount, err := os.OpenFile(root, os.O_RDONLY|syscall.O_DIRECTORY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return err
	}
	defer mount.Close()
	root, err = g.pin(mount, args[1], args[0] != "verify")
	if err != nil {
		return err
	}
	info, err := mount.Stat()
	if err != nil {
		return err
	}
	// A bind mount (including the verifier's separate /history file) retains
	// st_dev. Check children against the opened volume, not a UUID copy.
	g.device = uint64(info.Sys().(*syscall.Stat_t).Dev)
	if args[0] != "verify" {
		if filepath.Base(marker) != marker || marker == historyDir {
			return errors.New("invalid marker")
		}
		markerInfo, err := os.Lstat(filepath.Join(root, marker))
		if err != nil || !markerInfo.Mode().IsRegular() || !g.onVolume(markerInfo) {
			return errors.New("missing or invalid state root marker")
		}
		if err := g.trustedDir(root, 0o022); err != nil {
			return err
		}
		// Different applications can sync concurrently. Serialize approvals
		// with reconciliation, including the comparison of both old copies.
		if err := syscall.Flock(int(mount.Fd()), syscall.LOCK_EX); err != nil {
			return err
		}
		for name := range entries {
			if !objectName.MatchString(name) {
				return fmt.Errorf("invalid directory name %q", name)
			}
			info, err := os.Lstat(filepath.Join(root, name))
			if err != nil && !os.IsNotExist(err) {
				return err
			}
			if err == nil && !g.onVolume(info) {
				return fmt.Errorf("%s: payload on another filesystem", name)
			}
		}
	}
	for name, entry := range entries {
		mode, err := strconv.ParseUint(entry.Mode, 8, 32)
		if !objectName.MatchString(name) || name == marker || err != nil || mode > 0o777 || entry.UID < 0 || entry.GID < 0 {
			return fmt.Errorf("invalid directory declaration %q", name)
		}
		want := receipt{Name: name, declaration: entry}
		if name == "kubernetes-volumes" {
			if args[0] != "guard" || entry != (declaration{Entry: Entry{Mode: "0700"}}) {
				return errors.New("expected a private root-owned provisioner parent")
			}
		} else {
			want.binding, err = g.lookup(entry)
			if err != nil {
				return fmt.Errorf("%s: %w", name, err)
			}
		}
		if args[0] == "verify" {
			var recorded receipt
			recorded, err = g.read(g.history)
			if err == nil {
				err = g.inspect(root, want, mode, recorded)
			}
		} else {
			err = g.reconcile(root, want, mode, previous, nextUID)
		}
		if err != nil {
			return fmt.Errorf("%s: %w", name, err)
		}
	}
	return nil
}

func (g guard) onVolume(info os.FileInfo) bool {
	return uint64(info.Sys().(*syscall.Stat_t).Dev) == g.device
}

func (g guard) trustedDir(path string, forbidden os.FileMode) error {
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	st := info.Sys().(*syscall.Stat_t)
	if !g.onVolume(info) || st.Uid != g.uid || st.Gid != g.gid || !info.IsDir() || info.Mode()&forbidden != 0 {
		return fmt.Errorf("untrusted directory: %s", path)
	}
	return nil
}

func (g guard) read(path string) (receipt, error) {
	var r receipt
	// Do not follow links from a writable workload directory. Check the
	// opened file, not a pathname that can be swapped before the read.
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return r, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return r, err
	}
	st := info.Sys().(*syscall.Stat_t)
	if !g.onVolume(info) || st.Uid != g.uid || st.Gid != g.gid || info.Mode() != 0o444 || st.Nlink != 1 {
		return r, fmt.Errorf("untrusted receipt: %s", path)
	}
	if info.Size() > 16384 {
		return r, fmt.Errorf("oversized receipt: %s", path)
	}
	data, err := io.ReadAll(io.LimitReader(f, 16384))
	if err != nil {
		return r, err
	}
	err = json.Unmarshal(data, &r)
	return r, err
}

func (g guard) inspect(dir string, want receipt, mode uint64, recorded receipt) error {
	info, err := os.Lstat(dir)
	if err != nil {
		return err
	}
	if !info.IsDir() || !g.onVolume(info) {
		return errors.New("not a retained directory")
	}
	if err := matches(dir, want.Entry, mode); err != nil {
		return err
	}
	want.Directory = uint64(info.Sys().(*syscall.Stat_t).Ino)
	want.PayloadID = recorded.PayloadID
	if recorded.PayloadID == "" || recorded != want {
		return errors.New("history does not match directory or live binding")
	}
	got, err := g.read(filepath.Join(dir, receiptFile))
	if err != nil {
		return err
	}
	if got != recorded {
		return errors.New("receipt differs from protected history")
	}
	return nil
}

func (g guard) reconcile(root string, want receipt, mode uint64, previous *receipt, nextUID string) error {
	history := filepath.Join(root, historyDir)
	dir := filepath.Join(root, want.Name)
	ledger := filepath.Join(history, want.Name)
	stage := filepath.Join(history, ".allocating-"+want.Name)
	if previous == nil {
		if err := os.Mkdir(history, 0o700); err != nil && !os.IsExist(err) {
			return err
		}
	}
	if err := g.trustedDir(history, 0o077); err != nil {
		return err
	}
	old, err := g.read(ledger)
	if os.IsNotExist(err) && previous == nil {
		return g.allocate(root, history, dir, ledger, stage, want, mode)
	}
	if err != nil {
		return err
	}
	if previous == nil {
		if _, err := os.Lstat(dir); !os.IsNotExist(err) {
			return g.inspect(dir, want, mode, old)
		}
		// Only a matching, unpublished stage can finish a committed allocation.
		if err := g.inspect(stage, want, mode, old); err != nil {
			return fmt.Errorf("missing retained directory; cannot resume allocation: %w", err)
		}
		return move(stage, dir)
	}

	if nextUID != want.ClaimUID || previous.binding == want.binding {
		return errors.New("approval must identify a changed live binding")
	}
	current := want
	current.binding = previous.binding
	if err := g.inspect(dir, current, mode, *previous); err != nil {
		return err
	}
	next := *previous
	next.binding = want.binding
	// Consumers must be stopped. The final rename consumes the authorization,
	// so even restoring an old payload receipt cannot replay a completed approval.
	pending := filepath.Join(history, ".approving-"+want.Name)
	switch old {
	case *previous:
		if err := publish(history, pending, next); err != nil {
			return err
		}
		if err := publish(history, ledger, next); err != nil {
			return err
		}
	case next:
		staged, err := g.read(pending)
		if err != nil || staged != next {
			return errors.New("no matching interrupted approval")
		}
	default:
		return errors.New("approval differs from protected history")
	}
	return move(pending, filepath.Join(dir, receiptFile))
}

func (g guard) allocate(root, history, dir, ledger, stage string, want receipt, mode uint64) error {
	if _, err := os.Lstat(dir); !os.IsNotExist(err) {
		if err != nil {
			return err
		}
		return errors.New("directory already exists without history; refusing adoption")
	}
	entries, err := os.ReadDir(history)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		if !objectName.MatchString(entry.Name()) {
			continue // private staging names start with a dot
		}
		r, err := g.read(filepath.Join(history, entry.Name()))
		if err != nil {
			return err
		}
		if r.Name != entry.Name() || r.PayloadID == "" {
			return fmt.Errorf("invalid protected history for %s", entry.Name())
		}
		if want.PV != "" && (r.PV == want.PV || (r.Namespace == want.Namespace && r.Claim == want.Claim)) {
			return fmt.Errorf("claim or PV already recorded for %s; refusing fresh allocation", r.Name)
		}
	}
	if err := os.Mkdir(stage, 0o700); err != nil && !os.IsExist(err) {
		return err
	}
	info, err := os.Lstat(stage)
	if err != nil {
		return err
	}
	if !info.IsDir() || !g.onVolume(info) {
		return errors.New("invalid allocation stage")
	}
	st := info.Sys().(*syscall.Stat_t)
	want.Directory = uint64(st.Ino)
	contents, err := os.ReadDir(stage)
	if err != nil {
		return err
	}
	path := filepath.Join(stage, receiptFile)
	switch len(contents) {
	case 0:
		if err := g.trustedDir(stage, 0o077); err != nil {
			return err
		}
		want.PayloadID = rand.Text()
		if err := publish(history, path, want); err != nil {
			return err
		}
	case 1:
		staged, err := g.read(path)
		if err != nil {
			return err
		}
		want.PayloadID = staged.PayloadID
		if want.PayloadID == "" || staged != want {
			return errors.New("allocation stage does not match directory or live binding")
		}
	default:
		return errors.New("unexpected files in allocation stage")
	}
	// After chown, a restart before ledger publication must not chmod a
	// workload-owned directory: the allocator deliberately lacks CAP_FOWNER.
	if st.Uid == g.uid && st.Gid == g.gid {
		if err := os.Chmod(stage, os.FileMode(mode)); err != nil {
			return err
		}
		if err := os.Lchown(stage, want.UID, want.GID); err != nil {
			return err
		}
	} else if err := matches(stage, want.Entry, mode); err != nil {
		return err
	}
	if err := syncDir(stage); err != nil {
		return err
	}
	if err := syncDir(root); err != nil {
		return err
	}
	if err := publish(history, ledger, want); err != nil {
		return err
	}
	return move(stage, dir)
}

func move(stage, dest string) error {
	if err := os.Rename(stage, dest); err != nil {
		return err
	}
	if err := syncDir(filepath.Dir(dest)); err != nil {
		return err
	}
	return syncDir(filepath.Dir(stage))
}

func publish(history, dest string, value receipt) error {
	f, err := os.CreateTemp(history, ".pending-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	defer f.Close()
	if err := json.NewEncoder(f).Encode(value); err != nil {
		return err
	}
	if err := f.Chmod(0o444); err != nil {
		return err
	}
	if err := f.Sync(); err != nil {
		return err
	}
	// The root lock serializes writers. Rename avoids a crash window with
	// two links, which would make a committed receipt fail its trust check.
	if err := os.Rename(f.Name(), dest); err != nil {
		return err
	}
	return syncDir(filepath.Dir(dest))
}

func syncDir(path string) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	return f.Sync()
}
