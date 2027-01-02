#include "rtk_internal.hpp"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <unordered_map>
#include <vector>

namespace {

// TruthField enum indices matching lib/truth_data.dart
enum FieldIdx {
  kGpsWeek = 0,
  kGpsSeconds = 1,
  kUtcTime = 2,
  kLatitude = 3,
  kLongitude = 4,
  kHeight = 5,
  kVe = 6,
  kVn = 7,
  kVu = 8,
  kRoll = 9,
  kPitch = 10,
  kHeading = 11,
};

inline RtkTruthMapping empty_mapping() {
  RtkTruthMapping m{};
  for (int i = 0; i < RTK_TRUTH_FIELD_COUNT; ++i) m.columns[i] = -1;
  m.delimiter_code = 0;
  return m;
}

static int lookup_alias(std::string_view token) {
  std::string norm;
  norm.reserve(token.size());
  for (char ch : token) {
    const unsigned char c = static_cast<unsigned char>(ch);
    if (c >= 'A' && c <= 'Z') {
      norm.push_back(static_cast<char>(c - 'A' + 'a'));
    } else if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) {
      norm.push_back(static_cast<char>(c));
    }
  }
  if (norm == "week" || norm == "gpsweek" || norm == "gpsw") return kGpsWeek;
  if (norm == "gpstime" || norm == "gpsseconds" || norm == "gpst" ||
      norm == "tow" || norm == "secondsofweek" || norm == "sow") {
    return kGpsSeconds;
  }
  if (norm == "utc" || norm == "utctime" || norm == "utcdatetime" ||
      norm == "timestamp" || norm == "datetime") {
    return kUtcTime;
  }
  if (norm == "latitude" || norm == "lat" || norm == "latitudedeg") {
    return kLatitude;
  }
  if (norm == "longitude" || norm == "lon" || norm == "long" ||
      norm == "lng" || norm == "longitudedeg") {
    return kLongitude;
  }
  if (norm == "hell" || norm == "height" || norm == "ellipsoidheight" ||
      norm == "altitude" || norm == "alt") {
    return kHeight;
  }
  if (norm == "veast" || norm == "ve" || norm == "velocityeast" ||
      norm == "eastvelocity") {
    return kVe;
  }
  if (norm == "vnorth" || norm == "vn" || norm == "velocitynorth" ||
      norm == "northvelocity") {
    return kVn;
  }
  if (norm == "vup" || norm == "vu" || norm == "velocityup" ||
      norm == "upvelocity") {
    return kVu;
  }
  if (norm == "roll" || norm == "rolldeg") return kRoll;
  if (norm == "pitch" || norm == "pitchdeg") return kPitch;
  if (norm == "heading" || norm == "headingdeg" || norm == "yaw" ||
      norm == "azimuth") {
    return kHeading;
  }
  return -1;
}

inline bool has_coords(const RtkTruthMapping& m) {
  return m.columns[kLatitude] >= 0 && m.columns[kLongitude] >= 0;
}

inline int detect_delimiter(std::string_view line) {
  if (line.find(',') != std::string_view::npos) return 1;
  if (line.find('\t') != std::string_view::npos) return 2;
  return 3;
}

inline std::string_view strip_leading_junk(std::string_view line) {
  line = rtk::trim_ascii(line);
  size_t i = 0;
  bool stripped_any = false;
  while (i < line.size()) {
    // Strip UTF-8 BOM (EF BB BF)
    if (i + 3 <= line.size() &&
        static_cast<uint8_t>(line[i]) == 0xEF &&
        static_cast<uint8_t>(line[i + 1]) == 0xBB &&
        static_cast<uint8_t>(line[i + 2]) == 0xBF) {
      i += 3;
      stripped_any = true;
    } else if (line[i] == '#' || line[i] == '%') {
      ++i;
      stripped_any = true;
    } else {
      break;
    }
  }
  if (stripped_any) {
    while (i < line.size() && rtk::is_ascii_space(line[i])) ++i;
  }
  return line.substr(i);
}

inline bool is_comment_line(std::string_view line) {
  size_t i = 0;
  while (i < line.size() && rtk::is_ascii_space(line[i])) ++i;
  return i < line.size() && (line[i] == '#' || line[i] == '%');
}

inline std::string_view strip_outer_quotes(std::string_view sv) {
  sv = rtk::trim_ascii(sv);
  if (sv.size() >= 1 && sv.front() == '"') sv.remove_prefix(1);
  if (sv.size() >= 1 && sv.back() == '"') sv.remove_suffix(1);
  return sv;
}

static void split_tokens(std::string_view line, int delim_code,
                         std::vector<std::string_view>& out) {
  out.clear();
  if (delim_code == 3) {
    const std::string_view t = rtk::trim_ascii(line);
    size_t i = 0;
    const size_t n = t.size();
    while (i < n) {
      while (i < n && rtk::is_ascii_space(t[i])) ++i;
      if (i >= n) break;
      const size_t start = i;
      while (i < n && !rtk::is_ascii_space(t[i])) ++i;
      out.push_back(t.substr(start, i - start));
    }
    return;
  }
  const char delim = (delim_code == 2) ? '\t' : ',';
  size_t start = 0;
  while (true) {
    const size_t pos = line.find(delim, start);
    if (pos == std::string_view::npos) {
      out.push_back(strip_outer_quotes(line.substr(start)));
      break;
    }
    out.push_back(strip_outer_quotes(line.substr(start, pos - start)));
    start = pos + 1;
  }
}

static RtkTruthMapping auto_detect_mapping(
    const std::vector<std::string_view>& tokens, int delim_code) {
  RtkTruthMapping m = empty_mapping();
  m.delimiter_code = delim_code;
  for (size_t i = 0; i < tokens.size(); ++i) {
    const int field = lookup_alias(tokens[i]);
    if (field >= 0 && m.columns[field] < 0) {
      m.columns[field] = static_cast<int32_t>(i);
    }
  }
  return m;
}

static bool validate_mapping(const RtkTruthMapping& m, std::string& err) {
  for (int i = 0; i < RTK_TRUTH_FIELD_COUNT; ++i) {
    if (m.columns[i] < -1) {
      err = "列索引不能为负数。";
      return false;
    }
  }
  if (m.columns[kLatitude] < 0 || m.columns[kLongitude] < 0) {
    err = "请选择经度和纬度列。";
    return false;
  }
  if (m.columns[kUtcTime] < 0 &&
      (m.columns[kGpsWeek] < 0 || m.columns[kGpsSeconds] < 0)) {
    err = "请选择 UTC 时间列，或 GPS 周和周内秒列。";
    return false;
  }
  return true;
}

static bool parse_strict_iso_utc(std::string_view sv, int64_t& out_micros) {
  // Matches:
  // ^(\d{4})-(\d{2})-(\d{2})(?:[Tt ](\d{2}):(\d{2})(?::(\d{2})(?:[.,]\d+)?)?(?:[Zz]|[+-](\d{2}):?(\d{2}))?)?$
  sv = rtk::trim_ascii(sv);
  if (sv.size() < 10) return false;
  int year = 0, month = 0, day = 0;
  if (sv[4] != '-' || sv[7] != '-') return false;
  if (!rtk::parse_digits_int(sv.data(), 4, year) ||
      !rtk::parse_digits_int(sv.data() + 5, 2, month) ||
      !rtk::parse_digits_int(sv.data() + 8, 2, day)) {
    return false;
  }
  if (!rtk::is_valid_civil_date(year, month, day)) return false;
  size_t pos = 10;
  int hour = 0, minute = 0, sec = 0;
  int64_t sub_us = 0;
  int64_t tz_offset_secs = 0;

  if (pos < sv.size()) {
    if (sv[pos] != 'T' && sv[pos] != 't' && sv[pos] != ' ') return false;
    ++pos;
    if (pos + 5 > sv.size() || sv[pos + 2] != ':') return false;
    if (!rtk::parse_digits_int(sv.data() + pos, 2, hour) ||
        !rtk::parse_digits_int(sv.data() + pos + 3, 2, minute)) {
      return false;
    }
    pos += 5;
    if (pos < sv.size() && sv[pos] == ':') {
      ++pos;
      if (pos + 2 > sv.size() ||
          !rtk::parse_digits_int(sv.data() + pos, 2, sec)) {
        return false;
      }
      pos += 2;
      if (pos < sv.size() && (sv[pos] == '.' || sv[pos] == ',')) {
        ++pos;
        if (pos >= sv.size()) return false;
        int64_t scale = 100000LL;
        int64_t digits_seen = 0;
        while (pos < sv.size()) {
          const unsigned char c = static_cast<unsigned char>(sv[pos]);
          if (c < '0' || c > '9') break;
          if (scale > 0) {
            sub_us += static_cast<int64_t>(c - '0') * scale;
            scale /= 10;
          }
          ++digits_seen;
          ++pos;
        }
        if (digits_seen == 0) return false;
      }
    }
    if (pos < sv.size()) {
      if (sv[pos] == 'Z' || sv[pos] == 'z') {
        ++pos;
      } else if (sv[pos] == '+' || sv[pos] == '-') {
        const int sign = (sv[pos] == '-') ? -1 : 1;
        ++pos;
        if (pos + 2 > sv.size()) return false;
        int tzh = 0, tzm = 0;
        if (!rtk::parse_digits_int(sv.data() + pos, 2, tzh)) return false;
        pos += 2;
        if (pos < sv.size() && sv[pos] == ':') ++pos;
        if (pos + 2 > sv.size() ||
            !rtk::parse_digits_int(sv.data() + pos, 2, tzm)) {
          return false;
        }
        pos += 2;
        if (tzh > 23 || tzm > 59) return false;
        tz_offset_secs = sign * (tzh * 3600LL + tzm * 60LL);
      } else {
        return false;
      }
    }
  }
  if (pos != sv.size()) return false;
  if (hour > 23 || minute > 59 || sec > 59) return false;

  out_micros = rtk::utc_to_micros(year, month, day, hour, minute, sec, sub_us) -
               tz_offset_secs * rtk::kMicrosPerSecond;
  return true;
}

inline bool is_units_row(const std::vector<std::string_view>& tokens) {
  for (auto t : tokens) {
    if (t.find("(deg)") != std::string_view::npos ||
        t.find("(sec)") != std::string_view::npos) {
      return true;
    }
  }
  return false;
}

inline bool looks_like_data(const std::vector<std::string_view>& tokens) {
  double v = 0.0;
  for (auto t : tokens) {
    if (rtk::parse_double_ascii(t, v, true)) return true;
  }
  int64_t um = 0;
  for (auto t : tokens) {
    if (t.find('T') != std::string_view::npos && parse_strict_iso_utc(t, um)) {
      return true;
    }
  }
  return false;
}

static void fill_string_list(RtkTruthStringList& out,
                             const std::vector<std::string>& strs) {
  out.count = static_cast<int32_t>(strs.size());
  out.buf = nullptr;
  out.offsets = nullptr;
  out.lengths = nullptr;
  if (strs.empty()) return;
  size_t total = 0;
  for (const auto& s : strs) total += s.size();
  out.offsets = rtk::alloc_array<int32_t>(strs.size());
  out.lengths = rtk::alloc_array<int32_t>(strs.size());
  if (total > 0) out.buf = rtk::alloc_array<char>(total);
  size_t cur = 0;
  for (size_t i = 0; i < strs.size(); ++i) {
    out.offsets[i] = static_cast<int32_t>(cur);
    out.lengths[i] = static_cast<int32_t>(strs[i].size());
    if (!strs[i].empty()) {
      std::memcpy(out.buf + cur, strs[i].data(), strs[i].size());
      cur += strs[i].size();
    }
  }
}

static void free_string_list(RtkTruthStringList& s) {
  rtk_free(s.buf);
  rtk_free(s.offsets);
  rtk_free(s.lengths);
  s.buf = nullptr;
  s.offsets = nullptr;
  s.lengths = nullptr;
  s.count = 0;
}

struct TruthSamplePod {
  int64_t utc_micros;
  double lat;
  double lon;
  double height;
  double ve;
  double vn;
  double vu;
  double roll;
  double pitch;
  double heading;
  uint8_t flags;
};

struct TruthParserState {
  bool has_mapping = false;
  RtkTruthMapping mapping = empty_mapping();
  int32_t gps_utc_offset_seconds = 18;
  std::vector<std::string> headers;
  int detected_delimiter = 0;
  std::vector<TruthSamplePod> ordered;
  bool use_map = false;
  std::unordered_map<int64_t, TruthSamplePod> map;
  bool has_last_micros = false;
  int64_t last_micros = 0;
  int32_t skipped_rows = 0;
  std::vector<std::string_view> tokens;

  bool init(const RtkTruthMapping* m_opt, int32_t offset_sec, std::string& err) {
    gps_utc_offset_seconds = offset_sec;
    if (offset_sec < 0 || offset_sec > 60) {
      err = "GPS−UTC 秒差应在 0 到 60 秒之间。";
      return false;
    }
    if (m_opt) {
      mapping = *m_opt;
      if (!validate_mapping(mapping, err)) return false;
      has_mapping = true;
    }
    return true;
  }

  bool get_num(int field, double& out) const {
    const int32_t idx = mapping.columns[field];
    if (idx < 0 || static_cast<size_t>(idx) >= tokens.size()) return false;
    return rtk::parse_double_ascii(tokens[idx], out, true);
  }

  bool get_time(int64_t& out_micros) const {
    const int32_t utc_idx = mapping.columns[kUtcTime];
    if (utc_idx >= 0 && static_cast<size_t>(utc_idx) < tokens.size()) {
      const std::string_view tok = rtk::trim_ascii(tokens[utc_idx]);
      double sec = 0.0;
      if (rtk::parse_double_ascii(tok, sec, true) &&
          std::abs(sec) >= 100000000.0 && std::abs(sec) < 8640000000000.0) {
        out_micros = static_cast<int64_t>(std::llround(sec * 1e6));
        return true;
      }
      if (tok.find_first_of("-T:") != std::string_view::npos) {
        if (parse_strict_iso_utc(tok, out_micros)) return true;
      }
    }
    double week = 0.0, sow = 0.0;
    if (!get_num(kGpsWeek, week) || !get_num(kGpsSeconds, sow)) return false;
    if (week != std::round(week) || week < 0.0 || week > 10000.0 ||
        sow < 0.0 || sow >= 604800.0) {
      return false;
    }
    out_micros =
        rtk::kGpsEpochUnixMicros +
        static_cast<int64_t>(std::llround(
            (week * 604800.0 + sow - static_cast<double>(gps_utc_offset_seconds)) *
            1e6));
    return true;
  }

  bool add_line(std::string_view raw_line, std::string& err) {
    const std::string_view content = strip_leading_junk(raw_line);
    if (content.empty()) return true;
    const int delim = (has_mapping && mapping.delimiter_code != 0)
                          ? mapping.delimiter_code
                          : (detected_delimiter != 0
                                 ? detected_delimiter
                                 : detect_delimiter(content));
    split_tokens(content, delim, tokens);
    const RtkTruthMapping detected = auto_detect_mapping(tokens, delim);
    if (has_coords(detected)) {
      headers.clear();
      headers.reserve(tokens.size());
      for (auto t : tokens) headers.emplace_back(t);
      detected_delimiter = delim;
      if (!has_mapping) {
        mapping = detected;
        has_mapping = true;
      }
      return validate_mapping(mapping, err);
    }
    if (is_comment_line(raw_line) || is_units_row(tokens)) return true;
    if (!has_mapping) {
      if (looks_like_data(tokens)) {
        err = "无法自动识别真值列，请手动指定经纬度和时间列。";
        return false;
      }
      return true;
    }
    if (detected_delimiter == 0) detected_delimiter = delim;

    double lat = 0.0, lon = 0.0;
    int64_t micros = 0;
    if (!get_num(kLatitude, lat) || !get_num(kLongitude, lon) ||
        std::abs(lat) > 90.0 || std::abs(lon) > 180.0 || !get_time(micros)) {
      ++skipped_rows;
      return true;
    }

    TruthSamplePod s{};
    s.utc_micros = micros;
    s.lat = lat;
    s.lon = lon;
    uint8_t fl = 0;
    if (get_num(kHeight, s.height)) fl |= RTK_TRUTH_FLAG_HEIGHT;
    if (get_num(kVe, s.ve)) fl |= RTK_TRUTH_FLAG_VE;
    if (get_num(kVn, s.vn)) fl |= RTK_TRUTH_FLAG_VN;
    if (get_num(kVu, s.vu)) fl |= RTK_TRUTH_FLAG_VU;
    if (get_num(kRoll, s.roll)) fl |= RTK_TRUTH_FLAG_ROLL;
    if (get_num(kPitch, s.pitch)) fl |= RTK_TRUTH_FLAG_PITCH;
    if (get_num(kHeading, s.heading)) fl |= RTK_TRUTH_FLAG_HEADING;
    s.flags = fl;

    if (use_map) {
      map[micros] = s;
    } else if (!has_last_micros || micros > last_micros) {
      ordered.push_back(s);
      last_micros = micros;
      has_last_micros = true;
    } else if (micros == last_micros) {
      ordered.back() = s;
    } else {
      map.reserve(ordered.size() * 2 + 16);
      for (const auto& ex : ordered) map[ex.utc_micros] = ex;
      ordered.clear();
      map[micros] = s;
      use_map = true;
    }
    return true;
  }

  RtkTruthDatasetResult* finish(std::string& err) {
    if (!has_mapping) {
      err = "未找到可识别的真值列。";
      return nullptr;
    }
    if (use_map) {
      if (map.empty()) {
        err = "真值文件中没有有效的时间和经纬度数据。";
        return nullptr;
      }
      ordered.reserve(map.size());
      for (const auto& kv : map) ordered.push_back(kv.second);
      map.clear();
      std::sort(ordered.begin(), ordered.end(),
                [](const TruthSamplePod& a, const TruthSamplePod& b) {
                  return a.utc_micros < b.utc_micros;
                });
    } else if (ordered.empty()) {
      err = "真值文件中没有有效的时间和经纬度数据。";
      return nullptr;
    }

    auto* out = static_cast<RtkTruthDatasetResult*>(
        rtk_alloc(sizeof(RtkTruthDatasetResult)));
    std::memset(out, 0, sizeof(RtkTruthDatasetResult));
    fill_string_list(out->headers, headers);
    out->mapping = mapping;
    out->skipped_rows = skipped_rows;
    const size_t n = ordered.size();
    out->count = static_cast<int32_t>(n);

    out->utc_micros = rtk::alloc_array<int64_t>(n);
    out->flags = rtk::alloc_array<uint8_t>(n);
    out->lat = rtk::alloc_array<double>(n);
    out->lon = rtk::alloc_array<double>(n);
    out->height = rtk::alloc_array<double>(n);
    out->ve = rtk::alloc_array<double>(n);
    out->vn = rtk::alloc_array<double>(n);
    out->vu = rtk::alloc_array<double>(n);
    out->roll = rtk::alloc_array<double>(n);
    out->pitch = rtk::alloc_array<double>(n);
    out->heading = rtk::alloc_array<double>(n);

    for (size_t i = 0; i < n; ++i) {
      const auto& s = ordered[i];
      out->utc_micros[i] = s.utc_micros;
      out->flags[i] = s.flags;
      out->lat[i] = s.lat;
      out->lon[i] = s.lon;
      out->height[i] = s.height;
      out->ve[i] = s.ve;
      out->vn[i] = s.vn;
      out->vu[i] = s.vu;
      out->roll[i] = s.roll;
      out->pitch[i] = s.pitch;
      out->heading[i] = s.heading;
    }
    return out;
  }
};

static int32_t load_truth_file_impl(
    const char* path_utf8,
    const RtkTruthMapping* mapping_or_null,
    int32_t gps_utc_offset_seconds,
    RtkTruthDatasetResult** out_dataset,
    std::atomic<int64_t>* processed_atomic,
    std::atomic<int64_t>* total_atomic,
    std::atomic<bool>* cancel_atomic,
    std::string& err_msg) {
  if (!path_utf8 || !out_dataset) {
    err_msg = "Invalid argument";
    return RTK_ERR_INVALID_ARG;
  }
  TruthParserState parser;
  if (!parser.init(mapping_or_null, gps_utc_offset_seconds, err_msg)) {
    return RTK_ERR_FORMAT;
  }
  const int64_t total_bytes = rtk::file_size_utf8(path_utf8);
  if (total_atomic) total_atomic->store(total_bytes > 0 ? total_bytes : 0);

  std::FILE* fin = rtk::open_file_utf8(path_utf8, "rb");
  if (!fin) {
    err_msg = std::string("Cannot open truth file: ") + path_utf8;
    return RTK_ERR_IO;
  }

  std::vector<char> buf(256 * 1024);
  std::string carry;
  int64_t processed = 0;

  while (true) {
    if (cancel_atomic && cancel_atomic->load(std::memory_order_relaxed)) {
      std::fclose(fin);
      return RTK_ERR_CANCELLED;
    }
    const size_t nread = std::fread(buf.data(), 1, buf.size(), fin);
    if (nread == 0) {
      if (std::ferror(fin)) {
        std::fclose(fin);
        err_msg = "Failed reading truth file";
        return RTK_ERR_IO;
      }
      break;
    }

    size_t start = 0;
    for (size_t i = 0; i < nread; ++i) {
      if (buf[i] == '\n') {
        std::string_view line;
        if (!carry.empty()) {
          carry.append(buf.data() + start, i - start);
          if (!carry.empty() && carry.back() == '\r') carry.pop_back();
          line = carry;
        } else {
          size_t len = i - start;
          if (len > 0 && buf[start + len - 1] == '\r') --len;
          line = std::string_view(buf.data() + start, len);
        }
        if (!parser.add_line(line, err_msg)) {
          std::fclose(fin);
          return RTK_ERR_FORMAT;
        }
        carry.clear();
        start = i + 1;
      }
    }
    if (start < nread) {
      carry.append(buf.data() + start, nread - start);
    }
    processed += static_cast<int64_t>(nread);
    if (processed_atomic) {
      processed_atomic->store(processed, std::memory_order_relaxed);
    }
  }
  std::fclose(fin);

  if (!carry.empty()) {
    if (carry.back() == '\r') carry.pop_back();
    if (!parser.add_line(carry, err_msg)) {
      return RTK_ERR_FORMAT;
    }
  }

  RtkTruthDatasetResult* ds = parser.finish(err_msg);
  if (!ds) return RTK_ERR_FORMAT;
  *out_dataset = ds;
  return RTK_OK;
}

}  // namespace

struct RtkTruthJob {
  std::atomic<int32_t> state{RTK_JOB_RUNNING};
  std::atomic<int64_t> processed_bytes{0};
  std::atomic<int64_t> total_bytes{0};
  std::atomic<bool> cancel_requested{false};
  std::mutex mutex;
  std::string err_msg;
  RtkTruthDatasetResult* result = nullptr;
  std::thread worker;
};

extern "C" {

RTK_API int32_t rtk_gps_time_to_utc_micros(
    int32_t week,
    double seconds,
    int32_t gps_utc_offset_seconds,
    int64_t* out_micros,
    char* err_buf,
    size_t err_cap) {
  if (!out_micros) return RTK_ERR_INVALID_ARG;
  if (week < 0 || week > 10000 || !std::isfinite(seconds) ||
      seconds < 0.0 || seconds >= 604800.0) {
    rtk::write_err(err_buf, err_cap, "GPS 周或周内秒超出有效范围。");
    return RTK_ERR_FORMAT;
  }
  if (gps_utc_offset_seconds < 0 || gps_utc_offset_seconds > 60) {
    rtk::write_err(err_buf, err_cap, "GPS−UTC 秒差应在 0 到 60 秒之间。");
    return RTK_ERR_FORMAT;
  }
  *out_micros =
      rtk::kGpsEpochUnixMicros +
      static_cast<int64_t>(std::llround(
          (static_cast<double>(week) * 604800.0 + seconds -
           static_cast<double>(gps_utc_offset_seconds)) *
          1e6));
  return RTK_OK;
}

RTK_API int32_t rtk_truth_preview_file(
    const char* path_utf8,
    RtkTruthPreviewResult** out_preview,
    char* err_buf,
    size_t err_cap) {
  if (!path_utf8 || !out_preview) return RTK_ERR_INVALID_ARG;
  try {
    std::FILE* fin = rtk::open_file_utf8(path_utf8, "rb");
    if (!fin) {
      rtk::write_err(err_buf, err_cap,
                     std::string("Cannot open truth file: ") + path_utf8);
      return RTK_ERR_IO;
    }

    std::vector<std::string> headers;
    std::vector<std::vector<std::string>> examples;
    RtkTruthMapping mapping = empty_mapping();
    bool has_header_idx = false;
    int32_t header_idx = 0;
    int32_t line_idx = 0;
    int delim = 0;
    std::vector<std::string_view> tokens;

    std::string line;
    char chunk[4096];
    auto process_line = [&](std::string_view raw) -> bool {
      const std::string_view content = strip_leading_junk(raw);
      if (content.empty()) {
        ++line_idx;
        return true;
      }
      const int cur_delim = delim != 0 ? delim : detect_delimiter(content);
      split_tokens(content, cur_delim, tokens);
      const RtkTruthMapping detected = auto_detect_mapping(tokens, cur_delim);
      if (has_coords(detected)) {
        headers.clear();
        for (auto t : tokens) headers.emplace_back(t);
        mapping = detected;
        delim = cur_delim;
        has_header_idx = true;
        header_idx = line_idx;
        examples.clear();
      } else if (!is_comment_line(raw) && !is_units_row(tokens)) {
        if (headers.empty() && looks_like_data(tokens)) {
          headers.clear();
          for (size_t i = 0; i < tokens.size(); ++i) {
            headers.push_back("列 " + std::to_string(i + 1));
          }
          delim = cur_delim;
          mapping = empty_mapping();
          mapping.delimiter_code = delim;
        }
        if (!headers.empty() && looks_like_data(tokens)) {
          std::vector<std::string> row;
          row.reserve(tokens.size());
          for (auto t : tokens) row.emplace_back(t);
          examples.push_back(std::move(row));
        }
      }
      if (examples.size() >= 3 || line_idx >= 99) return false;
      ++line_idx;
      return true;
    };

    bool keep_going = true;
    while (keep_going) {
      const size_t nread = std::fread(chunk, 1, sizeof(chunk), fin);
      if (nread == 0) break;
      for (size_t i = 0; i < nread; ++i) {
        if (chunk[i] == '\n') {
          if (!line.empty() && line.back() == '\r') line.pop_back();
          if (!process_line(line)) {
            keep_going = false;
            line.clear();
            break;
          }
          line.clear();
        } else {
          line.push_back(chunk[i]);
        }
      }
    }
    std::fclose(fin);
    if (keep_going && !line.empty()) {
      if (line.back() == '\r') line.pop_back();
      process_line(line);
    }

    if (headers.empty()) {
      rtk::write_err(err_buf, err_cap, "未找到真值表头或数据列。");
      return RTK_ERR_FORMAT;
    }

    auto* out = static_cast<RtkTruthPreviewResult*>(
        rtk_alloc(sizeof(RtkTruthPreviewResult)));
    std::memset(out, 0, sizeof(RtkTruthPreviewResult));
    fill_string_list(out->headers, headers);
    out->example_count = static_cast<int32_t>(std::min<size_t>(examples.size(), 3));
    for (int i = 0; i < out->example_count; ++i) {
      fill_string_list(out->examples[i], examples[i]);
    }
    out->mapping = mapping;
    out->has_header_line_index = has_header_idx ? 1 : 0;
    out->header_line_index = header_idx;
    *out_preview = out;
    return RTK_OK;
  } catch (const std::exception& e) {
    rtk::write_err(err_buf, err_cap, e.what());
    return RTK_ERR_INTERNAL;
  } catch (...) {
    rtk::write_err(err_buf, err_cap, "Unknown preview error");
    return RTK_ERR_INTERNAL;
  }
}

RTK_API void rtk_truth_preview_free(RtkTruthPreviewResult* preview) {
  if (!preview) return;
  free_string_list(preview->headers);
  for (int i = 0; i < 3; ++i) free_string_list(preview->examples[i]);
  rtk_free(preview);
}

RTK_API int32_t rtk_truth_parse_text(
    const char* text_utf8,
    size_t len,
    const RtkTruthMapping* mapping_or_null,
    int32_t gps_utc_offset_seconds,
    RtkTruthDatasetResult** out_dataset,
    char* err_buf,
    size_t err_cap) {
  if (!out_dataset) return RTK_ERR_INVALID_ARG;
  try {
    TruthParserState parser;
    std::string err;
    if (!parser.init(mapping_or_null, gps_utc_offset_seconds, err)) {
      rtk::write_err(err_buf, err_cap, err);
      return RTK_ERR_FORMAT;
    }
    if (text_utf8 && len > 0) {
      size_t start = 0;
      for (size_t i = 0; i <= len; ++i) {
        if (i == len || text_utf8[i] == '\n') {
          size_t line_len = i - start;
          if (line_len > 0 && text_utf8[start + line_len - 1] == '\r') {
            --line_len;
          }
          if (i < len || line_len > 0) {
            if (!parser.add_line(std::string_view(text_utf8 + start, line_len),
                                 err)) {
              rtk::write_err(err_buf, err_cap, err);
              return RTK_ERR_FORMAT;
            }
          }
          start = i + 1;
        }
      }
    }
    RtkTruthDatasetResult* ds = parser.finish(err);
    if (!ds) {
      rtk::write_err(err_buf, err_cap, err);
      return RTK_ERR_FORMAT;
    }
    *out_dataset = ds;
    return RTK_OK;
  } catch (const std::exception& e) {
    rtk::write_err(err_buf, err_cap, e.what());
    return RTK_ERR_INTERNAL;
  } catch (...) {
    rtk::write_err(err_buf, err_cap, "Unknown truth parse error");
    return RTK_ERR_INTERNAL;
  }
}

RTK_API int32_t rtk_truth_load_file_sync(
    const char* path_utf8,
    const RtkTruthMapping* mapping_or_null,
    int32_t gps_utc_offset_seconds,
    RtkTruthDatasetResult** out_dataset,
    char* err_buf,
    size_t err_cap) {
  try {
    std::string err;
    const int32_t rc = load_truth_file_impl(
        path_utf8, mapping_or_null, gps_utc_offset_seconds,
        out_dataset, nullptr, nullptr, nullptr, err);
    if (rc != RTK_OK) rtk::write_err(err_buf, err_cap, err);
    return rc;
  } catch (const std::exception& e) {
    rtk::write_err(err_buf, err_cap, e.what());
    return RTK_ERR_INTERNAL;
  } catch (...) {
    rtk::write_err(err_buf, err_cap, "Unknown truth load error");
    return RTK_ERR_INTERNAL;
  }
}

RTK_API void rtk_truth_dataset_free(RtkTruthDatasetResult* ds) {
  if (!ds) return;
  free_string_list(ds->headers);
  rtk_free(ds->utc_micros);
  rtk_free(ds->flags);
  rtk_free(ds->lat);
  rtk_free(ds->lon);
  rtk_free(ds->height);
  rtk_free(ds->ve);
  rtk_free(ds->vn);
  rtk_free(ds->vu);
  rtk_free(ds->roll);
  rtk_free(ds->pitch);
  rtk_free(ds->heading);
  rtk_free(ds);
}

RTK_API RtkTruthJob* rtk_truth_job_start(
    const char* path_utf8,
    const RtkTruthMapping* mapping_or_null,
    int32_t gps_utc_offset_seconds) {
  if (!path_utf8) return nullptr;
  try {
    auto* job = new RtkTruthJob();
    std::string path(path_utf8);
    bool has_m = mapping_or_null != nullptr;
    RtkTruthMapping m = has_m ? *mapping_or_null : empty_mapping();
    job->worker = std::thread([job, path = std::move(path), has_m, m,
                               gps_utc_offset_seconds]() {
      std::string err;
      RtkTruthDatasetResult* ds = nullptr;
      try {
        const int32_t rc = load_truth_file_impl(
            path.c_str(), has_m ? &m : nullptr, gps_utc_offset_seconds,
            &ds, &job->processed_bytes, &job->total_bytes,
            &job->cancel_requested, err);
        if (rc == RTK_OK) {
          {
            std::lock_guard<std::mutex> lock(job->mutex);
            job->result = ds;
          }
          job->state.store(RTK_JOB_DONE, std::memory_order_release);
        } else if (rc == RTK_ERR_CANCELLED) {
          rtk_truth_dataset_free(ds);
          job->state.store(RTK_JOB_CANCELLED, std::memory_order_release);
        } else {
          rtk_truth_dataset_free(ds);
          {
            std::lock_guard<std::mutex> lock(job->mutex);
            job->err_msg = std::move(err);
          }
          job->state.store(RTK_JOB_ERROR, std::memory_order_release);
        }
      } catch (const std::exception& e) {
        rtk_truth_dataset_free(ds);
        {
          std::lock_guard<std::mutex> lock(job->mutex);
          job->err_msg = e.what();
        }
        job->state.store(RTK_JOB_ERROR, std::memory_order_release);
      } catch (...) {
        rtk_truth_dataset_free(ds);
        {
          std::lock_guard<std::mutex> lock(job->mutex);
          job->err_msg = "Unknown truth load error";
        }
        job->state.store(RTK_JOB_ERROR, std::memory_order_release);
      }
    });
    return job;
  } catch (...) {
    return nullptr;
  }
}

RTK_API int32_t rtk_truth_job_poll(
    RtkTruthJob* job,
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

RTK_API RtkTruthDatasetResult* rtk_truth_job_take_result(RtkTruthJob* job) {
  if (!job) return nullptr;
  std::lock_guard<std::mutex> lock(job->mutex);
  RtkTruthDatasetResult* ds = job->result;
  job->result = nullptr;
  return ds;
}

RTK_API void rtk_truth_job_cancel(RtkTruthJob* job) {
  if (!job) return;
  job->cancel_requested.store(true, std::memory_order_relaxed);
}

RTK_API void rtk_truth_job_destroy(RtkTruthJob* job) {
  if (!job) return;
  job->cancel_requested.store(true, std::memory_order_relaxed);
  if (job->worker.joinable()) job->worker.join();
  if (job->result) rtk_truth_dataset_free(job->result);
  delete job;
}

}  // extern "C"
