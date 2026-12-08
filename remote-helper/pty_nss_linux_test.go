package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestPTYNSSFallback(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USER", "nss-fixture")
	t.Setenv("LOGNAME", "ssh-login-fixture")
	t.Setenv("PATH", "/fixture/bin:/usr/bin:/bin")
	t.Setenv("LANG", "C.UTF-8")
	t.Setenv("LC_CTYPE", "C.UTF-8")
	t.Setenv("BASH_ENV", "/untrusted")
	t.Setenv("ENV", "/untrusted")
	t.Setenv("FUSION_UNLISTED_ENV", "untrusted")
	shells := filepath.Join(t.TempDir(), "shells")
	if err := os.WriteFile(shells, []byte("/bin/bash\n/bin/sh\n"), 0600); err != nil {
		t.Fatal(err)
	}
	nonExecutable := filepath.Join(t.TempDir(), "shell")
	if err := os.WriteFile(nonExecutable, []byte("fixture"), 0600); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct{ name, shell, shells, want string }{
		{"listed", "/bin/bash", shells, "/bin/bash"},
		{"unlisted", "/usr/bin/bash", shells, "/bin/sh"},
		{"missing-list", "/bin/bash", shells + "-absent", "/bin/sh"},
		{"relative", "bash", shells, "/bin/sh"},
		{"missing-shell", "/missing-shell", shells, "/bin/sh"},
		{"directory", home, shells, "/bin/sh"},
		{"not-executable", nonExecutable, shells, "/bin/sh"},
		{"empty", "", shells, "/bin/sh"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("SHELL", tc.shell)
			cmd, err := ptyLoginCommandFrom(strings.NewReader(""), 42, tc.shells)
			if err != nil {
				t.Fatal(err)
			}
			if cmd.Path != tc.want || len(cmd.Args) != 2 || cmd.Args[0] != "-"+filepath.Base(tc.want) || cmd.Args[1] != "-i" || cmd.Dir != home {
				t.Fatal("NSS fallback did not preserve interactive login invocation and home")
			}
			want := map[string]string{
				"HOME": home, "USER": "nss-fixture", "LOGNAME": "ssh-login-fixture", "SHELL": tc.want,
				"TERM": "xterm-256color", "PATH": "/fixture/bin:/usr/bin:/bin", "LANG": "C.UTF-8", "LC_CTYPE": "C.UTF-8",
			}
			for _, entry := range cmd.Env {
				key, value, _ := strings.Cut(entry, "=")
				if expected, found := want[key]; found {
					if value != expected {
						t.Fatalf("unexpected value for %s", key)
					}
					delete(want, key)
				} else if !strings.HasPrefix(key, "LC_") {
					t.Fatalf("unexpected inherited environment key %s", key)
				}
			}
			if len(want) != 0 {
				t.Fatal("missing expected login environment")
			}
		})
	}
}

func TestPTYNSSFallbackValidation(t *testing.T) {
	t.Setenv("HOME", "/fixture-home")
	t.Setenv("USER", "nss-fixture")
	t.Setenv("LOGNAME", "nss-fixture")
	t.Setenv("SHELL", "/bin/bash")
	for _, tc := range []struct{ name, key, value string }{
		{"relative-home", "HOME", "relative"},
		{"empty-home", "HOME", ""},
		{"empty-user", "USER", ""},
		{"empty-logname", "LOGNAME", ""},
		{"newline-home", "HOME", "/fixture\nhome"},
		{"newline-user", "USER", "fixture\nuser"},
		{"newline-logname", "LOGNAME", "fixture\rname"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv(tc.key, tc.value)
			if _, err := ptyLoginCommandFrom(strings.NewReader(""), 42, "/etc/shells"); err == nil {
				t.Fatal("invalid SSH account environment accepted")
			}
		})
	}
	for _, passwd := range []string{
		"fixture:x:42:42::relative:/bin/bash\n",
		strings.Repeat("x", 65537),
	} {
		if _, err := ptyLoginCommandFrom(strings.NewReader(passwd), 42, "/etc/shells"); err == nil {
			t.Fatal("passwd error incorrectly used NSS fallback")
		}
	}
	cmd, err := ptyLoginCommandFrom(strings.NewReader("local-fixture:x:42:42::/local-home:/bin/sh\n"), 42, "/etc/shells")
	if err != nil || cmd.Dir != "/local-home" {
		t.Fatal("local passwd account did not take precedence")
	}
	for _, expected := range []string{"HOME=/local-home", "USER=local-fixture", "LOGNAME=local-fixture", "SHELL=/bin/sh"} {
		found := false
		for _, entry := range cmd.Env {
			found = found || entry == expected
		}
		if !found {
			t.Fatal("local passwd environment did not take precedence")
		}
	}
}
