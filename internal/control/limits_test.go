// SPDX-License-Identifier: GPL-3.0-or-later

package control

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/hughobrien/comfortd/internal/history"
	"github.com/hughobrien/comfortd/internal/store"
)

type fakeLimits struct {
	calls [][3]any
	err   error
}

func (f *fakeLimits) SetLimits(_ context.Context, serial string, lo, hi float64) error {
	f.calls = append(f.calls, [3]any{serial, lo, hi})
	return f.err
}

func TestSetLimits(t *testing.T) {
	prof, err := os.ReadFile("../../pkg/kumo/kumotest/fixtures/profile_house.json") // cool 19-30, heat 10-28
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name      string
		lo, hi    float64
		sendErr   error
		wantCalls int
		wantErr   error
	}{
		{"ok", 19, 24, nil, 1, nil},
		{"half steps", 19.5, 24.5, nil, 1, nil},
		{"floor below profile cool min", 18, 24, nil, 0, ErrInvalid},
		{"ceiling above profile heat max", 19, 29, nil, 0, ErrInvalid},
		{"floor not below ceiling", 24, 24, nil, 0, ErrInvalid},
		{"not a half step", 19.3, 24, nil, 0, ErrInvalid},
		{"cloud refuses", 19, 24, errors.New("boom"), 1, errors.New("boom")},
	} {
		t.Run(tc.name, func(t *testing.T) {
			st := store.New([]store.Unit{{Slug: "house", Serial: "SER"}})
			if err := st.Put("house", store.EndpointProfile, prof, time.Now()); err != nil {
				t.Fatal(err)
			}
			if err := st.Put("house", store.EndpointStatus, []byte(`{"minSetPoint":19.5,"maxSetPoint":28}`), time.Now()); err != nil {
				t.Fatal(err)
			}
			f := &fakeLimits{err: tc.sendErr}
			o := Options{Store: st, Limits: f}
			err := New(o).SetLimits(context.Background(), "house", tc.lo, tc.hi, "ui")
			if (err == nil) != (tc.wantErr == nil) || (tc.wantErr != nil && tc.sendErr == nil && !errors.Is(err, tc.wantErr)) {
				t.Fatalf("err %v, want %v", err, tc.wantErr)
			}
			if len(f.calls) != tc.wantCalls {
				t.Fatalf("calls %v", f.calls)
			}
			if tc.wantCalls == 1 && f.calls[0] != [3]any{"SER", tc.lo, tc.hi} {
				t.Fatalf("sent %v", f.calls[0])
			}
		})
	}
}

type blockingPrefs struct {
	started chan struct{}
	release chan struct{}
	active  atomic.Int32
	overlap atomic.Bool
	on      bool
}

func (b *blockingPrefs) MinMaxEnabled(context.Context) (bool, error) { return b.on, nil }

func (b *blockingPrefs) SetMinMaxEnabled(ctx context.Context, on bool) error {
	if b.active.Add(1) > 1 {
		b.overlap.Store(true)
	}
	defer b.active.Add(-1)
	if b.started != nil {
		select {
		case b.started <- struct{}{}:
		default:
		}
	}
	if b.release != nil {
		select {
		case <-b.release:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	b.on = on
	return nil
}

func TestSetLimitsOnDetachedSerializedAndLogged(t *testing.T) {
	st := store.New([]store.Unit{{Slug: "office", Serial: "S1"}, {Slug: "house", Serial: "S2"}})
	hist, err := history.Open(filepath.Join(t.TempDir(), "h.jsonl"), history.DefaultMaxBytes)
	if err != nil {
		t.Fatal(err)
	}
	defer hist.Close()
	bp := &blockingPrefs{started: make(chan struct{}, 2), release: make(chan struct{})}
	ctl := New(Options{Store: st, History: hist, Limits: &fakeLimits{}, Prefs: bp})

	ctx, cancel := context.WithCancel(context.Background())
	var wg sync.WaitGroup
	errs := make([]error, 2)
	wg.Add(2)
	go func() {
		defer wg.Done()
		errs[0] = ctl.SetLimitsOn(ctx, "office", true)
	}()
	<-bp.started
	cancel() // request cancelled mid-flight; detached write must still finish
	go func() {
		defer wg.Done()
		errs[1] = ctl.SetLimitsOn(context.Background(), "house", false)
	}()
	time.Sleep(20 * time.Millisecond)
	close(bp.release)
	wg.Wait()

	if errs[0] != nil || errs[1] != nil {
		t.Fatalf("errs = %v", errs)
	}
	if bp.overlap.Load() {
		t.Fatal("SetMinMaxEnabled calls overlapped")
	}
	recs := hist.Recent("", 10)
	if len(recs) != 2 || recs[0].Endpoint != "preferences" || recs[1].Endpoint != "preferences" {
		t.Fatalf("history records = %+v", recs)
	}
}
