#ifndef RTK_INTERNAL_HPP_
#define RTK_INTERNAL_HPP_

#include "rtk_core.h"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <string_view>

#ifdef _WIN32
  #ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
  #endif
  #include <windows.h>
  #include <sys/stat.h>
#else
  #include <sys/stat.h>
#endif

namespace rtk {

inline constexpr double kPi = 3.1415926535897932384626;
inline constexpr int64_t kMicrosPerSecond = 1000000LL;
inline constexpr int64_t kSecondsPerDay = 86400LL;
inline constexpr int64_t kMicrosPerDay = kSecondsPerDay * kMicrosPerSecond;
inline constexpr int64_t kSecondsPerWeek = 604800LL;
inline constexpr uint64_t kNanosPerWeek = 604800000000000ULL;
// Howard Hinnant days_from_civil(1980, 1, 6) == 3657 days since 1970-01-01.
inline constexpr int64_t kGpsEpochUnixDays = 3657LL;
inline constexpr int64_t kGpsEpochUnixMicros = kGpsEpochUnixDays * kMicrosPerDay;

inline void write_err(char* err_buf, size_t err_cap, const std::string& msg) {
  if (!err_buf || err_cap == 0) return;
  const size_t n = std::min(msg.size(), err_cap - 1);
  if (n > 0) std::memcpy(err_buf, msg.data(), n);
  err_buf[n] = '\0';
}

inline uint16_t read_u16_le(const uint8_t* p) {
  uint16_t v;
  std::memcpy(&v, p, sizeof(v));
  return v;
}

inline int16_t read_i16_le(const uint8_t* p) {
  int16_t v;
  std::memcpy(&v, p, sizeof(v));
  return v;
}

inline uint32_t read_u32_le(const uint8_t* p) {
  uint32_t v;
  std::memcpy(&v, p, sizeof(v));
  return v;
}

inline int32_t read_i32_le(const uint8_t* p) {
  int32_t v;
  std::memcpy(&v, p, sizeof(v));
  return v;
}

inline uint64_t read_u64_le(const uint8_t* p) {
  uint64_t v;
  std::memcpy(&v, p, sizeof(v));
  return v;
}

inline int64_t read_i64_le(const uint8_t* p) {
  int64_t v;
  std::memcpy(&v, p, sizeof(v));
  return v;
}

/* Euclidean modulo matching Dart's `%` operator for positive divisor. */
inline double euclidean_mod(double x, double m) {
  double r = std::fmod(x, m);
  if (r < 0.0) r += m;
  return r;
}

/* Matches Dart: (angle + 180) % 360 - 180 */
inline double wrap_angle_180(double angle) {
  return euclidean_mod(angle + 180.0, 360.0) - 180.0;
}

/* Matches Dart's _wrapHeadingDegrees in lib/imu_file_data.dart verbatim. */
inline double wrap_heading_180(double value) {
  if (value >= -180.0 && value <= 180.0) return value;
  const double wrapped = euclidean_mod(value, 360.0);
  if (wrapped > 180.0) return wrapped - 360.0;
  return (wrapped == 180.0 && value < 0.0) ? -180.0 : wrapped;
}

inline bool is_finite(double v) {
  return std::isfinite(v);
}

/* Howard Hinnant's exact civil <-> Unix days conversion (proleptic Gregorian). */
inline int64_t days_from_civil(int y, unsigned m, unsigned d) {
  y -= m <= 2;
  const int64_t era = (y >= 0 ? y : y - 399) / 400;
  const unsigned yoe = static_cast<unsigned>(y - era * 400);
  const unsigned doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1;
  const unsigned doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
  return era * 146097 + static_cast<int64_t>(doe) - 719468;
}

inline void civil_from_days(int64_t z, int& y, int& m, int& d) {
  z += 719468;
  const int64_t era = (z >= 0 ? z : z - 146096) / 146097;
  const unsigned doe = static_cast<unsigned>(z - era * 146097);
  const unsigned yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
  y = static_cast<int>(yoe + era * 400);
  const unsigned doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
  const unsigned mp = (5 * doy + 2) / 153;
  d = static_cast<int>(doy - (153 * mp + 2) / 5 + 1);
  m = static_cast<int>(mp + (mp < 10 ? 3 : -9));
  y += (m <= 2);
}

inline bool is_valid_civil_date(int y, int m, int d) {
  if (m < 1 || m > 12 || d < 1 || d > 31) return false;
  static constexpr int kDays[12] = {31, 28, 31, 30, 31, 30,
                                    31, 31, 30, 31, 30, 31};
  int dim = kDays[m - 1];
  if (m == 2 && ((y % 4 == 0 && y % 100 != 0) || (y % 400 == 0))) {
    dim = 29;
  }
  return d <= dim;
}

inline int64_t utc_to_micros(
    int y, int m, int d, int h, int mi, int s, int64_t sub_us = 0) {
  const int64_t days = days_from_civil(y, static_cast<unsigned>(m),
                                       static_cast<unsigned>(d));
  const int64_t secs =
      days * kSecondsPerDay + h * 3600LL + mi * 60LL + s;
  return secs * kMicrosPerSecond + sub_us;
}

inline int64_t floor_div(int64_t a, int64_t b) {
  int64_t q = a / b;
  int64_t r = a % b;
  if (r < 0) --q;
  return q;
}

inline int64_t floor_to_utc_day_micros(int64_t micros) {
  return floor_div(micros, kMicrosPerDay) * kMicrosPerDay;
}

/* Cross-platform UTF-8 file helpers (mandatory for Chinese paths on Windows). */
#ifdef _WIN32
inline std::wstring utf8_to_wide(const char* utf8) {
  if (!utf8 || !*utf8) return std::wstring();
  const int len = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, nullptr, 0);
  if (len <= 0) return std::wstring();
  std::wstring out(static_cast<size_t>(len - 1), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8, -1, out.data(), len);
  return out;
}

inline std::FILE* open_file_utf8(const char* utf8_path, const char* mode) {
  if (!utf8_path || !mode) return nullptr;
  std::wstring wpath = utf8_to_wide(utf8_path);
  std::wstring wmode = utf8_to_wide(mode);
  if (wpath.empty() || wmode.empty()) return nullptr;
  return _wfopen(wpath.c_str(), wmode.c_str());
}

inline int64_t file_size_utf8(const char* utf8_path) {
  if (!utf8_path) return -1;
  std::wstring wpath = utf8_to_wide(utf8_path);
  if (wpath.empty()) return -1;
  struct _stat64 st{};
  if (_wstat64(wpath.c_str(), &st) != 0) return -1;
  return static_cast<int64_t>(st.st_size);
}
#else
inline std::FILE* open_file_utf8(const char* utf8_path, const char* mode) {
  if (!utf8_path || !mode) return nullptr;
  return std::fopen(utf8_path, mode);
}

inline int64_t file_size_utf8(const char* utf8_path) {
  if (!utf8_path) return -1;
  struct stat st{};
  if (stat(utf8_path, &st) != 0) return -1;
  return static_cast<int64_t>(st.st_size);
}
#endif

inline bool is_ascii_space(char c) {
  return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\v' || c == '\f';
}

inline std::string_view trim_ascii(std::string_view sv) {
  while (!sv.empty() && is_ascii_space(sv.front())) sv.remove_prefix(1);
  while (!sv.empty() && is_ascii_space(sv.back())) sv.remove_suffix(1);
  return sv;
}

/* Locale-independent ASCII double parser with optional Fortran D/d exponent. */
inline bool parse_double_ascii(std::string_view sv, double& out,
                               bool allow_fortran_d = false) {
  sv = trim_ascii(sv);
  if (sv.empty()) return false;
  char stack_buf[128];
  std::string heap_buf;
  const char* src = nullptr;
  const size_t n = sv.size();
  bool has_d = false;
  if (allow_fortran_d) {
    for (size_t i = 0; i < n; ++i) {
      if (sv[i] == 'D' || sv[i] == 'd') {
        has_d = true;
        break;
      }
    }
  }
  // Reject leading '0x'/'0X' hex floats that strtod accepts but Dart rejects.
  size_t s0 = 0;
  if (sv[s0] == '+' || sv[s0] == '-') ++s0;
  if (s0 + 1 < n && sv[s0] == '0' && (sv[s0 + 1] == 'x' || sv[s0 + 1] == 'X')) {
    return false;
  }

  if (n < sizeof(stack_buf)) {
    std::memcpy(stack_buf, sv.data(), n);
    stack_buf[n] = '\0';
    if (has_d) {
      for (size_t i = 0; i < n; ++i) {
        if (stack_buf[i] == 'D' || stack_buf[i] == 'd') stack_buf[i] = 'e';
      }
    }
    src = stack_buf;
  } else {
    heap_buf.assign(sv.data(), n);
    if (has_d) {
      for (char& ch : heap_buf) {
        if (ch == 'D' || ch == 'd') ch = 'e';
      }
    }
    src = heap_buf.c_str();
  }

  char* end = nullptr;
  const double v = std::strtod(src, &end);
  if (end != src + n) return false;
  if (!std::isfinite(v)) return false;
  out = v;
  return true;
}

inline bool parse_int64_ascii(std::string_view sv, int64_t& out) {
  sv = trim_ascii(sv);
  if (sv.empty()) return false;
  size_t i = 0;
  bool neg = false;
  if (sv[i] == '-') {
    neg = true;
    ++i;
  } else if (sv[i] == '+') {
    ++i;
  }
  if (i >= sv.size()) return false;
  uint64_t acc = 0;
  for (; i < sv.size(); ++i) {
    const unsigned char c = static_cast<unsigned char>(sv[i]);
    if (c < '0' || c > '9') return false;
    const uint64_t d = static_cast<uint64_t>(c - '0');
    if (acc > (UINT64_MAX - d) / 10ULL) return false;
    acc = acc * 10ULL + d;
  }
  if (neg) {
    if (acc > (1ULL << 63)) return false;
    out = acc == (1ULL << 63) ? INT64_MIN : -static_cast<int64_t>(acc);
  } else {
    if (acc > static_cast<uint64_t>(INT64_MAX)) return false;
    out = static_cast<int64_t>(acc);
  }
  return true;
}

inline bool parse_digits_int(const char* p, size_t n, int& out) {
  int v = 0;
  for (size_t i = 0; i < n; ++i) {
    const unsigned char c = static_cast<unsigned char>(p[i]);
    if (c < '0' || c > '9') return false;
    v = v * 10 + static_cast<int>(c - '0');
  }
  out = v;
  return true;
}

inline bool imu_horizontal_ready(const RtkImuFrame& f) {
  if (f.bits1 & RTK_IMU_BIT1_STARTUP_STAGE) {
    return f.startup_stage == 1 || f.startup_stage == 2 || f.startup_stage == 3;
  }
  return (f.bits1 & RTK_IMU_BIT1_FUSION_STATE) &&
         (f.fusion_state == 1 || f.fusion_state == 4 || f.fusion_state == 5);
}

inline bool imu_heading_ready(const RtkImuFrame& f) {
  if (f.bits1 & RTK_IMU_BIT1_STARTUP_STAGE) {
    return f.startup_stage == 3;
  }
  return (f.bits1 & RTK_IMU_BIT1_FUSION_STATE) &&
         (f.fusion_state == 4 || f.fusion_state == 5);
}

inline int64_t imu_utc_subsecond_usec(const RtkImuFrame& f) {
  if (f.bits1 & RTK_IMU_BIT1_UTC_USEC) return static_cast<int64_t>(f.utc_usec);
  if (f.bits1 & RTK_IMU_BIT1_UTC_MSEC) {
    return static_cast<int64_t>(f.utc_msec) * 1000LL;
  }
  return -1;
}

inline bool imu_utc_micros(const RtkImuFrame& f, int64_t& out_micros) {
  constexpr uint32_t kNeed =
      RTK_IMU_BIT1_UTC_YEAR | RTK_IMU_BIT1_UTC_MONTH | RTK_IMU_BIT1_UTC_DAY |
      RTK_IMU_BIT1_UTC_HOUR | RTK_IMU_BIT1_UTC_MIN | RTK_IMU_BIT1_UTC_SEC;
  if ((f.bits1 & kNeed) != kNeed) return false;
  int64_t sub = imu_utc_subsecond_usec(f);
  if (sub < 0) sub = 0;
  if (sub >= 1000000LL) return false;
  if (f.utc_year < 0 || f.utc_year > 9999) return false;
  if (!is_valid_civil_date(f.utc_year, f.utc_month, f.utc_day)) return false;
  if (f.utc_hour < 0 || f.utc_hour > 23 || f.utc_min < 0 || f.utc_min > 59 ||
      f.utc_sec < 0 || f.utc_sec >= 60) {
    return false;
  }
  out_micros = utc_to_micros(
      f.utc_year, f.utc_month, f.utc_day,
      f.utc_hour, f.utc_min, f.utc_sec, sub);
  return true;
}

inline bool parse_utc_seconds_of_day_ascii(std::string_view sv, double& out_sec,
                                           int* out_frac_digits = nullptr) {
  // Accept HHMMSS(.digits)? or HH:MM:SS(.digits)?
  size_t pos = 0;
  int h = 0, m = 0, s = 0;
  if (sv.size() >= 6 && sv[2] != ':') {
    if (!parse_digits_int(sv.data(), 6, h)) return false;
    s = h % 100;
    h /= 100;
    m = h % 100;
    h /= 100;
    pos = 6;
  } else if (sv.size() >= 8 && sv[2] == ':' && sv[5] == ':') {
    if (!parse_digits_int(sv.data(), 2, h) ||
        !parse_digits_int(sv.data() + 3, 2, m) ||
        !parse_digits_int(sv.data() + 6, 2, s)) {
      return false;
    }
    pos = 8;
  } else {
    return false;
  }
  if (h > 23 || m > 59 || s >= 60) return false;
  double frac = 0.0;
  int fdigits = 0;
  if (pos < sv.size()) {
    if (sv[pos] != '.' || pos + 1 >= sv.size()) return false;
    double scale = 0.1;
    for (size_t i = pos + 1; i < sv.size(); ++i) {
      const unsigned char c = static_cast<unsigned char>(sv[i]);
      if (c < '0' || c > '9') return false;
      frac += (c - '0') * scale;
      scale *= 0.1;
      ++fdigits;
    }
  }
  out_sec = h * 3600.0 + m * 60.0 + s + frac;
  if (out_frac_digits) *out_frac_digits = (fdigits <= 6) ? fdigits : -1;
  return true;
}

inline int64_t seconds_to_micros_rounded(double v) {
  return static_cast<int64_t>(std::llround(v * 1e6));
}

template <typename T>
inline T* alloc_array(size_t count) {
  if (count == 0) return nullptr;
  return static_cast<T*>(rtk_alloc(count * sizeof(T)));
}

/* Shared helper to populate an RtkImuFrame from a raw 0x59 0x53 buffer. */
void decode_imu_buffer(
    const uint8_t* data,
    size_t len,
    std::string_view* /*unused*/ = nullptr);

/* Internal C++ class forward declarations for reuse between modules. */
class ImuParserCore {
 public:
  void reset();
  void feed(const uint8_t* data, size_t len,
            void (*cb)(const RtkImuFrame&, void*), void* ctx);
  template <typename Fn>
  void feed_fn(const uint8_t* data, size_t len, Fn&& fn) {
    struct Tr {
      Fn* f;
      static void call(const RtkImuFrame& frame, void* p) {
        (*static_cast<Tr*>(p)->f)(frame);
      }
    } tr{&fn};
    feed(data, len, &Tr::call, &tr);
  }

 private:
  uint8_t* buf_ = nullptr;
  size_t cap_ = 0;
  size_t head_ = 0;
  size_t tail_ = 0;
  void append(const uint8_t* data, size_t add_len);
  void grow(size_t needed);
 public:
  ~ImuParserCore() { std::free(buf_); }
  ImuParserCore() = default;
  ImuParserCore(const ImuParserCore&) = delete;
  ImuParserCore& operator=(const ImuParserCore&) = delete;
};

/* Internal streaming NMEA line extractor matching PositioningPage's NmeaParser. */
class NmeaParserCore {
 public:
  ~NmeaParserCore() { std::free(buf_); }
  NmeaParserCore() = default;
  NmeaParserCore(const NmeaParserCore&) = delete;
  NmeaParserCore& operator=(const NmeaParserCore&) = delete;
  void reset();
  void feed(const uint8_t* data, size_t len,
            void (*cb)(const char*, size_t, void*), void* ctx);
  template <typename Fn>
  void feed_fn(const uint8_t* data, size_t len, Fn&& fn) {
    struct Tr {
      Fn* f;
      static void call(const char* line, size_t n, void* p) {
        (*static_cast<Tr*>(p)->f)(line, n);
      }
    } tr{&fn};
    feed(data, len, &Tr::call, &tr);
  }

 private:
  uint8_t* buf_ = nullptr;
  size_t cap_ = 0;
  size_t head_ = 0;
  size_t tail_ = 0;
  void append(const uint8_t* data, size_t add_len);
};

/* Internal IMU file builder factory (reused by position_file_load). */
RtkImuFileBuilder* internal_imu_file_builder_create(int32_t max_points);
void internal_imu_file_builder_add(RtkImuFileBuilder* b, const RtkImuFrame& f);
RtkImuFileResult* internal_imu_file_builder_build(RtkImuFileBuilder* b);
void internal_imu_file_builder_destroy(RtkImuFileBuilder* b);

/* Internal position line parser (reused by position_file_load & mqtt_fix_parser). */
bool internal_parse_position_line(const char* line, size_t len, bool gga_only,
                                  RtkParsedPosition& out);

/* Phase 2 internal ISO-8601 UTC timestamp parser (supports Z and ±HH:MM). */
bool parse_iso8601_utc_micros(std::string_view sv, int64_t& out_micros);

/* Fast single-pass MQTT fix parser backed by pooled yyjson. Caller must call
 * free_yyjson_doc(out_doc_to_free) when finished reading out_dev_id / out_gga. */
bool parse_mqtt_fix_fast(
    const char* payload_utf8,
    size_t len,
    RtkParsedPosition& out_pos,
    std::string_view& out_dev_id,
    std::string_view& out_gga,
    bool& out_has_send_time,
    int64_t& out_send_time_us,
    void*& out_doc_to_free,
    bool& out_doc_from_pool);
void free_yyjson_doc(void* doc, bool from_pool);

/* Phase 2 internal cross-platform directory creation (UTF-8 aware). */
bool ensure_dir_utf8(const char* dir_utf8);

/* Phase 2 internal serial <-> NTRIP <-> FirmwareUpdater hooks. */
using SerialRawHook = void (*)(const uint8_t* data, size_t len, void* ctx);
using SerialImuHook = void (*)(const RtkImuFrame& frame, void* ctx);
using SerialErrHook = void (*)(const char* msg, size_t len, void* ctx);

void internal_serial_add_raw_hook(RtkSerialPort* port, void* owner, SerialRawHook cb, void* ctx);
void internal_serial_remove_raw_hook(RtkSerialPort* port, void* owner);
void internal_serial_add_imu_hook(RtkSerialPort* port, void* owner, SerialImuHook cb, void* ctx);
void internal_serial_remove_imu_hook(RtkSerialPort* port, void* owner);
void internal_serial_set_fw_hooks(RtkSerialPort* port, SerialRawHook rx_cb, SerialErrHook err_cb, void* ctx);
void internal_serial_clear_fw_hooks(RtkSerialPort* port);

/* Phase 3 internal helpers. */
void format_iso8601_utc_from_micros(int64_t micros, std::string& out);
void append_utf8_sanitized(std::string& dst, const uint8_t* data, size_t len);
void format_stm32_config_summary(const RtkStm32DeviceConfig& cfg, std::string& l0,
                                 std::string& l1, std::string& l2, std::string& l3,
                                 std::string& l4);
void format_imu_data_summary(const RtkImuFrame& f, std::string& out);
int32_t decimate_live_imu_series(
    const int64_t* t_ptr,
    const double* x_ptr,
    const double* y_ptr,
    const double* z_ptr,
    int32_t count,
    bool has_latest,
    int64_t end_us,
    int32_t seconds,
    double plot_left,
    double plot_top,
    double plot_width,
    double plot_height,
    RtkLiveImuChartResult* out);

}  // namespace rtk

#endif  // RTK_INTERNAL_HPP_
