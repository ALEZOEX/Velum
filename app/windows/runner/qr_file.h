#ifndef RUNNER_QR_FILE_H_
#define RUNNER_QR_FILE_H_

#include <cstdint>
#include <string>
#include <vector>

// Optional diagnostics for native tests. Never return the input path or bytes
// in an error, even when a Win32 call fails.
struct QrFileError {
  const char* stage = "none";
  uint32_t code = 0;
};

// Returns an empty buffer on failure. Dart validates the PNG structure.
std::vector<uint8_t> ReadLocalQrFile(const std::string& path,
                                     QrFileError* error = nullptr);

#endif  // RUNNER_QR_FILE_H_
