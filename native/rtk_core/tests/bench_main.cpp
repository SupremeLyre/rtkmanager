#include "rtk_core.h"

#include <chrono>
#include <cstdio>
#include <cstring>
#include <vector>

using Clock = std::chrono::steady_clock;

static double ms_since(Clock::time_point t0) {
  return std::chrono::duration<double, std::milli>(Clock::now() - t0).count();
}

int main() {
  // STM32F4 CRC32 4 MiB
  std::vector<uint8_t> buf4(4 * 1024 * 1024);
  for (size_t i = 0; i < buf4.size(); ++i) buf4[i] = static_cast<uint8_t>(i * 31 + 7);
  volatile uint32_t sink32 = rtk_stm32f4_crc32(buf4.data(), buf4.size());
  auto t0 = Clock::now();
  for (int r = 0; r < 5; ++r) sink32 = rtk_stm32f4_crc32(buf4.data(), buf4.size());
  double crc32_ms = ms_since(t0) / 5.0;
  std::printf("[NATIVE] stm32f4_crc32_4mb: %.2f ms (%.1f MiB/s) crc=%08x\n",
              crc32_ms, 4.0 / (crc32_ms / 1000.0), sink32);

  // XMODEM CRC16 16 MiB
  std::vector<uint8_t> buf16(16 * 1024 * 1024);
  for (size_t i = 0; i < buf16.size(); ++i) buf16[i] = static_cast<uint8_t>(i * 17 + 3);
  volatile uint16_t sink16 = rtk_xmodem_crc16(buf16.data(), buf16.size());
  t0 = Clock::now();
  for (int r = 0; r < 5; ++r) sink16 = rtk_xmodem_crc16(buf16.data(), buf16.size());
  double crc16_ms = ms_since(t0) / 5.0;
  std::printf("[NATIVE] xmodem_crc16_16mb: %.2f ms (%.1f MiB/s) crc=%04x\n",
              crc16_ms, 16.0 / (crc16_ms / 1000.0), sink16);

  // EPSG:3857 100k projection
  const int32_t N = 100000;
  std::vector<double> lats(N), lons(N), xs(N), ys(N);
  for (int32_t i = 0; i < N; ++i) {
    lats[i] = 30.5 + (i % 1000) * 1e-4;
    lons[i] = 114.3 + (i / 1000) * 1e-4;
  }
  rtk_epsg3857_project_batch(lats.data(), lons.data(), N, 14.0, xs.data(), ys.data());
  t0 = Clock::now();
  for (int r = 0; r < 10; ++r) {
    rtk_epsg3857_project_batch(lats.data(), lons.data(), N, 14.0, xs.data(), ys.data());
  }
  double proj_ms = ms_since(t0) / 10.0;
  std::printf("[NATIVE] trajectory_project_100k: %.3f ms (%.2f M pts/s)\n",
              proj_ms, (N / 1e6) / (proj_ms / 1000.0));
  return 0;
}
