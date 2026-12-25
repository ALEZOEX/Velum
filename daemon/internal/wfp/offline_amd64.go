//go:build wfp_lab

package wfp

import (
	"crypto/rand"
	"encoding/base32"
	"encoding/binary"
	"errors"
	"fmt"
	"strings"
	"unsafe"
)

const (
	offlineProbe   = "velum-wfp-restart.exe"
	offlineWitness = "velum-wfp-witness.exe"
)

// The offline experiment can only narrow the hosted app-only block to the
// verified software loopback interface. Both conditions must survive BFE.
type loopbackPolicy struct {
	*policy
	luid uint64
}

func (p loopbackPolicy) filter(slot int) *filter0 {
	f := p.policy.filter(slot)
	conditions := [2]condition0{
		*f.conditions,
		{localInterface, matchEqual, value0{fwpUint64, unsafe.Pointer(&p.luid)}},
	}
	f.conditions, f.count = &conditions[0], 2
	return f
}

func (p loopbackPolicy) checkFilter(slot int, f *filter0) error {
	if p.luid == 0 || f == nil || f.conditions == nil || f.count != 2 {
		return errors.New("expected both App ID and loopback conditions")
	}
	conditions := unsafe.Slice(f.conditions, f.count)
	app, link := &conditions[0], &conditions[1]
	if app.field == localInterface {
		app, link = link, app
	}
	if link.field != localInterface || link.match != matchEqual || link.value.kind != fwpUint64 ||
		link.value.data == nil || *(*uint64)(link.value.data) != p.luid {
		return fmt.Errorf("loopback condition mismatch (fieldMatch=%t matchType=%d valueType=%d)", link.field == localInterface, link.match, link.value.kind)
	}
	// Reuse the full original ownership, action, weight and App ID checks.
	single := *f
	single.count, single.conditions = 1, app
	return p.policy.checkFilter(slot, &single)
}

// No CI aliases, implicit fallback or hosted context are accepted here.
func offlineEnvironment(env []string) error {
	var allowed bool
	for _, entry := range env {
		key, value, _ := strings.Cut(entry, "=")
		key = strings.ToUpper(key)
		if key == "CI" || strings.HasPrefix(key, "GITHUB_") || strings.HasPrefix(key, "RUNNER_") ||
			key == "TF_BUILD" || key == "GITLAB_CI" || key == "VELUM_WFP_CHILD" {
			return errors.New("offline WFP experiment forbidden in CI")
		}
		if key == "VELUM_WFP_TEST_VM" {
			if allowed || value != "offline-console-snapshot" {
				return errors.New("invalid offline WFP opt-in")
			}
			allowed = true
		}
	}
	if !allowed {
		return errors.New("requires an offline disposable VM, hypervisor console and snapshot")
	}
	return nil
}

type restartEpoch struct {
	boot [16]byte
	bfe  uint64 // Creation FILETIME of the process that is currently hosting BFE.
}

func (e restartEpoch) valid() bool { return e.boot != [16]byte{} && e.bfe != 0 }

// The console receipt has no paths, keys, SIDs or policy parameters. Its
// entire canonical representation is bound into each object's providerData.
func offlineReceipt(phase, receipt string, now restartEpoch) (string, error) {
	var data [40]byte // 128 random bits, boot identifier, BFE host creation time
	invalid := errors.New("invalid offline WFP phase or receipt")
	switch phase {
	case "before-windows", "before-bfe":
		if receipt != "" || !now.valid() {
			return "", invalid
		}
		if _, err := rand.Read(data[:16]); err != nil {
			return "", err
		}
		if [16]byte(data[:16]) == [16]byte{} {
			return "", invalid
		}
		copy(data[16:32], now.boot[:])
		binary.LittleEndian.PutUint64(data[32:], now.bfe)
		return "v1-" + strings.TrimPrefix(phase, "before-") + "-" + base32.StdEncoding.EncodeToString(data[:]), nil
	case "after-windows", "after-bfe", "cleanup":
	default:
		return "", invalid
	}
	kind, encoded, ok := strings.Cut(strings.TrimPrefix(receipt, "v1-"), "-")
	if !ok || !strings.HasPrefix(receipt, "v1-") || kind != "windows" && kind != "bfe" ||
		len(encoded) != base32.StdEncoding.EncodedLen(len(data)) {
		return "", invalid
	}
	n, err := base32.StdEncoding.Decode(data[:], []byte(encoded))
	if err != nil || n != len(data) || base32.StdEncoding.EncodeToString(data[:]) != encoded {
		return "", invalid
	}
	before := restartEpoch{boot: [16]byte(data[16:32]), bfe: binary.LittleEndian.Uint64(data[32:])}
	if !before.valid() || [16]byte(data[:16]) == [16]byte{} {
		return "", invalid
	}
	if phase == "cleanup" {
		return receipt, nil // Still requires all three objects in the removal transaction.
	}
	if !now.valid() || phase != "after-"+kind {
		return "", invalid
	}
	if kind == "windows" && before.boot == now.boot {
		return "", errors.New("no new Windows boot observed")
	}
	if kind == "bfe" && (before.boot != now.boot || now.bfe <= before.bfe) {
		return "", errors.New("no newer BFE host process in the same Windows boot")
	}
	return receipt, nil
}

func offlineGeneration(receipt string, image [32]byte, luid uint64) string {
	return fmt.Sprintf("offline/%s/%x/%d", receipt, image, luid)
}
