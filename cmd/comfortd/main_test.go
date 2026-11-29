// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"bytes"
	"io"
	"strings"
	"testing"
	"time"
)

func TestVersionFlag(t *testing.T) {
	var out bytes.Buffer
	if code := run([]string{"-version"}, &out); code != 0 {
		t.Fatalf("exit code = %d, want 0", code)
	}
	if got := out.String(); got != "dev\n" {
		t.Fatalf("stdout = %q, want %q", got, "dev\n")
	}
}

func TestEnvDuration(t *testing.T) {
	for _, name := range []string{"COMFORTD_POLL_INTERVAL", "COMFORTD_BACKSTOP"} {
		for _, tc := range []struct {
			desc, val string
			want      time.Duration
			wantErr   bool
		}{
			{"valid", "30s", 30 * time.Second, false},
			{"unparseable", "30", time.Minute, true},
			{"zero", "0s", time.Minute, true},
			{"negative", "-5s", time.Minute, true},
		} {
			t.Run(name+"/"+tc.desc, func(t *testing.T) {
				t.Setenv(name, tc.val)
				d := time.Minute
				err := envDuration(name, &d)
				if (err != nil) != tc.wantErr {
					t.Fatalf("err = %v, wantErr %v", err, tc.wantErr)
				}
				if err != nil && (!strings.Contains(err.Error(), name) || !strings.Contains(err.Error(), tc.val)) {
					t.Fatalf("error %q should name %s and %q", err, name, tc.val)
				}
				if d != tc.want {
					t.Fatalf("d = %v, want %v", d, tc.want)
				}
			})
		}
		t.Run(name+"/run", func(t *testing.T) {
			t.Setenv(name, "30")
			if code := run(nil, io.Discard); code != 2 {
				t.Fatalf("exit code = %d, want 2", code)
			}
		})
	}
}
