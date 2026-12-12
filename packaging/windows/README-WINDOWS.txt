Velum for Windows x64 (alpha)
=============================

Before starting
---------------
Verify the ZIP against SHA256SUMS from the same trusted release. In PowerShell,
use Get-FileHash .\velum-windows-x64.zip -Algorithm SHA256. Extract the complete
ZIP to a dedicated local directory on NTFS. Keep the DLLs, data and bin next
to velum.exe. The desktop GUI requires the Microsoft Visual C++ Redistributable
v14 for x64. If it is missing, use Microsoft's installer.
https://learn.microsoft.com/en-us/cpp/windows/latest-supported-vc-redist

Run velum.exe as your normal user. Only authorize elevation for a verified
package. The GUI uses a local service for TUN. Windows x64 sing-box embeds
Wintun 0.14.1. No separate Wintun DLL download is needed.

Install the service
-------------------
Use the service installation button in the GUI to request UAC elevation.
Alternatively, from an elevated PowerShell window in the extracted directory,
run ONE of these commands.

    .\scripts\install-windows-service.ps1 -Action install
    .\bin\velumd.exe --service install --tun

The installer registers the Velum service with delayed automatic startup.
It copies velumd.exe, sing-box.exe and xray.exe into the system ProgramData
known folder under Velum\bin. The service runs as LocalSystem by default.
The GUI authenticates to 127.0.0.1:27841 with the token in Velum\token under
that same known folder. SYSTEM and Administrators have full control. The
elevated installing identity receives read access. Using a different account
at the UAC prompt can leave the GUI user without access to the token.

The installer refuses unexpected existing files, unsafe permissions and
links. Do not repair a failure by granting broad access. For new binaries,
remove the old service first. See docs\windows-service-acl.md for the checks.

Remove the service
------------------
Disconnect first. From elevated PowerShell run ONE of these commands.

    .\scripts\install-windows-service.ps1 -Action uninstall
    .\bin\velumd.exe --service uninstall

The service token and user profiles are retained. Profiles can contain
plaintext credentials. Keep them private.

Scope and limitations
---------------------
This ZIP contains a Flutter GUI, Go daemon, sing-box 1.12.12 and Xray
26.10.31 for XHTTP. See LICENSE, NOTICE and bin\LICENSE.* for terms.
There is no MSI or kill switch. Normal connectivity can return after a crash.
Packaging checks do not verify GUI elevation, Wintun traffic or DNS and route
recovery. See docs\windows.md for runtime validation status.
