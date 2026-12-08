package main

import "testing"

func TestLaunchArgumentsKeepModesSeparate(t *testing.T) {
	for _, args := range [][]string{nil, {"--container"}, {"--root", "/project", "--container"}, {"--idle", "--root", "/project"}, {"--container", "--idle"}, {"--container", "--lock-dir", "/tmp", "--root", "/project"}} {
		if _, _, _, err := launchArguments(args); err == nil {
			t.Fatalf("accepted mixed or configurable layout: %q", args)
		}
	}
	for _, root := range []string{"/project", "/space ' quoted", "--container"} {
		for _, container := range []bool{false, true} {
			args := []string{"--root", root}
			if container {
				args = append([]string{"--container"}, args...)
			}
			got, mode, idle, err := launchArguments(args)
			if err != nil || got != root || mode != container || idle {
				t.Fatalf("incorrect literal root or mode: %q", args)
			}
		}
	}
	if root, container, idle, err := launchArguments([]string{"--idle"}); err != nil || root != "" || container || !idle {
		t.Fatal("idle launch rejected")
	}
}

func TestContainerModeRefusesTestExecutableOutsideFixedLayout(t *testing.T) {
	if fd, err := openContainerDirectory(); err == nil {
		t.Fatalf("test executable accepted as fixed container helper: %d", fd)
	}
	if fd, err := openInstallDirectory(); err == nil {
		t.Fatalf("test executable accepted as SSH installation: %d", fd)
	}
}
