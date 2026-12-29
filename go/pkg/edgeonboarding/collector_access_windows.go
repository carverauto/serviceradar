//go:build windows

package edgeonboarding

// Windows enrollment uses the calling account, checked by opening the file.
func (owner fileOwner) canReadCert(_ string) bool {
	return !owner.assign
}

func (owner fileOwner) canTraverseDir(_ string) bool {
	return !owner.assign
}
