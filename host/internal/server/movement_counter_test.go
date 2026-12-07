package server

import (
	"bytes"
	"strconv"
	"testing"
	"time"

	"github.com/EdmundLimBoEn/stage-wand/host/internal/protocol"
)

type movementOutput struct {
	bytes.Buffer
	syncs int
}

func (o *movementOutput) Sync() error {
	o.syncs++
	return nil
}

func TestMovementCounterInTestServerMode(t *testing.T) {
	output, count := driveMovementCounter(t, true)
	if got := output.String(); got != "MOVES 200\nMOVES 400\n" {
		t.Fatalf("counter output = %q", got)
	}
	if output.syncs != 2 || count != 401 {
		t.Fatalf("syncs = %d, count = %d", output.syncs, count)
	}
}

func TestMovementCounterDisabledInProduction(t *testing.T) {
	output, count := driveMovementCounter(t, false)
	if output.Len() != 0 || output.syncs != 0 || count != 0 {
		t.Fatalf("unexpected counter output = %q, syncs = %d, count = %d", output.String(), output.syncs, count)
	}
}

func driveMovementCounter(t *testing.T, testServer bool) (*movementOutput, int) {
	t.Helper()
	cfg := DefaultConfig()
	cfg.Ports = []int{0}
	cfg.TestServer = testServer
	commands := make(chan protocol.Command, 401)
	srv := New(NewSession("0000"), cfg, func(command protocol.Command) { commands <- command })
	output := &movementOutput{}
	srv.moveOutput = output
	t.Cleanup(func() { srv.Close() })
	port, err := srv.Start()
	if err != nil {
		t.Fatal(err)
	}
	conn := dial(t, "ws://127.0.0.1:"+strconv.Itoa(port)+"/")
	if err := conn.WriteJSON(map[string]string{"t": "auth", "code": "0000"}); err != nil {
		t.Fatal(err)
	}
	if readJSON(t, conn, time.Second)["t"] != "status" {
		t.Fatal("auth failed")
	}
	for i := 0; i < 401; i++ {
		if err := conn.WriteJSON(map[string]any{"t": "move", "dx": 1, "dy": 0}); err != nil {
			t.Fatal(err)
		}
	}
	deadline := time.After(3 * time.Second)
	for i := 0; i < 401; i++ {
		select {
		case command := <-commands:
			if _, ok := command.(protocol.Move); !ok {
				t.Fatalf("unexpected command %T", command)
			}
		case <-deadline:
			t.Fatalf("received only %d moves", i)
		}
	}
	return output, srv.moves
}
