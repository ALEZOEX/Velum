package wfp

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"testing"
)

type streamObservation struct {
	written        int
	writeErr       error
	data           []byte
	readErr        error
	classifiedDrop bool
}

// A TCP reset can originate from either endpoint. Like a successful local
// write followed by silence, it requires independent evidence from BFE.
func (o streamObservation) check(payload []byte, denied, reset, abort error) error {
	if denied == nil {
		if o.writeErr != nil || o.written != len(payload) || o.readErr != nil || !bytes.Equal(o.data, payload) {
			return fmt.Errorf("TCP delivery mismatch: sent %d/%d (%v), received %d (%v)", o.written, len(payload), o.writeErr, len(o.data), o.readErr)
		}
		return nil
	}
	broken := func(err error) bool {
		return err != nil && (errors.Is(err, reset) || errors.Is(err, abort))
	}
	if len(o.data) != 0 || !(errors.Is(o.readErr, os.ErrDeadlineExceeded) || broken(o.readErr)) {
		return fmt.Errorf("expected no TCP data, received %d bytes: %v", len(o.data), o.readErr)
	}
	if o.written == 0 && errors.Is(o.writeErr, denied) {
		return nil
	}
	if o.classifiedDrop && (o.written == len(payload) && o.writeErr == nil || o.written == 0 && broken(o.writeErr)) {
		return nil
	}
	return fmt.Errorf("missing TCP denial or matching classify drop: sent %d/%d (%v), read: %v", o.written, len(payload), o.writeErr, o.readErr)
}

func TestHostedStreamEvidence(t *testing.T) {
	payload := []byte("abc")
	denied, reset, abort := errors.New("access denied"), errors.New("reset"), errors.New("aborted")
	timeout := os.ErrDeadlineExceeded
	for _, tc := range []struct {
		name string
		want error
		obs  streamObservation
		ok   bool
	}{
		{"delivered", nil, streamObservation{written: 3, data: payload}, true},
		{"wrong phase", nil, streamObservation{written: 3, data: []byte("abd")}, false},
		{"truncated", nil, streamObservation{written: 3, data: payload[:1], readErr: io.ErrUnexpectedEOF}, false},
		{"send denied", denied, streamObservation{writeErr: fmt.Errorf("send: %w", denied), readErr: timeout}, true},
		{"accepted then dropped", denied, streamObservation{written: 3, readErr: timeout, classifiedDrop: true}, true},
		{"dropped then reset", denied, streamObservation{written: 3, readErr: fmt.Errorf("recv: %w", reset), classifiedDrop: true}, true},
		{"reset both ends", denied, streamObservation{writeErr: abort, readErr: reset, classifiedDrop: true}, true},
		{"unconfirmed reset", denied, streamObservation{writeErr: abort, readErr: reset}, false},
		{"timeout alone", denied, streamObservation{written: 3, readErr: timeout}, false},
		{"EOF", denied, streamObservation{written: 3, readErr: io.EOF, classifiedDrop: true}, false},
		{"partial send", denied, streamObservation{written: 1, writeErr: abort, readErr: reset, classifiedDrop: true}, false},
		{"unexpected send error", denied, streamObservation{writeErr: os.ErrClosed, readErr: timeout, classifiedDrop: true}, false},
		{"unexpected read error", denied, streamObservation{writeErr: denied, readErr: os.ErrClosed}, false},
		{"one byte leaked", denied, streamObservation{written: 3, data: payload[:1], readErr: reset, classifiedDrop: true}, false},
		{"denied with data", denied, streamObservation{writeErr: denied, data: payload, readErr: timeout}, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if err := tc.obs.check(payload, tc.want, reset, abort); (err == nil) != tc.ok {
				t.Fatalf("want accepted=%t, got %v", tc.ok, err)
			}
		})
	}
}
