package retained

import (
	"bufio"
	"bytes"
	"errors"
	"fmt"
	"os"
	"strings"
	"syscall"
	"unsafe"
)

func pinVolume(f *os.File, expected string, root bool) (string, error) {
	// Linux 6.10: FS_IOC_GETFSUUID = _IOR(0x15, 0, struct fsuuid2).
	const getFSUUID = 0x80111500
	var id struct {
		length byte
		uuid   [16]byte
	}
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), getFSUUID, uintptr(unsafe.Pointer(&id))); errno != 0 {
		return "", fmt.Errorf("FS_IOC_GETFSUUID: %w", errno)
	}
	u := id.uuid
	if id.length != 16 || u == [16]byte{} || expected != fmt.Sprintf("%x-%x-%x-%x-%x", u[:4], u[4:6], u[6:8], u[8:10], u[10:]) {
		return "", errors.New("missing or mismatched filesystem UUID")
	}

	if root {
		info, err := f.Stat()
		if err != nil {
			return "", err
		}
		if info.Sys().(*syscall.Stat_t).Ino != 2 { // EXT4_ROOT_INO, even through a bind mount
			return "", errors.New("expected filesystem root mount")
		}
	}

	// statfs magic is shared with ext2 and ext3. Match the opened mount,
	// not its pathname.
	info, err := os.ReadFile(fmt.Sprintf("/proc/self/fdinfo/%d", f.Fd()))
	if err != nil {
		return "", err
	}
	_, after, ok := bytes.Cut(info, []byte("mnt_id:\t"))
	if !ok {
		return "", errors.New("missing mount ID")
	}
	mountID, _, _ := bytes.Cut(after, []byte("\n"))
	mounts, err := os.Open("/proc/self/mountinfo")
	if err != nil {
		return "", err
	}
	defer mounts.Close()
	scanner := bufio.NewScanner(mounts)
	prefix := append(mountID[:len(mountID):len(mountID)], ' ')
	for scanner.Scan() {
		if !bytes.HasPrefix(scanner.Bytes(), prefix) {
			continue
		}
		_, fs, _ := strings.Cut(scanner.Text(), " - ")
		if !strings.HasPrefix(fs, "ext4 ") {
			return "", errors.New("expected ext4 filesystem")
		}
		// Keep subsequent lookups on this descriptor even if the original
		// path is overmounted. The final dot lets Lstat inspect the directory.
		return fmt.Sprintf("/proc/self/fd/%d/.", f.Fd()), nil
	}
	if err := scanner.Err(); err != nil {
		return "", err
	}
	return "", errors.New("unidentified mount")
}
