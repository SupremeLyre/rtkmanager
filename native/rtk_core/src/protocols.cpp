#include "rtk_internal.hpp"

#include <algorithm>
#include <array>
#include <cstring>
#include <map>
#include <string>
#include <string_view>
#include <vector>

namespace {

constexpr uint8_t kMuxSync0 = 0xAA;
constexpr uint8_t kMuxSync1 = 0x55;
constexpr uint8_t kMuxVersion = 0x01;
constexpr size_t kMuxHeaderSize = 7;
constexpr size_t kMuxCrcSize = 2;
constexpr size_t kMuxMaxPayload = 512;
constexpr size_t kMuxMaxFrameSize = kMuxHeaderSize + kMuxMaxPayload + kMuxCrcSize;

constexpr std::array<uint32_t, 256> make_crc32_be_table() {
  std::array<uint32_t, 256> t{};
  for (uint32_t i = 0; i < 256; ++i) {
    uint32_t crc = i << 24;
    for (int bit = 0; bit < 8; ++bit) {
      if (crc & 0x80000000u) {
        crc = (crc << 1) ^ 0x04C11DB7u;
      } else {
        crc <<= 1;
      }
    }
    t[i] = crc;
  }
  return t;
}

constexpr std::array<uint16_t, 256> make_crc16_table() {
  std::array<uint16_t, 256> t{};
  for (uint32_t i = 0; i < 256; ++i) {
    uint16_t crc = static_cast<uint16_t>(i << 8);
    for (int bit = 0; bit < 8; ++bit) {
      if (crc & 0x8000u) {
        crc = static_cast<uint16_t>((crc << 1) ^ 0x1021u);
      } else {
        crc = static_cast<uint16_t>(crc << 1);
      }
    }
    t[i] = crc;
  }
  return t;
}

constexpr auto kCrc32BeTable = make_crc32_be_table();
constexpr auto kCrc16Table = make_crc16_table();

/* Slicing-by-8 tables for CRC-16/CCITT/XMODEM (poly 0x1021, non-reflected,
 * big-endian stream). Table T[k][b] is the CRC of byte b followed by k zero bytes. */
constexpr std::array<std::array<uint16_t, 256>, 8> make_crc16_slice8_tables() {
  std::array<std::array<uint16_t, 256>, 8> t{};
  for (uint32_t i = 0; i < 256; ++i) {
    uint16_t c = static_cast<uint16_t>(i << 8);
    for (int bit = 0; bit < 8; ++bit) {
      c = (c & 0x8000u) ? static_cast<uint16_t>((c << 1) ^ 0x1021u)
                        : static_cast<uint16_t>(c << 1);
    }
    t[0][i] = c;
  }
  for (size_t k = 1; k < 8; ++k) {
    for (uint32_t i = 0; i < 256; ++i) {
      const uint16_t prev = t[k - 1][i];
      t[k][i] = static_cast<uint16_t>((prev << 8) ^ t[0][(prev >> 8) & 0xFFu]);
    }
  }
  return t;
}

constexpr auto kCrc16Slice8 = make_crc16_slice8_tables();

inline uint16_t crc16_compute_fast(uint16_t init, const uint8_t* data, size_t len) {
  uint16_t crc = init;
  size_t i = 0;
  for (; i + 8 <= len; i += 8) {
    const uint8_t b0 = static_cast<uint8_t>(data[i] ^ (crc >> 8));
    const uint8_t b1 = static_cast<uint8_t>(data[i + 1] ^ (crc & 0xFFu));
    crc = static_cast<uint16_t>(
        kCrc16Slice8[7][b0] ^
        kCrc16Slice8[6][b1] ^
        kCrc16Slice8[5][data[i + 2]] ^
        kCrc16Slice8[4][data[i + 3]] ^
        kCrc16Slice8[3][data[i + 4]] ^
        kCrc16Slice8[2][data[i + 5]] ^
        kCrc16Slice8[1][data[i + 6]] ^
        kCrc16Slice8[0][data[i + 7]]);
  }
  for (; i < len; ++i) {
    const uint8_t idx = static_cast<uint8_t>((crc >> 8) ^ data[i]);
    crc = static_cast<uint16_t>((crc << 8) ^ kCrc16Table[idx]);
  }
  return crc;
}

inline uint32_t crc32_feed_byte(uint32_t crc, uint8_t b) {
  return (crc << 8) ^ kCrc32BeTable[((crc >> 24) ^ b) & 0xFFu];
}

inline int32_t parse_gsv_system(std::string_view header) {
  if (header.find("GL") != std::string_view::npos) return 1;
  if (header.find("GP") != std::string_view::npos) return 0;
  if (header.find("GA") != std::string_view::npos) return 2;
  if (header.find("GB") != std::string_view::npos ||
      header.find("BD") != std::string_view::npos) {
    return 3;
  }
  if (header.find("GI") != std::string_view::npos) return 5;
  if (header.find("GQ") != std::string_view::npos) return 4;
  return 6; /* unknown */
}

inline int32_t parse_int_or_zero(std::string_view sv) {
  int64_t v = 0;
  return rtk::parse_int64_ascii(sv, v) ? static_cast<int32_t>(v) : 0;
}

static bool parse_gsv_impl(const char* line, size_t len, RtkGsvParseResult& out) {
  std::memset(&out, 0, sizeof(out));
  if (!line || len < 4 || line[0] != '$') return false;
  std::string_view data(line + 1, len - 1);
  const size_t star = data.find('*');
  if (star != std::string_view::npos) {
    data = data.substr(0, star);
  }

  std::string_view parts[72];
  size_t nparts = 0;
  size_t start = 0;
  while (nparts < 72) {
    const size_t comma = data.find(',', start);
    if (comma == std::string_view::npos) {
      parts[nparts++] = data.substr(start);
      break;
    }
    parts[nparts++] = data.substr(start, comma - start);
    start = comma + 1;
  }
  if (nparts < 4) return false;

  const int32_t sys = parse_gsv_system(parts[0]);

  int64_t tmp = 0;
  out.total_sentences = rtk::parse_int64_ascii(parts[1], tmp)
                            ? static_cast<int32_t>(tmp)
                            : 1;
  out.sentence_index = rtk::parse_int64_ascii(parts[2], tmp)
                           ? static_cast<int32_t>(tmp)
                           : 1;
  out.total_satellites = rtk::parse_int64_ascii(parts[3], tmp)
                             ? static_cast<int32_t>(tmp)
                             : 0;
  out.system = sys;

  size_t data_fields = nparts - 4;
  std::string_view sig_id = "0";
  if (data_fields > 0 && (data_fields % 4) == 1) {
    sig_id = parts[nparts - 1];
    --data_fields;
  }
  const size_t sig_copy = std::min<size_t>(sig_id.size(), 15);
  if (sig_copy > 0) std::memcpy(out.signal_id, sig_id.data(), sig_copy);
  out.signal_id[sig_copy] = '\0';

  const size_t sat_count = std::min<size_t>(data_fields / 4, 16);
  for (size_t i = 0; i < sat_count; ++i) {
    const size_t b = 4 + i * 4;
    RtkSatelliteRecord& rec = out.sats[i];
    rec.satellite_id = parse_int_or_zero(parts[b]);
    rec.elevation = parse_int_or_zero(parts[b + 1]);
    rec.azimuth = parse_int_or_zero(parts[b + 2]);
    rec.snr = parse_int_or_zero(parts[b + 3]);
    rec.system = sys;
    rec.is_used_in_fix = 0;
  }
  out.sat_count = static_cast<int32_t>(sat_count);
  out.valid = 1;
  return true;
}

}  // namespace

struct RtkUartMuxParser {
  std::vector<uint8_t> buf;
  size_t head = 0;
  size_t tail = 0;
  int64_t crc_errors = 0;
  int64_t sync_drops = 0;
  int64_t dropped_noise_bytes = 0;

  std::vector<RtkUartMuxFrameMeta> frames;
  std::vector<uint8_t> payload_buf;

  void reset() {
    head = 0;
    tail = 0;
    crc_errors = 0;
    sync_drops = 0;
    dropped_noise_bytes = 0;
    frames.clear();
    payload_buf.clear();
    if (buf.size() > 4096) {
      std::vector<uint8_t>().swap(buf);
    }
  }

  void append(const uint8_t* data, size_t add_len) {
    if (add_len == 0) return;
    const size_t rem = tail - head;
    if (head > 0 && buf.size() - tail < add_len) {
      if (rem > 0) std::memmove(buf.data(), buf.data() + head, rem);
      head = 0;
      tail = rem;
    }
    if (buf.size() - tail < add_len) {
      const size_t new_cap =
          std::max(kMuxMaxFrameSize, std::max(buf.size() * 2, rem + add_len));
      std::vector<uint8_t> next(new_cap);
      if (rem > 0) std::memcpy(next.data(), buf.data() + head, rem);
      buf.swap(next);
      head = 0;
      tail = rem;
    }
    std::memcpy(buf.data() + tail, data, add_len);
    tail += add_len;
  }

  void drop(size_t count) {
    head += count;
    sync_drops += static_cast<int64_t>(count);
    dropped_noise_bytes += static_cast<int64_t>(count);
  }

  void feed(const uint8_t* data, size_t len) {
    frames.clear();
    payload_buf.clear();
    if (!data || len == 0) return;
    append(data, len);

    while (head < tail) {
      const size_t avail = tail - head;
      if (buf[head] != kMuxSync0) {
        const void* hit = std::memchr(buf.data() + head + 1, kMuxSync0, avail - 1);
        if (!hit) {
          drop(avail);
          break;
        }
        const size_t next_sync = static_cast<const uint8_t*>(hit) - buf.data();
        drop(next_sync - head);
        continue;
      }
      if (avail < 2) break;
      if (buf[head + 1] != kMuxSync1) {
        drop(1);
        continue;
      }
      if (avail < kMuxHeaderSize) break;
      const uint8_t ver = buf[head + 2];
      const uint8_t type = buf[head + 3];
      const uint8_t seq = buf[head + 4];
      const uint16_t payload_len = static_cast<uint16_t>(
          buf[head + 5] | (static_cast<uint16_t>(buf[head + 6]) << 8));
      if (ver != kMuxVersion || payload_len > kMuxMaxPayload) {
        ++crc_errors;
        drop(1);
        continue;
      }
      const size_t frame_len = kMuxHeaderSize + payload_len + kMuxCrcSize;
      if (avail < frame_len) break;

      const uint16_t expected_crc = static_cast<uint16_t>(
          buf[head + kMuxHeaderSize + payload_len] |
          (static_cast<uint16_t>(buf[head + kMuxHeaderSize + payload_len + 1])
           << 8));
      const uint16_t actual_crc =
          rtk_uart_mux_crc16(buf.data() + head + 2, 5 + payload_len);
      if (actual_crc != expected_crc) {
        ++crc_errors;
        drop(1);
        continue;
      }

      const int32_t off = static_cast<int32_t>(payload_buf.size());
      if (payload_len > 0) {
        payload_buf.insert(
            payload_buf.end(),
            buf.data() + head + kMuxHeaderSize,
            buf.data() + head + kMuxHeaderSize + payload_len);
      }
      frames.push_back(RtkUartMuxFrameMeta{type, seq, 0, off, payload_len});
      head += frame_len;
    }

    if (head >= tail) {
      head = 0;
      tail = 0;
    } else if (head > 2048) {
      const size_t left = tail - head;
      std::memmove(buf.data(), buf.data() + head, left);
      head = 0;
      tail = left;
    }
  }
};

struct RtkSatelliteTracker {
  struct BufferedSentence {
    int32_t total = 1;
    int32_t index = 1;
    std::vector<RtkSatelliteRecord> sats;
  };
  std::map<std::string, std::map<int32_t, BufferedSentence>> sig_buffers[6];
  std::map<std::string, std::vector<RtkSatelliteRecord>> sig_data[6];
  bool has_last_update[6]{};
  int64_t last_update_ms[6]{};
  std::vector<RtkSatelliteRecord> merged[6];
  std::vector<RtkSatelliteRecord> flat_snapshot;
  int32_t counts[6]{};
  int32_t total = 0;
  bool dirty = false;

  void clear() {
    for (int s = 0; s < 6; ++s) {
      sig_buffers[s].clear();
      sig_data[s].clear();
      has_last_update[s] = false;
      last_update_ms[s] = 0;
      merged[s].clear();
      counts[s] = 0;
    }
    flat_snapshot.clear();
    total = 0;
    dirty = false;
  }

  void merge_all() {
    total = 0;
    flat_snapshot.clear();
    for (int s = 0; s < 6; ++s) {
      merged[s].clear();
      std::map<int32_t, RtkSatelliteRecord> by_prn;
      for (const auto& kv : sig_data[s]) {
        for (const auto& sat : kv.second) {
          auto it = by_prn.find(sat.satellite_id);
          if (it == by_prn.end() || sat.snr > it->second.snr) {
            by_prn[sat.satellite_id] = sat;
          }
        }
      }
      merged[s].reserve(by_prn.size());
      for (const auto& kv : by_prn) {
        merged[s].push_back(kv.second);
        flat_snapshot.push_back(kv.second);
      }
      counts[s] = static_cast<int32_t>(merged[s].size());
      total += counts[s];
    }
    dirty = false;
  }
};

extern "C" {

RTK_API uint32_t rtk_stm32f4_crc32(const uint8_t* data, size_t len) {
  if (!data || len == 0) return 0xFFFFFFFFu;
  uint32_t crc = 0xFFFFFFFFu;
  size_t i = 0;
  // Full 4-byte big-endian words (exact match to STM32F4 hardware CRC32).
  for (; i + 4 <= len; i += 4) {
    crc = crc32_feed_byte(crc, data[i]);
    crc = crc32_feed_byte(crc, data[i + 1]);
    crc = crc32_feed_byte(crc, data[i + 2]);
    crc = crc32_feed_byte(crc, data[i + 3]);
  }
  if (i < len) {
    for (size_t j = 0; j < 4; ++j) {
      const uint8_t b = (i + j < len) ? data[i + j] : 0u;
      crc = crc32_feed_byte(crc, b);
    }
  }
  return crc;
}

RTK_API uint16_t rtk_uart_mux_crc16(const uint8_t* data, size_t len) {
  if (!data || len == 0) return 0xFFFFu;
  return crc16_compute_fast(0xFFFFu, data, len);
}

RTK_API int32_t rtk_uart_mux_encode(
    uint8_t type,
    uint8_t seq,
    const uint8_t* payload,
    size_t payload_len,
    uint8_t* out_frame,
    size_t out_cap,
    size_t* out_len) {
  if (payload_len > kMuxMaxPayload) return RTK_ERR_INVALID_ARG;
  const size_t total = kMuxHeaderSize + payload_len + kMuxCrcSize;
  if (!out_frame || out_cap < total) return RTK_ERR_INVALID_ARG;
  out_frame[0] = kMuxSync0;
  out_frame[1] = kMuxSync1;
  out_frame[2] = kMuxVersion;
  out_frame[3] = type;
  out_frame[4] = seq;
  out_frame[5] = static_cast<uint8_t>(payload_len & 0xFFu);
  out_frame[6] = static_cast<uint8_t>((payload_len >> 8) & 0xFFu);
  if (payload && payload_len > 0) {
    std::memcpy(out_frame + kMuxHeaderSize, payload, payload_len);
  }
  const uint16_t crc = rtk_uart_mux_crc16(out_frame + 2, 5 + payload_len);
  out_frame[kMuxHeaderSize + payload_len] = static_cast<uint8_t>(crc & 0xFFu);
  out_frame[kMuxHeaderSize + payload_len + 1] =
      static_cast<uint8_t>((crc >> 8) & 0xFFu);
  if (out_len) *out_len = total;
  return RTK_OK;
}

RTK_API RtkUartMuxParser* rtk_uart_mux_parser_create(void) {
  try {
    return new RtkUartMuxParser();
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_uart_mux_parser_destroy(RtkUartMuxParser* parser) {
  delete parser;
}

RTK_API void rtk_uart_mux_parser_reset(RtkUartMuxParser* parser) {
  if (parser) parser->reset();
}

RTK_API int32_t rtk_uart_mux_parser_feed(
    RtkUartMuxParser* parser,
    const uint8_t* data,
    size_t len,
    const RtkUartMuxFrameMeta** out_frames,
    int32_t* out_count,
    const uint8_t** out_payload_buf) {
  if (!parser || !out_frames || !out_count || !out_payload_buf) {
    return RTK_ERR_INVALID_ARG;
  }
  try {
    parser->feed(data, len);
  } catch (...) {
    return RTK_ERR_OOM;
  }
  *out_frames = parser->frames.empty() ? nullptr : parser->frames.data();
  *out_count = static_cast<int32_t>(parser->frames.size());
  *out_payload_buf =
      parser->payload_buf.empty() ? nullptr : parser->payload_buf.data();
  return RTK_OK;
}

RTK_API void rtk_uart_mux_parser_stats(
    RtkUartMuxParser* parser,
    int64_t* out_crc_errors,
    int64_t* out_sync_drops,
    int64_t* out_dropped_noise_bytes) {
  if (!parser) return;
  if (out_crc_errors) *out_crc_errors = parser->crc_errors;
  if (out_sync_drops) *out_sync_drops = parser->sync_drops;
  if (out_dropped_noise_bytes) {
    *out_dropped_noise_bytes = parser->dropped_noise_bytes;
  }
}

RTK_API uint16_t rtk_xmodem_crc16(const uint8_t* data, size_t len) {
  if (!data || len == 0) return 0u;
  return crc16_compute_fast(0u, data, len);
}

RTK_API int32_t rtk_map_boot_baud_code(int32_t code) {
  switch (code) {
    case 1:
      return 230400;
    case 2:
      return 460800;
    case 6:
      return 3000000;
    case 12:
      return 6000000;
    case 24:
      return 12000000;
    default:
      return 115200;
  }
}

RTK_API int32_t rtk_parse_boot_header(
    const uint8_t* data,
    size_t len,
    RtkBootHeaderInfo* out_info) {
  if (!out_info) return RTK_ERR_INVALID_ARG;
  std::memset(out_info, 0, sizeof(*out_info));
  if (!data || len < 36 ||
      data[0] != 'B' || data[1] != 'O' || data[2] != 'O' || data[3] != 'T') {
    return RTK_OK;
  }
  out_info->has_boot_header = 1;
  out_info->payload_offset = 36;
  const int8_t code = static_cast<int8_t>(data[0x13]);
  out_info->baud_code = code;
  out_info->target_baud_rate = rtk_map_boot_baud_code(code);

  auto read_nul_ascii = [&](size_t start, size_t end, char* dst, size_t cap) {
    const size_t limit = std::min(end, len);
    size_t n = 0;
    for (size_t i = start; i < limit && n + 1 < cap; ++i) {
      const uint8_t b = data[i];
      if (b == 0) break;
      if (b >= 0x20 && b <= 0x7E) dst[n++] = static_cast<char>(b);
    }
    dst[n] = '\0';
  };
  read_nul_ascii(0x04, 0x13, out_info->header_string, sizeof(out_info->header_string));
  read_nul_ascii(0x14, 0x24, out_info->ack_string, sizeof(out_info->ack_string));
  read_nul_ascii(0x24, 0x40, out_info->version_string, sizeof(out_info->version_string));
  return RTK_OK;
}

RTK_API int32_t rtk_parse_gsv_sentence(
    const char* line, size_t len, RtkGsvParseResult* out_result) {
  if (!out_result) return 0;
  return parse_gsv_impl(line, len, *out_result) ? 1 : 0;
}

RTK_API RtkSatelliteTracker* rtk_satellite_tracker_create(void) {
  try {
    return new RtkSatelliteTracker();
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_satellite_tracker_destroy(RtkSatelliteTracker* tracker) {
  delete tracker;
}

RTK_API void rtk_satellite_tracker_clear(RtkSatelliteTracker* tracker) {
  if (tracker) tracker->clear();
}

RTK_API int32_t rtk_satellite_tracker_process_gsv(
    RtkSatelliteTracker* tracker,
    const char* line,
    size_t len,
    int64_t now_ms) {
  if (!tracker || !line || len == 0) return 0;
  try {
    RtkGsvParseResult gsv;
    if (!parse_gsv_impl(line, len, gsv) || gsv.system < 0 || gsv.system >= 6) {
      return 0;
    }
    const int sys = gsv.system;
    std::string sig(gsv.signal_id);
    auto& msg_buf = tracker->sig_buffers[sys][sig];
    if (gsv.sentence_index == 1) {
      msg_buf.clear();
    } else if (!msg_buf.empty() &&
               msg_buf.begin()->second.total != gsv.total_sentences) {
      msg_buf.clear();
    }
    RtkSatelliteTracker::BufferedSentence bs;
    bs.total = gsv.total_sentences;
    bs.index = gsv.sentence_index;
    bs.sats.assign(gsv.sats, gsv.sats + gsv.sat_count);
    msg_buf[gsv.sentence_index] = std::move(bs);

    if (static_cast<int32_t>(msg_buf.size()) == gsv.total_sentences) {
      std::vector<RtkSatelliteRecord> full;
      for (const auto& kv : msg_buf) {
        full.insert(full.end(), kv.second.sats.begin(), kv.second.sats.end());
      }
      tracker->sig_data[sys][sig] = std::move(full);
      msg_buf.clear();
      tracker->has_last_update[sys] = true;
      tracker->last_update_ms[sys] = now_ms;
      tracker->dirty = true;
      return 1;
    }
    return 0;
  } catch (...) {
    return 0;
  }
}

RTK_API int32_t rtk_satellite_tracker_prune_stale(
    RtkSatelliteTracker* tracker,
    int64_t now_ms,
    int64_t timeout_ms) {
  if (!tracker) return 0;
  bool changed = false;
  for (int s = 0; s < 6; ++s) {
    if (tracker->has_last_update[s] &&
        (now_ms - tracker->last_update_ms[s]) > timeout_ms) {
      if (!tracker->sig_data[s].empty()) {
        tracker->sig_data[s].clear();
        changed = true;
      }
      tracker->sig_buffers[s].clear();
    }
  }
  if (changed) tracker->dirty = true;
  return changed ? 1 : 0;
}

RTK_API int32_t rtk_satellite_tracker_snapshot(
    RtkSatelliteTracker* tracker,
    const RtkSatelliteRecord** out_sats,
    const int32_t* out_counts_per_system,
    int32_t* out_total) {
  if (!tracker || !out_sats || !out_total) return RTK_ERR_INVALID_ARG;
  if (tracker->dirty) tracker->merge_all();
  *out_sats = tracker->flat_snapshot.empty()
                  ? nullptr
                  : tracker->flat_snapshot.data();
  if (out_counts_per_system) {
    std::memcpy(const_cast<int32_t*>(out_counts_per_system),
                tracker->counts, sizeof(tracker->counts));
  }
  *out_total = tracker->total;
  return RTK_OK;
}

}  // extern "C"
