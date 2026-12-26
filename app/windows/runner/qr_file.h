#ifndef RUNNER_QR_FILE_H_
#define RUNNER_QR_FILE_H_

#include <cstdint>
#include <string>
#include <vector>

// Returns an empty buffer on failure. Dart validates the PNG structure.
std::vector<uint8_t> ReadLocalQrFile(const std::string& path);

#endif  // RUNNER_QR_FILE_H_
