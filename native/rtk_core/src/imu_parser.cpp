#include "rtk_internal.hpp"

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <vector>

namespace rtk {

void ImuParserCore::reset() {
  head_ = 0;
  tail_ = 0;
  if (cap_ > 65536) {
    std::free(buf_);
    buf_ = nullptr;
    cap_ = 0;
  }
}

void ImuParserCore::grow(size_t needed) {
  const size_t new_cap = std::max<size_t>(256, std::max(cap_ * 2, needed));
  auto* next = static_cast<uint8_t*>(std::malloc(new_cap));
  if (!next) return;
  const size_t remaining = tail_ - head_;
  if (remaining > 0 && buf_) {
    std::memcpy(next, buf_ + head_, remaining);
  }
  std::free(buf_);
  buf_ = next;
  cap_ = new_cap;
  head_ = 0;
  tail_ = remaining;
}

void ImuParserCore::append(const uint8_t* data, size_t add_len) {
  if (add_len == 0) return;
  const size_t remaining = tail_ - head_;
  if (head_ > 0 && cap_ - tail_ < add_len) {
    if (remaining > 0) {
      std::memmove(buf_, buf_ + head_, remaining);
    }
    head_ = 0;
    tail_ = remaining;
  }
  if (cap_ - tail_ < add_len) {
    grow(remaining + add_len);
  }
  std::memcpy(buf_ + tail_, data, add_len);
  tail_ += add_len;
}

static inline void decode_frame(const uint8_t* p, uint8_t payload_len,
                                RtkImuFrame& f) {
  f.bits0 = 0;
  f.bits1 = RTK_IMU_BIT1_TID;
  f.tid = static_cast<int32_t>(read_u16_le(p + 2));

  size_t offset = 5;
  const size_t end_offset = 5 + static_cast<size_t>(payload_len);

  while (offset + 2 <= end_offset) {
    const uint8_t id = p[offset];
    const uint8_t len = p[offset + 1];
    offset += 2;
    if (offset + len > end_offset) break;

    switch (id) {
      case 0x01:
        if (len == 2) {
          f.temp_imu = read_i16_le(p + offset) * 0.01;
          f.bits0 |= RTK_IMU_BIT0_TEMP_IMU;
        }
        break;
      case 0x10:
        if (len == 12) {
          f.ax = read_i32_le(p + offset) * 0.000001;
          f.ay = read_i32_le(p + offset + 4) * 0.000001;
          f.az = read_i32_le(p + offset + 8) * 0.000001;
          f.bits0 |= RTK_IMU_BIT0_AX | RTK_IMU_BIT0_AY | RTK_IMU_BIT0_AZ;
        }
        break;
      case 0x20:
        if (len == 12) {
          f.wx = read_i32_le(p + offset) * 0.000001;
          f.wy = read_i32_le(p + offset + 4) * 0.000001;
          f.wz = read_i32_le(p + offset + 8) * 0.000001;
          f.bits0 |= RTK_IMU_BIT0_WX | RTK_IMU_BIT0_WY | RTK_IMU_BIT0_WZ;
        }
        break;
      case 0x30:
        if (len == 12) {
          f.mx = read_i32_le(p + offset) * 0.001;
          f.my = read_i32_le(p + offset + 4) * 0.001;
          f.mz = read_i32_le(p + offset + 8) * 0.001;
          f.bits0 |= RTK_IMU_BIT0_MX | RTK_IMU_BIT0_MY | RTK_IMU_BIT0_MZ;
        }
        break;
      case 0x40:
        // Order in firmware protocol: pitch, roll, yaw!
        if (len == 12) {
          f.pitch = read_i32_le(p + offset) * 0.000001;
          f.roll = read_i32_le(p + offset + 4) * 0.000001;
          f.yaw = read_i32_le(p + offset + 8) * 0.000001;
          f.bits0 |= RTK_IMU_BIT0_PITCH | RTK_IMU_BIT0_ROLL | RTK_IMU_BIT0_YAW;
        }
        break;
      case 0x41:
        if (len == 16) {
          f.q0 = read_i32_le(p + offset) * 0.000001;
          f.q1 = read_i32_le(p + offset + 4) * 0.000001;
          f.q2 = read_i32_le(p + offset + 8) * 0.000001;
          f.q3 = read_i32_le(p + offset + 12) * 0.000001;
          f.bits0 |= RTK_IMU_BIT0_Q0 | RTK_IMU_BIT0_Q1 |
                     RTK_IMU_BIT0_Q2 | RTK_IMU_BIT0_Q3;
        }
        break;
      case 0x50:
        if (len == 11) {
          f.utc_msec = read_u32_le(p + offset);
          f.utc_year = static_cast<int32_t>(read_u16_le(p + offset + 4)) + 2000;
          f.utc_month = p[offset + 6];
          f.utc_day = p[offset + 7];
          f.utc_hour = p[offset + 8];
          f.utc_min = p[offset + 9];
          f.utc_sec = p[offset + 10];
          f.bits1 |= RTK_IMU_BIT1_UTC_MSEC | RTK_IMU_BIT1_UTC_YEAR |
                     RTK_IMU_BIT1_UTC_MONTH | RTK_IMU_BIT1_UTC_DAY |
                     RTK_IMU_BIT1_UTC_HOUR | RTK_IMU_BIT1_UTC_MIN |
                     RTK_IMU_BIT1_UTC_SEC;
        }
        break;
      case 0x51:
        if (len == 4) {
          uint32_t usec = read_u32_le(p + offset);
          if (usec > 999999u) usec = 999999u;
          f.utc_usec = usec;
          f.bits1 |= RTK_IMU_BIT1_UTC_USEC;
        }
        break;
      case 0x52:
        if (len == 10) {
          const uint64_t tow = read_u64_le(p + offset + 2);
          if (tow < kNanosPerWeek) {
            f.gps_week = static_cast<int32_t>(read_u16_le(p + offset));
            f.gps_tow_nanos = tow;
            f.bits1 |= RTK_IMU_BIT1_GPS_WEEK | RTK_IMU_BIT1_GPS_TOW_NANOS;
          }
        }
        break;
      case 0x68:
        if (len == 20) {
          f.lat = read_i64_le(p + offset) * 0.0000000001;
          f.lon = read_i64_le(p + offset + 8) * 0.0000000001;
          f.alt = read_i32_le(p + offset + 16) * 0.001;
          f.bits0 |= RTK_IMU_BIT0_LAT | RTK_IMU_BIT0_LON | RTK_IMU_BIT0_ALT;
        }
        break;
      case 0x70:
        if (len == 12) {
          f.ve = read_i32_le(p + offset) * 0.001;
          f.vn = read_i32_le(p + offset + 4) * 0.001;
          f.vu = read_i32_le(p + offset + 8) * 0.001;
          f.bits0 |= RTK_IMU_BIT0_VE | RTK_IMU_BIT0_VN | RTK_IMU_BIT0_VU;
        }
        break;
      case 0x80:
        if (len == 1) {
          const uint8_t st = p[offset];
          f.fusion_state = st & 0x0Fu;
          f.gnss_state = (st >> 4) & 0x0Fu;
          f.bits1 |= RTK_IMU_BIT1_FUSION_STATE | RTK_IMU_BIT1_GNSS_STATE;
        }
        break;
      case 0x85:
        if (len == 1) {
          f.startup_stage = p[offset];
          f.bits1 |= RTK_IMU_BIT1_STARTUP_STAGE;
        }
        break;
      default:
        break;
    }
    offset += len;
  }
}

void ImuParserCore::feed(const uint8_t* data, size_t len,
                         void (*cb)(const RtkImuFrame&, void*), void* ctx) {
  if (!data || len == 0) return;

  // Zero-copy direct scan when no partial frame is buffered.
  const uint8_t* src = data;
  size_t src_len = len;
  bool direct = (head_ == tail_);
  if (!direct) {
    append(data, len);
    src = buf_ + head_;
    src_len = tail_ - head_;
  }

  size_t pos = 0;
  while (src_len - pos >= 7) {
    const size_t avail_search = (src_len - 1) - pos;
    const void* hit = std::memchr(src + pos, 0x59, avail_search);
    if (!hit) {
      pos = (src[src_len - 1] == 0x59) ? (src_len - 1) : src_len;
      break;
    }
    const size_t i = static_cast<const uint8_t*>(hit) - src;
    if (src[i + 1] != 0x53) {
      pos = i + 1;
      continue;
    }
    const uint8_t payload_len = src[i + 4];
    const size_t frame_total_len = 5 + static_cast<size_t>(payload_len) + 2;
    if (src_len - i < frame_total_len) {
      pos = i;
      break;
    }

    const size_t ck_end = i + 5 + static_cast<size_t>(payload_len);
    uint8_t ck1 = 0;
    uint8_t ck2 = 0;
    for (size_t k = i + 2; k < ck_end; ++k) {
      ck1 = static_cast<uint8_t>(ck1 + src[k]);
      ck2 = static_cast<uint8_t>(ck2 + ck1);
    }
    if (ck1 == src[ck_end] && ck2 == src[ck_end + 1]) {
      RtkImuFrame frame;
      decode_frame(src + i, payload_len, frame);
      pos = i + frame_total_len;
      cb(frame, ctx);
    } else {
      pos = i + 1;
    }
  }

  if (direct) {
    if (pos < src_len) {
      head_ = 0;
      tail_ = 0;
      append(src + pos, src_len - pos);
    } else if (cap_ > 65536) {
      std::free(buf_);
      buf_ = nullptr;
      cap_ = 0;
    }
  } else {
    head_ += pos;
    if (head_ == tail_) {
      head_ = 0;
      tail_ = 0;
      if (cap_ > 65536) {
        std::free(buf_);
        buf_ = nullptr;
        cap_ = 0;
      }
    } else if (head_ > 32768) {
      const size_t remaining = tail_ - head_;
      std::memmove(buf_, buf_ + head_, remaining);
      head_ = 0;
      tail_ = remaining;
    }
  }
}

}  // namespace rtk

struct RtkImuParser {
  rtk::ImuParserCore core;
  std::vector<RtkImuFrame> frames;
};

extern "C" {

RTK_API RtkImuParser* rtk_imu_parser_create(void) {
  try {
    return new RtkImuParser();
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_imu_parser_destroy(RtkImuParser* parser) {
  delete parser;
}

RTK_API void rtk_imu_parser_reset(RtkImuParser* parser) {
  if (!parser) return;
  parser->core.reset();
  parser->frames.clear();
}

RTK_API int32_t rtk_imu_parser_feed(
    RtkImuParser* parser,
    const uint8_t* data,
    size_t len,
    const RtkImuFrame** out_frames,
    int32_t* out_count) {
  if (!parser || !out_frames || !out_count) return RTK_ERR_INVALID_ARG;
  parser->frames.clear();
  if (data && len > 0) {
    try {
      parser->core.feed_fn(data, len, [&](const RtkImuFrame& f) {
        parser->frames.push_back(f);
      });
    } catch (...) {
      return RTK_ERR_OOM;
    }
  }
  *out_frames = parser->frames.empty() ? nullptr : parser->frames.data();
  *out_count = static_cast<int32_t>(parser->frames.size());
  return RTK_OK;
}

}  // extern "C"
