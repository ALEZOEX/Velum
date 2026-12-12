//go:build wfp_lab

package wfp

import (
	"bufio"
	"errors"
	"io"
	"net"
	"os"
	"testing"
	"time"

	"golang.org/x/sys/windows"
)

// These opt-in tests are separate processes. See docs/windows-guard.md for
// the private two-VM network, echo servers and independent witness.
func requireLab(t *testing.T) {
	t.Helper()
	if os.Getenv("VELUM_WFP_TEST_VM") != "isolated" {
		t.Fatal("requires a disposable isolated Windows VM")
	}
}

func TestLabOwner(t *testing.T) {
	requireLab(t)
	iface, err := net.InterfaceByName("Velum")
	if err != nil {
		t.Fatal(err)
	}
	row := windows.MibIfRow2{InterfaceIndex: uint32(iface.Index)}
	if err = windows.GetIfEntry2Ex(windows.MibIfEntryNormal, &row); err != nil {
		t.Fatal(err)
	}
	guard, err := OpenProbe(t.Context(), row.InterfaceLuid)
	if guard != nil {
		t.Cleanup(func() {
			if err := guard.Close(); err != nil {
				t.Errorf("close WFP session: %v", err)
			}
		})
	}
	if err != nil {
		t.Fatal(err)
	}
	t.Logf("installed for this executable, LUID=%#x. Press Enter to close the session.", row.InterfaceLuid)
	if _, err := bufio.NewReader(os.Stdin).ReadString('\n'); err != nil {
		t.Fatal(err)
	}
}

func TestLabConnections(t *testing.T) {
	requireLab(t)
	want := os.Getenv("VELUM_WFP_EXPECT")
	if want != "echo" && want != "denied" {
		t.Fatal("choose echo or denied for this phase")
	}
	for _, target := range []string{"198.19.0.2:8080", "[fd00:19::2]:8080"} {
		for _, network := range []string{"tcp", "udp"} {
			t.Run(network+"-"+target, func(t *testing.T) {
				err := echo(network, target)
				// Neither a timeout nor a lost route proves that WFP denied a flow.
				if want == "denied" {
					if !errors.Is(err, windows.WSAEACCES) {
						t.Fatalf("expected WSAEACCES, got %v", err)
					}
				} else if err != nil {
					t.Fatal(err)
				}
			})
		}
	}
}

func echo(network, target string) error {
	const message = "velum-wfp-lab\n"
	deadline := time.Now().Add(4 * time.Second)
	d := net.Dialer{Deadline: deadline}
	c, err := d.Dial(network, target)
	if err != nil {
		return err
	}
	defer c.Close()
	if err = c.SetDeadline(deadline); err != nil {
		return err
	}
	if _, err = io.WriteString(c, message); err != nil {
		return err
	}
	var reply [len(message)]byte
	if _, err = io.ReadFull(c, reply[:]); err != nil {
		return err
	}
	if string(reply[:]) != message {
		return errors.New("unexpected echo response")
	}
	return nil
}
