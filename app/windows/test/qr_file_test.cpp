// Run in a disposable Windows VM with permission to create symbolic links.
#include "../runner/qr_file.h"

#include <windows.h>

#include <filesystem>
#include <fstream>
#include <iostream>

namespace fs = std::filesystem;

int main() {
  const auto dir = fs::temp_directory_path() /
                   ("velum-qr-" + std::to_string(GetCurrentProcessId()));
  if (!fs::create_directory(dir)) {
    std::cerr << "Fixture directory already exists\n";
    return 1;
  }
  struct Cleanup {
    fs::path path;
    ~Cleanup() { fs::remove_all(path); }
  } cleanup{dir};

  const auto folder = dir / "source.png";
  const auto file = folder / L"test-\u0412\u0435\u043b\u0443\u043c.PNG";
  fs::create_directory(folder);
  // Only test bounded handle reads. PNG decoding is covered by Flutter.
  const std::string bytes(64, 'x');
  std::ofstream(file, std::ios::binary) << bytes;
  QrFileError error;
  const auto fail = [&](const char* step, int code) {
    std::cerr << "Failed check " << step << " (reader " << error.stage
              << ", status 0x" << std::hex << error.code << ")\n";
    return code;
  };
  const auto actual = ReadLocalQrFile(file.u8string(), &error);
  if (std::string(actual.begin(), actual.end()) != bytes) {
    return fail("ordinary local file", 2);
  }
  for (const auto& invalid : {file.filename(), folder / "." / file.filename(),
                              folder / ".." / folder.filename() / file.filename()}) {
    if (!ReadLocalQrFile(invalid.u8string(), &error).empty()) {
      return fail("relative or dot path", 8);
    }
  }
  if (!ReadLocalQrFile(folder.u8string(), &error).empty() ||
      !ReadLocalQrFile((file / file.filename()).u8string(), &error).empty()) {
    return fail("wrong type for parent or leaf", 10);
  }
  const auto other = dir / "test.txt";
  if (!fs::copy_file(file, other) || !ReadLocalQrFile(other.u8string()).empty()) {
    return fail("wrong extension", 9);
  }

  const auto link = dir / "link.png";
  const auto parent = dir / "link";
  if (!CreateSymbolicLinkW(link.c_str(), file.c_str(),
                           SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE) ||
      !CreateSymbolicLinkW(parent.c_str(), folder.c_str(),
                           SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE |
                               SYMBOLIC_LINK_FLAG_DIRECTORY)) {
    std::cerr << "Cannot create test links, Win32 error " << GetLastError() << "\n";
    return 3;
  }
  if (!ReadLocalQrFile(link.u8string()).empty() ||
      !ReadLocalQrFile((parent / file.filename()).u8string()).empty()) {
    return fail("link rejection", 4);
  }
  auto stream = file;
  stream += L":extra.png";
  if (!(std::ofstream(stream, std::ios::binary) << bytes)) {
    return fail("stream fixture", 5);
  }
  if (!ReadLocalQrFile(stream.u8string(), &error).empty()) {
    return fail("stream rejection", 5);
  }
  fs::resize_file(file, 8 * 1024 * 1024);
  if (ReadLocalQrFile(file.u8string(), &error).size() != 8 * 1024 * 1024) {
    return fail("exact size limit", 6);
  }
  fs::resize_file(file, 8 * 1024 * 1024 + 1);
  if (!ReadLocalQrFile(file.u8string(), &error).empty() ||
      std::string(error.stage) != "size") {
    return fail("oversized file", 7);
  }
  return 0;
}
