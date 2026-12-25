package main

import (
	"errors"
	"os"
	"path/filepath"
	"sync/atomic"

	"github.com/sagernet/sing-box/experimental/libbox"
)

// A platform log writer implicitly enables libbox cache.db even with logging
// disabled. Never let the Android process resolve it relative to "/".
func setupPlatform(privateDir string) error {
	if !filepath.IsAbs(privateDir) || filepath.Clean(privateDir) != privateDir || privateDir == "/" {
		return errors.New("invalid app storage")
	}
	work := filepath.Join(privateDir, "libbox")
	if err := os.MkdirAll(work, 0700); err != nil {
		return err
	}
	return libbox.Setup(&libbox.SetupOptions{BasePath: privateDir, WorkingPath: work, TempPath: work, FixAndroidStack: true})
}

// Android owns link selection and the original descriptor. libbox duplicates it
// in OpenTun. Its outbound socket hook runs before connect, including UDP.
type androidPlatform struct {
	fd         int32
	name       string
	index, mtu int32
	protect    func(int32) bool
	closed     atomic.Bool
}

var _ libbox.PlatformInterface = (*androidPlatform)(nil)

func (*androidPlatform) UsePlatformAutoDetectInterfaceControl() bool { return true }

// A dial can outlive its session. The JNI callback uses the current Android
// route, so reject both late calls and success returned after a handover.
func (p *androidPlatform) protectSocket(fd int32) bool {
	return fd >= 0 && p.protect != nil && !p.closed.Load() && p.protect(fd) && !p.closed.Load()
}

func (p *androidPlatform) AutoDetectInterfaceControl(fd int32) error {
	if !p.protectSocket(fd) {
		return errors.New("Android refused socket protection")
	}
	return nil
}
func (p *androidPlatform) OpenTun(libbox.TunOptions) (int32, error) {
	if p.closed.Load() || p.fd < 0 {
		return -1, errors.New("VPN descriptor unavailable")
	}
	return p.fd, nil
}

// No raw core logs or package inspection. Connectivity
// callbacks and network-specific DNS are handled by the VpnService.
func (*androidPlatform) LocalDNSTransport() libbox.LocalDNSTransport { return nil }
func (*androidPlatform) WriteLog(string)                             {}
func (*androidPlatform) UseProcFS() bool                             { return false }
func (*androidPlatform) FindConnectionOwner(int32, string, int32, string, int32) (int32, error) {
	return -1, os.ErrPermission
}
func (*androidPlatform) PackageNameByUid(int32) (string, error) { return "", os.ErrPermission }
func (*androidPlatform) UIDByPackageName(string) (int32, error) { return -1, os.ErrPermission }

// With auto_detect_interface libbox selects an interface before calling
// protect(). Expose only the physical network selected for this session.
// A link change is a new session, never a global in-place iterator mutation.
func (p *androidPlatform) StartDefaultInterfaceMonitor(listener libbox.InterfaceUpdateListener) error {
	if p.index <= 0 || p.name == "" {
		return errors.New("no physical network")
	}
	listener.UpdateDefaultInterface(p.name, p.index, false, false)
	return nil
}
func (*androidPlatform) CloseDefaultInterfaceMonitor(libbox.InterfaceUpdateListener) error {
	return nil
}

type singleLink struct{ link *libbox.NetworkInterface }

func (s *singleLink) HasNext() bool { return s.link != nil }
func (s *singleLink) Next() *libbox.NetworkInterface {
	link := s.link
	s.link = nil
	return link
}
func (p *androidPlatform) GetInterfaces() (libbox.NetworkInterfaceIterator, error) {
	if p.index <= 0 || p.name == "" {
		return nil, errors.New("no physical network")
	}
	return &singleLink{link: &libbox.NetworkInterface{
		Name: p.name, Index: p.index, MTU: p.mtu, Type: libbox.InterfaceTypeOther,
		Flags: 0x1 | 0x40, // Android IFF_UP | IFF_RUNNING
	}}, nil
}
func (*androidPlatform) UnderNetworkExtension() bool                 { return false }
func (*androidPlatform) IncludeAllNetworks() bool                    { return false }
func (*androidPlatform) ReadWIFIState() *libbox.WIFIState            { return nil }
func (*androidPlatform) SystemCertificates() libbox.StringIterator   { return nil }
func (*androidPlatform) ClearDNSCache()                              {}
func (*androidPlatform) SendNotification(*libbox.Notification) error { return os.ErrPermission }
