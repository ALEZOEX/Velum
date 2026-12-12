package main

import (
	"errors"
	"github.com/sagernet/sing-box/experimental/libbox"
	"os"
)

// Android owns link selection and the original descriptor. libbox duplicates it
// in OpenTun. Its outbound socket hook runs before connect, including UDP.
type androidPlatform struct {
	fd      int32
	protect func(int32) bool
}

var _ libbox.PlatformInterface = (*androidPlatform)(nil)

func (*androidPlatform) UsePlatformAutoDetectInterfaceControl() bool { return true }
func (p *androidPlatform) AutoDetectInterfaceControl(fd int32) error {
	if fd < 0 || p.protect == nil || !p.protect(fd) {
		return errors.New("Android refused socket protection")
	}
	return nil
}
func (p *androidPlatform) OpenTun(libbox.TunOptions) (int32, error) {
	if p.fd < 0 {
		return -1, errors.New("VPN descriptor unavailable")
	}
	return p.fd, nil
}

// No raw core logs, package inspection or interface enumeration. Connectivity
// callbacks and network-specific DNS are handled by the VpnService.
func (*androidPlatform) LocalDNSTransport() libbox.LocalDNSTransport { return nil }
func (*androidPlatform) WriteLog(string)                             {}
func (*androidPlatform) UseProcFS() bool                             { return false }
func (*androidPlatform) FindConnectionOwner(int32, string, int32, string, int32) (int32, error) {
	return -1, os.ErrPermission
}
func (*androidPlatform) PackageNameByUid(int32) (string, error) { return "", os.ErrPermission }
func (*androidPlatform) UIDByPackageName(string) (int32, error) { return -1, os.ErrPermission }
func (*androidPlatform) StartDefaultInterfaceMonitor(libbox.InterfaceUpdateListener) error {
	return nil
}
func (*androidPlatform) CloseDefaultInterfaceMonitor(libbox.InterfaceUpdateListener) error {
	return nil
}
func (*androidPlatform) GetInterfaces() (libbox.NetworkInterfaceIterator, error) { return nil, nil }
func (*androidPlatform) UnderNetworkExtension() bool                             { return false }
func (*androidPlatform) IncludeAllNetworks() bool                                { return false }
func (*androidPlatform) ReadWIFIState() *libbox.WIFIState                        { return nil }
func (*androidPlatform) SystemCertificates() libbox.StringIterator               { return nil }
func (*androidPlatform) ClearDNSCache()                                          {}
func (*androidPlatform) SendNotification(*libbox.Notification) error             { return os.ErrPermission }
