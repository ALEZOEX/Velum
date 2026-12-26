#include "qr_file.h"

#include <windows.h>
#include <winternl.h>

#include <memory>

namespace {

using Handle = std::unique_ptr<void, decltype(&CloseHandle)>;

bool IsLocalDiskEntry(HANDLE handle, bool directory) {
  BY_HANDLE_FILE_INFORMATION info{};
  constexpr DWORD excluded =
      FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_OFFLINE |
      FILE_ATTRIBUTE_RECALL_ON_OPEN | FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS;
  return GetFileType(handle) == FILE_TYPE_DISK &&
         GetFileInformationByHandle(handle, &info) &&
         ((info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) == directory &&
         (info.dwFileAttributes & excluded) == 0;
}

}  // namespace

std::vector<uint8_t> ReadLocalQrFile(const std::string& path, QrFileError* error) {
  if (error) *error = {};
  const auto reject = [error](const char* stage, uint32_t code = 0) {
    if (error) *error = {stage, code};
    return std::vector<uint8_t>{};
  };
  if (path.size() < 7 || path.size() > 32767 || path[1] != ':' ||
      path[2] != '\\' || path.find_first_of("/:", 2) != std::string::npos ||
      path.find('\0') != std::string::npos ||
      !((path[0] >= 'A' && path[0] <= 'Z') ||
        (path[0] >= 'a' && path[0] <= 'z'))) {
    return reject("path");
  }
  std::wstring wide(path.size(), L'\0');
  const int count = MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, path.data(), static_cast<int>(path.size()),
      wide.data(), static_cast<int>(wide.size()));
  if (count < 7 || _wcsicmp(wide.c_str() + count - 4, L".png") != 0) {
    return reject("extension");
  }
  wide.resize(count);

  // Anchor traversal to a local volume GUID, never a UNC or mapped drive.
  const auto mount = wide.substr(0, 3);
  const UINT drive = GetDriveTypeW(mount.c_str());
  if (drive != DRIVE_FIXED && drive != DRIVE_REMOVABLE &&
      drive != DRIVE_CDROM && drive != DRIVE_RAMDISK) {
    return reject("drive", drive);
  }
  wchar_t volume[MAX_PATH]{};
  if (!GetVolumeNameForVolumeMountPointW(mount.c_str(), volume, MAX_PATH)) {
    return reject("volume", GetLastError());
  }
  constexpr DWORD sharing =
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;
  HANDLE root = CreateFileW(
      volume, FILE_TRAVERSE | FILE_READ_ATTRIBUTES, sharing, nullptr,
      OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
      nullptr);
  if (root == INVALID_HANDLE_VALUE) return reject("root", GetLastError());
  Handle entry(root, CloseHandle);
  if (!IsLocalDiskEntry(root, true)) return reject("root attributes");

  // NtOpenFile takes a directory handle. Open exactly one child at a time,
  // so a replaced ancestor can never redirect a subsequent open.
  size_t start = 3;
  for (;;) {
    const auto end = wide.find(L'\\', start);
    const auto length = (end == std::wstring::npos ? wide.size() : end) - start;
    if (length == 0 || wide[start + length - 1] == L'.' ||
        wide[start + length - 1] == L' ') {
      return reject("component");
    }
    const bool last = end == std::wstring::npos;
    UNICODE_STRING name{};
    name.Length = name.MaximumLength = static_cast<USHORT>(length * sizeof(WCHAR));
    name.Buffer = wide.data() + start;
    OBJECT_ATTRIBUTES attributes{};
    InitializeObjectAttributes(&attributes, &name, OBJ_CASE_INSENSITIVE,
                               entry.get(), nullptr);
    IO_STATUS_BLOCK status{};
    HANDLE child = nullptr;
    const auto access = FILE_READ_ATTRIBUTES | SYNCHRONIZE |
                        (last ? FILE_READ_DATA : FILE_TRAVERSE);
    // FILE_DIRECTORY_FILE restricts the allowed options on NtOpenFile.
    // Keep no-follow and no-recall on every component. Check its type on
    // the returned handle before using it as a parent or reading any data.
    const auto options = FILE_OPEN_REPARSE_POINT | FILE_OPEN_NO_RECALL |
                         FILE_SYNCHRONOUS_IO_NONALERT;
    const auto rc = NtOpenFile(&child, access, &attributes, &status,
                               last ? FILE_SHARE_READ : sharing, options);
    if (rc != 0) return reject(last ? "open file" : "open folder",
                               static_cast<uint32_t>(rc));
    entry.reset(child);
    if (!IsLocalDiskEntry(child, !last)) {
      return reject(last ? "file attributes" : "folder attributes");
    }
    if (last) break;
    start = end + 1;
  }

  LARGE_INTEGER size{};
  if (!GetFileSizeEx(entry.get(), &size)) return reject("measure", GetLastError());
  if (size.QuadPart < 33 ||
      size.QuadPart > 8 * 1024 * 1024) {
    return reject("size");
  }
  const auto length = static_cast<DWORD>(size.QuadPart);
  std::vector<uint8_t> bytes(length);
  DWORD read = 0;
  uint8_t extra;
  if (!ReadFile(entry.get(), bytes.data(), length, &read, nullptr)) {
    return reject("read", GetLastError());
  }
  if (read != length) return reject("short read");
  if (!ReadFile(entry.get(), &extra, 1, &read, nullptr)) {
    return reject("end of file", GetLastError());
  }
  if (read != 0) return reject("trailing bytes");
  return bytes;
}
