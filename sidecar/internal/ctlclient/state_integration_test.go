package ctlclient_test

import (
	"bytes"
	"encoding/json"
	"errors"
	"net"
	"testing"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/control"
	"github.com/rderaison/bromure/sidecar/internal/ctlclient"
	"github.com/rderaison/bromure/sidecar/internal/panes"
	"github.com/rderaison/bromure/sidecar/internal/paths"
	"github.com/rderaison/bromure/sidecar/internal/sessions"
)

type state = map[string]any

func TestTrayAndControl(t *testing.T) {
	paths.SetDataDirForTest(t.TempDir())
	engine := sessions.New(func() (panes.Client, error) { return nil, errors.New("no panes") })
	api := control.API{Engine: engine}
	server := control.Server{Route: api.Route}
	c, s := net.Pipe()
	defer c.Close()
	var m ctlclient.StateMirror
	updates := make(chan struct{}, 1)
	go server.ServeConn(s)
	go m.Subscribe(c, updates)
	wait := func() state {
		select {
		case <-updates:
			return m.Load()
		case <-time.After(4 * time.Second):
			t.Fatal("no update")
			return nil
		}
	}
	first := wait()
	if first["supportsPush"] != true {
		t.Fatal(first)
	}
	for _, items := range [][]any{{state{"id": "a"}}, {state{"id": "b"}}, {}} {
		api.Route(&control.Request{Method: "POST", Path: "/grid-layout", Body: state{"cells": items}})
		current := wait()
		cells := current["gridLayout"].(state)["cells"]
		got, _ := json.Marshal(cells)
		want, _ := json.Marshal(items)
		if !bytes.Equal(got, want) {
			t.Fatalf("got %s, want %s", got, want)
		}
		if len(first["gridLayout"].(state)["cells"].([]any)) != 0 {
			t.Fatal("mutated a previous snapshot")
		}
	}
}
