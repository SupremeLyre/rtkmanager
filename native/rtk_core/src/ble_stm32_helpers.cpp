#include "rtk_internal.hpp"
#include "yyjson.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <string_view>
#include <vector>

namespace {

inline int hex_val(uint8_t c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  return -1;
}

std::string base64_encode(std::string_view input) {
  static constexpr char kTable[] =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  std::string out;
  out.reserve(((input.size() + 2) / 3) * 4);
  size_t i = 0;
  while (i + 3 <= input.size()) {
    const uint32_t v =
        (static_cast<uint8_t>(input[i]) << 16) |
        (static_cast<uint8_t>(input[i + 1]) << 8) |
        static_cast<uint8_t>(input[i + 2]);
    out.push_back(kTable[(v >> 18) & 0x3F]);
    out.push_back(kTable[(v >> 12) & 0x3F]);
    out.push_back(kTable[(v >> 6) & 0x3F]);
    out.push_back(kTable[v & 0x3F]);
    i += 3;
  }
  const size_t rem = input.size() - i;
  if (rem == 1) {
    const uint32_t v = static_cast<uint8_t>(input[i]) << 16;
    out.push_back(kTable[(v >> 18) & 0x3F]);
    out.push_back(kTable[(v >> 12) & 0x3F]);
    out.push_back('=');
    out.push_back('=');
  } else if (rem == 2) {
    const uint32_t v =
        (static_cast<uint8_t>(input[i]) << 16) |
        (static_cast<uint8_t>(input[i + 1]) << 8);
    out.push_back(kTable[(v >> 18) & 0x3F]);
    out.push_back(kTable[(v >> 12) & 0x3F]);
    out.push_back(kTable[(v >> 6) & 0x3F]);
    out.push_back('=');
  }
  return out;
}

void copy_yy_str(char* dst, size_t cap, yyjson_val* v) {
  if (!dst || cap == 0) return;
  dst[0] = '\0';
  if (!v) return;
  if (yyjson_is_str(v)) {
    const char* s = yyjson_get_str(v);
    const size_t n = std::min(yyjson_get_len(v), cap - 1);
    if (n > 0) std::memcpy(dst, s, n);
    dst[n] = '\0';
  } else if (yyjson_is_int(v)) {
    std::snprintf(dst, cap, "%lld", static_cast<long long>(yyjson_get_sint(v)));
  } else if (yyjson_is_uint(v)) {
    std::snprintf(dst, cap, "%llu", static_cast<unsigned long long>(yyjson_get_uint(v)));
  } else if (yyjson_is_real(v)) {
    std::snprintf(dst, cap, "%g", yyjson_get_real(v));
  } else if (yyjson_is_bool(v)) {
    std::snprintf(dst, cap, "%s", yyjson_get_bool(v) ? "true" : "false");
  }
}

int32_t read_yy_int(yyjson_val* v) {
  if (!v) return 0;
  if (yyjson_is_int(v)) return static_cast<int32_t>(yyjson_get_sint(v));
  if (yyjson_is_uint(v)) return static_cast<int32_t>(yyjson_get_uint(v));
  if (yyjson_is_real(v)) return static_cast<int32_t>(yyjson_get_real(v));
  return 0;
}

constexpr std::array<char[3], 256> make_hex_lut() {
  std::array<char[3], 256> lut{};
  constexpr char kDigits[] = "0123456789ABCDEF";
  for (int i = 0; i < 256; ++i) {
    lut[i][0] = kDigits[(i >> 4) & 0x0F];
    lut[i][1] = kDigits[i & 0x0F];
    lut[i][2] = ' ';
  }
  return lut;
}

constexpr auto kHexLut = make_hex_lut();

}  // namespace

extern "C" {

RTK_API int32_t rtk_ble_decode_gnss_notification(
    const uint8_t* bytes,
    size_t len,
    char* out_buf,
    size_t out_cap,
    int32_t* out_offsets,
    int32_t* out_lengths,
    int32_t max_sentences,
    int32_t* out_count) {
  if (out_count) *out_count = 0;
  if (!bytes || len < 2 || !out_count) return RTK_OK;
  if (bytes[len - 2] != '\r' || bytes[len - 1] != '\n') return RTK_OK;
  for (size_t i = 0; i < len; ++i) {
    if (bytes[i] > 127) return RTK_OK;
  }

  size_t out_pos = 0;
  int32_t count = 0;
  size_t pos = 0;

  while (pos < len) {
    size_t end = pos;
    while (end + 1 < len && !(bytes[end] == '\r' && bytes[end + 1] == '\n')) {
      ++end;
    }
    if (end + 1 >= len) break;
    const size_t line_len = end - pos;
    const uint8_t* line = bytes + pos;
    pos = end + 2;

    if (line_len < 7 || line_len > 254) continue;
    if (line[0] != '$' || line[1] != 'G' ||
        (line[2] != 'P' && line[2] != 'N' && line[2] != 'B') ||
        line[3] != 'G' || line[4] != 'G' || line[5] != 'A' || line[6] != ',') {
      continue;
    }

    int commas = 0;
    size_t star = std::string::npos;
    bool printable = true;
    for (size_t i = 0; i < line_len; ++i) {
      const uint8_t b = line[i];
      if (b < 32 || b > 126) {
        printable = false;
        break;
      }
      if (b == ',') ++commas;
      if (b == '*' && star == std::string::npos) star = i;
    }
    if (!printable || commas < 14) continue;

    if (star != std::string::npos) {
      if (star + 3 != line_len) continue;
      const int hi = hex_val(line[star + 1]);
      const int lo = hex_val(line[star + 2]);
      if (hi < 0 || lo < 0) continue;
      const uint8_t expected = static_cast<uint8_t>((hi << 4) | lo);
      uint8_t actual = 0;
      for (size_t i = 1; i < star; ++i) actual ^= line[i];
      if (actual != expected) continue;
    }

    if (count < max_sentences && out_buf && out_pos + line_len <= out_cap) {
      std::memcpy(out_buf + out_pos, line, line_len);
      if (out_offsets) out_offsets[count] = static_cast<int32_t>(out_pos);
      if (out_lengths) out_lengths[count] = static_cast<int32_t>(line_len);
      out_pos += line_len;
      ++count;
    }
  }

  *out_count = count;
  return RTK_OK;
}

RTK_API int32_t rtk_stm32_parse_config_json(
    const char* json_utf8,
    size_t len,
    RtkStm32DeviceConfig* out_config) {
  if (!out_config) return RTK_ERR_INVALID_ARG;
  std::memset(out_config, 0, sizeof(*out_config));
  if (!json_utf8 || len == 0) return RTK_OK;

  try {
    yyjson_doc* doc = yyjson_read(json_utf8, len, 0);
    if (!doc) return RTK_OK;
    yyjson_val* root = yyjson_doc_get_root(doc);
    if (!root || !yyjson_is_obj(root)) {
      yyjson_doc_free(doc);
      return RTK_OK;
    }
    yyjson_val* lever = yyjson_obj_get(root, "leverarm_m");
    if (!lever || !yyjson_is_arr(lever) || yyjson_arr_size(lever) != 3) {
      yyjson_doc_free(doc);
      return RTK_OK;
    }
    for (size_t i = 0; i < 3; ++i) {
      yyjson_val* item = yyjson_arr_get(lever, i);
      if (!item || !yyjson_is_num(item)) {
        yyjson_doc_free(doc);
        return RTK_OK;
      }
      const double dv = yyjson_get_num(item);
      if (!std::isfinite(dv)) {
        yyjson_doc_free(doc);
        return RTK_OK;
      }
      out_config->leverarm_m[i] = dv;
    }

    yyjson_val* v_4g = yyjson_obj_get(root, "four_g_enabled");
    const bool four_g = v_4g && yyjson_is_bool(v_4g) && yyjson_get_bool(v_4g);
    out_config->four_g_enabled = four_g ? 1 : 0;

    yyjson_val* v_nm = yyjson_obj_get(root, "net_mode");
    if (v_nm && yyjson_is_str(v_nm)) {
      copy_yy_str(out_config->net_mode, sizeof(out_config->net_mode), v_nm);
    } else {
      std::snprintf(out_config->net_mode, sizeof(out_config->net_mode), "%s", four_g ? "4g" : "off");
    }

    yyjson_val* v_mqtt = yyjson_obj_get(root, "mqtt_enabled");
    out_config->mqtt_enabled = (v_mqtt && yyjson_is_bool(v_mqtt) && yyjson_get_bool(v_mqtt)) ? 1 : 0;
    out_config->mqtt_port = read_yy_int(yyjson_obj_get(root, "mqtt_port"));
    out_config->mqtt_qos = read_yy_int(yyjson_obj_get(root, "mqtt_qos"));
    out_config->nav_rate_hz = read_yy_int(yyjson_obj_get(root, "nav_rate_hz"));

    copy_yy_str(out_config->ntrip_url, sizeof(out_config->ntrip_url), yyjson_obj_get(root, "ntrip_url"));
    copy_yy_str(out_config->apn, sizeof(out_config->apn), yyjson_obj_get(root, "apn"));
    copy_yy_str(out_config->wifi_ssid, sizeof(out_config->wifi_ssid), yyjson_obj_get(root, "wifi_ssid"));
    copy_yy_str(out_config->wifi_password, sizeof(out_config->wifi_password), yyjson_obj_get(root, "wifi_password"));
    copy_yy_str(out_config->mqtt_host, sizeof(out_config->mqtt_host), yyjson_obj_get(root, "mqtt_host"));
    copy_yy_str(out_config->mqtt_username, sizeof(out_config->mqtt_username), yyjson_obj_get(root, "mqtt_username"));
    copy_yy_str(out_config->mqtt_password, sizeof(out_config->mqtt_password), yyjson_obj_get(root, "mqtt_password"));
    copy_yy_str(out_config->mqtt_topic, sizeof(out_config->mqtt_topic), yyjson_obj_get(root, "mqtt_topic"));
    copy_yy_str(out_config->mqtt_client_id, sizeof(out_config->mqtt_client_id), yyjson_obj_get(root, "mqtt_client_id"));
    copy_yy_str(out_config->device_sn, sizeof(out_config->device_sn), yyjson_obj_get(root, "device_sn"));
    copy_yy_str(out_config->nav_fw_version, sizeof(out_config->nav_fw_version), yyjson_obj_get(root, "nav_fw_version"));

    out_config->valid = 1;
    yyjson_doc_free(doc);
    return RTK_OK;
  } catch (...) {
    out_config->valid = 0;
    return RTK_ERR_INTERNAL;
  }
}

RTK_API int32_t rtk_stm32_preprocess_command(
    const char* raw_utf8,
    size_t len,
    char* out_buf,
    size_t out_cap,
    size_t* out_len) {
  if (!out_len) return RTK_ERR_INVALID_ARG;
  *out_len = 0;
  if (!raw_utf8 || len == 0) {
    if (out_buf && out_cap > 0) out_buf[0] = '\0';
    return RTK_OK;
  }

  std::string_view sv(raw_utf8, len);
  while (!sv.empty() && (sv.back() == '\r' || sv.back() == '\n')) sv.remove_suffix(1);
  sv = rtk::trim_ascii(sv);
  std::string result;

  constexpr std::string_view kSsid = "set wifi_ssid";
  constexpr std::string_view kPass = "set wifi_pass";

  if (sv == kSsid) {
    result = "set wifi_ssid_b64";
  } else if (sv.size() > kSsid.size() && sv.substr(0, kSsid.size()) == kSsid &&
             (sv[kSsid.size()] == ' ' || sv[kSsid.size()] == '\t')) {
    std::string_view arg = sv.substr(kSsid.size() + 1);
    while (!arg.empty() && (arg.front() == ' ' || arg.front() == '\t')) arg.remove_prefix(1);
    result = arg.empty() ? "set wifi_ssid_b64" : ("set wifi_ssid_b64 " + base64_encode(arg));
  } else if (sv == kPass) {
    result = "set wifi_pass_b64";
  } else if (sv.size() > kPass.size() && sv.substr(0, kPass.size()) == kPass &&
             (sv[kPass.size()] == ' ' || sv[kPass.size()] == '\t')) {
    std::string_view arg = sv.substr(kPass.size() + 1);
    while (!arg.empty() && (arg.front() == ' ' || arg.front() == '\t')) arg.remove_prefix(1);
    result = arg.empty() ? "set wifi_pass_b64" : ("set wifi_pass_b64 " + base64_encode(arg));
  } else {
    result.assign(sv.data(), sv.size());
  }

  *out_len = result.size();
  if (out_buf && out_cap > result.size()) {
    std::memcpy(out_buf, result.data(), result.size());
    out_buf[result.size()] = '\0';
    return RTK_OK;
  }
  return out_buf ? RTK_ERR_INVALID_ARG : RTK_OK;
}

RTK_API int32_t rtk_format_hex_bytes(
    const uint8_t* data,
    size_t len,
    char* out_buf,
    size_t out_cap,
    size_t* out_len) {
  const size_t needed = len * 3;
  if (out_len) *out_len = needed;
  if (len == 0) {
    if (out_buf && out_cap > 0) out_buf[0] = '\0';
    return RTK_OK;
  }
  if (!data || !out_buf || out_cap < needed) return RTK_ERR_INVALID_ARG;
  char* dst = out_buf;
  for (size_t i = 0; i < len; ++i) {
    const auto& entry = kHexLut[data[i]];
    dst[0] = entry[0];
    dst[1] = entry[1];
    dst[2] = entry[2];
    dst += 3;
  }
  return RTK_OK;
}

}  // extern "C"

namespace {

const char* lookup_stm32_error_hint(std::string_view code) {
  code = rtk::trim_ascii(code);
  if (code.empty() || code.size() > 32) return nullptr;
  char upper[32];
  for (size_t i = 0; i < code.size(); ++i) {
    const unsigned char c = static_cast<unsigned char>(code[i]);
    upper[i] = (c >= 'a' && c <= 'z') ? static_cast<char>(c - 'a' + 'A')
                                      : static_cast<char>(c);
  }
  const std::string_view k(upper, code.size());
  if (k == "CRC") return "CRC32 校验缺失、格式错误或不匹配";
  if (k == "OVERFLOW") return "单行命令超过 447 字节上限";
  if (k == "CMD") return "未识别的配置命令";
  if (k == "BUSY") return "当前有源表或配置查询正在进行，请稍后重试";
  if (k == "UART") return "设备回复期间 UART DMA 发送超时";
  if (k == "SAVE") return "配置校验未通过或 Flash 擦写失败";
  if (k == "PLATFORM") return "平台参数无效（支持 vehicle/uav/car/drone/0/1）";
  if (k == "LEVERARM") return "杆臂须为 3 个有限数值（前 右 下，单位 m）";
  if (k == "NAVRATE") return "解算频率仅支持 10、20 或 50 Hz";
  if (k == "NETMODE") return "链路模式仅支持 off/4g/wifi（或 0/1/2）";
  if (k == "4G") return "4G 开关参数无效，或非 4G 模式下请求源表";
  if (k == "APN") return "APN 须为 1–63 字节可见 ASCII，不含引号、反斜杠或逗号";
  if (k == "WIFI_SSID") return "Wi-Fi 名称须为 0–32 字节 UTF-8，不含控制字符";
  if (k == "WIFI_PASS") return "Wi-Fi 密码须为 0–64 字节 UTF-8，不含控制字符";
  if (k == "NTRIP") return "NTRIP URL 格式错误或字段超长（user:pass@host:port/mount）";
  if (k == "HOST") return "源表地址格式无效（应为 host:port）";
  if (k == "MQTT") return "MQTT 开关仅支持 on/off（或 1/0）";
  if (k == "MQTT_HOST") return "MQTT 服务器须为 1–127 字节可见 ASCII，不含 :/@\"\\,";
  if (k == "MQTT_PORT") return "MQTT 端口须为 1–65535 的整数";
  if (k == "MQTT_USER") return "MQTT 用户名须为 0–63 字节可见 ASCII，不含 \"\\,";
  if (k == "MQTT_PASS") return "MQTT 密码须为 0–63 字节可见 ASCII，不含 \"\\,";
  if (k == "MQTT_TOPIC") return "MQTT 主题须为 1–127 字节可见 ASCII，不含 #+\"\\,";
  if (k == "MQTT_CLIENTID") return "MQTT 客户端 ID 须为 0–63 字节可见 ASCII，不含 \"\\,";
  if (k == "MQTT_QOS") return "MQTT QoS 仅支持 0、1 或 2";
  return nullptr;
}

inline bool is_hex_digit(char c) {
  return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
}

inline bool is_hex8(std::string_view sv) {
  if (sv.size() != 8) return false;
  for (char c : sv) {
    if (!is_hex_digit(c)) return false;
  }
  return true;
}

inline std::string_view rtrim_ascii(std::string_view sv) {
  while (!sv.empty() && rtk::is_ascii_space(sv.back())) sv.remove_suffix(1);
  return sv;
}

inline void trim_utf8_ws(std::string_view& sv) {
  sv = rtk::trim_ascii(sv);
}

std::string format_lever_coord(double v) {
  char buf[64];
  std::snprintf(buf, sizeof(buf), "%.4f", v);
  size_t n = std::strlen(buf);
  while (n > 0 && buf[n - 1] == '0') --n;
  if (n > 0 && buf[n - 1] == '.') --n;
  return std::string(buf, n);
}

std::string_view first_ws_token(std::string_view sv) {
  sv = rtk::trim_ascii(sv);
  size_t end = 0;
  while (end < sv.size() && !rtk::is_ascii_space(sv[end])) ++end;
  return sv.substr(0, end);
}

std::string_view nth_ws_token(std::string_view sv, size_t idx) {
  size_t pos = 0;
  for (size_t cur = 0;; ++cur) {
    while (pos < sv.size() && rtk::is_ascii_space(sv[pos])) ++pos;
    if (pos >= sv.size()) return {};
    size_t end = pos;
    while (end < sv.size() && !rtk::is_ascii_space(sv[end])) ++end;
    if (cur == idx) return sv.substr(pos, end - pos);
    pos = end;
  }
}

std::string_view nth_semi_field(std::string_view sv, size_t idx) {
  size_t pos = 0;
  for (size_t cur = 0;; ++cur) {
    const size_t semi = sv.find(';', pos);
    if (cur == idx) {
      return semi == std::string_view::npos ? sv.substr(pos) : sv.substr(pos, semi - pos);
    }
    if (semi == std::string_view::npos) return {};
    pos = semi + 1;
  }
}

inline void append_replacement(std::string& dst) {
  // UTF-8 encoding of U+FFFD
  dst.push_back(static_cast<char>(0xEF));
  dst.push_back(static_cast<char>(0xBF));
  dst.push_back(static_cast<char>(0xBD));
}

}  // namespace

namespace rtk {

void append_utf8_sanitized(std::string& dst, const uint8_t* data, size_t len) {
  size_t i = 0;
  while (i < len) {
    const uint8_t b0 = data[i];
    if (b0 < 0x80) {
      dst.push_back(static_cast<char>(b0));
      ++i;
    } else if ((b0 & 0xE0) == 0xC0) {
      if (i + 1 < len && (data[i + 1] & 0xC0) == 0x80 && b0 >= 0xC2) {
        dst.push_back(static_cast<char>(b0));
        dst.push_back(static_cast<char>(data[i + 1]));
        i += 2;
      } else {
        append_replacement(dst);
        ++i;
      }
    } else if ((b0 & 0xF0) == 0xE0) {
      if (i + 2 < len && (data[i + 1] & 0xC0) == 0x80 && (data[i + 2] & 0xC0) == 0x80) {
        const uint32_t cp = ((b0 & 0x0Fu) << 12) | ((data[i + 1] & 0x3Fu) << 6) | (data[i + 2] & 0x3Fu);
        if (cp >= 0x800 && !(cp >= 0xD800 && cp <= 0xDFFF)) {
          dst.push_back(static_cast<char>(b0));
          dst.push_back(static_cast<char>(data[i + 1]));
          dst.push_back(static_cast<char>(data[i + 2]));
          i += 3;
          continue;
        }
      }
      append_replacement(dst);
      ++i;
    } else if ((b0 & 0xF8) == 0xF0) {
      if (i + 3 < len && (data[i + 1] & 0xC0) == 0x80 && (data[i + 2] & 0xC0) == 0x80 &&
          (data[i + 3] & 0xC0) == 0x80) {
        const uint32_t cp = ((b0 & 0x07u) << 18) | ((data[i + 1] & 0x3Fu) << 12) |
                            ((data[i + 2] & 0x3Fu) << 6) | (data[i + 3] & 0x3Fu);
        if (cp >= 0x10000 && cp <= 0x10FFFF) {
          dst.push_back(static_cast<char>(b0));
          dst.push_back(static_cast<char>(data[i + 1]));
          dst.push_back(static_cast<char>(data[i + 2]));
          dst.push_back(static_cast<char>(data[i + 3]));
          i += 4;
          continue;
        }
      }
      append_replacement(dst);
      ++i;
    } else {
      append_replacement(dst);
      ++i;
    }
  }
}

void format_stm32_config_summary(
    const RtkStm32DeviceConfig& cfg,
    std::string& l0,
    std::string& l1,
    std::string& l2,
    std::string& l3,
    std::string& l4) {
  std::string_view nm(cfg.net_mode);
  std::string_view mode_label =
      nm == "4g" ? "4G 蜂窝" : (nm == "wifi" ? "Wi-Fi" : (nm == "off" ? "关闭" : nm));
  const char* sn = cfg.device_sn[0] ? cfg.device_sn : "-";
  const char* fw = cfg.nav_fw_version[0] ? cfg.nav_fw_version : "-";
  const char* ssid = cfg.wifi_ssid[0] ? cfg.wifi_ssid : "未配置";
  const char* wifi_pw = cfg.wifi_password[0] ? "已配置" : "无（开放）";
  const char* cid = cfg.mqtt_client_id[0] ? cfg.mqtt_client_id : "自动 (设备 UID)";
  const char* muser = cfg.mqtt_username[0] ? cfg.mqtt_username : "匿名";
  const char* mpw = cfg.mqtt_password[0] ? "已配置" : "未配置";

  l0.reserve(96);
  l0.assign("[当前配置] SN: ");
  l0.append(sn);
  l0.append(" · 固件: ");
  l0.append(fw);

  l1.reserve(192);
  l1.assign("  链路: ");
  l1.append(mode_label);
  l1.append(" (4G=");
  l1.append(cfg.four_g_enabled ? "on" : "off");
  l1.append(") · APN: ");
  l1.append(cfg.apn);
  l1.append(" · Wi-Fi: ");
  l1.append(ssid);
  l1.append(" (密码: ");
  l1.append(wifi_pw);
  l1.push_back(')');

  l2.assign("  NTRIP: ");
  l2.append(cfg.ntrip_url);

  l3.reserve(128);
  l3.assign("  导航: 频率 ");
  l3.append(std::to_string(cfg.nav_rate_hz));
  l3.append(" Hz · 杆臂 [");
  l3.append(format_lever_coord(cfg.leverarm_m[0]));
  l3.append(", ");
  l3.append(format_lever_coord(cfg.leverarm_m[1]));
  l3.append(", ");
  l3.append(format_lever_coord(cfg.leverarm_m[2]));
  l3.append("] m (前/右/下)");

  l4.reserve(224);
  l4.assign("  MQTT: ");
  l4.append(cfg.mqtt_enabled ? "启用" : "关闭");
  l4.append(" · ");
  l4.append(cfg.mqtt_host);
  l4.push_back(':');
  l4.append(std::to_string(cfg.mqtt_port));
  l4.append(" · Topic: ");
  l4.append(cfg.mqtt_topic);
  l4.append(" · QoS: ");
  l4.append(std::to_string(cfg.mqtt_qos));
  l4.append(" · ClientID: ");
  l4.append(cid);
  l4.append(" · User: ");
  l4.append(muser);
  l4.append(" (密码: ");
  l4.append(mpw);
  l4.push_back(')');
}

void format_imu_data_summary(const RtkImuFrame& f, std::string& out) {
  char buf[512];
  const double ax = (f.bits0 & RTK_IMU_BIT0_AX) ? f.ax : 0.0;
  const double ay = (f.bits0 & RTK_IMU_BIT0_AY) ? f.ay : 0.0;
  const double az = (f.bits0 & RTK_IMU_BIT0_AZ) ? f.az : 0.0;
  const double wx = (f.bits0 & RTK_IMU_BIT0_WX) ? f.wx : 0.0;
  const double wy = (f.bits0 & RTK_IMU_BIT0_WY) ? f.wy : 0.0;
  const double wz = (f.bits0 & RTK_IMU_BIT0_WZ) ? f.wz : 0.0;
  const double roll = (f.bits0 & RTK_IMU_BIT0_ROLL) ? f.roll : 0.0;
  const double pitch = (f.bits0 & RTK_IMU_BIT0_PITCH) ? f.pitch : 0.0;
  const double yaw = (f.bits0 & RTK_IMU_BIT0_YAW) ? f.yaw : 0.0;
  int n = std::snprintf(
      buf, sizeof(buf),
      "IMU[tid=%d] acc=(%.4f,%.4f,%.4f) gyro=(%.3f,%.3f,%.3f) euler=(%.2f,%.2f,%.2f) st=(g=%d,f=%d)",
      (f.bits1 & RTK_IMU_BIT1_TID) ? f.tid : 0,
      ax, ay, az,
      wx, wy, wz,
      roll, pitch, yaw,
      (f.bits1 & RTK_IMU_BIT1_GNSS_STATE) ? f.gnss_state : -1,
      (f.bits1 & RTK_IMU_BIT1_FUSION_STATE) ? f.fusion_state : -1);
  if (n > 0) out.assign(buf, static_cast<size_t>(std::min<int>(n, static_cast<int>(sizeof(buf) - 1))));
  else out.clear();
}

}  // namespace rtk

struct RtkStm32RespParser {
  static constexpr size_t kMaxLineBytes = 16384;

  std::vector<uint8_t> line_bytes;
  std::string decoded_scratch;
  bool in_sourcetable = false;
  int32_t mount_count = 0;

  // Per-feed output buffers (kept alive until next feed/reset/destroy):
  std::vector<RtkStm32RespEventMeta> events;
  std::vector<RtkStm32DeviceConfig> configs;
  std::string text_buf;
  std::vector<int32_t> line_offsets;
  std::vector<int32_t> line_lengths;

  void reset() {
    line_bytes.clear();
    in_sourcetable = false;
    mount_count = 0;
    events.clear();
    configs.clear();
    text_buf.clear();
    line_offsets.clear();
    line_lengths.clear();
  }

  void begin_feed() {
    events.clear();
    configs.clear();
    text_buf.clear();
    line_offsets.clear();
    line_lengths.clear();
  }

  std::pair<int32_t, int32_t> add_text(std::string_view sv) {
    if (sv.empty()) return {0, 0};
    const int32_t off = static_cast<int32_t>(text_buf.size());
    text_buf.append(sv.data(), sv.size());
    return {off, static_cast<int32_t>(sv.size())};
  }

  void add_display_line(std::string_view sv) {
    const auto [off, len] = add_text(sv);
    line_offsets.push_back(off);
    line_lengths.push_back(len);
  }

  void classify_line(std::string_view raw_line) {
    std::string_view line = raw_line;
    trim_utf8_ws(line);
    if (line.empty()) return;

    auto init_meta = [&](int32_t kind) {
      RtkStm32RespEventMeta m{};
      m.kind = kind;
      m.config_index = -1;
      auto [ro, rl] = add_text(line);
      m.raw_offset = ro;
      m.raw_length = rl;
      m.display_first_line = static_cast<int32_t>(line_offsets.size());
      return m;
    };

    if (line == "sourcetable begin") {
      in_sourcetable = true;
      mount_count = 0;
      auto m = init_meta(RTK_STM32_EVT_SOURCETABLE_BEGIN);
      add_display_line("[源表] 开始接收 4G 源表…");
      m.display_line_count = 1;
      events.push_back(m);
      return;
    }

    if (line.rfind("sourcetable end OK", 0) == 0) {
      std::string_view bytes_text = nth_ws_token(line, 3);
      const int32_t count = mount_count;
      in_sourcetable = false;
      auto m = init_meta(RTK_STM32_EVT_SOURCETABLE_END_OK);
      std::string d = "[源表完成] 共解析 " + std::to_string(count) + " 个挂载点";
      if (!bytes_text.empty()) {
        d.append("（原始 ");
        d.append(bytes_text);
        d.append(" B）");
      }
      add_display_line(d);
      m.display_line_count = 1;
      events.push_back(m);
      return;
    }

    if (line.rfind("sourcetable end ERR", 0) == 0) {
      std::string_view code = nth_ws_token(line, 3);
      if (code.empty()) code = "FETCH";
      std::string_view bytes_text = nth_ws_token(line, 4);
      const char* hint = lookup_stm32_error_hint(code);
      in_sourcetable = false;
      auto m = init_meta(RTK_STM32_EVT_SOURCETABLE_END_ERROR);
      auto [co, cl] = add_text(code);
      m.err_code_offset = co;
      m.err_code_length = cl;
      if (hint) {
        auto [ho, hl] = add_text(hint);
        m.err_hint_offset = ho;
        m.err_hint_length = hl;
      }
      std::string d = "[源表失败] ";
      d.append(line);
      if (hint) {
        d.append(" — ");
        d.append(hint);
      }
      if (!bytes_text.empty()) {
        d.append("（已收 ");
        d.append(bytes_text);
        d.append(" B）");
      }
      add_display_line(d);
      m.display_line_count = 1;
      events.push_back(m);
      return;
    }

    if (in_sourcetable) {
      if (line.rfind("STR;", 0) == 0) {
        std::string_view mount = nth_semi_field(line, 1);
        if (!mount.empty()) {
          ++mount_count;
          std::string_view format = nth_semi_field(line, 3);
          std::string_view nav_sys = nth_semi_field(line, 6);
          auto m = init_meta(RTK_STM32_EVT_SOURCETABLE_MOUNT);
          auto [mo, ml] = add_text(mount);
          m.mount_offset = mo;
          m.mount_length = ml;
          std::string d = "  • ";
          d.append(mount);
          if (!format.empty() || !nav_sys.empty()) {
            d.append(" (");
            if (!format.empty()) d.append(format);
            if (!format.empty() && !nav_sys.empty()) d.append(" / ");
            if (!nav_sys.empty()) d.append(nav_sys);
            d.push_back(')');
          }
          add_display_line(d);
          m.display_line_count = 1;
          events.push_back(m);
        }
      }
      return;
    }

    if (line.rfind("config ", 0) == 0) {
      std::string_view json_text = line.substr(7);
      RtkStm32DeviceConfig cfg{};
      rtk_stm32_parse_config_json(json_text.data(), json_text.size(), &cfg);
      if (!cfg.valid) {
        auto m = init_meta(RTK_STM32_EVT_ERROR);
        auto [co, cl] = add_text("JSON");
        m.err_code_offset = co;
        m.err_code_length = cl;
        auto [ho, hl] = add_text("config JSON 解析失败");
        m.err_hint_offset = ho;
        m.err_hint_length = hl;
        std::string d = "[配置报错] config JSON 解析失败: ";
        d.append(line);
        add_display_line(d);
        m.display_line_count = 1;
        events.push_back(m);
        return;
      }
      auto m = init_meta(RTK_STM32_EVT_CONFIG_SNAPSHOT);
      m.has_config = 1;
      m.config_index = static_cast<int32_t>(configs.size());
      configs.push_back(cfg);
      std::string l0, l1, l2, l3, l4;
      rtk::format_stm32_config_summary(cfg, l0, l1, l2, l3, l4);
      add_display_line(l0);
      add_display_line(l1);
      add_display_line(l2);
      add_display_line(l3);
      add_display_line(l4);
      m.display_line_count = 5;
      events.push_back(m);
      return;
    }

    if (line.rfind("platform ", 0) == 0) {
      std::string_view value = rtk::trim_ascii(line.substr(9));
      auto m = init_meta(RTK_STM32_EVT_PLATFORM);
      std::string d = value == "uav" ? "[当前平台] 无人机 (uav)" : "[当前平台] 车载 (vehicle)";
      add_display_line(d);
      m.display_line_count = 1;
      events.push_back(m);
      return;
    }

    const size_t err_idx = line.find(" ERR");
    if (line.rfind("ERR", 0) == 0 || err_idx != std::string_view::npos) {
      std::string_view rest = (line.rfind("ERR", 0) == 0)
                                  ? rtk::trim_ascii(line.substr(3))
                                  : rtk::trim_ascii(line.substr(err_idx + 4));
      std::string_view code = rest.empty() ? std::string_view("ERR") : first_ws_token(rest);
      const char* hint = lookup_stm32_error_hint(code);
      auto m = init_meta(RTK_STM32_EVT_ERROR);
      auto [co, cl] = add_text(code);
      m.err_code_offset = co;
      m.err_code_length = cl;
      if (hint) {
        auto [ho, hl] = add_text(hint);
        m.err_hint_offset = ho;
        m.err_hint_length = hl;
      }
      std::string d = "[配置报错] ";
      d.append(line);
      if (hint) {
        d.append(" — ");
        d.append(hint);
      }
      add_display_line(d);
      m.display_line_count = 1;
      events.push_back(m);
      return;
    }

    if (line.size() >= 3 && line.substr(line.size() - 3) == " OK") {
      auto m = init_meta(RTK_STM32_EVT_OK);
      std::string d = "[执行成功] ";
      d.append(line);
      add_display_line(d);
      m.display_line_count = 1;
      events.push_back(m);
      return;
    }

    auto m = init_meta(RTK_STM32_EVT_INFO);
    std::string d = "[配置回显] ";
    d.append(line);
    add_display_line(d);
    m.display_line_count = 1;
    events.push_back(m);
  }

  void feed(const uint8_t* data, size_t len) {
    begin_feed();
    if (!data || len == 0) return;
    for (size_t i = 0; i < len; ++i) {
      const uint8_t b = data[i];
      if (b == '\n') {
        if (!line_bytes.empty() && line_bytes.back() == '\r') {
          line_bytes.pop_back();
        }
        if (!line_bytes.empty()) {
          decoded_scratch.clear();
          rtk::append_utf8_sanitized(decoded_scratch, line_bytes.data(), line_bytes.size());
          line_bytes.clear();
          classify_line(decoded_scratch);
        }
      } else if (line_bytes.size() < kMaxLineBytes) {
        line_bytes.push_back(b);
      } else {
        line_bytes.clear();
        RtkStm32RespEventMeta m{};
        m.kind = RTK_STM32_EVT_ERROR;
        m.config_index = -1;
        auto [ro, rl] = add_text("ERR OVERFLOW");
        m.raw_offset = ro;
        m.raw_length = rl;
        auto [co, cl] = add_text("OVERFLOW");
        m.err_code_offset = co;
        m.err_code_length = cl;
        auto [ho, hl] = add_text("单行响应超过 16 KB，已重置行缓冲");
        m.err_hint_offset = ho;
        m.err_hint_length = hl;
        m.display_first_line = static_cast<int32_t>(line_offsets.size());
        add_display_line("[配置报错] ERR OVERFLOW — 单行响应超过 16 KB，已重置行缓冲");
        m.display_line_count = 1;
        events.push_back(m);
      }
    }
  }
};

extern "C" {

RTK_API int32_t rtk_stm32_describe_error(
    const char* code_utf8,
    size_t code_len,
    char* out_buf,
    size_t out_cap,
    size_t* out_len) {
  if (out_len) *out_len = 0;
  if (!code_utf8 || code_len == 0) return RTK_ERR_FORMAT;
  const char* hint = lookup_stm32_error_hint(std::string_view(code_utf8, code_len));
  if (!hint) return RTK_ERR_FORMAT;
  const size_t n = std::strlen(hint);
  if (out_len) *out_len = n;
  if (out_buf && out_cap > n) {
    std::memcpy(out_buf, hint, n);
    out_buf[n] = '\0';
    return RTK_OK;
  }
  return out_buf ? RTK_ERR_INVALID_ARG : RTK_OK;
}

RTK_API int32_t rtk_stm32_encode_config_command(
    const char* raw_utf8,
    size_t raw_len,
    uint8_t seq,
    RtkStm32EncodedCmd* out_cmd,
    char* err_buf,
    size_t err_cap) {
  if (!out_cmd) return RTK_ERR_INVALID_ARG;
  std::memset(out_cmd, 0, sizeof(*out_cmd));
  std::string_view stripped = raw_utf8 ? std::string_view(raw_utf8, raw_len) : std::string_view();
  while (!stripped.empty() && (stripped.back() == '\n' || stripped.back() == '\r')) {
    stripped.remove_suffix(1);
  }
  for (char c : stripped) {
    if (c == '\r' || c == '\n') {
      rtk::write_err(err_buf, err_cap, "命令不能包含换行符");
      return RTK_ERR_FORMAT;
    }
  }

  std::string pre(std::max<size_t>(512, stripped.size() * 2 + 64), '\0');
  size_t pre_len = 0;
  if (rtk_stm32_preprocess_command(
          stripped.data(), stripped.size(), pre.data(), pre.size(), &pre_len) != RTK_OK) {
    rtk::write_err(err_buf, err_cap, "命令超长（超过 447 字节上限）");
    return RTK_ERR_FORMAT;
  }
  pre.resize(pre_len);
  if (pre.empty()) {
    rtk::write_err(err_buf, err_cap, "命令内容不能为空");
    return RTK_ERR_FORMAT;
  }

  std::string_view payload = pre;
  uint32_t crc32 = 0;
  char crc_hex[12]{};
  bool reused = false;

  const size_t star = payload.rfind('*');
  if (star != std::string_view::npos && star > 0 && star + 9 == payload.size()) {
    const std::string_view hex_part = payload.substr(star + 1);
    if (is_hex8(hex_part)) {
      const std::string_view prefix = rtrim_ascii(payload.substr(0, star));
      if (!prefix.empty()) {
        const uint32_t expected = rtk_stm32f4_crc32(
            reinterpret_cast<const uint8_t*>(prefix.data()), prefix.size());
        uint32_t supplied = 0;
        for (char c : hex_part) {
          supplied = (supplied << 4) | static_cast<uint32_t>(hex_val(static_cast<uint8_t>(c)));
        }
        if (supplied == expected) {
          payload = prefix;
          crc32 = expected;
          for (size_t i = 0; i < 8; ++i) {
            const char c = hex_part[i];
            crc_hex[i] = (c >= 'a' && c <= 'f') ? static_cast<char>(c - 'a' + 'A') : c;
          }
          crc_hex[8] = '\0';
          reused = true;
        }
      }
    }
  }

  if (!reused) {
    crc32 = rtk_stm32f4_crc32(
        reinterpret_cast<const uint8_t*>(payload.data()), payload.size());
    std::snprintf(crc_hex, sizeof(crc_hex), "%08X", crc32);
  }

  // line_with_crc = "<payload>*<CRC32>"
  const size_t line_len = payload.size() + 1 + 8;
  if (line_len > 447) {
    rtk::write_err(err_buf, err_cap, "命令超长（超过 447 字节上限）");
    return RTK_ERR_FORMAT;
  }

  out_cmd->crc32 = crc32;
  out_cmd->payload_len = static_cast<uint32_t>(payload.size());
  out_cmd->line_len = static_cast<uint32_t>(line_len);
  std::memcpy(out_cmd->crc32_hex, crc_hex, 9);
  std::memcpy(out_cmd->payload, payload.data(), payload.size());
  out_cmd->payload[payload.size()] = '\0';

  std::memcpy(out_cmd->line_with_crc, payload.data(), payload.size());
  out_cmd->line_with_crc[payload.size()] = '*';
  std::memcpy(out_cmd->line_with_crc + payload.size() + 1, crc_hex, 8);
  out_cmd->line_with_crc[line_len] = '\0';

  uint8_t crlf_buf[532];
  std::memcpy(crlf_buf, out_cmd->line_with_crc, line_len);
  crlf_buf[line_len] = '\r';
  crlf_buf[line_len + 1] = '\n';

  size_t frame_len = 0;
  const int32_t rc = rtk_uart_mux_encode(
      0x10, seq, crlf_buf, line_len + 2,
      out_cmd->frame, sizeof(out_cmd->frame), &frame_len);
  if (rc != RTK_OK) {
    rtk::write_err(err_buf, err_cap, "uart_mux 封帧失败");
    return rc;
  }
  out_cmd->frame_len = static_cast<uint32_t>(frame_len);
  return RTK_OK;
}

RTK_API RtkStm32RespParser* rtk_stm32_resp_parser_create(void) {
  try {
    return new RtkStm32RespParser();
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_stm32_resp_parser_destroy(RtkStm32RespParser* parser) {
  delete parser;
}

RTK_API void rtk_stm32_resp_parser_reset(RtkStm32RespParser* parser) {
  if (parser) parser->reset();
}

RTK_API int32_t rtk_stm32_resp_parser_feed(
    RtkStm32RespParser* parser,
    const uint8_t* data,
    size_t len,
    RtkStm32RespBatch* out_batch) {
  if (!parser || !out_batch) return RTK_ERR_INVALID_ARG;
  try {
    parser->feed(data, len);
    std::memset(out_batch, 0, sizeof(*out_batch));
    out_batch->events = parser->events.empty() ? nullptr : parser->events.data();
    out_batch->event_count = static_cast<int32_t>(parser->events.size());
    out_batch->configs = parser->configs.empty() ? nullptr : parser->configs.data();
    out_batch->config_count = static_cast<int32_t>(parser->configs.size());
    out_batch->text_buf = parser->text_buf.empty() ? nullptr : parser->text_buf.data();
    out_batch->text_len = parser->text_buf.size();
    out_batch->line_offsets = parser->line_offsets.empty() ? nullptr : parser->line_offsets.data();
    out_batch->line_lengths = parser->line_lengths.empty() ? nullptr : parser->line_lengths.data();
    out_batch->line_count = static_cast<int32_t>(parser->line_lengths.size());
    return RTK_OK;
  } catch (...) {
    return RTK_ERR_INTERNAL;
  }
}

}  // extern "C"
