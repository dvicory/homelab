//go:build linux

package bootstrap

import (
	"archive/tar"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/dvicory/homelab/compute-runtime/internal/incusops"
	incus "github.com/lxc/incus/v7/client"
)

// Keep mount validation, extraction and publication in one agent invocation.
// An interrupted upload never promotes a partial archive, even across reboots.
const receiveCredentials = `
set -eu
export PATH=/run/current-system/sw/bin:/bin
printf 1
for tool in findmnt flock tar cmp systemctl stat mktemp rm cp chmod mv; do
    command -v "$tool" >/dev/null
done
printf 2
umask 077
cd "$1"
test "$(pwd -P)" = "$1"
findmnt -rn -M "$1" -t tmpfs >/dev/null
test "$(stat -c %u:%g:%a .)" = 0:0:700
printf 3
exec 9<.
flock -n 9
next=$(mktemp -d .next.XXXXXX)
trap 'rm -rf -- "$next"' EXIT
printf 4
tar --extract --no-same-owner --directory="$next" --file=-
`

// Only keep the last phase digit. Never relay guest-controlled output, even
// if the agent continues streaming after a timeout.
type credentialPhase struct{ digit atomic.Uint32 }

func (p *credentialPhase) Write(data []byte) (int, error) {
	if len(data) != 0 {
		p.digit.Store(uint32(data[len(data)-1]))
	}
	return len(data), nil
}

func sendCredentials(ctx context.Context, server incus.InstanceServer, name, source, destination, publish string, files ...string) error {
	var input bytes.Buffer
	archive := tar.NewWriter(&input)
	for _, file := range files {
		data, err := os.ReadFile(filepath.Join(source, file))
		if err != nil {
			return err
		}
		if err := archive.WriteHeader(&tar.Header{Name: file, Mode: 0o400, Size: int64(len(data))}); err != nil {
			return err
		}
		if _, err := archive.Write(data); err != nil {
			return err
		}
	}
	if err := archive.Close(); err != nil {
		return err
	}
	argv := []string{"/bin/sh", "-c", receiveCredentials + publish, "receive-credentials", destination}
	var phase credentialPhase
	if err := incusops.Exec(ctx, server, name, argv, &input, &phase, io.Discard); err != nil {
		labels := [...]string{"tools", "mount", "lock", "extract", "identity", "sshd", "publish", "reconcile", "receipt"}
		if i := phase.digit.Load() - '1'; i < uint32(len(labels)) {
			return fmt.Errorf("credential phase %s: %w", labels[i], err)
		}
		return err
	}
	return nil
}

// DeliverVMIdentity requires the lifecycle lock and a host-validated key pair.
// Do not wait for Kubernetes: a new cluster may not have namespaces yet.
func DeliverVMIdentity(ctx context.Context, server incus.InstanceServer, name, identityPath string) error {
	const key = "ssh_host_ed25519_key"
	return sendCredentials(ctx, server, name, identityPath, "/srv/identity", `
printf 5
key=ssh_host_ed25519_key
test -s "$next/$key" && test -s "$next/$key.pub" || exit 1
if cmp -s "$next/$key" "$key" && cmp -s "$next/$key.pub" "$key.pub" &&
    cmp -s "$key.pub" .applied && systemctl is-active --quiet sshd; then
    exit 0
fi
# Matching files alone cannot prove sshd loaded them before an interruption.
rm -f .applied
cp "$next/$key.pub" "$next/receipt"
chmod 0444 "$next/$key.pub"
mv -fT "$next/$key.pub" "$key.pub"
mv -fT "$next/$key" "$key"
printf 6
systemctl restart sshd.service
systemctl is-active --quiet sshd.service
mv -fT "$next/receipt" .applied
`, key, key+".pub")
}

func deliverVMCredentials(ctx context.Context, server incus.InstanceServer, target descriptor, expected string) error {
	ctx, cancel := context.WithTimeout(ctx, 6*time.Minute)
	defer cancel()
	if err := DeliverVMIdentity(ctx, server, target.Instance, target.VMIdentityPath); err != nil {
		return fmt.Errorf("deliver VM identity: %w", err)
	}
	// compute-stage-secrets-current@ also publishes under this inner lock.
	lock, err := os.OpenFile("/run/lock/compute-"+target.Project+"-"+target.Instance+"-secrets.lock", os.O_RDWR, 0)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_SH|syscall.LOCK_NB); err != nil {
		return errors.New("another runtime Secret publication is running")
	}
	generation, names, err := ReadRuntimeSecretGeneration(runtimeSecretStagePath)
	if err != nil {
		return err
	}
	if expected != "" && generation != expected {
		return errors.New("runtime Secret generation changed during bootstrap")
	}
	if err := verifyRuntimeSecretInventory(target.RuntimeSecrets, names); err != nil {
		return err
	}
	return sendCredentials(ctx, server, target.Instance, runtimeSecretStagePath, "/srv/secrets", `
printf 7
if ! cmp -s "$next/runtime-secrets.commit" runtime-secrets.commit ||
   ! cmp -s "$next/runtime-secrets.yaml" runtime-secrets.yaml ||
   ! cmp -s "$next/runtime-secrets.names" runtime-secrets.names; then
    rm -f .applied runtime-secrets.commit
    for file in runtime-secrets.yaml runtime-secrets.names runtime-secrets.commit; do
        mv -fT "$next/$file" "$file"
    done
fi
# Require a fresh acknowledgement even when the source is unchanged.
rm -f .previous
if test -f .applied; then mv -fT .applied .previous; fi
printf 8
systemctl start kubernetes-runtime-secrets.service
printf 9
cmp -s runtime-secrets.commit .applied
`, "runtime-secrets.yaml", "runtime-secrets.names", "runtime-secrets.commit")
}
