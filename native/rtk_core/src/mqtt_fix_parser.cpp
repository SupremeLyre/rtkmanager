#include "rtk_internal.hpp"
#include "yyjson.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <string_view>

namespace rtk {

bool parse_iso8601_utc_micros(std::string_view sv, int64_t& out_micros) {
  sv = trim_ascii(sv);
  // Minimum: YYYY-MM-DDTHH:MM:SS
  if (sv.size() < 19) return false;
  int y = 0, mo = 0, d = 0, h = 0, mi = 0, s = 0;
  if (!parse_digits_int(sv.data(), 4, y) || sv[4] != '-' ||
      !parse_digits_int(sv.data() + 5, 2, mo) || sv[7] != '-' ||
      !parse_digits_int(sv.data() + 8, 2, d) ||
      (sv[10] != 'T' && sv[10] != 't' && sv[10] != ' ') ||
      !parse_digits_int(sv.data() + 11, 2, h) || sv[13] != ':' ||
      !parse_digits_int(sv.data() + 14, 2, mi) || sv[16] != ':' ||
      !parse_digits_int(sv.data() + 17, 2, s)) {
    return false;
  }
  if (!is_valid_civil_date(y, mo, d) || h > 23 || mi > 59 || s > 60) {
    return false;
  }
  size_t pos = 19;
  int64_t sub_us = 0;
  if (pos < sv.size() && (sv[pos] == '.' || sv[pos] == ',')) {
    ++pos;
    int64_t weight = 100000LL;
    bool any = false;
    while (pos < sv.size() && sv[pos] >= '0' && sv[pos] <= '9') {
      any = true;
      if (weight > 0) {
        sub_us += static_cast<int64_t>(sv[pos] - '0') * weight;
        weight /= 10;
      }
      ++pos;
    }
    if (!any) return false;
  }
  int64_t tz_offset_us = 0;
  if (pos < sv.size()) {
    const char c = sv[pos];
    if (c == 'Z' || c == 'z') {
      ++pos;
    } else if (c == '+' || c == '-') {
      const int64_t sign = (c == '+') ? 1 : -1;
      ++pos;
      if (pos + 2 > sv.size()) return false;
      int tzh = 0, tzm = 0;
      if (!parse_digits_int(sv.data() + pos, 2, tzh)) return false;
      pos += 2;
      if (pos < sv.size()) {
        if (sv[pos] == ':') ++pos;
        if (pos + 2 <= sv.size()) {
          if (!parse_digits_int(sv.data() + pos, 2, tzm)) return false;
          pos += 2;
        }
      }
      if (tzh > 23 || tzm > 59) return false;
      tz_offset_us = sign * (tzh * 3600LL + tzm * 60LL) * kMicrosPerSecond;
    } else {
      return false;
    }
  }
  if (pos != sv.size()) return false;
  out_micros = utc_to_micros(y, mo, d, h, mi, s, sub_us) - tz_offset_us;
  return true;
}

}  // namespace rtk

namespace {

inline int hex_val(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  return -1;
}

inline int32_t parse_int_or_zero(std::string_view sv) {
  int64_t v = 0;
  return rtk::parse_int64_ascii(sv, v) ? static_cast<int32_t>(v) : 0;
}

// Single-pass strict MQTT GGA validator + RtkParsedPosition populator.
// Avoids duplicate comma splitting, duplicate strtod calls, and full memset.
bool validate_and_parse_mqtt_gga(std::string_view gga, RtkParsedPosition& out) {
  // Matches ^\$[A-Z]{2}GGA,[^\r\n]*\*([0-9A-Fa-f]{2})$
  if (gga.size() < 11 || gga.size() > 1024) return false;
  if (gga[0] != '$' || gga[1] < 'A' || gga[1] > 'Z' || gga[2] < 'A' || gga[2] > 'Z' ||
      gga[3] != 'G' || gga[4] != 'G' || gga[5] != 'A' || gga[6] != ',') {
    return false;
  }
  const size_t star = gga.size() - 3;
  if (gga[star] != '*') return false;
  const int hi = hex_val(gga[star + 1]);
  const int lo = hex_val(gga[star + 2]);
  if (hi < 0 || lo < 0) return false;
  const uint8_t expected = static_cast<uint8_t>((hi << 4) | lo);

  std::string_view parts[20];
  size_t count = 0;
  size_t field_start = 0;
  uint8_t ck = 0;
  for (size_t i = 1; i < star; ++i) {
    const char c = gga[i];
    if (c == '\r' || c == '\n') return false;
    ck ^= static_cast<uint8_t>(c);
    if (c == ',' && count < 19) {
      parts[count++] = gga.substr(field_start, i - field_start);
      field_start = i + 1;
    }
  }
  if (ck != expected) return false;
  if (count < 20) {
    // Preserve tail including "*HH" to match internal_parse_position_line split.
    parts[count++] = gga.substr(field_start);
  }
  if (count < 15) return false;

  // Validate UTC time field HHMMSS(.digits)?
  const std::string_view t = parts[1];
  if (t.size() < 6) return false;
  int hh = 0, mm = 0;
  if (!rtk::parse_digits_int(t.data(), 2, hh) ||
      !rtk::parse_digits_int(t.data() + 2, 2, mm)) {
    return false;
  }
  if (hh > 23 || mm > 59) return false;
  int ss = 0;
  if (!rtk::parse_digits_int(t.data() + 4, 2, ss)) return false;
  int frac_digits = 0;
  double frac = 0.0;
  if (t.size() > 6) {
    if (t[6] != '.' || t.size() == 7) return false;
    double scale = 0.1;
    for (size_t i = 7; i < t.size(); ++i) {
      const unsigned char c = static_cast<unsigned char>(t[i]);
      if (c < '0' || c > '9') return false;
      frac += (c - '0') * scale;
      scale *= 0.1;
      ++frac_digits;
    }
  }
  const double sec = static_cast<double>(ss) + frac;
  if (sec >= 61.0) return false;

  const int32_t status = parse_int_or_zero(parts[6]);
  if (status == 0) return false;

  const std::string_view lat_str = parts[2];
  const std::string_view lat_dir = parts[3];
  const std::string_view lon_str = parts[4];
  const std::string_view lon_dir = parts[5];
  if (lat_str.empty() || lon_str.empty() ||
      (lat_dir != "N" && lat_dir != "S") ||
      (lon_dir != "E" && lon_dir != "W")) {
    return false;
  }

  double raw_lat = 0.0, raw_lon = 0.0, dop = 0.0, alt = 0.0;
  if (!rtk::parse_double_ascii(lat_str, raw_lat, false) ||
      !rtk::parse_double_ascii(lon_str, raw_lon, false) ||
      !rtk::parse_double_ascii(parts[8], dop, false) ||
      !rtk::parse_double_ascii(parts[9], alt, false)) {
    return false;
  }
  if (!std::isfinite(raw_lat) || !std::isfinite(raw_lon) ||
      !std::isfinite(dop) || !std::isfinite(alt) ||
      raw_lat < 0.0 || raw_lon < 0.0 ||
      raw_lat > 9000.0 || raw_lon > 18000.0 ||
      std::fmod(raw_lat, 100.0) >= 60.0 ||
      std::fmod(raw_lon, 100.0) >= 60.0 ||
      dop < 0.0) {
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

  uint32_t flags = 0;
  if (ss < 60) {
    out.utc_sec = hh * 3600.0 + mm * 60.0 + sec;
    out.frac_digits = (frac_digits <= 6) ? frac_digits : -1;
    flags |= RTK_POS_FLAG_UTC_SEC;
    if (out.frac_digits < 0) {
      const size_t n = std::min<size_t>(t.size(), 63);
      std::memcpy(out.raw_utc, t.data(), n);
      out.raw_utc[n] = '\0';
      flags |= RTK_POS_FLAG_RAW_UTC;
    }
  } else {
    out.utc_sec = 0.0;
    out.frac_digits = -1;
    const size_t n = std::min<size_t>(t.size(), 63);
    std::memcpy(out.raw_utc, t.data(), n);
    out.raw_utc[n] = '\0';
    flags |= RTK_POS_FLAG_RAW_UTC;
  }

  const int32_t satellites = parse_int_or_zero(parts[7]);

  double geoid = 0.0;
  if (count > 11 && rtk::parse_double_ascii(parts[11], geoid, false)) {
    out.ellip_height = alt + geoid;
    flags |= RTK_POS_FLAG_ELLIP;
  } else {
    out.ellip_height = 0.0;
  }

  double diff_age = 0.0;
  if (count > 13 && !parts[13].empty() && rtk::parse_double_ascii(parts[13], diff_age, false)) {
    out.diff_age = diff_age;
    flags |= RTK_POS_FLAG_DIFF_AGE;
  } else {
    out.diff_age = 0.0;
  }

  out.valid = 1;
  out.kind = 0;
  out.status = status;
  out.satellites = satellites;
  out.flags = flags;
  out.loc_lat = gcj_lat;
  out.loc_lon = gcj_lon;
  out.wgs_lat = lat;
  out.wgs_lon = lon;
  out.alt = alt;
  out.dop1 = dop;
  out.dop2 = 0.0;
  out.dop3 = 0.0;
  out.ve = 0.0;
  out.vn = 0.0;
  out.vu = 0.0;
  out.speed = 0.0;
  out.pos_acc = 0.0;
  out.speed_acc = 0.0;
  out.utc_micros = 0;
  return true;
}

alignas(8) thread_local uint8_t g_yyjson_pool[32768];

}  // namespace

namespace rtk {

void free_yyjson_doc(void* doc, bool from_pool) {
  if (!doc || from_pool) return;
  yyjson_doc_free(static_cast<yyjson_doc*>(doc));
}

bool parse_mqtt_fix_fast(
    const char* payload_utf8,
    size_t len,
    RtkParsedPosition& out_pos,
    std::string_view& out_dev_id,
    std::string_view& out_gga,
    bool& out_has_send_time,
    int64_t& out_send_time_us,
    void*& out_doc_to_free,
    bool& out_doc_from_pool) {
  out_doc_to_free = nullptr;
  out_doc_from_pool = false;
  out_has_send_time = false;
  out_send_time_us = 0;
  if (!payload_utf8 || len == 0 || len > 16384) return false;

  yyjson_doc* doc = nullptr;
  bool from_pool = false;
  if (len <= 8192) {
    yyjson_alc alc;
    yyjson_alc_pool_init(&alc, g_yyjson_pool, sizeof(g_yyjson_pool));
    doc = yyjson_read_opts(const_cast<char*>(payload_utf8), len, 0, &alc, nullptr);
    if (doc) {
      from_pool = true;
    } else {
      // Fallback in case AST exceeded pool capacity.
      doc = yyjson_read(payload_utf8, len, 0);
    }
  } else {
    doc = yyjson_read(payload_utf8, len, 0);
  }
  if (!doc) return false;

  yyjson_val* root = yyjson_doc_get_root(doc);
  if (!root || !yyjson_is_obj(root)) {
    free_yyjson_doc(doc, from_pool);
    return false;
  }

  yyjson_val* v_id = yyjson_obj_get(root, "device_id");
  yyjson_val* v_gga = yyjson_obj_get(root, "gga");
  if (!v_gga) v_gga = yyjson_obj_get(root, "GGA");
  if (!v_id || !yyjson_is_str(v_id) || !v_gga || !yyjson_is_str(v_gga)) {
    free_yyjson_doc(doc, from_pool);
    return false;
  }

  const std::string_view raw_id(yyjson_get_str(v_id), yyjson_get_len(v_id));
  const std::string_view raw_gga(yyjson_get_str(v_gga), yyjson_get_len(v_gga));
  const std::string_view id_trim = trim_ascii(raw_id);
  const std::string_view gga_trim = trim_ascii(raw_gga);
  if (id_trim.empty() || raw_id.size() > 128 || gga_trim.size() > 1024) {
    free_yyjson_doc(doc, from_pool);
    return false;
  }

  if (!validate_and_parse_mqtt_gga(gga_trim, out_pos)) {
    free_yyjson_doc(doc, from_pool);
    return false;
  }

  yyjson_val* v_time = yyjson_obj_get(root, "send_time");
  if (v_time && yyjson_is_str(v_time)) {
    int64_t us = 0;
    if (parse_iso8601_utc_micros(
            std::string_view(yyjson_get_str(v_time), yyjson_get_len(v_time)), us)) {
      out_has_send_time = true;
      out_send_time_us = us;
    }
  }

  out_dev_id = id_trim;
  out_gga = gga_trim;
  out_doc_to_free = doc;
  out_doc_from_pool = from_pool;
  return true;
}

}  // namespace rtk

extern "C" {

RTK_API int32_t rtk_mqtt_parse_fix(
    const char* payload_utf8,
    size_t len,
    RtkMqttParsedFix* out_fix) {
  if (!out_fix) return RTK_ERR_INVALID_ARG;
  out_fix->valid = 0;
  out_fix->has_send_time = 0;
  out_fix->send_time_micros = 0;
  if (!payload_utf8 || len == 0 || len > 16384) return RTK_OK;

  try {
    std::string_view id_trim;
    std::string_view gga_trim;
    bool has_st = false;
    int64_t st_us = 0;
    void* doc = nullptr;
    bool from_pool = false;
    if (!rtk::parse_mqtt_fix_fast(
            payload_utf8, len, out_fix->pos,
            id_trim, gga_trim, has_st, st_us, doc, from_pool)) {
      return RTK_OK;
    }

    const size_t id_n = std::min<size_t>(id_trim.size(), sizeof(out_fix->device_id) - 1);
    std::memcpy(out_fix->device_id, id_trim.data(), id_n);
    out_fix->device_id[id_n] = '\0';

    const size_t gga_n = std::min<size_t>(gga_trim.size(), sizeof(out_fix->gga) - 1);
    std::memcpy(out_fix->gga, gga_trim.data(), gga_n);
    out_fix->gga[gga_n] = '\0';

    out_fix->has_send_time = has_st ? 1 : 0;
    out_fix->send_time_micros = st_us;
    out_fix->valid = 1;
    rtk::free_yyjson_doc(doc, from_pool);
    return RTK_OK;
  } catch (...) {
    out_fix->valid = 0;
    return RTK_ERR_INTERNAL;
  }
}

}  // extern "C"
