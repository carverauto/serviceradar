//go:build windows

package edgeonboarding

import (
	"errors"
	"os"
)

var errPrivilegedHostTrustRequiresUnix = errors.New("privileged host trust requires a unix host")

func establishPrivilegedHostTrust(string) error {
	return errPrivilegedHostTrustRequiresUnix
}

func checkPrivilegedTrustParent(os.FileInfo) error {
	return errPrivilegedHostTrustRequiresUnix
}
