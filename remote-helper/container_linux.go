package main

import (
	"os"

	"golang.org/x/sys/unix"
)

// Container launch has its own fixed layout; SSH installation checks never change.
func openContainerDirectory() (int, error) {
	executable, err := os.Readlink("/proc/self/exe")
	if err != nil {
		return -1, err
	}
	if executable != "/fusion-remote-helper" || os.Geteuid() != 65532 || os.Getegid() != 65532 {
		return -1, unix.EACCES
	}
	var binary unix.Stat_t
	if unix.Stat(executable, &binary) != nil || binary.Mode != unix.S_IFREG|0555 || binary.Uid != 0 || binary.Gid != 0 || binary.Nlink != 1 {
		return -1, unix.EACCES
	}
	// Open the fixed mount directly: this one private tmpfs may cross a mount boundary.
	directory, err := openRoot("/run/fusion-helper")
	if err != nil {
		return -1, err
	}
	defer directory.close()
	fd, err := openPrivateDirectory(directory.root, ".")
	if err != nil {
		return -1, err
	}
	var info unix.Stat_t
	if unix.Fstat(fd, &info) != nil || info.Gid != 65532 {
		unix.Close(fd)
		return -1, unix.EACCES
	}
	return fd, nil
}
