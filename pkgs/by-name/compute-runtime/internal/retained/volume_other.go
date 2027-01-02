//go:build !linux

package retained

import (
	"errors"
	"os"
)

func pinVolume(*os.File, string, bool) (string, error) {
	return "", errors.New("guarded volumes require Linux")
}
