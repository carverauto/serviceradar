//go:build windows

// Package winacl limits the agent's files on Windows to SYSTEM and
// Administrators. Go file modes set no access list there, so a file otherwise
// keeps whatever access its parent directory hands down.
package winacl

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/sys/windows"
)

// ErrNotDirectory means the tree's root is a file or a link.
var ErrNotDirectory = errors.New("not a directory")

// ErrUntrustedOwner means a file does not belong to SYSTEM or Administrators.
var ErrUntrustedOwner = errors.New("file is not owned by SYSTEM or Administrators")

// Access lists in SDDL. SY is SYSTEM and BA is Administrators; both get full
// access (FA). P blocks inheritance from the parent, OICI hands the entry down
// to files and directories, and ID marks an entry as inherited. ARAI makes
// Windows record the list as inheritance-aware, so later changes to a parent
// still reach its children; it reads back as AI.
//
// startedDescriptor grants the same access as rootDescriptor in another order.
// The root carries it until every entry below is done, so EnsureTree can tell an
// unfinished run from a finished one.
const (
	startedDescriptor   = "O:BAD:PARAI(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)"
	rootDescriptor      = "O:BAD:PARAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)"
	rootAccess          = "D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)"
	fileAccess          = "D:PAI(A;;FA;;;SY)(A;;FA;;;BA)"
	childAccessPrefix   = "D:ARAI"
	childDirectoryRules = "(A;OICIID;FA;;;SY)(A;OICIID;FA;;;BA)"
	childFileRules      = "(A;ID;FA;;;SY)(A;ID;FA;;;BA)"
	// readOnlyOwnerRule replaces the right every owner otherwise has to change
	// the access list with the right to read it.
	readOnlyOwnerRule = "(A;;RC;;;S-1-3-4)"
)

// addonDir is where the agent keeps the add-ons it runs, below the root. It must
// match the add-on root in go/pkg/agent.
const addonDir = `data\agent\addons`

// RestrictTree creates root if it is missing and limits it, and everything
// already in it, to SYSTEM and Administrators. Entries created later inherit
// the same access. Access granted to anyone else inside the tree is removed.
//
// Entries keep their owner, because ReadAdminFile relies on it. Links inside the
// tree are never followed.
//
// Any account may have created what is found under a root that was not restricted
// yet. The agent writes through links and runs add-ons as SYSTEM, so all links and
// add-ons found there are removed, without touching a link's target. The agent
// stages its assigned add-ons again. Under a restricted root add-ons stay, and so
// do links that SYSTEM or Administrators own.
func RestrictTree(root string) error {
	restricted := rootRestricted(root)

	if err := os.MkdirAll(root, 0o755); err != nil {
		return err
	}
	if err := enableRestorePrivilege(); err != nil {
		return fmt.Errorf("enable restore privilege: %w", err)
	}
	// The root comes first, so nothing can be added while its children are done.
	if err := restrictRoot(root, startedDescriptor); err != nil {
		return err
	}

	addons, err := restrictChildren(root, restricted)
	if err != nil {
		return err
	}
	if !restricted && addons != "" {
		if err := os.RemoveAll(addons); err != nil {
			return fmt.Errorf("remove earlier add-ons: %w", err)
		}
	}

	return restrictRoot(root, rootDescriptor)
}

// restrictChildren restricts every entry below root and returns the add-on
// directory's path if there is one. An entry that fails does not stop the others.
func restrictChildren(root string, keepLinks bool) (string, error) {
	var (
		failed []error
		addons string
	)

	err := filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
		descend := true
		if err == nil && path != root {
			descend, err = restrictChild(path, keepLinks)
		}
		// A running agent can remove its own files during the walk.
		if err != nil && !errors.Is(err, fs.ErrNotExist) {
			failed = append(failed, err)
		}
		// Windows file names ignore case.
		if strings.EqualFold(path, filepath.Join(root, addonDir)) {
			addons = path
		}
		if !descend && entry.IsDir() {
			return fs.SkipDir
		}

		return nil
	})

	return addons, errors.Join(append(failed, err)...)
}

// EnsureTree calls RestrictTree unless an earlier run finished on root. Access an
// administrator granted on entries below a restricted root is left alone.
func EnsureTree(root string) error {
	if rootRestricted(root) {
		return nil
	}

	return RestrictTree(root)
}

// RestrictFile limits one file to SYSTEM and Administrators, whatever its
// directory allows.
func RestrictFile(path string) error {
	handle, _, err := open(path, windows.WRITE_DAC)
	if err != nil {
		return err
	}
	defer func() { _ = windows.CloseHandle(handle) }()

	return setSecurity(handle, path, windows.DACL_SECURITY_INFORMATION, fileAccess)
}

// ReadAdminFile reads path only if SYSTEM or Administrators own it.
func ReadAdminFile(path string) ([]byte, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer func() { _ = file.Close() }()

	trusted, err := adminOwned(windows.Handle(file.Fd()))
	if err != nil {
		return nil, fmt.Errorf("read owner of %s: %w", path, err)
	}
	if !trusted {
		return nil, fmt.Errorf("%w: %s", ErrUntrustedOwner, path)
	}

	return io.ReadAll(file)
}

func rootRestricted(root string) bool {
	handle, attributes, err := open(root, windows.READ_CONTROL)
	if err != nil {
		return false
	}
	defer func() { _ = windows.CloseHandle(handle) }()

	if trusted, err := adminOwned(handle); err != nil || !trusted || !isDirectory(attributes) {
		return false
	}

	access, err := windows.GetSecurityInfo(handle, windows.SE_FILE_OBJECT, windows.DACL_SECURITY_INFORMATION)

	return err == nil && access.String() == rootAccess
}

func restrictRoot(root, descriptor string) error {
	handle, attributes, err := open(root, windows.WRITE_DAC|windows.WRITE_OWNER)
	if err != nil {
		return err
	}
	defer func() { _ = windows.CloseHandle(handle) }()

	if !isDirectory(attributes) {
		return fmt.Errorf("%w: %s", ErrNotDirectory, root)
	}

	return setSecurity(handle, root, windows.OWNER_SECURITY_INFORMATION|windows.DACL_SECURITY_INFORMATION, descriptor)
}

// restrictChild restricts one entry below the root and reports whether it is a
// directory to descend into. It removes a link unless keepLinks is set and SYSTEM
// or Administrators own the link.
func restrictChild(path string, keepLinks bool) (bool, error) {
	handle, attributes, err := open(path, windows.READ_CONTROL|windows.WRITE_DAC)
	if err != nil {
		return false, err
	}
	defer func() { _ = windows.CloseHandle(handle) }()

	trusted, err := adminOwned(handle)
	if err != nil {
		return false, fmt.Errorf("read owner of %s: %w", path, err)
	}

	if attributes&windows.FILE_ATTRIBUTE_REPARSE_POINT != 0 && (!keepLinks || !trusted) {
		return false, os.Remove(path)
	}

	access := childAccessPrefix
	if !trusted {
		access += readOnlyOwnerRule
	}
	if attributes&windows.FILE_ATTRIBUTE_DIRECTORY != 0 {
		access += childDirectoryRules
	} else {
		access += childFileRules
	}

	if err := setSecurity(handle, path, windows.DACL_SECURITY_INFORMATION, access); err != nil {
		return false, err
	}

	return isDirectory(attributes), nil
}

// open opens a file or directory itself, not the target of a link, and returns
// its attributes.
func open(path string, access uint32) (windows.Handle, uint32, error) {
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return windows.InvalidHandle, 0, &fs.PathError{Op: "open", Path: path, Err: err}
	}

	handle, err := windows.CreateFile(
		name,
		access,
		windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE|windows.FILE_SHARE_DELETE,
		nil,
		windows.OPEN_EXISTING,
		windows.FILE_FLAG_BACKUP_SEMANTICS|windows.FILE_FLAG_OPEN_REPARSE_POINT,
		0,
	)
	if err != nil {
		return windows.InvalidHandle, 0, &fs.PathError{Op: "open", Path: path, Err: err}
	}

	var info windows.ByHandleFileInformation
	if err := windows.GetFileInformationByHandle(handle, &info); err != nil {
		_ = windows.CloseHandle(handle)

		return windows.InvalidHandle, 0, &fs.PathError{Op: "stat", Path: path, Err: err}
	}

	return handle, info.FileAttributes, nil
}

func isDirectory(attributes uint32) bool {
	return attributes&windows.FILE_ATTRIBUTE_DIRECTORY != 0 && attributes&windows.FILE_ATTRIBUTE_REPARSE_POINT == 0
}

func adminOwned(handle windows.Handle) (bool, error) {
	descriptor, err := windows.GetSecurityInfo(handle, windows.SE_FILE_OBJECT, windows.OWNER_SECURITY_INFORMATION)
	if err != nil {
		return false, err
	}

	owner, _, err := descriptor.Owner()
	if err != nil {
		return false, err
	}

	return owner != nil &&
		(owner.IsWellKnown(windows.WinLocalSystemSid) || owner.IsWellKnown(windows.WinBuiltinAdministratorsSid)), nil
}

// setSecurity writes the parts of sddl that parts selects to this object only.
// It does not touch the object's children.
func setSecurity(handle windows.Handle, path string, parts windows.SECURITY_INFORMATION, sddl string) error {
	descriptor, err := windows.SecurityDescriptorFromString(sddl)
	if err != nil {
		return fmt.Errorf("parse access list: %w", err)
	}
	if err := windows.SetKernelObjectSecurity(handle, parts, descriptor); err != nil {
		return &fs.PathError{Op: "restrict", Path: path, Err: err}
	}

	return nil
}

// enableRestorePrivilege lets this process change the access list of a file
// whose current list excludes it. SYSTEM and elevated administrators hold the
// privilege but have to enable it. For any other account this has no effect, and
// opening the tree then fails with access denied.
func enableRestorePrivilege() error {
	name, err := windows.UTF16PtrFromString("SeRestorePrivilege")
	if err != nil {
		return err
	}

	var token windows.Token
	if err := windows.OpenProcessToken(windows.CurrentProcess(), windows.TOKEN_ADJUST_PRIVILEGES|windows.TOKEN_QUERY, &token); err != nil {
		return err
	}
	defer func() { _ = token.Close() }()

	state := windows.Tokenprivileges{PrivilegeCount: 1}
	state.Privileges[0].Attributes = windows.SE_PRIVILEGE_ENABLED
	if err := windows.LookupPrivilegeValue(nil, name, &state.Privileges[0].Luid); err != nil {
		return err
	}

	return windows.AdjustTokenPrivileges(token, false, &state, 0, nil, nil)
}
