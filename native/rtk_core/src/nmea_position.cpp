#include "rtk_internal.hpp"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

namespace {

constexpr size_t kMaxGgaLen = 1024;
constexpr size_t kPrefixLen = 7; /* $GNGGA, / $GPGGA, / $GBGGA, */

inline bool is_hex_digit(uint8_t b) {
  return (b >= '0' && b <= '9') ||
         (b >= 'A' && b <= 'F') ||
         (b >= 'a' && b <= 'f');
}

inline bool is_gga_prefix(const uint8_t* p) {
  return p[0] == '$' && p[1] == 'G' &&
         (p[2] == 'N' || p[2] == 'P' || p[2] == 'B') &&
         p[3] == 'G' && p[4] == 'G' && p[5] == 'A' && p[6] == ',';
}

inline bool is_printable_ascii(const uint8_t* buf, size_t start, size_t end) {
  for (size_t i = start; i < end; ++i) {
    if (buf[i] < 0x20 || buf[i] > 0x7e) return false;
  }
  return true;
}

inline bool matches_gga_line_prefix(std::string_view sv) {
  return sv.size() >= 7 && sv[0] == '$' &&
         sv[1] >= 'A' && sv[1] <= 'Z' &&
         sv[2] >= 'A' && sv[2] <= 'Z' &&
         sv[3] == 'G' && sv[4] == 'G' && sv[5] == 'A' && sv[6] == ',';
}

inline size_t split_csv_sv(std::string_view line, std::string_view* parts,
                           size_t max_parts) {
  size_t count = 0;
  size_t start = 0;
  while (count < max_parts) {
    const size_t comma = line.find(',', start);
    if (comma == std::string_view::npos) {
      parts[count++] = line.substr(start);
      break;
    }
    parts[count++] = line.substr(start, comma - start);
    start = comma + 1;
  }
  return count;
}

inline double parse_double_or_zero(std::string_view sv) {
  double v = 0.0;
  return rtk::parse_double_ascii(sv, v, false) ? v : 0.0;
}

inline int32_t parse_int_or_zero(std::string_view sv) {
  int64_t v = 0;
  return rtk::parse_int64_ascii(sv, v) ? static_cast<int32_t>(v) : 0;
}

inline bool parse_compact_utc(std::string_view sv, int64_t& out_micros) {
  if (sv.size() < 14) return false;
  int year = 0, month = 0, day = 0;
  if (!rtk::parse_digits_int(sv.data(), 4, year) ||
      !rtk::parse_digits_int(sv.data() + 4, 2, month) ||
      !rtk::parse_digits_int(sv.data() + 6, 2, day)) {
    return false;
  }
  if (!rtk::is_valid_civil_date(year, month, day)) return false;
  double sec = 0.0;
  if (!rtk::parse_utc_seconds_of_day_ascii(sv.substr(8), sec, nullptr)) {
    return false;
  }
  const int64_t day_us = rtk::days_from_civil(
                             year, static_cast<unsigned>(month),
                             static_cast<unsigned>(day)) *
                         rtk::kMicrosPerDay;
  out_micros = day_us + rtk::seconds_to_micros_rounded(sec);
  return true;
}

inline void copy_raw_utc(char dst[64], const std::string& src) {
  const size_t n = std::min<size_t>(src.size(), 63);
  if (n > 0) std::memcpy(dst, src.data(), n);
  dst[n] = '\0';
}

inline int32_t effective_imu_status(const RtkImuFrame& d) {
  const int32_t st = (d.bits1 & RTK_IMU_BIT1_GNSS_STATE) ? d.gnss_state : 0;
  if ((st < 1 || st > 5) && (d.bits1 & RTK_IMU_BIT1_FUSION_STATE) &&
      d.fusion_state == 5) {
    return 6;
  }
  return st;
}

}  // namespace

namespace rtk {

bool internal_parse_position_line(const char* line, size_t len, bool gga_only,
                                  RtkParsedPosition& out) {
  std::memset(&out, 0, sizeof(out));
  if (!line || len == 0) return false;
  std::string_view sv(line, len);

  if (matches_gga_line_prefix(sv)) {
    std::string_view parts[20];
    const size_t nparts = split_csv_sv(sv, parts, 20);
    if (nparts < 15) return false;

    const int32_t status = parse_int_or_zero(parts[6]);
    if (status == 0) return false;

    const std::string_view raw_time = parts[1];
    const std::string_view lat_str = parts[2];
    const std::string_view lat_dir = parts[3];
    const std::string_view lon_str = parts[4];
    const std::string_view lon_dir = parts[5];
    if (lat_str.empty() || lon_str.empty()) return false;

    double raw_lat = 0.0, raw_lon = 0.0;
    if (!parse_double_ascii(lat_str, raw_lat, false) ||
        !parse_double_ascii(lon_str, raw_lon, false)) {
      return false;
    }
    if (raw_lat < 0.0 || raw_lon < 0.0 || raw_lat > 9000.0 ||
        raw_lon > 18000.0 || std::fmod(raw_lat, 100.0) >= 60.0 ||
        std::fmod(raw_lon, 100.0) >= 60.0 ||
        (lat_dir != "N" && lat_dir != "S") ||
        (lon_dir != "E" && lon_dir != "W")) {
      return false;
    }

    const double lat_deg = std::floor(raw_lat / 100.0);
    double lat = lat_deg + (raw_lat - lat_deg * 100.0) / 60.0;
    if (lat_dir == "S") lat = -lat;

    const double lon_deg = std::floor(raw_lon / 100.0);
    double lon = lon_deg + (raw_lon - lon_deg * 100.0) / 60.0;
    if (lon_dir == "W") lon = -lon;

    double gcj_lat = lat, gcj_lon = lon;
    rtk_wgs84_to_gcj02(lat, lon, &gcj_lat, &gcj_lon);

    double utc_sec = 0.0;
    int frac_digits = -1;
    const bool ok_std =
        parse_utc_seconds_of_day_ascii(raw_time, utc_sec, &frac_digits);

    uint32_t flags = 0;
    if (ok_std && frac_digits >= 0) {
      flags |= RTK_POS_FLAG_UTC_SEC;
    } else if (ok_std) {
      flags |= RTK_POS_FLAG_UTC_SEC | RTK_POS_FLAG_RAW_UTC;
      frac_digits = -1;
      std::string fb;
      if (raw_time.size() >= 6) {
        fb.reserve(raw_time.size() + 2);
        fb.append(raw_time.substr(0, 2)).push_back(':');
        fb.append(raw_time.substr(2, 2)).push_back(':');
        fb.append(raw_time.substr(4));
      } else {
        fb.assign(raw_time);
      }
      copy_raw_utc(out.raw_utc, fb);
    } else {
      flags |= RTK_POS_FLAG_RAW_UTC;
      frac_digits = -1;
      std::string fb;
      if (raw_time.size() >= 6) {
        fb.reserve(raw_time.size() + 2);
        fb.append(raw_time.substr(0, 2)).push_back(':');
        fb.append(raw_time.substr(2, 2)).push_back(':');
        fb.append(raw_time.substr(4));
      } else {
        fb.assign(raw_time);
      }
      copy_raw_utc(out.raw_utc, fb);
    }

    double alt_m = 0.0, geoid_sep = 0.0;
    const bool has_alt_m = parse_double_ascii(parts[9], alt_m, false);
    const bool has_geoid_m = parse_double_ascii(parts[11], geoid_sep, false);
    if (has_alt_m && has_geoid_m && parts[10] == "M" && parts[12] == "M") {
      flags |= RTK_POS_FLAG_ELLIP;
      out.ellip_height = alt_m + geoid_sep;
    }

    double diff_age = 0.0;
    if (parse_double_ascii(parts[13], diff_age, false)) {
      flags |= RTK_POS_FLAG_DIFF_AGE;
      out.diff_age = diff_age;
    }

    out.valid = 1;
    out.kind = 0;
    out.status = status;
    out.satellites = parse_int_or_zero(parts[7]);
    out.flags = flags;
    out.frac_digits = frac_digits;
    out.loc_lat = gcj_lat;
    out.loc_lon = gcj_lon;
    out.wgs_lat = lat;
    out.wgs_lon = lon;
    out.alt = has_alt_m ? alt_m : 0.0;
    out.dop1 = parse_double_or_zero(parts[8]);
    out.utc_sec = utc_sec;
    return true;
  }

  if (gga_only || sv.size() < 7 || sv.substr(0, 7) != "$PPPSOL") return false;

  std::string_view parts[26];
  const size_t nparts = split_csv_sv(sv, parts, 26);
  if (nparts < 23) return false;

  const int32_t status = parse_int_or_zero(parts[2]);
  double lon = 0.0, lat = 0.0;
  if (!parse_double_ascii(parts[4], lon, false) ||
      !parse_double_ascii(parts[6], lat, false)) {
    return false;
  }
  if (std::abs(lon) > 180.0 || std::abs(lat) > 90.0 ||
      (lon == 0.0 && lat == 0.0)) {
    return false;
  }

  double gcj_lat = lat, gcj_lon = lon;
  rtk_wgs84_to_gcj02(lat, lon, &gcj_lat, &gcj_lon);

  const std::string_view raw_time = parts[1];
  uint32_t flags = 0;
  double utc_sec = 0.0;
  int frac_digits = -1;
  bool ok_std = false;
  if (raw_time.size() >= 14) {
    const std::string_view time_part = raw_time.substr(8);
    ok_std = parse_utc_seconds_of_day_ascii(time_part, utc_sec, &frac_digits);
    if (ok_std && frac_digits >= 0) {
      flags |= RTK_POS_FLAG_UTC_SEC;
    } else if (ok_std) {
      flags |= RTK_POS_FLAG_UTC_SEC | RTK_POS_FLAG_RAW_UTC;
      frac_digits = -1;
      std::string fb;
      fb.append(raw_time.substr(8, 2)).push_back(':');
      fb.append(raw_time.substr(10, 2)).push_back(':');
      fb.append(raw_time.substr(12));
      copy_raw_utc(out.raw_utc, fb);
    } else {
      flags |= RTK_POS_FLAG_RAW_UTC;
      frac_digits = -1;
      std::string fb;
      fb.append(raw_time.substr(8, 2)).push_back(':');
      fb.append(raw_time.substr(10, 2)).push_back(':');
      fb.append(raw_time.substr(12));
      copy_raw_utc(out.raw_utc, fb);
    }
  } else {
    flags |= RTK_POS_FLAG_RAW_UTC;
    frac_digits = -1;
    copy_raw_utc(out.raw_utc, std::string(raw_time));
  }

  int64_t utc_micros = 0;
  if (parse_compact_utc(raw_time, utc_micros)) {
    flags |= RTK_POS_FLAG_UTC_DT;
    out.utc_micros = utc_micros;
  }

  double ellip = 0.0;
  if (parse_double_ascii(parts[8], ellip, false)) {
    flags |= RTK_POS_FLAG_ELLIP;
    out.ellip_height = ellip;
  }

  double ve = 0.0, vn = 0.0, vu = 0.0;
  if (parse_double_ascii(parts[11], ve, false)) {
    flags |= RTK_POS_FLAG_VEL_E;
    out.ve = ve;
  }
  if (parse_double_ascii(parts[13], vn, false)) {
    flags |= RTK_POS_FLAG_VEL_N;
    out.vn = vn;
  }
  if (parse_double_ascii(parts[15], vu, false)) {
    flags |= RTK_POS_FLAG_VEL_U;
    out.vu = vu;
  }

  const double east_acc = parse_double_or_zero(parts[5]);
  const double north_acc = parse_double_or_zero(parts[7]);
  const double up_acc = parse_double_or_zero(parts[9]);
  const double ve_acc = parse_double_or_zero(parts[12]);
  const double vn_acc = parse_double_or_zero(parts[14]);
  const double vu_acc = parse_double_or_zero(parts[16]);

  out.valid = 1;
  out.kind = 1;
  out.status = status;
  out.satellites = parse_int_or_zero(parts[3]);
  out.flags = flags;
  out.frac_digits = frac_digits;
  out.loc_lat = gcj_lat;
  out.loc_lon = gcj_lon;
  out.wgs_lat = lat;
  out.wgs_lon = lon;
  out.alt = (flags & RTK_POS_FLAG_ELLIP) ? ellip : 0.0;
  out.speed = std::sqrt(ve * ve + vn * vn + vu * vu);
  out.pos_acc =
      std::sqrt(east_acc * east_acc + north_acc * north_acc + up_acc * up_acc);
  out.speed_acc =
      std::sqrt(ve_acc * ve_acc + vn_acc * vn_acc + vu_acc * vu_acc);
  out.dop1 = parse_double_or_zero(parts[20]);
  out.dop2 = parse_double_or_zero(parts[21]);
  out.dop3 = parse_double_or_zero(parts[22]);
  out.utc_sec = utc_sec;
  return true;
}

void NmeaParserCore::reset() {
  head_ = 0;
  tail_ = 0;
}

void NmeaParserCore::append(const uint8_t* data, size_t add_len) {
  if (add_len == 0) return;
  const size_t remaining = tail_ - head_;
  if (head_ > 0 && cap_ - tail_ < add_len) {
    if (remaining > 0) std::memmove(buf_, buf_ + head_, remaining);
    head_ = 0;
    tail_ = remaining;
  }
  if (cap_ - tail_ < add_len) {
    const size_t new_cap = std::max<size_t>(256, std::max(cap_ * 2, remaining + add_len));
    auto* next = static_cast<uint8_t*>(std::malloc(new_cap));
    if (!next) return;
    if (remaining > 0 && buf_) std::memcpy(next, buf_ + head_, remaining);
    std::free(buf_);
    buf_ = next;
    cap_ = new_cap;
    head_ = 0;
    tail_ = remaining;
  }
  std::memcpy(buf_ + tail_, data, add_len);
  tail_ += add_len;
}

void NmeaParserCore::feed(const uint8_t* data, size_t len,
                          void (*cb)(const char*, size_t, void*), void* ctx) {
  if (!data || len == 0) return;
  append(data, len);
  size_t start_idx = head_;
  while (start_idx < tail_) {
    const void* dollar_hit =
        std::memchr(buf_ + start_idx, '$', tail_ - start_idx);
    if (!dollar_hit) break;
    const size_t dollar = static_cast<const uint8_t*>(dollar_hit) - buf_;

    const void* nl_hit = std::memchr(buf_ + dollar, '\n', tail_ - dollar);
    if (!nl_hit) {
      head_ = dollar;
      const size_t remaining = tail_ - head_;
      if (remaining > 4096) {
        // Find last '$' in [head_, tail_ - 1]
        size_t last_dollar = head_;
        for (size_t k = tail_; k > head_; --k) {
          if (buf_[k - 1] == '$') {
            last_dollar = k - 1;
            break;
          }
        }
        if (last_dollar > head_) {
          head_ = last_dollar;
        } else {
          head_ = 0;
          tail_ = 0;
        }
      } else if (head_ > 0) {
        std::memmove(buf_, buf_ + head_, remaining);
        head_ = 0;
        tail_ = remaining;
      }
      return;
    }
    const size_t nl = static_cast<const uint8_t*>(nl_hit) - buf_;
    // Match Dart NmeaParser: binary IMU frames may contain raw 0x24 ('$')
    // bytes before the actual NMEA sentence without an intervening '\n'.
    size_t last_dollar = dollar;
    for (size_t k = nl; k > dollar; --k) {
      if (buf_[k - 1] == '$') {
        last_dollar = k - 1;
        break;
      }
    }
    size_t line_end = nl;
    if (line_end > last_dollar && buf_[line_end - 1] == '\r') --line_end;
    if (line_end > last_dollar && (line_end - last_dollar) < 1024) {
      cb(reinterpret_cast<const char*>(buf_ + last_dollar),
         line_end - last_dollar, ctx);
    }
    start_idx = nl + 1;
  }
  head_ = 0;
  tail_ = 0;
}

}  // namespace rtk

struct RtkGgaExtractor {
  std::vector<uint8_t> buf;
  size_t head = 0;
  size_t tail = 0;
  std::string out_buf;
  std::vector<int32_t> out_offsets;
  std::vector<int32_t> out_lengths;

  void reset() {
    head = 0;
    tail = 0;
    out_buf.clear();
    out_offsets.clear();
    out_lengths.clear();
  }

  void append(const uint8_t* data, size_t add_len) {
    if (add_len == 0) return;
    const size_t remaining = tail - head;
    if (head > 0 && buf.size() - tail < add_len) {
      if (remaining > 0) std::memmove(buf.data(), buf.data() + head, remaining);
      head = 0;
      tail = remaining;
    }
    if (buf.size() - tail < add_len) {
      const size_t new_cap =
          std::max<size_t>(256, std::max(buf.size() * 2, remaining + add_len));
      std::vector<uint8_t> next(new_cap);
      if (remaining > 0) std::memcpy(next.data(), buf.data() + head, remaining);
      buf.swap(next);
      head = 0;
      tail = remaining;
    }
    std::memcpy(buf.data() + tail, data, add_len);
    tail += add_len;
  }

  int64_t find_start(size_t from) const {
    if (tail < kPrefixLen || from > tail - kPrefixLen) return -1;
    const size_t limit = tail - kPrefixLen;
    size_t pos = from;
    while (pos <= limit) {
      const void* hit = std::memchr(buf.data() + pos, '$', (limit - pos) + 1);
      if (!hit) return -1;
      const size_t i = static_cast<const uint8_t*>(hit) - buf.data();
      if (is_gga_prefix(buf.data() + i)) return static_cast<int64_t>(i);
      pos = i + 1;
    }
    return -1;
  }

  void feed(const uint8_t* data, size_t len) {
    out_buf.clear();
    out_offsets.clear();
    out_lengths.clear();
    if (data && len > 0) append(data, len);

    while (true) {
      const int64_t start = find_start(head);
      if (start < 0) {
        const size_t keep = kPrefixLen - 1;
        const size_t rem = tail - head;
        if (rem > keep) head = tail - keep;
        break;
      }
      head = static_cast<size_t>(start);
      const int64_t next_start = find_start(head + 1);
      int64_t star = -1;
      if (head + kPrefixLen < tail) {
        const void* hit = std::memchr(
            buf.data() + head + kPrefixLen, '*', tail - (head + kPrefixLen));
        if (hit) {
          star = static_cast<int64_t>(
              static_cast<const uint8_t*>(hit) - buf.data());
        }
      }
      if (next_start >= 0 && (star < 0 || next_start < star)) {
        head = static_cast<size_t>(next_start);
        continue;
      }
      if (star < 0) {
        if (tail - head > kMaxGgaLen) {
          ++head;
          continue;
        }
        break;
      }
      const size_t sentence_end = static_cast<size_t>(star) + 3;
      if (sentence_end - head > kMaxGgaLen) {
        ++head;
        continue;
      }
      if (tail < sentence_end) break;

      if (!is_hex_digit(buf[star + 1]) ||
          !is_hex_digit(buf[star + 2]) ||
          !is_printable_ascii(buf.data(), head, sentence_end)) {
        ++head;
        continue;
      }

      const int32_t off = static_cast<int32_t>(out_buf.size());
      const int32_t slen = static_cast<int32_t>(sentence_end - head);
      out_buf.append(reinterpret_cast<const char*>(buf.data() + head), slen);
      out_offsets.push_back(off);
      out_lengths.push_back(slen);
      head = sentence_end;
    }

    const size_t rem = tail - head;
    if (rem == 0) {
      head = 0;
      tail = 0;
    } else if (head > 4096) {
      std::memmove(buf.data(), buf.data() + head, rem);
      head = 0;
      tail = rem;
    }
  }
};

struct RtkNmeaParser {
  rtk::NmeaParserCore core;
  std::string out_buf;
  std::vector<int32_t> out_offsets;
  std::vector<int32_t> out_lengths;
};

namespace {

template <typename T>
static T* copy_vec_to_rtk(const std::vector<T>& v) {
  if (v.empty()) return nullptr;
  T* p = rtk::alloc_array<T>(v.size());
  std::memcpy(p, v.data(), v.size() * sizeof(T));
  return p;
}

static int32_t load_position_file_impl(
    const char* path_utf8,
    int32_t max_vis_points,
    RtkPositionFileResult** out_result,
    std::atomic<int64_t>* processed_atomic,
    std::atomic<int64_t>* total_atomic,
    std::atomic<bool>* cancel_atomic,
    std::string& err_msg) {
  if (!path_utf8 || !out_result) {
    err_msg = "Invalid argument";
    return RTK_ERR_INVALID_ARG;
  }
  const int64_t total_bytes = rtk::file_size_utf8(path_utf8);
  if (total_atomic) total_atomic->store(total_bytes > 0 ? total_bytes : 0);

  std::FILE* fin = rtk::open_file_utf8(path_utf8, "rb");
  if (!fin) {
    err_msg = std::string("Cannot open position file: ") + path_utf8;
    return RTK_ERR_IO;
  }

  rtk::ImuParserCore imu_parser;
  rtk::NmeaParserCore nmea_parser;
  RtkImuFileBuilder* vis =
      rtk::internal_imu_file_builder_create(max_vis_points);

  std::vector<uint8_t> kinds;
  std::vector<double> g_loc_lat, g_loc_lon, g_wgs_lat, g_wgs_lon;
  std::vector<double> g_alt, g_ellip, g_utc_sec, g_hdop, g_diff_age;
  std::vector<int32_t> g_status_sat, g_raw_utc_idx;
  std::vector<uint8_t> g_flags;
  std::vector<int8_t> g_frac;

  std::vector<double> p_loc_lat, p_loc_lon, p_wgs_lat, p_wgs_lon;
  std::vector<double> p_alt, p_ellip, p_ve, p_vn, p_vu;
  std::vector<double> p_speed, p_pos_acc, p_speed_acc;
  std::vector<double> p_dop1, p_dop2, p_dop3, p_utc_sec;
  std::vector<int64_t> p_utc_micros;
  std::vector<int32_t> p_status_sat, p_raw_utc_idx;
  std::vector<uint8_t> p_flags;
  std::vector<int8_t> p_frac;

  std::string raw_utc_buf;
  std::vector<int32_t> raw_utc_offsets;
  std::vector<int32_t> raw_utc_lengths;

  std::vector<RtkImuFrame> imu_frames;
  std::vector<int32_t> imu_status;
  std::vector<double> imu_gcj_lat, imu_gcj_lon;
  std::vector<int64_t> imu_utc_micros;
  std::vector<uint8_t> imu_has_utc;

  bool has_last_sec = false;
  int32_t last_sec = 0;

  std::vector<uint8_t> in_buf(256 * 1024);
  int64_t processed = 0;

  while (true) {
    if (cancel_atomic && cancel_atomic->load(std::memory_order_relaxed)) {
      rtk::internal_imu_file_builder_destroy(vis);
      std::fclose(fin);
      return RTK_ERR_CANCELLED;
    }
    const size_t nread = std::fread(in_buf.data(), 1, in_buf.size(), fin);
    if (nread == 0) {
      if (std::ferror(fin)) {
        rtk::internal_imu_file_builder_destroy(vis);
        std::fclose(fin);
        err_msg = "Failed reading position file";
        return RTK_ERR_IO;
      }
      break;
    }

    imu_parser.feed_fn(in_buf.data(), nread, [&](const RtkImuFrame& d) {
      rtk::internal_imu_file_builder_add(vis, d);
      if ((d.bits1 & RTK_IMU_BIT1_UTC_YEAR) && d.utc_year > 2000 &&
          (d.bits1 & RTK_IMU_BIT1_UTC_SEC) &&
          (!has_last_sec || d.utc_sec != last_sec) &&
          (d.bits0 & RTK_IMU_BIT0_LAT) && (d.bits0 & RTK_IMU_BIT0_LON) &&
          d.lat != 0.0 && d.lon != 0.0) {
        has_last_sec = true;
        last_sec = d.utc_sec;
        double gcj_lat = d.lat, gcj_lon = d.lon;
        rtk_wgs84_to_gcj02(d.lat, d.lon, &gcj_lat, &gcj_lon);
        int64_t um = 0;
        const bool has_u = rtk::imu_utc_micros(d, um);
        kinds.push_back(2);
        imu_frames.push_back(d);
        imu_status.push_back(effective_imu_status(d));
        imu_gcj_lat.push_back(gcj_lat);
        imu_gcj_lon.push_back(gcj_lon);
        imu_utc_micros.push_back(has_u ? um : 0);
        imu_has_utc.push_back(has_u ? 1 : 0);
      }
    });

    nmea_parser.feed_fn(in_buf.data(), nread, [&](const char* line, size_t n) {
      RtkParsedPosition pos;
      if (!rtk::internal_parse_position_line(line, n, false, pos)) return;
      int32_t raw_idx = 0;
      if (pos.flags & RTK_POS_FLAG_RAW_UTC) {
        raw_idx = static_cast<int32_t>(raw_utc_offsets.size());
        const int32_t off = static_cast<int32_t>(raw_utc_buf.size());
        const int32_t slen = static_cast<int32_t>(std::strlen(pos.raw_utc));
        raw_utc_buf.append(pos.raw_utc, slen);
        raw_utc_offsets.push_back(off);
        raw_utc_lengths.push_back(slen);
      }
      if (pos.kind == 0) {
        kinds.push_back(0);
        g_loc_lat.push_back(pos.loc_lat);
        g_loc_lon.push_back(pos.loc_lon);
        g_wgs_lat.push_back(pos.wgs_lat);
        g_wgs_lon.push_back(pos.wgs_lon);
        g_alt.push_back(pos.alt);
        g_ellip.push_back(pos.ellip_height);
        g_utc_sec.push_back(pos.utc_sec);
        g_hdop.push_back(pos.dop1);
        g_diff_age.push_back(pos.diff_age);
        g_status_sat.push_back(
            (pos.status & 0xFFFF) | (pos.satellites << 16));
        g_flags.push_back(static_cast<uint8_t>(pos.flags & 0xFF));
        g_frac.push_back(static_cast<int8_t>(pos.frac_digits));
        g_raw_utc_idx.push_back(raw_idx);
      } else {
        kinds.push_back(1);
        p_loc_lat.push_back(pos.loc_lat);
        p_loc_lon.push_back(pos.loc_lon);
        p_wgs_lat.push_back(pos.wgs_lat);
        p_wgs_lon.push_back(pos.wgs_lon);
        p_alt.push_back(pos.alt);
        p_ellip.push_back(pos.ellip_height);
        p_ve.push_back(pos.ve);
        p_vn.push_back(pos.vn);
        p_vu.push_back(pos.vu);
        p_speed.push_back(pos.speed);
        p_pos_acc.push_back(pos.pos_acc);
        p_speed_acc.push_back(pos.speed_acc);
        p_dop1.push_back(pos.dop1);
        p_dop2.push_back(pos.dop2);
        p_dop3.push_back(pos.dop3);
        p_utc_sec.push_back(pos.utc_sec);
        p_utc_micros.push_back(pos.utc_micros);
        p_status_sat.push_back(
            (pos.status & 0xFFFF) | (pos.satellites << 16));
        p_flags.push_back(static_cast<uint8_t>(pos.flags & 0xFF));
        p_frac.push_back(static_cast<int8_t>(pos.frac_digits));
        p_raw_utc_idx.push_back(raw_idx);
      }
    });

    processed += static_cast<int64_t>(nread);
    if (processed_atomic) {
      processed_atomic->store(processed, std::memory_order_relaxed);
    }
  }
  std::fclose(fin);

  auto* res = static_cast<RtkPositionFileResult*>(
      rtk_alloc(sizeof(RtkPositionFileResult)));
  std::memset(res, 0, sizeof(RtkPositionFileResult));
  res->total_count = static_cast<int32_t>(kinds.size());
  res->kinds = copy_vec_to_rtk(kinds);

  res->gga_count = static_cast<int32_t>(g_loc_lat.size());
  res->gga_loc_lat = copy_vec_to_rtk(g_loc_lat);
  res->gga_loc_lon = copy_vec_to_rtk(g_loc_lon);
  res->gga_wgs_lat = copy_vec_to_rtk(g_wgs_lat);
  res->gga_wgs_lon = copy_vec_to_rtk(g_wgs_lon);
  res->gga_alt = copy_vec_to_rtk(g_alt);
  res->gga_ellip = copy_vec_to_rtk(g_ellip);
  res->gga_utc_sec = copy_vec_to_rtk(g_utc_sec);
  res->gga_hdop = copy_vec_to_rtk(g_hdop);
  res->gga_diff_age = copy_vec_to_rtk(g_diff_age);
  res->gga_status_sat = copy_vec_to_rtk(g_status_sat);
  res->gga_flags = copy_vec_to_rtk(g_flags);
  res->gga_frac_digits = copy_vec_to_rtk(g_frac);
  res->gga_raw_utc_idx = copy_vec_to_rtk(g_raw_utc_idx);

  res->ppp_count = static_cast<int32_t>(p_loc_lat.size());
  res->ppp_loc_lat = copy_vec_to_rtk(p_loc_lat);
  res->ppp_loc_lon = copy_vec_to_rtk(p_loc_lon);
  res->ppp_wgs_lat = copy_vec_to_rtk(p_wgs_lat);
  res->ppp_wgs_lon = copy_vec_to_rtk(p_wgs_lon);
  res->ppp_alt = copy_vec_to_rtk(p_alt);
  res->ppp_ellip = copy_vec_to_rtk(p_ellip);
  res->ppp_ve = copy_vec_to_rtk(p_ve);
  res->ppp_vn = copy_vec_to_rtk(p_vn);
  res->ppp_vu = copy_vec_to_rtk(p_vu);
  res->ppp_speed = copy_vec_to_rtk(p_speed);
  res->ppp_pos_acc = copy_vec_to_rtk(p_pos_acc);
  res->ppp_speed_acc = copy_vec_to_rtk(p_speed_acc);
  res->ppp_dop1 = copy_vec_to_rtk(p_dop1);
  res->ppp_dop2 = copy_vec_to_rtk(p_dop2);
  res->ppp_dop3 = copy_vec_to_rtk(p_dop3);
  res->ppp_utc_sec = copy_vec_to_rtk(p_utc_sec);
  res->ppp_utc_micros = copy_vec_to_rtk(p_utc_micros);
  res->ppp_status_sat = copy_vec_to_rtk(p_status_sat);
  res->ppp_flags = copy_vec_to_rtk(p_flags);
  res->ppp_frac_digits = copy_vec_to_rtk(p_frac);
  res->ppp_raw_utc_idx = copy_vec_to_rtk(p_raw_utc_idx);

  res->raw_utc_count = static_cast<int32_t>(raw_utc_offsets.size());
  if (!raw_utc_buf.empty()) {
    res->raw_utc_buf = rtk::alloc_array<char>(raw_utc_buf.size());
    std::memcpy(res->raw_utc_buf, raw_utc_buf.data(), raw_utc_buf.size());
  }
  res->raw_utc_offsets = copy_vec_to_rtk(raw_utc_offsets);
  res->raw_utc_lengths = copy_vec_to_rtk(raw_utc_lengths);

  res->imu_count = static_cast<int32_t>(imu_frames.size());
  res->imu_frames = copy_vec_to_rtk(imu_frames);
  res->imu_status = copy_vec_to_rtk(imu_status);
  res->imu_gcj_lat = copy_vec_to_rtk(imu_gcj_lat);
  res->imu_gcj_lon = copy_vec_to_rtk(imu_gcj_lon);
  res->imu_utc_micros = copy_vec_to_rtk(imu_utc_micros);
  res->imu_has_utc = copy_vec_to_rtk(imu_has_utc);

  res->dataset = rtk::internal_imu_file_builder_build(vis);
  rtk::internal_imu_file_builder_destroy(vis);

  *out_result = res;
  return RTK_OK;
}

}  // namespace

struct RtkPositionFileJob {
  std::atomic<int32_t> state{RTK_JOB_RUNNING};
  std::atomic<int64_t> processed_bytes{0};
  std::atomic<int64_t> total_bytes{0};
  std::atomic<bool> cancel_requested{false};
  std::mutex mutex;
  std::string err_msg;
  RtkPositionFileResult* result = nullptr;
  std::thread worker;
};

extern "C" {

RTK_API RtkGgaExtractor* rtk_gga_extractor_create(void) {
  try {
    return new RtkGgaExtractor();
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_gga_extractor_destroy(RtkGgaExtractor* ext) {
  delete ext;
}

RTK_API void rtk_gga_extractor_reset(RtkGgaExtractor* ext) {
  if (ext) ext->reset();
}

RTK_API int32_t rtk_gga_extractor_feed(
    RtkGgaExtractor* ext,
    const uint8_t* data,
    size_t len,
    const char** out_buf,
    const int32_t** out_offsets,
    const int32_t** out_lengths,
    int32_t* out_count) {
  if (!ext || !out_buf || !out_offsets || !out_lengths || !out_count) {
    return RTK_ERR_INVALID_ARG;
  }
  try {
    ext->feed(data, len);
  } catch (...) {
    return RTK_ERR_OOM;
  }
  *out_buf = ext->out_buf.empty() ? nullptr : ext->out_buf.data();
  *out_offsets = ext->out_offsets.empty() ? nullptr : ext->out_offsets.data();
  *out_lengths = ext->out_lengths.empty() ? nullptr : ext->out_lengths.data();
  *out_count = static_cast<int32_t>(ext->out_offsets.size());
  return RTK_OK;
}

RTK_API int32_t rtk_parse_position_line(
    const char* line, size_t len, int32_t gga_only,
    RtkParsedPosition* out_pos) {
  if (!out_pos) return 0;
  return rtk::internal_parse_position_line(line, len, gga_only != 0, *out_pos)
             ? 1
             : 0;
}

RTK_API RtkNmeaParser* rtk_nmea_parser_create(void) {
  try {
    return new RtkNmeaParser();
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_nmea_parser_destroy(RtkNmeaParser* parser) {
  delete parser;
}

RTK_API void rtk_nmea_parser_reset(RtkNmeaParser* parser) {
  if (!parser) return;
  parser->core.reset();
  parser->out_buf.clear();
  parser->out_offsets.clear();
  parser->out_lengths.clear();
}

RTK_API int32_t rtk_nmea_parser_feed(
    RtkNmeaParser* parser,
    const uint8_t* data,
    size_t len,
    const char** out_buf,
    const int32_t** out_offsets,
    const int32_t** out_lengths,
    int32_t* out_count) {
  if (!parser || !out_buf || !out_offsets || !out_lengths || !out_count) {
    return RTK_ERR_INVALID_ARG;
  }
  parser->out_buf.clear();
  parser->out_offsets.clear();
  parser->out_lengths.clear();
  if (data && len > 0) {
    try {
      parser->core.feed_fn(data, len, [&](const char* line, size_t n) {
        const int32_t off = static_cast<int32_t>(parser->out_buf.size());
        parser->out_buf.append(line, n);
        parser->out_offsets.push_back(off);
        parser->out_lengths.push_back(static_cast<int32_t>(n));
      });
    } catch (...) {
      return RTK_ERR_OOM;
    }
  }
  *out_buf = parser->out_buf.empty() ? nullptr : parser->out_buf.data();
  *out_offsets =
      parser->out_offsets.empty() ? nullptr : parser->out_offsets.data();
  *out_lengths =
      parser->out_lengths.empty() ? nullptr : parser->out_lengths.data();
  *out_count = static_cast<int32_t>(parser->out_offsets.size());
  return RTK_OK;
}

RTK_API void rtk_position_file_result_free(RtkPositionFileResult* r) {
  if (!r) return;
  rtk_free(r->kinds);
  rtk_free(r->gga_loc_lat);
  rtk_free(r->gga_loc_lon);
  rtk_free(r->gga_wgs_lat);
  rtk_free(r->gga_wgs_lon);
  rtk_free(r->gga_alt);
  rtk_free(r->gga_ellip);
  rtk_free(r->gga_utc_sec);
  rtk_free(r->gga_hdop);
  rtk_free(r->gga_diff_age);
  rtk_free(r->gga_status_sat);
  rtk_free(r->gga_flags);
  rtk_free(r->gga_frac_digits);
  rtk_free(r->gga_raw_utc_idx);

  rtk_free(r->ppp_loc_lat);
  rtk_free(r->ppp_loc_lon);
  rtk_free(r->ppp_wgs_lat);
  rtk_free(r->ppp_wgs_lon);
  rtk_free(r->ppp_alt);
  rtk_free(r->ppp_ellip);
  rtk_free(r->ppp_ve);
  rtk_free(r->ppp_vn);
  rtk_free(r->ppp_vu);
  rtk_free(r->ppp_speed);
  rtk_free(r->ppp_pos_acc);
  rtk_free(r->ppp_speed_acc);
  rtk_free(r->ppp_dop1);
  rtk_free(r->ppp_dop2);
  rtk_free(r->ppp_dop3);
  rtk_free(r->ppp_utc_sec);
  rtk_free(r->ppp_utc_micros);
  rtk_free(r->ppp_status_sat);
  rtk_free(r->ppp_flags);
  rtk_free(r->ppp_frac_digits);
  rtk_free(r->ppp_raw_utc_idx);

  rtk_free(r->raw_utc_buf);
  rtk_free(r->raw_utc_offsets);
  rtk_free(r->raw_utc_lengths);

  rtk_free(r->imu_frames);
  rtk_free(r->imu_status);
  rtk_free(r->imu_gcj_lat);
  rtk_free(r->imu_gcj_lon);
  rtk_free(r->imu_utc_micros);
  rtk_free(r->imu_has_utc);

  if (r->dataset) rtk_imu_file_result_free(r->dataset);
  rtk_free(r);
}

RTK_API int32_t rtk_position_file_load_sync(
    const char* path_utf8,
    int32_t max_vis_points,
    RtkPositionFileResult** out_result,
    char* err_buf,
    size_t err_cap) {
  try {
    std::string err;
    const int32_t rc = load_position_file_impl(
        path_utf8, max_vis_points, out_result,
        nullptr, nullptr, nullptr, err);
    if (rc != RTK_OK) rtk::write_err(err_buf, err_cap, err);
    return rc;
  } catch (const std::exception& e) {
    rtk::write_err(err_buf, err_cap, e.what());
    return RTK_ERR_INTERNAL;
  } catch (...) {
    rtk::write_err(err_buf, err_cap, "Unknown position file load error");
    return RTK_ERR_INTERNAL;
  }
}

RTK_API RtkPositionFileJob* rtk_position_file_job_start(
    const char* path_utf8, int32_t max_vis_points) {
  if (!path_utf8) return nullptr;
  try {
    auto* job = new RtkPositionFileJob();
    std::string path(path_utf8);
    job->worker = std::thread([job, path = std::move(path), max_vis_points]() {
      std::string err;
      RtkPositionFileResult* res = nullptr;
      try {
        const int32_t rc = load_position_file_impl(
            path.c_str(), max_vis_points, &res,
            &job->processed_bytes, &job->total_bytes,
            &job->cancel_requested, err);
        if (rc == RTK_OK) {
          {
            std::lock_guard<std::mutex> lock(job->mutex);
            job->result = res;
          }
          job->state.store(RTK_JOB_DONE, std::memory_order_release);
        } else if (rc == RTK_ERR_CANCELLED) {
          rtk_position_file_result_free(res);
          job->state.store(RTK_JOB_CANCELLED, std::memory_order_release);
        } else {
          rtk_position_file_result_free(res);
          {
            std::lock_guard<std::mutex> lock(job->mutex);
            job->err_msg = std::move(err);
          }
          job->state.store(RTK_JOB_ERROR, std::memory_order_release);
        }
      } catch (const std::exception& e) {
        rtk_position_file_result_free(res);
        {
          std::lock_guard<std::mutex> lock(job->mutex);
          job->err_msg = e.what();
        }
        job->state.store(RTK_JOB_ERROR, std::memory_order_release);
      } catch (...) {
        rtk_position_file_result_free(res);
        {
          std::lock_guard<std::mutex> lock(job->mutex);
          job->err_msg = "Unknown position file load error";
        }
        job->state.store(RTK_JOB_ERROR, std::memory_order_release);
      }
    });
    return job;
  } catch (...) {
    return nullptr;
  }
}

RTK_API int32_t rtk_position_file_job_poll(
    RtkPositionFileJob* job,
    int64_t* out_processed_bytes,
    int64_t* out_total_bytes,
    char* err_buf,
    size_t err_cap) {
  if (!job) return RTK_JOB_ERROR;
  if (out_processed_bytes) {
    *out_processed_bytes = job->processed_bytes.load(std::memory_order_relaxed);
  }
  if (out_total_bytes) {
    *out_total_bytes = job->total_bytes.load(std::memory_order_relaxed);
  }
  const int32_t st = job->state.load(std::memory_order_acquire);
  if (st == RTK_JOB_ERROR) {
    std::lock_guard<std::mutex> lock(job->mutex);
    rtk::write_err(err_buf, err_cap, job->err_msg);
  }
  return st;
}

RTK_API RtkPositionFileResult* rtk_position_file_job_take_result(
    RtkPositionFileJob* job) {
  if (!job) return nullptr;
  std::lock_guard<std::mutex> lock(job->mutex);
  RtkPositionFileResult* res = job->result;
  job->result = nullptr;
  return res;
}

RTK_API void rtk_position_file_job_cancel(RtkPositionFileJob* job) {
  if (!job) return;
  job->cancel_requested.store(true, std::memory_order_relaxed);
}

RTK_API void rtk_position_file_job_destroy(RtkPositionFileJob* job) {
  if (!job) return;
  job->cancel_requested.store(true, std::memory_order_relaxed);
  if (job->worker.joinable()) job->worker.join();
  if (job->result) rtk_position_file_result_free(job->result);
  delete job;
}

}  // extern "C"
