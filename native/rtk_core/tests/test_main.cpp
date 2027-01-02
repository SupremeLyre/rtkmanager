#include "rtk_core.h"

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>

#ifdef _WIN32
  #ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
  #endif
  #include <winsock2.h>
  #include <ws2tcpip.h>
  #include <windows.h>
  using sock_t = SOCKET;
  static constexpr sock_t kBadSock = INVALID_SOCKET;
  static inline void close_sock(sock_t s) { closesocket(s); }
#else
  #include <arpa/inet.h>
  #include <netinet/in.h>
  #include <sys/socket.h>
  #include <unistd.h>
  using sock_t = int;
  static constexpr sock_t kBadSock = -1;
  static inline void close_sock(sock_t s) { ::close(s); }
#endif
#include <atomic>
#include <chrono>
#include <thread>

static int g_failures = 0;

#define CHECK(cond, msg)                                                      \
  do {                                                                        \
    if (!(cond)) {                                                            \
      std::fprintf(stderr, "[FAIL] %s:%d: %s\n", __FILE__, __LINE__, (msg));  \
      ++g_failures;                                                           \
    }                                                                         \
  } while (0)

#define CHECK_NEAR(a, b, eps, msg)                                            \
  do {                                                                        \
    const double _a = (a), _b = (b), _e = (eps);                              \
    if (!(std::abs(_a - _b) <= _e)) {                                         \
      std::fprintf(stderr, "[FAIL] %s:%d: %s (got %.12g, expected %.12g)\n",  \
                   __FILE__, __LINE__, (msg), _a, _b);                        \
      ++g_failures;                                                           \
    }                                                                         \
  } while (0)

static uint32_t slow_stm32f4_crc32(const uint8_t* data, size_t len) {
  uint32_t crc = 0xFFFFFFFFu;
  for (size_t i = 0; i < len; i += 4) {
    uint32_t word = 0;
    for (size_t j = 0; j < 4; ++j) {
      word <<= 8;
      if (i + j < len) word |= data[i + j];
    }
    crc ^= word;
    for (int bit = 0; bit < 32; ++bit) {
      if (crc & 0x80000000u) {
        crc = (crc << 1) ^ 0x04C11DB7u;
      } else {
        crc <<= 1;
      }
    }
  }
  return crc;
}

static void push_u16_le(std::vector<uint8_t>& v, uint16_t x) {
  v.push_back(static_cast<uint8_t>(x & 0xFF));
  v.push_back(static_cast<uint8_t>((x >> 8) & 0xFF));
}

static void push_u32_le(std::vector<uint8_t>& v, uint32_t x) {
  for (int i = 0; i < 4; ++i) v.push_back(static_cast<uint8_t>((x >> (8 * i)) & 0xFF));
}

static void push_i32_le(std::vector<uint8_t>& v, int32_t x) {
  push_u32_le(v, static_cast<uint32_t>(x));
}

static std::vector<uint8_t> make_imu_frame(uint16_t tid,
                                           const std::vector<uint8_t>& payload) {
  std::vector<uint8_t> b;
  b.push_back(0x59);
  b.push_back(0x53);
  push_u16_le(b, tid);
  b.push_back(static_cast<uint8_t>(payload.size()));
  b.insert(b.end(), payload.begin(), payload.end());
  uint8_t ck1 = 0, ck2 = 0;
  for (size_t i = 2; i < b.size(); ++i) {
    ck1 = static_cast<uint8_t>(ck1 + b[i]);
    ck2 = static_cast<uint8_t>(ck2 + ck1);
  }
  b.push_back(ck1);
  b.push_back(ck2);
  return b;
}

static void test_coords() {
  double glat = 0, glon = 0;
  rtk_wgs84_to_gcj02(30.528142, 114.355708, &glat, &glon);
  CHECK(glat != 30.528142 && glon != 114.355708, "China point should shift");
  // Out of China
  rtk_wgs84_to_gcj02(48.1173, 11.5166, &glat, &glon);
  CHECK_NEAR(glat, 48.1173, 1e-12, "Europe lat unchanged");
  CHECK_NEAR(glon, 11.5166, 1e-12, "Europe lon unchanged");

  // ENU tangent check at equator/prime meridian
  double e = 0, n = 0, u = 0;
  int32_t hu = 0;
  const double dlon = 0.00001;
  const double pi = 3.1415926535897932384626;
  rtk_position_error_enu(0.0, dlon, 1, 5.0, 0.0, 0.0, 1, 0.0, &e, &n, &u, &hu);
  CHECK(hu == 1, "has_u should be 1");
  CHECK_NEAR(e, (6378137.0 + 5.0) * std::sin(dlon * pi / 180.0), 1e-8, "ENU East");
  CHECK_NEAR(n, 0.0, 1e-8, "ENU North");
  CHECK_NEAR(u, (6378137.0 + 5.0) * std::cos(dlon * pi / 180.0) - 6378137.0, 1e-8, "ENU Up");
  rtk_position_error_enu(0.0, dlon, 0, 0.0, 0.0, 0.0, 1, 0.0, &e, &n, &u, &hu);
  CHECK(hu == 0, "has_u should be 0 when height missing");

  // EPSG:3857 origin at (0,0) zoom 0 -> (128, 128)
  double lat0 = 0.0, lon0 = 0.0, x0 = 0.0, y0 = 0.0;
  rtk_epsg3857_project_batch(&lat0, &lon0, 1, 0.0, &x0, &y0);
  CHECK_NEAR(x0, 128.0, 1e-9, "EPSG3857 origin X");
  CHECK_NEAR(y0, 128.0, 1e-9, "EPSG3857 origin Y");
}

static void test_protocols() {
  // STM32F4 CRC32 table vs bit-by-bit reference across lengths 0..64
  std::vector<uint8_t> data(65);
  for (size_t i = 0; i < data.size(); ++i) data[i] = static_cast<uint8_t>(i * 37 + 11);
  for (size_t len = 0; len <= 64; ++len) {
    CHECK(rtk_stm32f4_crc32(data.data(), len) == slow_stm32f4_crc32(data.data(), len),
          "STM32F4 CRC32 mismatch");
  }
  const char* cmd = "get config";
  CHECK(rtk_stm32f4_crc32(reinterpret_cast<const uint8_t*>(cmd), std::strlen(cmd)) == 0x2F4D18CEu,
        "get config CRC32 vector");
  const char* mqtt_on = "set mqtt on";
  CHECK(rtk_stm32f4_crc32(reinterpret_cast<const uint8_t*>(mqtt_on), std::strlen(mqtt_on)) == 0xC8BB6527u,
        "set mqtt on CRC32 vector");

  // XMODEM CRC16 slicing-by-8 check against byte-by-byte table
  const char* v = "123456789";
  CHECK(rtk_xmodem_crc16(reinterpret_cast<const uint8_t*>(v), 9) == 0x31C3u,
        "XMODEM CRC16 vector");
  for (size_t len = 0; len <= 64; ++len) {
    uint16_t ref = 0;
    for (size_t i = 0; i < len; ++i) {
      ref ^= static_cast<uint16_t>(data[i] << 8);
      for (int bit = 0; bit < 8; ++bit) {
        ref = (ref & 0x8000u) ? static_cast<uint16_t>((ref << 1) ^ 0x1021u)
                              : static_cast<uint16_t>(ref << 1);
      }
    }
    CHECK(rtk_xmodem_crc16(data.data(), len) == ref, "XMODEM CRC16 slice-8 mismatch");
  }

  // UART Mux encode/parse with noise and bad CRC
  const char* payload = "set navrate 20 OK\r\n";
  uint8_t frame[128];
  size_t flen = 0;
  CHECK(rtk_uart_mux_encode(0x01, 7,
                            reinterpret_cast<const uint8_t*>(payload),
                            std::strlen(payload), frame, sizeof(frame), &flen) == RTK_OK,
        "mux encode");
  std::vector<uint8_t> stream = {0x59, 0x53, 0xAA, 0xAA, 0x55, 0x09};
  std::vector<uint8_t> bad(frame, frame + flen);
  bad.back() ^= 0xFF;
  stream.insert(stream.end(), bad.begin(), bad.end());
  stream.insert(stream.end(), frame, frame + flen);

  RtkUartMuxParser* mp = rtk_uart_mux_parser_create();
  const RtkUartMuxFrameMeta* metas = nullptr;
  int32_t count = 0;
  const uint8_t* pbuf = nullptr;
  int32_t total_frames = 0;
  for (size_t i = 0; i < stream.size(); ++i) {
    rtk_uart_mux_parser_feed(mp, &stream[i], 1, &metas, &count, &pbuf);
    if (count > 0) {
      total_frames += count;
      CHECK(metas[0].type == 0x01 && metas[0].seq == 7, "mux meta");
      CHECK(std::memcmp(pbuf + metas[0].offset, payload, metas[0].length) == 0,
            "mux payload");
    }
  }
  CHECK(total_frames == 1, "mux expected exactly 1 good frame");
  rtk_uart_mux_parser_destroy(mp);

  // BOOT header
  std::vector<uint8_t> boot(64, 0);
  std::memcpy(boot.data(), "BOOTDLS", 7);
  boot[0x13] = 2; // 460800
  std::memcpy(boot.data() + 0x14, "Delos >", 7);
  std::memcpy(boot.data() + 0x24, "324", 3);
  RtkBootHeaderInfo bi{};
  rtk_parse_boot_header(boot.data(), boot.size(), &bi);
  CHECK(bi.has_boot_header == 1 && bi.target_baud_rate == 460800 &&
        std::strcmp(bi.header_string, "DLS") == 0 &&
        std::strcmp(bi.ack_string, "Delos >") == 0 &&
        std::strcmp(bi.version_string, "324") == 0,
        "BOOT header parse");
}

static void test_imu_parser_and_truth_accuracy() {
  // IMU TLV 0x40 order: pitch, roll, yaw + 0x52 reject out-of-range tow + 0x51 clamp
  std::vector<uint8_t> p;
  p.push_back(0x40); p.push_back(12);
  push_i32_le(p, 1000000);   // pitch = 1.0
  push_i32_le(p, 2000000);   // roll  = 2.0
  push_i32_le(p, 359000000); // yaw   = 359.0
  p.push_back(0x51); p.push_back(4);
  push_u32_le(p, 1500000);   // clamp to 999999
  p.push_back(0x52); p.push_back(10);
  push_u16_le(p, 2442);
  // Invalid tow = 604800000000000ULL
  uint64_t bad_tow = 604800000000000ULL;
  for (int i = 0; i < 8; ++i) p.push_back(static_cast<uint8_t>((bad_tow >> (8 * i)) & 0xFF));

  auto f = make_imu_frame(7, p);
  std::vector<uint8_t> stream = {0x59, 0x53, 0x01, 0x00, 0x00, 0x99, 0x99}; // bad ck
  stream.insert(stream.end(), f.begin(), f.end());

  RtkImuParser* ip = rtk_imu_parser_create();
  const RtkImuFrame* frames = nullptr;
  int32_t fc = 0;
  rtk_imu_parser_feed(ip, stream.data(), stream.size(), &frames, &fc);
  CHECK(fc == 1, "expected 1 valid IMU frame after resync");
  CHECK_NEAR(frames[0].pitch, 1.0, 1e-9, "IMU pitch");
  CHECK_NEAR(frames[0].roll, 2.0, 1e-9, "IMU roll");
  CHECK_NEAR(frames[0].yaw, 359.0, 1e-9, "IMU yaw");
  CHECK(frames[0].utc_usec == 999999u, "IMU usec clamp");
  CHECK((frames[0].bits1 & RTK_IMU_BIT1_GPS_WEEK) == 0, "bad tow rejected");
  rtk_imu_parser_destroy(ip);

  // Check batch decode CSV formatting (signed zero, padding, precision)
  std::string bin_path = "rtk_dec_test.bin";
  std::string csv_path = "rtk_dec_test.csv";
  {
    std::vector<uint8_t> dp;
    dp.push_back(0x01); dp.push_back(2); push_u16_le(dp, static_cast<uint16_t>(-125)); // -1.25
    dp.push_back(0x10); dp.push_back(12);
    push_i32_le(dp, 1000000); push_i32_le(dp, -2000000); push_i32_le(dp, 0);
    dp.push_back(0x20); dp.push_back(12);
    push_i32_le(dp, 500000); push_i32_le(dp, 0); push_i32_le(dp, -1);
    dp.push_back(0x52); dp.push_back(10); push_u16_le(dp, 2400);
    uint64_t tow = 123456123456789ULL;
    for (int i = 0; i < 8; ++i) dp.push_back(static_cast<uint8_t>((tow >> (8 * i)) & 0xFF));
    auto fr = make_imu_frame(7, dp);
    std::FILE* fp = std::fopen(bin_path.c_str(), "wb");
    if (fp) {
      std::fwrite(fr.data(), 1, fr.size(), fp);
      std::fclose(fp);
    }
  }
  RtkImuDecodeOptions dopts{};
  dopts.output_tid = 1;
  dopts.output_temp = 1;
  char derr[256] = {};
  CHECK(rtk_imu_decode_file_sync(bin_path.c_str(), csv_path.c_str(), &dopts, derr, sizeof(derr)) == RTK_OK,
        "imu batch decode sync");
  {
    std::ifstream ifs(csv_path);
    std::string header, row;
    std::getline(ifs, header);
    std::getline(ifs, row);
    CHECK(header == "GPSWeek,GPSSow,gx,gy,gz,ax,ay,az,tid,tempImu", "CSV header");
    CHECK(row == "2400,123456.123456789,  0.500000,  0.000000, -0.000001,  1.000000, -2.000000,  0.000000,00007,  -1.25",
          "CSV row exact format");
  }
  std::remove(bin_path.c_str());
  std::remove(csv_path.c_str());

  // Truth parse text (Fortran D exponent + out-of-order dedup)
  const char* truth_txt =
      "Week,GPSTime,Latitude,Longitude,Heading\n"
      "2442,351160.0,3.05D1,114.3,1.0\n"
      "2442,351158.0,30.5,114.3,359.0\n"
      "2442,351160.0,30.6,114.3,0.0\n";
  RtkTruthDatasetResult* tds = nullptr;
  char err[256] = {};
  CHECK(rtk_truth_parse_text(truth_txt, std::strlen(truth_txt), nullptr, 18,
                             &tds, err, sizeof(err)) == RTK_OK,
        "truth parse text");
  CHECK(tds && tds->count == 2, "truth dedup count");
  CHECK_NEAR(tds->lat[0], 30.5, 1e-9, "truth sorted first");
  CHECK_NEAR(tds->lat[1], 30.6, 1e-9, "truth kept last duplicate");
  rtk_truth_dataset_free(tds);

  // GGA extractor
  RtkGgaExtractor* ext = rtk_gga_extractor_create();
  const char* gga = "$GNGGA,123519.00,4807.038,N,01131.000,E,1,08,0.9,545.4,M,46.9,M,,*47";
  const char* obuf = nullptr;
  const int32_t* ooff = nullptr;
  const int32_t* olen = nullptr;
  int32_t ocnt = 0;
  rtk_gga_extractor_feed(ext, reinterpret_cast<const uint8_t*>(gga),
                         std::strlen(gga), &obuf, &ooff, &olen, &ocnt);
  CHECK(ocnt == 1 && olen[0] == static_cast<int32_t>(std::strlen(gga)), "gga extract");
  rtk_gga_extractor_destroy(ext);

  // NMEA parser last-'$' recovery when binary 0x24 precedes sentence on same line
  RtkNmeaParser* np = rtk_nmea_parser_create();
  std::string noisy = std::string("\x24\x01\x02") + gga + "\r\n";
  rtk_nmea_parser_feed(np, reinterpret_cast<const uint8_t*>(noisy.data()),
                       noisy.size(), &obuf, &ooff, &olen, &ocnt);
  CHECK(ocnt == 1 && olen[0] == static_cast<int32_t>(std::strlen(gga)) &&
        std::memcmp(obuf + ooff[0], gga, olen[0]) == 0,
        "NMEA last-'$' recovery");
  rtk_nmea_parser_destroy(np);
}

static void test_utf8_file_io() {
  // Verify Chinese UTF-8 file path works on Windows (_wfopen) and POSIX
  std::string path = "rtk_测试_路径.bin";
  {
    std::vector<uint8_t> p;
    p.push_back(0x10); p.push_back(12);
    push_i32_le(p, 1000000); push_i32_le(p, 0); push_i32_le(p, -1000000);
    p.push_back(0x52); p.push_back(10);
    push_u16_le(p, 2400);
    uint64_t tow = 123456123456789ULL;
    for (int i = 0; i < 8; ++i) p.push_back(static_cast<uint8_t>((tow >> (8 * i)) & 0xFF));
    auto frame = make_imu_frame(1, p);
#ifdef _WIN32
    int wlen = MultiByteToWideChar(CP_UTF8, 0, path.c_str(), -1, nullptr, 0);
    std::wstring wpath(wlen - 1, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, path.c_str(), -1, wpath.data(), wlen);
    std::FILE* fp = _wfopen(wpath.c_str(), L"wb");
#else
    std::FILE* fp = std::fopen(path.c_str(), "wb");
#endif
    CHECK(fp != nullptr, "create UTF-8 test file");
    if (fp) {
      std::fwrite(frame.data(), 1, frame.size(), fp);
      std::fclose(fp);
    }
  }
  RtkImuFileResult* res = nullptr;
  char err[256] = {};
  CHECK(rtk_imu_file_load_sync(path.c_str(), 12000, &res, err, sizeof(err)) == RTK_OK,
        "load IMU file with UTF-8 Chinese path");
  CHECK(res && res->frame_count == 1 && res->series[0].count == 1, "UTF-8 IMU content");
  if (res) rtk_imu_file_result_free(res);
#ifdef _WIN32
  int wlen = MultiByteToWideChar(CP_UTF8, 0, path.c_str(), -1, nullptr, 0);
  std::wstring wpath(wlen - 1, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, path.c_str(), -1, wpath.data(), wlen);
  _wremove(wpath.c_str());
#else
  std::remove(path.c_str());
#endif
}

static void test_satellite_tracker() {
  RtkSatelliteTracker* tr = rtk_satellite_tracker_create();
  const char* s1 = "$GPGSV,2,1,05,01,45,049,47,02,17,308,41,03,04,224,00,04,51,099,47,1*00";
  const char* s2 = "$GPGSV,2,2,05,05,30,120,38,1*00";
  CHECK(rtk_satellite_tracker_process_gsv(tr, s1, std::strlen(s1), 1000) == 0,
        "incomplete GSV should not commit");
  CHECK(rtk_satellite_tracker_process_gsv(tr, s2, std::strlen(s2), 1010) == 1,
        "complete GSV should commit");
  const RtkSatelliteRecord* sats = nullptr;
  int32_t counts[6]{};
  int32_t total = 0;
  rtk_satellite_tracker_snapshot(tr, &sats, counts, &total);
  CHECK(total == 5 && counts[0] == 5, "5 GPS satellites");
  CHECK(rtk_satellite_tracker_prune_stale(tr, 5000, 3000) == 1, "prune stale");
  rtk_satellite_tracker_snapshot(tr, &sats, counts, &total);
  CHECK(total == 0, "0 after prune");
  rtk_satellite_tracker_destroy(tr);
}

static void test_trajectory_culler() {
  const int32_t n = 1000;
  std::vector<double> xs(n), ys(n);
  std::vector<uint16_t> si(n, 0);
  for (int32_t i = 0; i < n; ++i) {
    xs[i] = 100.0;
    ys[i] = 100.0;
  }
  const int32_t bc = (n + 255) / 256;
  std::vector<double> bminx(bc), bmaxx(bc), bminy(bc), bmaxy(bc);
  std::vector<float> bmaxr(bc), half_sizes = {3.0f};
  std::vector<uint8_t> bfin(bc);
  rtk_track_update_blocks(xs.data(), ys.data(), si.data(), n, 0,
                          half_sizes.data(), 1,
                          bminx.data(), bmaxx.data(), bminy.data(), bmaxy.data(),
                          bmaxr.data(), bfin.data(), bc);
  std::vector<uint8_t> grid(400 * 400, 0);
  std::vector<int32_t> touched(4096), sstyle(4096);
  std::vector<float> sx(4096), sy(4096);
  const int32_t kept = rtk_track_cull_topmost(
      xs.data(), ys.data(), si.data(), n,
      bminx.data(), bmaxx.data(), bminy.data(), bmaxy.data(), bmaxr.data(), bfin.data(), bc,
      half_sizes.data(), 1,
      400.0, 400.0, 0.0, 0.0, 1.0, 0.0,
      2.0, 2, 4096, 400 * 400, 1,
      grid.data(), static_cast<int32_t>(grid.size()),
      touched.data(), sx.data(), sy.data(), sstyle.data());
  CHECK(kept == 2, "overlapping 1000 points should cull to maxPerCell=2");
}

static sock_t bind_loopback(int& out_port) {
#ifdef _WIN32
  WSADATA wsa{};
  WSAStartup(MAKEWORD(2, 2), &wsa);
#endif
  sock_t s = ::socket(AF_INET, SOCK_STREAM, 0);
  if (s == kBadSock) return kBadSock;
  int one = 1;
  ::setsockopt(s, SOL_SOCKET, SO_REUSEADDR, reinterpret_cast<const char*>(&one), sizeof(one));
  sockaddr_in addr{};
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = 0;
  if (::bind(s, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0 ||
      ::listen(s, 4) != 0) {
    close_sock(s);
    return kBadSock;
  }
  socklen_t len = sizeof(addr);
  ::getsockname(s, reinterpret_cast<sockaddr*>(&addr), &len);
  out_port = ntohs(addr.sin_port);
  return s;
}

static std::string make_gga_line(int sec, const char* talker = "GP") {
  char body[160];
  std::snprintf(body, sizeof(body),
                "%sGGA,1007%02d.00,4807.038000,N,01131.000000,E,4,12,0.8,545.400,M,,M,,",
                talker, sec % 60);
  uint8_t ck = 0;
  for (size_t i = 0; body[i]; ++i) ck ^= static_cast<uint8_t>(body[i]);
  char out[192];
  std::snprintf(out, sizeof(out), "$%s*%02X", body, ck);
  return std::string(out);
}

static void test_serial_engine() {
  char ports_buf[4096]{};
  size_t ports_len = 0;
  CHECK(rtk_serial_list_ports(ports_buf, sizeof(ports_buf), &ports_len) == RTK_OK,
        "rtk_serial_list_ports ok");

  RtkSerialPort* port = rtk_serial_create_virtual(115200);
  CHECK(port != nullptr && rtk_serial_is_open(port) == 1, "virtual serial open");
  CHECK(rtk_serial_baud_rate(port) == 115200, "virtual serial baud");
  char err[128]{};
  CHECK(rtk_serial_set_baud_rate(port, 460800, err, sizeof(err)) == RTK_OK, "set baud");
  CHECK(rtk_serial_baud_rate(port) == 460800, "baud updated");

  // Save to UTF-8 Chinese filename
  const char* save_path = "rtk_串口测试_tmp.bin";
  std::remove(save_path);
#ifdef _WIN32
  {
    int wlen = MultiByteToWideChar(CP_UTF8, 0, save_path, -1, nullptr, 0);
    std::wstring wp(static_cast<size_t>(wlen - 1), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, save_path, -1, wp.data(), wlen);
    _wremove(wp.c_str());
  }
#endif
  CHECK(rtk_serial_start_save(port, save_path, err, sizeof(err)) == RTK_OK, "start save");
  CHECK(rtk_serial_is_saving(port) == 1, "is saving");

  rtk_serial_set_consumers(
      port,
      RTK_SERIAL_CONSUMER_RAW | RTK_SERIAL_CONSUMER_LINE |
          RTK_SERIAL_CONSUMER_IMU_EVENTS | RTK_SERIAL_CONSUMER_IMU_HISTORY);

  std::vector<uint8_t> payload;
  payload.push_back(0x10); payload.push_back(12);
  push_i32_le(payload, 1000000); push_i32_le(payload, 2000000); push_i32_le(payload, 9800000);
  payload.push_back(0x52); payload.push_back(10);
  push_u16_le(payload, 2400);
  for (int i = 0; i < 8; ++i) payload.push_back(0);
  auto frame = make_imu_frame(1, payload);
  const char* text = "hello\r\nworld\n";
  rtk_serial_inject_rx(port, frame.data(), frame.size());
  rtk_serial_inject_rx(port, reinterpret_cast<const uint8_t*>(text), std::strlen(text));

  RtkSerialRxBatch batch{};
  CHECK(rtk_serial_poll_rx(port, &batch) == RTK_OK, "poll rx");
  CHECK(batch.raw_len == frame.size() + std::strlen(text), "raw len");
  CHECK(batch.imu_count == 1, "imu count");
  CHECK_NEAR(batch.imu_frames[0].ax, 1.0, 1e-9, "imu ax");
  CHECK(batch.line_count >= 2, "line count >= 2");

  const int64_t* t_ptr = nullptr;
  const double* x_ptr = nullptr;
  const double* y_ptr = nullptr;
  const double* z_ptr = nullptr;
  int32_t hcount = 0;
  CHECK(rtk_serial_imu_history_query(port, 0, 10, &t_ptr, &x_ptr, &y_ptr, &z_ptr, &hcount) == RTK_OK,
        "history query");
  CHECK(hcount == 1, "history has 1 point");
  CHECK_NEAR(z_ptr[0], 9.8, 1e-9, "history az");

  // Firmware lock blocks normal write and diverts RX away from normal streams.
  CHECK(rtk_serial_acquire_fw_lock(port) == 1, "acquire fw lock");
  CHECK(rtk_serial_acquire_fw_lock(port) == 0, "second acquire fails");
  CHECK(rtk_serial_is_fw_locked(port) == 1, "is locked");
  rtk_serial_inject_rx(port, reinterpret_cast<const uint8_t*>("CCC"), 3);
  CHECK(rtk_serial_poll_rx(port, &batch) == RTK_OK, "poll locked");
  CHECK(batch.raw_len == 3 && batch.line_count == 0, "locked delivers raw only");
  rtk_serial_release_fw_lock(port);
  CHECK(rtk_serial_is_fw_locked(port) == 0, "unlocked");

  rtk_serial_stop_save(port);
  CHECK(rtk_serial_is_saving(port) == 0, "stopped save");
#ifdef _WIN32
  {
    int wlen = MultiByteToWideChar(CP_UTF8, 0, save_path, -1, nullptr, 0);
    std::wstring wp(static_cast<size_t>(wlen - 1), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, save_path, -1, wp.data(), wlen);
    _wremove(wp.c_str());
  }
#else
  std::remove(save_path);
#endif
  rtk_serial_destroy(port);
}

static void test_ntrip_client() {
  // Format IMU GGA check
  RtkImuFrame f{};
  f.bits0 = RTK_IMU_BIT0_LAT | RTK_IMU_BIT0_LON | RTK_IMU_BIT0_ALT;
  f.bits1 = RTK_IMU_BIT1_UTC_HOUR | RTK_IMU_BIT1_UTC_MIN | RTK_IMU_BIT1_UTC_SEC | RTK_IMU_BIT1_GNSS_STATE;
  f.lat = 30.5; f.lon = 114.25; f.alt = 40.0;
  f.utc_hour = 12; f.utc_min = 34; f.utc_sec = 56; f.gnss_state = 4;
  char gga_buf[256]{};
  CHECK(rtk_imu_format_gga(&f, gga_buf, sizeof(gga_buf)) > 0, "format imu gga");
  CHECK(std::strstr(gga_buf, "$GNGGA,123456.00,3030.0000000,N,11415.0000000,E,4,") == gga_buf,
        "imu gga prefix");

  // Loopback mock NTRIP caster (sourcetable + streaming)
  int port = 0;
  sock_t listen_fd = bind_loopback(port);
  CHECK(listen_fd != kBadSock, "ntrip bind loopback");
  std::atomic<bool> got_gga{false};
  std::thread srv([&]() {
    // 1. Mountpoint request
    sock_t c1 = ::accept(listen_fd, nullptr, nullptr);
    if (c1 != kBadSock) {
      char buf[512];
      ::recv(c1, buf, sizeof(buf), 0);
      const char* resp = "SOURCETABLE 200 OK\r\nSTR;RTCM33;Test\r\nSTR;AUTO;Test\r\nENDSOURCETABLE\r\n";
      ::send(c1, resp, static_cast<int>(std::strlen(resp)), 0);
      close_sock(c1);
    }
    // 2. Streaming request
    sock_t c2 = ::accept(listen_fd, nullptr, nullptr);
    if (c2 != kBadSock) {
      char buf[512];
      ::recv(c2, buf, sizeof(buf), 0);
      const char* ok = "ICY 200 OK\r\n\r\nRTCM_PAYLOAD_123";
      ::send(c2, ok, static_cast<int>(std::strlen(ok)), 0);
      int n = ::recv(c2, buf, sizeof(buf) - 1, 0);
      if (n > 0) {
        buf[n] = '\0';
        if (std::strstr(buf, "$GPGGA,") != nullptr) got_gga.store(true);
      }
      std::this_thread::sleep_for(std::chrono::milliseconds(50));
      close_sock(c2);
    }
    close_sock(listen_fd);
  });

  // Fetch mountpoints
  auto* job = rtk_ntrip_mp_job_start("127.0.0.1", port, 3000);
  int32_t st = RTK_JOB_RUNNING;
  int32_t mp_count = 0;
  for (int i = 0; i < 100 && st == RTK_JOB_RUNNING; ++i) {
    std::this_thread::sleep_for(std::chrono::milliseconds(10));
    const char* mp_buf = nullptr;
    const int32_t* mp_off = nullptr;
    const int32_t* mp_len = nullptr;
    st = rtk_ntrip_mp_job_poll(job, &mp_buf, &mp_off, &mp_len, &mp_count, nullptr, nullptr, nullptr, nullptr);
  }
  CHECK(st == RTK_JOB_DONE && mp_count == 2, "ntrip mountpoint fetch");
  rtk_ntrip_mp_job_destroy(job);

  // Connect & route RTCM zero-hop to virtual serial + receive GGA zero-hop from virtual serial
  RtkSerialPort* vser = rtk_serial_create_virtual(115200);
  RtkNtripClient* nc = rtk_ntrip_create();
  rtk_ntrip_add_output_serial(nc, vser);
  rtk_ntrip_attach_gga_serial(nc, vser);
  rtk_ntrip_set_emit_rtcm_to_dart(nc, 1);
  CHECK(rtk_ntrip_connect(nc, "127.0.0.1", port, "RTCM33", "u", "p", 3000) == RTK_OK, "ntrip connect");
  bool saw_rtcm = false;
  bool sent_gga = false;
  std::string gga = make_gga_line(12) + "\r\n";
  for (int i = 0; i < 100; ++i) {
    std::this_thread::sleep_for(std::chrono::milliseconds(10));
    RtkNtripPollResult pr{};
    rtk_ntrip_poll(nc, &pr);
    if (pr.rtcm_len > 0) saw_rtcm = true;
    if (pr.connected && !sent_gga) {
      rtk_serial_inject_rx(vser, reinterpret_cast<const uint8_t*>(gga.data()), gga.size());
      sent_gga = true;
    }
    if (saw_rtcm && got_gga.load()) break;
  }
  CHECK(saw_rtcm, "ntrip received RTCM");
  CHECK(got_gga.load(), "ntrip zero-hop GGA forwarded from serial");
  int64_t rx_b = 0, tx_b = 0;
  rtk_serial_stats(vser, &rx_b, &tx_b);
  CHECK(tx_b >= 16, "ntrip zero-hop RTCM written to virtual serial");
  rtk_ntrip_disconnect(nc);
  rtk_ntrip_destroy(nc);
  rtk_serial_destroy(vser);
  srv.join();
}

static void test_firmware_updater() {
  // Packet builder + monitor formatter
  uint8_t payload[5] = {1, 2, 3, 4, 5};
  uint8_t frame[1029]{};
  size_t flen = 0;
  CHECK(rtk_xmodem_build_1k_packet(1, payload, 5, 0, 5, 1, frame, sizeof(frame), &flen) == RTK_OK,
        "xmodem packet build");
  CHECK(flen == 1029 && frame[0] == 0x02 && frame[1] == 1 && frame[2] == 0xFE && frame[8] == 0x1A,
        "xmodem packet header & CTRLZ");
  char mbuf[64]{};
  size_t mlen = 0;
  uint8_t ack = 0x06;
  rtk_format_serial_monitor_bytes(&ack, 1, 0, mbuf, sizeof(mbuf), &mlen);
  CHECK(std::strcmp(mbuf, "[Recv]1Byte: ACK") == 0, "monitor ACK");

  // Full 7-step state machine with BOOT header
  std::vector<uint8_t> loader(36 + 100, 0);
  std::memcpy(loader.data(), "BOOTDLS", 7);
  loader[0x13] = 2; // 460800
  std::memcpy(loader.data() + 0x14, "Delos >", 7);
  std::vector<uint8_t> fw(128, 0x42);

  RtkFwConfig cfg{};
  cfg.loader_bytes = loader.data();
  cfg.loader_len = loader.size();
  cfg.firmware_bytes = fw.data();
  cfg.firmware_len = fw.size();
  cfg.initial_baud_rate = 921600;
  cfg.bl_command = "xmodem pkg";

  RtkFwTimings t{};
  t.tick_interval_ms = 1;
  t.auto_reset_period_ticks = 10;
  t.auto_reset_burst_ticks = 3;
  t.loader_start_delay_ticks = 2;
  t.prompt_window_ticks = 5;
  t.max_prompt_retries = 4;
  t.wait_xmodem_timeout_ticks = 10;
  t.flash_timeout_ticks = 40;
  t.flash_progress_report_ticks = 5;
  t.xmodem_byte_timeout_ms = 500;
  t.xmodem_max_retries = 5;
  t.rom_baud_rate = 115200;

  RtkFwStateMachine* sm = rtk_fw_sm_create(&cfg, &t);
  CHECK(sm != nullptr, "fw sm create");
  int dev_stage = 0;
  int64_t now_ms = 0;
  RtkFwPollResult pr{};
  for (int iter = 0; iter < 100; ++iter) {
    now_ms += 1;
    int32_t done = rtk_fw_sm_step(sm, now_ms);
    rtk_fw_sm_poll(sm, &pr);
    for (int i = 0; i < pr.action_count; ++i) {
      const auto& a = pr.actions[i];
      if (a.kind == RTK_FW_ACT_WRITE && a.length > 0) {
        const uint8_t* p = pr.tx_buf + a.offset;
        if (dev_stage == 0 && a.length == 3 && std::memcmp(p, "DLS", 3) == 0) {
          dev_stage = 1;
          rtk_fw_sm_feed_rx(sm, reinterpret_cast<const uint8_t*>("CCC"), 3, now_ms);
        } else if (dev_stage == 2 && p[0] == 0x02) {
          rtk_fw_sm_feed_rx(sm, &ack, 1, now_ms);
        } else if (dev_stage == 2 && p[0] == 0x04) {
          dev_stage = 3;
          rtk_fw_sm_feed_rx(sm, &ack, 1, now_ms);
        } else if (dev_stage == 4 && a.length >= 10) {
          dev_stage = 5;
          const char* ready = "Waiting for XMODEM transfer ... ";
          rtk_fw_sm_feed_rx(sm, reinterpret_cast<const uint8_t*>(ready), std::strlen(ready), now_ms);
        } else if (dev_stage == 6 && p[0] == 0x02) {
          rtk_fw_sm_feed_rx(sm, &ack, 1, now_ms);
        } else if (dev_stage == 6 && p[0] == 0x04) {
          dev_stage = 7;
          rtk_fw_sm_feed_rx(sm, &ack, 1, now_ms);
        }
      } else if (a.kind == RTK_FW_ACT_FLUSH_INPUT) {
        const uint8_t c_req = 'C';
        if (dev_stage == 1) {
          dev_stage = 2;
          rtk_fw_sm_feed_rx(sm, &c_req, 1, now_ms);
        } else if (dev_stage == 5) {
          dev_stage = 6;
          rtk_fw_sm_feed_rx(sm, &c_req, 1, now_ms);
        }
      } else if (a.kind == RTK_FW_ACT_SET_BAUD && a.value == 460800 && dev_stage == 3) {
        dev_stage = 4;
        const char* prompt = "Delos >";
        rtk_fw_sm_feed_rx(sm, reinterpret_cast<const uint8_t*>(prompt), std::strlen(prompt), now_ms);
      }
    }
    if (dev_stage == 7 && pr.result.final_step == 6) {
      dev_stage = 8;
      const char* ok_txt = "Download and flash success";
      rtk_fw_sm_feed_rx(sm, reinterpret_cast<const uint8_t*>(ok_txt), std::strlen(ok_txt), now_ms);
    }
    if (done) break;
  }
  if (!(pr.result.finished == 1 && pr.result.succeeded == 1 && pr.result.final_step == 7)) {
    std::fprintf(stderr, "fw sm debug: dev_stage=%d fin=%d ok=%d step=%d err=%s\n",
                 dev_stage, pr.result.finished, pr.result.succeeded, pr.result.final_step,
                 pr.result.error_msg ? pr.result.error_msg : "(null)");
  }
  CHECK(pr.result.finished == 1 && pr.result.succeeded == 1 && pr.result.final_step == 7,
        "fw sm completed all 7 steps");
  rtk_fw_sm_destroy(sm);
}

static void test_mqtt_client_and_parser() {
  std::string gga = make_gga_line(5);
  std::string payload = "{\"device_id\":\"fusion_1\",\"send_time\":\"2026-12-26T10:07:04.125Z\",\"gga\":\"" + gga + "\\r\\n\"}";
  RtkMqttParsedFix fix{};
  CHECK(rtk_mqtt_parse_fix(payload.data(), payload.size(), &fix) == RTK_OK && fix.valid == 1,
        "mqtt fix parse valid");
  CHECK(std::strcmp(fix.device_id, "fusion_1") == 0, "mqtt device_id");
  CHECK(fix.has_send_time == 1, "mqtt send_time");
  CHECK_NEAR(fix.pos.wgs_lat, 48.1173, 1e-6, "mqtt lat");

  const char* bad = "{\"device_id\":\"a\",\"gga\":\"$GNGGA,broken*00\"}";
  CHECK(rtk_mqtt_parse_fix(bad, std::strlen(bad), &fix) == RTK_OK && fix.valid == 0,
        "mqtt fix reject bad");

  // Loopback mock MQTT 3.1.1 broker
  int port = 0;
  sock_t listen_fd = bind_loopback(port);
  CHECK(listen_fd != kBadSock, "mqtt bind loopback");
  std::thread srv([&]() {
    sock_t c = ::accept(listen_fd, nullptr, nullptr);
    if (c != kBadSock) {
      uint8_t buf[512];
      // CONNECT
      ::recv(c, reinterpret_cast<char*>(buf), sizeof(buf), 0);
      const uint8_t connack[4] = {0x20, 0x02, 0x00, 0x00};
      ::send(c, reinterpret_cast<const char*>(connack), 4, 0);
      // SUBSCRIBE
      int sn = ::recv(c, reinterpret_cast<char*>(buf), sizeof(buf), 0);
      if (sn >= 4) {
        const uint8_t suback[5] = {0x90, 0x03, buf[2], buf[3], 0x00};
        ::send(c, reinterpret_cast<const char*>(suback), 5, 0);
        // PUBLISH
        std::vector<uint8_t> pub;
        pub.push_back(0x30);
        const size_t rem = 2 + 3 + payload.size();
        size_t r = rem;
        do {
          uint8_t d = static_cast<uint8_t>(r & 0x7F);
          r >>= 7;
          if (r > 0) d |= 0x80;
          pub.push_back(d);
        } while (r > 0);
        pub.push_back(0); pub.push_back(3);
        pub.push_back('a'); pub.push_back('p'); pub.push_back('p');
        pub.insert(pub.end(), payload.begin(), payload.end());
        ::send(c, reinterpret_cast<const char*>(pub.data()), static_cast<int>(pub.size()), 0);
      }
      std::this_thread::sleep_for(std::chrono::milliseconds(100));
      close_sock(c);
    }
    close_sock(listen_fd);
  });

  RtkMqttClient* mc = rtk_mqtt_client_create();
  CHECK(rtk_mqtt_client_connect(mc, "127.0.0.1", port, "rtk_test", "app", "", "", 0, 20, 10, 3000, 3000) == RTK_OK,
        "mqtt connect");
  bool saw_sub = false, saw_msg = false;
  for (int i = 0; i < 100 && !(saw_sub && saw_msg); ++i) {
    std::this_thread::sleep_for(std::chrono::milliseconds(10));
    RtkMqttEventBatch batch{};
    rtk_mqtt_client_poll(mc, &batch);
    for (int j = 0; j < batch.count; ++j) {
      if (batch.events[j].type == RTK_MQTT_EVT_SUBSCRIBED) saw_sub = true;
      if (batch.events[j].type == RTK_MQTT_EVT_MESSAGE) saw_msg = true;
    }
  }
  CHECK(saw_sub && saw_msg, "mqtt subscribed and received publish");
  rtk_mqtt_client_disconnect(mc);
  rtk_mqtt_client_destroy(mc);
  srv.join();
}

static void test_log_archive_and_helpers() {
  char jsonl[512]{};
  size_t jlen = 0;
  CHECK(rtk_mqtt_format_record_jsonl("dev1", nullptr, "2026-12-26T00:00:00Z", "$GPGGA", jsonl, sizeof(jsonl), &jlen) == RTK_OK,
        "format jsonl");
  CHECK(std::strstr(jsonl, "\"send_time\":null") != nullptr && jsonl[jlen - 1] == '\n', "jsonl content");

  char err[128]{};
  RtkGgaLogWriter* lw = rtk_gga_log_create();
  CHECK(rtk_gga_log_validate_filename("GGA20261226.txt") == 1, "valid gga filename");
  CHECK(rtk_gga_log_validate_filename("../evil.txt") == 0, "reject traversal");
  CHECK(rtk_gga_log_write(lw, "rtk_log_测试", "GGA20261226.txt", "$GPGGA", 6, err, sizeof(err)) == RTK_OK,
        "gga log write");
  CHECK(rtk_gga_log_flush(lw, err, sizeof(err)) == RTK_OK, "gga log flush");
  CHECK(rtk_gga_log_delete(lw, "rtk_log_测试", "GGA20261226.txt", err, sizeof(err)) == RTK_OK,
        "gga log delete");
  rtk_gga_log_destroy(lw);
#ifdef _WIN32
  {
    int wlen = MultiByteToWideChar(CP_UTF8, 0, "rtk_log_测试", -1, nullptr, 0);
    std::wstring wp(static_cast<size_t>(wlen - 1), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, "rtk_log_测试", -1, wp.data(), wlen);
    RemoveDirectoryW(wp.c_str());
  }
#else
  std::remove("rtk_log_测试");
#endif

  // BLE GNSS decode
  std::string ble = make_gga_line(1) + "\r\n";
  char sbuf[512]{};
  int32_t soff[4]{}, slen[4]{}, scnt = 0;
  rtk_ble_decode_gnss_notification(
      reinterpret_cast<const uint8_t*>(ble.data()), ble.size(),
      sbuf, sizeof(sbuf), soff, slen, 4, &scnt);
  CHECK(scnt == 1, "ble decode 1 gga");

  // STM32 config JSON + preprocess
  const char* cfg_json =
      "{\"ntrip_url\":\"u:p@h:8001/M\",\"apn\":\"cmnet\",\"four_g_enabled\":true,"
      "\"net_mode\":\"4g\",\"mqtt_enabled\":true,\"wifi_ssid\":\"W\",\"wifi_password\":\"P\","
      "\"mqtt_host\":\"127.0.0.1\",\"mqtt_port\":1883,\"mqtt_username\":\"u\","
      "\"mqtt_password\":\"p\",\"mqtt_topic\":\"app\",\"mqtt_client_id\":\"\","
      "\"mqtt_qos\":0,\"leverarm_m\":[-0.2,0,-0.8],\"nav_rate_hz\":10,"
      "\"device_sn\":\"SN1\",\"nav_fw_version\":\"1.0\"}";
  RtkStm32DeviceConfig cfg{};
  CHECK(rtk_stm32_parse_config_json(cfg_json, std::strlen(cfg_json), &cfg) == RTK_OK && cfg.valid == 1,
        "stm32 config parse");
  CHECK(std::strcmp(cfg.device_sn, "SN1") == 0 && cfg.nav_rate_hz == 10, "stm32 config fields");

  char pbuf[256]{};
  size_t plen = 0;
  const char* ssid_cmd = "set wifi_ssid Lab 2.4G";
  CHECK(rtk_stm32_preprocess_command(ssid_cmd, std::strlen(ssid_cmd), pbuf, sizeof(pbuf), &plen) == RTK_OK,
        "preprocess wifi_ssid");
  CHECK(std::strcmp(pbuf, "set wifi_ssid_b64 TGFiIDIuNEc=") == 0, "wifi_ssid base64");

  uint8_t hb[3] = {0x0A, 0xBC, 0xFF};
  char hbuf[16]{};
  size_t hlen = 0;
  rtk_format_hex_bytes(hb, 3, hbuf, sizeof(hbuf), &hlen);
  hbuf[hlen] = '\0';
  CHECK(std::strcmp(hbuf, "0A BC FF ") == 0, "hex formatter");
}

static void test_phase3_stm32_protocol() {
  char err[128]{};
  RtkStm32EncodedCmd enc{};
  const char* c1 = "get config";
  CHECK(rtk_stm32_encode_config_command(c1, std::strlen(c1), 0, &enc, err, sizeof(err)) == RTK_OK,
        "stm32 encode get config");
  CHECK(std::strcmp(enc.line_with_crc, "get config*2F4D18CE") == 0, "stm32 crc vector");
  CHECK(enc.frame_len == 30 && enc.frame[0] == 0xAA && enc.frame[1] == 0x55, "stm32 frame hdr");

  const char* c2 = "get config*2f4d18ce\r\n";
  CHECK(rtk_stm32_encode_config_command(c2, std::strlen(c2), 0, &enc, err, sizeof(err)) == RTK_OK,
        "stm32 reuse crc");
  CHECK(std::strcmp(enc.line_with_crc, "get config*2F4D18CE") == 0, "stm32 reuse crc no double");

  const char* cbad = "get config\r\nsaveconfig";
  CHECK(rtk_stm32_encode_config_command(cbad, std::strlen(cbad), 0, &enc, err, sizeof(err)) != RTK_OK,
        "stm32 reject newline");

  char hint[128]{};
  size_t hlen = 0;
  CHECK(rtk_stm32_describe_error("navrate", 7, hint, sizeof(hint), &hlen) == RTK_OK && hlen > 0,
        "stm32 describe error");

  RtkStm32RespParser* rp = rtk_stm32_resp_parser_create();
  CHECK(rp != nullptr, "stm32 resp create");
  const std::string stream =
      "config {\"ntrip_url\":\"u:p@host:8001/M\",\"apn\":\"cmnet\",\"four_g_enabled\":true,"
      "\"net_mode\":\"wifi\",\"mqtt_enabled\":true,\"wifi_ssid\":\"办公室 2.4G\",\"wifi_password\":\"s\","
      "\"mqtt_host\":\"127.0.0.1\",\"mqtt_port\":1883,\"mqtt_username\":\"a\",\"mqtt_password\":\"b\","
      "\"mqtt_topic\":\"t\",\"mqtt_client_id\":\"\",\"mqtt_qos\":1,\"leverarm_m\":[-0.2,0,-0.8],"
      "\"nav_rate_hz\":20,\"device_sn\":\"fusion_01\",\"nav_fw_version\":\"1.1\"}\r\n"
      "set navrate 15 ERR NAVRATE\r\n"
      "sourcetable begin\r\n"
      "STR;RTCM33_C;BJ;RTCM 3.3;1004;2;GPS+BDS\r\n"
      "sourcetable end OK 128\r\n";
  int cfg_ev = 0, err_ev = 0, mp_ev = 0, end_ev = 0;
  for (size_t off = 0; off < stream.size(); off += 5) {
    const size_t n = std::min<size_t>(5, stream.size() - off);
    RtkStm32RespBatch batch{};
    rtk_stm32_resp_parser_feed(rp, reinterpret_cast<const uint8_t*>(stream.data() + off), n, &batch);
    for (int i = 0; i < batch.event_count; ++i) {
      const auto k = batch.events[i].kind;
      if (k == RTK_STM32_EVT_CONFIG_SNAPSHOT) ++cfg_ev;
      if (k == RTK_STM32_EVT_ERROR) ++err_ev;
      if (k == RTK_STM32_EVT_SOURCETABLE_MOUNT) ++mp_ev;
      if (k == RTK_STM32_EVT_SOURCETABLE_END_OK) ++end_ev;
    }
  }
  CHECK(cfg_ev == 1 && err_ev == 1 && mp_ev == 1 && end_ev == 1, "stm32 resp split utf8");
  rtk_stm32_resp_parser_destroy(rp);
}

static void test_phase3_xmodem_sm() {
  std::vector<uint8_t> payload(257u * 1024u + 17u);
  for (size_t i = 0; i < payload.size(); ++i) payload[i] = static_cast<uint8_t>(i & 0xFF);
  RtkXmodemSm* sm = rtk_xmodem_sm_create(payload.data(), payload.size(), 500, 5, 0);
  CHECK(sm != nullptr, "xmodem sm create");
  int64_t now_ms = 0;
  int blocks = 0;
  uint8_t last_seq = 0;
  RtkXmodemPollResult pr{};
  rtk_xmodem_sm_step(sm, now_ms);
  rtk_xmodem_sm_poll(sm, &pr);
  const uint8_t c_req = 'C';
  const uint8_t ack = 0x06;
  rtk_xmodem_sm_feed_rx(sm, &c_req, 1, now_ms);
  for (int iter = 0; iter < 300 && !pr.finished; ++iter) {
    rtk_xmodem_sm_poll(sm, &pr);
    for (int i = 0; i < pr.action_count; ++i) {
      const auto& a = pr.actions[i];
      if (a.kind == RTK_FW_ACT_WRITE && a.length > 0) {
        const uint8_t* p = pr.tx_buf + a.offset;
        if (p[0] == 0x02) {
          ++blocks;
          last_seq = p[1];
          rtk_xmodem_sm_feed_rx(sm, &ack, 1, now_ms);
        } else if (p[0] == 0x04) {
          rtk_xmodem_sm_feed_rx(sm, &ack, 1, now_ms);
        }
      }
    }
  }
  CHECK(pr.finished == 1 && pr.status_code == 0, "xmodem sm finished ok");
  CHECK(blocks == 258 && last_seq == 2, "xmodem sm rollover 255->0->1->2");
  rtk_xmodem_sm_destroy(sm);

  // Timeout sends 3x CAN
  uint8_t one = 0x42;
  RtkXmodemSm* sm2 = rtk_xmodem_sm_create(&one, 1, 100, 3, 0);
  rtk_xmodem_sm_step(sm2, 0);
  rtk_xmodem_sm_poll(sm2, &pr);
  rtk_xmodem_sm_step(sm2, 101);
  rtk_xmodem_sm_poll(sm2, &pr);
  int cans = 0;
  for (int i = 0; i < pr.action_count; ++i) {
    if (pr.actions[i].kind == RTK_FW_ACT_WRITE && pr.actions[i].length == 1 &&
        pr.tx_buf[pr.actions[i].offset] == 0x18) {
      ++cans;
    }
  }
  CHECK(pr.finished == 1 && pr.status_code == 3 && cans == 3, "xmodem sm sync timeout 3x CAN");
  rtk_xmodem_sm_destroy(sm2);
}

static void test_phase3_mqtt_store() {
  RtkMqttStore* st = rtk_mqtt_store_create(2, 3, 2);
  CHECK(st != nullptr, "mqtt store create");
  auto make_p = [](const char* id, const char* t, int s) {
    return std::string("{\"device_id\":\"") + id + "\",\"send_time\":\"" + t +
           "\",\"gga\":\"" + make_gga_line(s) + "\\r\\n\"}";
  };
  RtkMqttIngestSummary r{};
  auto p1 = make_p("a", "2026-01-01T00:00:01Z", 1);
  CHECK(rtk_mqtt_store_ingest(st, p1.data(), p1.size(), 1000, 1, &r) == RTK_OK && r.accepted == 1,
        "mqtt store accept a1");
  CHECK(r.is_new_device == 1 && r.device_slot >= 0, "mqtt store new slot a");
  const int32_t slot_a = r.device_slot;
  CHECK(r.jsonl_len > 10 && r.jsonl_line[r.jsonl_len - 1] == '\n', "mqtt store jsonl");

  // Lazy device meta & latest query
  int32_t dlen = 0;
  uint64_t drev = 0;
  CHECK(rtk_mqtt_store_device_meta(st, slot_a, &dlen, &drev) == RTK_OK && dlen == 1,
        "mqtt store device meta");
  RtkMqttStoredFix lf{};
  CHECK(rtk_mqtt_store_device_latest(st, slot_a, &lf) == RTK_OK && lf.received_at_us == 1000,
        "mqtt store device latest");

  // Duplicate rejected
  CHECK(rtk_mqtt_store_ingest(st, p1.data(), p1.size(), 2000, 0, &r) == RTK_OK && r.accepted == 0,
        "mqtt store reject dup");
  // Out of order rejected
  auto p0 = make_p("a", "2026-01-01T00:00:00Z", 0);
  CHECK(rtk_mqtt_store_ingest(st, p0.data(), p0.size(), 3000, 0, &r) == RTK_OK && r.accepted == 0,
        "mqtt store reject old");
  // Fill global cap & LRU
  auto p2 = make_p("a", "2026-01-01T00:00:02Z", 2);
  auto p3 = make_p("b", "2026-01-01T00:00:03Z", 3);
  auto p4 = make_p("b", "2026-01-01T00:00:04Z", 4);
  rtk_mqtt_store_ingest(st, p2.data(), p2.size(), 4000, 0, &r);
  rtk_mqtt_store_ingest(st, p3.data(), p3.size(), 5000, 0, &r);
  const int32_t slot_b = r.device_slot;
  rtk_mqtt_store_ingest(st, p4.data(), p4.size(), 6000, 0, &r);
  CHECK(r.total_points == 3, "mqtt store global evict");
  const RtkMqttStoredFix* pts = nullptr;
  int32_t pcnt = 0;
  CHECK(rtk_mqtt_store_device_points(st, slot_b, &pts, &pcnt) == RTK_OK && pcnt == 2,
        "mqtt store device points b");
  CHECK(rtk_mqtt_store_device_meta(st, slot_a, &dlen, &drev) == RTK_OK && dlen == 1,
        "mqtt store a evicted down to 1");
  auto p5 = make_p("c", "2026-01-01T00:00:05Z", 5);
  rtk_mqtt_store_ingest(st, p5.data(), p5.size(), 7000, 0, &r);
  CHECK(r.device_count == 2 && r.has_evicted_device == 1 && r.evicted_slot == slot_a,
        "mqtt store lru device evict");
  rtk_mqtt_store_destroy(st);

  // IMU history ring wrap + add_sample fast path
  RtkImuHistory* ih = rtk_imu_history_create(4, 10);
  for (int i = 0; i < 10; ++i) {
    rtk_imu_history_add_sample(
        ih,
        RTK_IMU_BIT0_AX | RTK_IMU_BIT0_AY | RTK_IMU_BIT0_AZ,
        RTK_IMU_BIT1_GPS_WEEK | RTK_IMU_BIT1_GPS_TOW_NANOS,
        static_cast<double>(i), 0.0, 1.0,
        0.0, 0.0, 0.0,
        0.0, 0.0, 0.0,
        2400, static_cast<uint64_t>(i) * 100000000ULL,
        i * 100000LL, 1000000LL + i * 100000LL);
  }
  const int64_t* qt = nullptr;
  const double* qx = nullptr;
  const double* qy = nullptr;
  const double* qz = nullptr;
  int32_t qn = 0;
  CHECK(rtk_imu_history_query_window(ih, 0, 5, &qt, &qx, &qy, &qz, &qn) == RTK_OK && qn == 4,
        "imu history ring wrap count");
  CHECK_NEAR(qx[0], 6.0, 1e-9, "imu history ring wrap first");
  CHECK_NEAR(qx[3], 9.0, 1e-9, "imu history ring wrap last");
  rtk_imu_history_destroy(ih);
}

static void test_phase3_charts_and_geometry() {
  // Accuracy chart series
  int64_t t[4] = {0, 1000000, 2000000, 3000000};
  double c0[4] = {-1.0, 2.0, std::numeric_limits<double>::quiet_NaN(), 0.5};
  double c1[4] = {0.0, 0.5, 0.0, -0.5};
  double c2[4] = {0.1, 0.2, 0.3, 0.4};
  RtkAccuracyChartSeries* s = rtk_accuracy_chart_series_create(4, t, c0, c1, c2, nullptr);
  int32_t hv = 0; double mn = 0, mx = 0;
  rtk_accuracy_chart_series_bounds(s, &hv, &mn, &mx);
  CHECK(hv == 1 && mn == -1.0 && mx == 2.0, "chart bounds");
  RtkChartPolylineResult pr{};
  rtk_accuracy_chart_series_decimate(s, 0, 0, 300, 100, -1.5, 2.5, &pr);
  CHECK(pr.axis_count == 3 && pr.counts[0] > 0, "chart decimate");
  CHECK(rtk_accuracy_chart_series_nearest(s, 150, 0, 300) == 1, "chart nearest tie left");
  rtk_accuracy_chart_series_destroy(s);

  // IMU file trace decimate (wrap degrees + break)
  double ft[5] = {0, 1, 2, 3, 4};
  double fv0[5] = {0, 1, 2, 3, 4};
  double fv1[5] = {0, 0, 0, 0, 0};
  double fv2[5] = {178, 179, -179, -178, -177};
  uint8_t ff[5] = {0, 0, 0, 1, 0};
  RtkImuFileTraceSource* ts = rtk_imu_file_trace_source_create(5, ft, fv0, fv1, fv2, ff);
  RtkImuFileTraceResult tr{};
  rtk_imu_file_trace_decimate(ts, 2, 0, 4, 400, 1, &tr);
  CHECK(tr.segment_count == 3, "imu file trace wrap+break splits into 3 segs");
  rtk_imu_file_trace_source_destroy(ts);

  // Simplify polyline ENU & nearest map point
  double lats[5] = {30.0, 30.0001, 30.0002, 30.0003, 30.0004};
  double lons[5] = {114.0, 114.0, 114.0005, 114.0, 114.0};
  int32_t keep[5]{}; int32_t kcnt = 0;
  // Points 1 and 3 are ~10m off legs 0->2 and 2->4; peak 2 is ~48m off 0->4.
  rtk_simplify_polyline_enu(lats, lons, 5, 15.0, keep, &kcnt);
  CHECK(kcnt == 3 && keep[0] == 0 && keep[1] == 2 && keep[2] == 4, "simplify ENU");

  double tx = 256.0 * std::pow(2.0, 15.0) * (114.0 / 360.0 + 0.5);
  double sinl = std::sin(30.0001 * 3.1415926535897932384626 / 180.0);
  double ty = 256.0 * std::pow(2.0, 15.0) *
              (0.5 - 0.5 * std::log((1.0 + sinl) / (1.0 - sinl)) / (2.0 * 3.1415926535897932384626));
  int32_t near_idx = rtk_find_nearest_map_point(lats, lons, nullptr, 5, 15.0, tx, ty, 29.0, 31.0, 1, 113.0, 115.0, 24.0);
  CHECK(near_idx == 1, "find nearest map point");
}

static void test_phase3_satellite_and_terminal() {
  RtkSerialPort* p = rtk_serial_create_virtual(460800);
  rtk_serial_set_consumers(p, RTK_SERIAL_CONSUMER_SATELLITE);
  const char* gsv = "$GPGSV,1,1,02,01,45,120,40,02,30,240,35,1*6E\r\n";
  rtk_serial_inject_rx(p, reinterpret_cast<const uint8_t*>(gsv), std::strlen(gsv));
  const RtkSatelliteRecord* sats = nullptr;
  int32_t counts[6]{}, total = 0;
  int64_t rev = 0, last_ms = 0;
  rtk_serial_satellite_snapshot(p, &sats, counts, &total, &rev, &last_ms);
  CHECK(total == 2 && counts[0] == 2 && rev > 0, "native serial satellite pipeline");

  RtkSerialTerminal* term = rtk_serial_terminal_create(1000);
  rtk_serial_terminal_set_options(term, 0, 0, 1, 1);
  rtk_serial_terminal_attach_serial(term, p);
  const uint8_t resp_payload[] = "get config OK\r\n";
  uint8_t frame[64]{};
  size_t flen = 0;
  rtk_uart_mux_encode(0x01, 0, resp_payload, sizeof(resp_payload) - 1, frame, sizeof(frame), &flen);
  rtk_serial_inject_rx(p, frame, flen);
  RtkSerialTerminalSnapshot snap{};
  rtk_serial_terminal_snapshot(term, -1, &snap);
  CHECK(snap.changed == 1 && snap.line_count == 1 && snap.line_kinds[0] == 2,
        "native serial terminal hook + configOk");
  rtk_serial_terminal_attach_serial(term, nullptr);
  rtk_serial_terminal_destroy(term);
  rtk_serial_destroy(p);
}

int main() {
  CHECK(rtk_core_version() == 0x00000300u, "version check");
  test_coords();
  test_protocols();
  test_imu_parser_and_truth_accuracy();
  test_utf8_file_io();
  test_satellite_tracker();
  test_trajectory_culler();
  test_serial_engine();
  test_ntrip_client();
  test_firmware_updater();
  test_mqtt_client_and_parser();
  test_log_archive_and_helpers();
  test_phase3_stm32_protocol();
  test_phase3_xmodem_sm();
  test_phase3_mqtt_store();
  test_phase3_charts_and_geometry();
  test_phase3_satellite_and_terminal();
  if (g_failures == 0) {
    std::printf("ALL rtk_core_tests PASSED\n");
    return 0;
  }
  std::fprintf(stderr, "%d rtk_core_tests FAILED\n", g_failures);
  return 1;
}
