#include "rtk_internal.hpp"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace {

constexpr uint16_t kFVal0 = 1u << 0;
constexpr uint16_t kFVal1 = 1u << 1;
constexpr uint16_t kFVal2 = 1u << 2;
constexpr uint16_t kFAxisBrk0 = 1u << 3;
constexpr uint16_t kFAxisBrk1 = 1u << 4;
constexpr uint16_t kFAxisBrk2 = 1u << 5;
constexpr uint16_t kFGpsBrk = 1u << 6;
constexpr uint16_t kFUtcBrk = 1u << 7;
constexpr uint16_t kFYawBrk = 1u << 8;
constexpr uint16_t kFHasGps = 1u << 9;
constexpr uint16_t kFHasUtc = 1u << 10;

constexpr uint16_t kBreakMask =
    kFAxisBrk0 | kFAxisBrk1 | kFAxisBrk2 | kFGpsBrk | kFUtcBrk | kFYawBrk;

inline bool is_discontinuity(bool has_delta, double delta,
                             bool has_step, double step) {
  if (!has_delta) return false;
  const double limit = std::max(1.0, (has_step ? step : 0.0) * 10.0);
  return delta < 0.0 || delta > limit;
}

inline double gps_seconds_since(int32_t week_a, uint64_t nanos_a,
                                int32_t week_b, uint64_t nanos_b) {
  const int64_t weeks =
      static_cast<int64_t>(week_a) - static_cast<int64_t>(week_b);
  const int64_t dnanos =
      static_cast<int64_t>(nanos_a) - static_cast<int64_t>(nanos_b);
  if (std::abs(weeks) < 10000LL) {
    return static_cast<double>(weeks * 604800000000000LL + dnanos) / 1e9;
  }
  return static_cast<double>(weeks) * 604800.0 +
         static_cast<double>(dnanos) / 1e9;
}

struct FileSeries {
  std::vector<int32_t> frames;
  std::vector<double> v0;
  std::vector<double> v1;
  std::vector<double> v2;
  std::vector<uint16_t> flags;
  std::vector<int32_t> gps_week;
  std::vector<uint64_t> gps_tow_nanos;
  std::vector<int64_t> utc_micros;

  bool has_prev = false;
  bool prev_has_gps = false;
  int32_t prev_gps_week = 0;
  uint64_t prev_gps_tow = 0;
  bool prev_has_utc = false;
  int64_t prev_utc_micros = 0;
  uint16_t prev_flags = 0;
  double prev_yaw = 0.0;
  bool has_gps_step = false;
  double gps_step = 0.0;
  bool has_utc_step = false;
  double utc_step = 0.0;

  void add(int32_t frame,
           bool hx, double x, bool hy, double y, bool hz, double z,
           bool has_gps, int32_t gw, uint64_t gnanos,
           bool has_utc, int64_t umicros,
           int32_t max_points, bool is_yaw) {
    const bool has_gd = has_prev && prev_has_gps && has_gps;
    const double gdelta =
        has_gd ? gps_seconds_since(gw, gnanos, prev_gps_week, prev_gps_tow)
               : 0.0;
    const bool has_ud = has_prev && prev_has_utc && has_utc;
    const double udelta =
        has_ud ? static_cast<double>(umicros - prev_utc_micros) / 1e6 : 0.0;

    const bool g_brk = is_discontinuity(has_gd, gdelta, has_gps_step, gps_step);
    const bool u_brk = is_discontinuity(has_ud, udelta, has_utc_step, utc_step);
    if (has_gd && gdelta > 0.0 && !g_brk) {
      has_gps_step = true;
      gps_step = gdelta;
    }
    if (has_ud && udelta > 0.0 && !u_brk) {
      has_utc_step = true;
      utc_step = udelta;
    }

    const bool y_brk = is_yaw && has_prev && (prev_flags & kFVal2) && hz &&
                       std::abs(z - prev_yaw) > 180.0;

    uint16_t fl = 0;
    if (hx) fl |= kFVal0;
    if (hy) fl |= kFVal1;
    if (hz) fl |= kFVal2;
    if (g_brk) fl |= kFGpsBrk;
    if (u_brk) fl |= kFUtcBrk;
    if (y_brk) fl |= kFYawBrk;
    if (has_gps) fl |= kFHasGps;
    if (has_utc) fl |= kFHasUtc;
    if (has_prev) {
      if (!(prev_flags & kFVal0) && hx) fl |= kFAxisBrk0;
      if (!(prev_flags & kFVal1) && hy) fl |= kFAxisBrk1;
      if (!(prev_flags & kFVal2) && hz) fl |= kFAxisBrk2;
    }

    frames.push_back(frame);
    v0.push_back(hx ? x : 0.0);
    v1.push_back(hy ? y : 0.0);
    v2.push_back(hz ? z : 0.0);
    flags.push_back(fl);
    gps_week.push_back(gw);
    gps_tow_nanos.push_back(gnanos);
    utc_micros.push_back(umicros);

    has_prev = true;
    prev_has_gps = has_gps;
    prev_gps_week = gw;
    prev_gps_tow = gnanos;
    prev_has_utc = has_utc;
    prev_utc_micros = umicros;
    prev_flags = fl;
    prev_yaw = hz ? z : 0.0;

    if (static_cast<int32_t>(frames.size()) > max_points * 2) {
      decimate_in_place(max_points);
    }
  }

  std::vector<int32_t> select_indices(int32_t limit) const {
    const int32_t len = static_cast<int32_t>(frames.size());
    std::vector<int32_t> selected;
    selected.reserve(static_cast<size_t>(std::min(len, limit + 16)));
    selected.push_back(0);
    selected.push_back(len - 1);
    if (limit < 13) {
      for (int32_t i = 1; i < limit - 1; ++i) {
        selected.push_back(static_cast<int32_t>(
            std::llround(static_cast<double>(i) * (len - 1) / (limit - 1))));
      }
    } else {
      const int32_t bucket_count = (limit - 2) / 11;
      const int32_t first_frame = frames[0];
      const double frame_span =
          static_cast<double>(frames[len - 1] - first_frame) + 1.0;
      int32_t first = 1;
      for (int32_t bucket = 0; bucket < bucket_count; ++bucket) {
        int32_t end = first;
        const double frame_end =
            static_cast<double>(first_frame) +
            static_cast<double>(bucket + 1) * frame_span /
                static_cast<double>(bucket_count);
        while (end < len - 1 && static_cast<double>(frames[end]) < frame_end) {
          ++end;
        }
        if (end == first) continue;
        selected.push_back(first);
        selected.push_back(end - 1);
        for (int axis = 0; axis < 3; ++axis) {
          const uint16_t valid_bit = static_cast<uint16_t>(1u << axis);
          const auto& vals = (axis == 0) ? v0 : (axis == 1 ? v1 : v2);
          int32_t min_idx = -1;
          int32_t max_idx = -1;
          int32_t null_idx = -1;
          for (int32_t idx = first; idx < end; ++idx) {
            if (!(flags[idx] & valid_bit)) {
              if (null_idx < 0) null_idx = idx;
            } else {
              const double val = vals[idx];
              if (min_idx < 0 || val < vals[min_idx]) min_idx = idx;
              if (max_idx < 0 || val > vals[max_idx]) max_idx = idx;
            }
          }
          if (min_idx >= 0) selected.push_back(min_idx);
          if (max_idx >= 0) selected.push_back(max_idx);
          if (null_idx >= 0) selected.push_back(null_idx);
        }
        first = end;
      }
    }
    std::sort(selected.begin(), selected.end());
    selected.erase(std::unique(selected.begin(), selected.end()), selected.end());
    return selected;
  }

  void decimate_in_place(int32_t limit) {
    const int32_t len = static_cast<int32_t>(frames.size());
    if (len <= limit) return;
    const std::vector<int32_t> ordered = select_indices(limit);
    int32_t cursor = 0;
    const size_t n = ordered.size();
    for (size_t out = 0; out < n; ++out) {
      const int32_t idx = ordered[out];
      uint16_t merged = 0;
      for (; cursor <= idx; ++cursor) {
        merged |= (flags[cursor] & kBreakMask);
      }
      frames[out] = frames[idx];
      v0[out] = v0[idx];
      v1[out] = v1[idx];
      v2[out] = v2[idx];
      flags[out] = static_cast<uint16_t>(flags[idx] | merged);
      gps_week[out] = gps_week[idx];
      gps_tow_nanos[out] = gps_tow_nanos[idx];
      utc_micros[out] = utc_micros[idx];
    }
    frames.resize(n);
    v0.resize(n);
    v1.resize(n);
    v2.resize(n);
    flags.resize(n);
    gps_week.resize(n);
    gps_tow_nanos.resize(n);
    utc_micros.resize(n);
  }

  RtkImuFileSeriesView build_view(int32_t limit, bool use_gps, bool use_utc,
                                  int32_t gps_origin_week,
                                  uint64_t gps_origin_nanos,
                                  int64_t utc_origin) const {
    RtkImuFileSeriesView view{};
    const int32_t len = static_cast<int32_t>(frames.size());
    if (len == 0) return view;
    const bool needs_dec = len > limit;
    std::vector<int32_t> ordered;
    if (needs_dec) ordered = select_indices(limit);
    const int32_t count =
        needs_dec ? static_cast<int32_t>(ordered.size()) : len;

    view.count = count;
    view.time = rtk::alloc_array<double>(static_cast<size_t>(count));
    view.v0 = rtk::alloc_array<double>(static_cast<size_t>(count));
    view.v1 = rtk::alloc_array<double>(static_cast<size_t>(count));
    view.v2 = rtk::alloc_array<double>(static_cast<size_t>(count));
    view.flags = rtk::alloc_array<uint16_t>(static_cast<size_t>(count));

    int32_t cursor = 0;
    for (int32_t out = 0; out < count; ++out) {
      const int32_t idx = needs_dec ? ordered[out] : out;
      uint16_t fl = flags[idx];
      if (needs_dec) {
        uint16_t merged = 0;
        for (; cursor <= idx; ++cursor) {
          merged |= (flags[cursor] & kBreakMask);
        }
        fl = static_cast<uint16_t>(fl | merged);
      }

      if (use_gps) {
        view.time[out] = gps_seconds_since(
            gps_week[idx], gps_tow_nanos[idx],
            gps_origin_week, gps_origin_nanos);
      } else if (use_utc) {
        view.time[out] =
            static_cast<double>(utc_micros[idx] - utc_origin) / 1e6;
      } else {
        view.time[out] = static_cast<double>(frames[idx]);
      }
      view.v0[out] = v0[idx];
      view.v1[out] = v1[idx];
      view.v2[out] = v2[idx];

      uint16_t out_fl = 0;
      if (fl & kFVal0) out_fl |= RTK_SERIES_VAL0;
      if (fl & kFVal1) out_fl |= RTK_SERIES_VAL1;
      if (fl & kFVal2) out_fl |= RTK_SERIES_VAL2;
      if (fl & kFAxisBrk0) out_fl |= RTK_SERIES_AXIS_BRK0;
      if (fl & kFAxisBrk1) out_fl |= RTK_SERIES_AXIS_BRK1;
      if ((fl & kFAxisBrk2) || (fl & kFYawBrk)) out_fl |= RTK_SERIES_AXIS_BRK2;
      const bool brk_bef = use_gps
                               ? (fl & kFGpsBrk) != 0
                               : (use_utc ? (fl & kFUtcBrk) != 0
                                          : (fl & (kFGpsBrk | kFUtcBrk)) != 0);
      if (brk_bef) out_fl |= RTK_SERIES_BREAK_BEF;
      view.flags[out] = out_fl;
    }
    return view;
  }
};

}  // namespace

struct RtkImuFileBuilder {
  explicit RtkImuFileBuilder(int32_t max_pts)
      : max_points(max_pts >= 2 ? max_pts : 12000) {}

  int32_t max_points;
  FileSeries series[5]; /* 0=acc, 1=gyro, 2=mag, 3=att, 4=vel */
  int32_t frame_count = 0;
  bool has_first_frame = false;
  int32_t first_frame = 0;
  int32_t last_frame = 0;
  bool has_gps_origin = false;
  int32_t gps_origin_week = 0;
  uint64_t gps_origin_nanos = 0;
  bool has_utc_origin = false;
  int64_t utc_origin = 0;
  bool all_gps = true;
  bool all_utc = true;
  double gps_start = 0.0;
  double gps_end = 0.0;
  double utc_start = 0.0;
  double utc_end = 0.0;

  void add(const RtkImuFrame& d) {
    const int32_t frame = frame_count++;
    const bool has_gps =
        (d.bits1 & RTK_IMU_BIT1_GPS_WEEK) &&
        (d.bits1 & RTK_IMU_BIT1_GPS_TOW_NANOS) &&
        d.gps_week >= 0 && d.gps_week <= 65535 &&
        d.gps_tow_nanos < rtk::kNanosPerWeek;

    const bool unsync_utc =
        (d.bits1 & RTK_IMU_BIT1_UTC_YEAR) && d.utc_year <= 2000;
    if (!has_gps && unsync_utc) return;

    const bool has_acc =
        (d.bits0 & (RTK_IMU_BIT0_AX | RTK_IMU_BIT0_AY | RTK_IMU_BIT0_AZ)) != 0;
    const bool has_gyro =
        (d.bits0 & (RTK_IMU_BIT0_WX | RTK_IMU_BIT0_WY | RTK_IMU_BIT0_WZ)) != 0;
    const bool has_mag =
        (d.bits0 & (RTK_IMU_BIT0_MX | RTK_IMU_BIT0_MY | RTK_IMU_BIT0_MZ)) != 0;
    const bool has_att =
        (d.bits0 &
         (RTK_IMU_BIT0_ROLL | RTK_IMU_BIT0_PITCH | RTK_IMU_BIT0_YAW)) != 0;
    const bool has_vel =
        (d.bits0 & (RTK_IMU_BIT0_VE | RTK_IMU_BIT0_VN | RTK_IMU_BIT0_VU)) != 0;
    if (!has_acc && !has_gyro && !has_mag && !has_att && !has_vel) return;

    int64_t umicros = 0;
    const bool has_utc = !unsync_utc && rtk::imu_utc_micros(d, umicros);

    if (!has_first_frame) {
      has_first_frame = true;
      first_frame = frame;
    }
    last_frame = frame;
    all_gps = all_gps && has_gps;
    all_utc = all_utc && has_utc;

    if (has_gps) {
      if (!has_gps_origin) {
        has_gps_origin = true;
        gps_origin_week = d.gps_week;
        gps_origin_nanos = d.gps_tow_nanos;
      }
      const double elapsed = gps_seconds_since(
          d.gps_week, d.gps_tow_nanos, gps_origin_week, gps_origin_nanos);
      if (elapsed < gps_start) gps_start = elapsed;
      if (elapsed > gps_end) gps_end = elapsed;
    }
    if (has_utc) {
      if (!has_utc_origin) {
        has_utc_origin = true;
        utc_origin = umicros;
      }
      const double elapsed = static_cast<double>(umicros - utc_origin) / 1e6;
      if (elapsed < utc_start) utc_start = elapsed;
      if (elapsed > utc_end) utc_end = elapsed;
    }

    const bool has_status =
        (d.bits1 & (RTK_IMU_BIT1_STARTUP_STAGE | RTK_IMU_BIT1_FUSION_STATE)) !=
        0;
    const bool horiz = !has_status || rtk::imu_horizontal_ready(d);
    const bool head = !has_status || rtk::imu_heading_ready(d);

    auto fopt = [](bool present, double v) {
      return present && std::isfinite(v);
    };

    if (has_acc) {
      series[0].add(frame,
                    fopt((d.bits0 & RTK_IMU_BIT0_AX) != 0, d.ax), d.ax,
                    fopt((d.bits0 & RTK_IMU_BIT0_AY) != 0, d.ay), d.ay,
                    fopt((d.bits0 & RTK_IMU_BIT0_AZ) != 0, d.az), d.az,
                    has_gps, d.gps_week, d.gps_tow_nanos,
                    has_utc, umicros, max_points, false);
    }
    if (has_gyro) {
      series[1].add(frame,
                    fopt((d.bits0 & RTK_IMU_BIT0_WX) != 0, d.wx), d.wx,
                    fopt((d.bits0 & RTK_IMU_BIT0_WY) != 0, d.wy), d.wy,
                    fopt((d.bits0 & RTK_IMU_BIT0_WZ) != 0, d.wz), d.wz,
                    has_gps, d.gps_week, d.gps_tow_nanos,
                    has_utc, umicros, max_points, false);
    }
    if (has_mag) {
      series[2].add(frame,
                    fopt((d.bits0 & RTK_IMU_BIT0_MX) != 0, d.mx), d.mx,
                    fopt((d.bits0 & RTK_IMU_BIT0_MY) != 0, d.my), d.my,
                    fopt((d.bits0 & RTK_IMU_BIT0_MZ) != 0, d.mz), d.mz,
                    has_gps, d.gps_week, d.gps_tow_nanos,
                    has_utc, umicros, max_points, false);
    }
    if (has_att) {
      const bool fr = horiz && fopt((d.bits0 & RTK_IMU_BIT0_ROLL) != 0, d.roll);
      const bool fp =
          horiz && fopt((d.bits0 & RTK_IMU_BIT0_PITCH) != 0, d.pitch);
      const bool fy = head && fopt((d.bits0 & RTK_IMU_BIT0_YAW) != 0, d.yaw);
      const double wy = fy ? rtk::wrap_heading_180(d.yaw) : 0.0;
      series[3].add(frame, fr, d.roll, fp, d.pitch, fy, wy,
                    has_gps, d.gps_week, d.gps_tow_nanos,
                    has_utc, umicros, max_points, true);
    }
    if (has_vel) {
      series[4].add(frame,
                    head && fopt((d.bits0 & RTK_IMU_BIT0_VE) != 0, d.ve), d.ve,
                    head && fopt((d.bits0 & RTK_IMU_BIT0_VN) != 0, d.vn), d.vn,
                    head && fopt((d.bits0 & RTK_IMU_BIT0_VU) != 0, d.vu), d.vu,
                    has_gps, d.gps_week, d.gps_tow_nanos,
                    has_utc, umicros, max_points, false);
    }
  }

  RtkImuFileResult* build() const {
    const bool use_gps = has_first_frame && all_gps && has_gps_origin;
    const bool use_utc = !use_gps && has_first_frame && all_utc && has_utc_origin;
    auto* res = static_cast<RtkImuFileResult*>(
        rtk_alloc(sizeof(RtkImuFileResult)));
    std::memset(res, 0, sizeof(RtkImuFileResult));
    res->frame_count = frame_count;
    res->time_basis_code = use_gps ? 1 : (use_utc ? 2 : 0);
    res->start = use_gps ? gps_start
                         : (use_utc ? utc_start
                                    : static_cast<double>(first_frame));
    res->end = use_gps ? gps_end
                       : (use_utc ? utc_end : static_cast<double>(last_frame));
    for (int i = 0; i < 5; ++i) {
      res->series[i] = series[i].build_view(
          max_points, use_gps, use_utc,
          gps_origin_week, gps_origin_nanos, utc_origin);
    }
    return res;
  }
};

namespace rtk {

RtkImuFileBuilder* internal_imu_file_builder_create(int32_t max_points) {
  return new RtkImuFileBuilder(max_points);
}

void internal_imu_file_builder_add(RtkImuFileBuilder* b, const RtkImuFrame& f) {
  b->add(f);
}

RtkImuFileResult* internal_imu_file_builder_build(RtkImuFileBuilder* b) {
  return b->build();
}

void internal_imu_file_builder_destroy(RtkImuFileBuilder* b) {
  delete b;
}

}  // namespace rtk

namespace {

int32_t load_imu_file_impl(
    const char* path_utf8,
    int32_t max_points,
    RtkImuFileResult** out_result,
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
    err_msg = std::string("Cannot open IMU file: ") + path_utf8;
    return RTK_ERR_IO;
  }

  std::vector<uint8_t> in_buf(256 * 1024);
  rtk::ImuParserCore parser;
  RtkImuFileBuilder builder(max_points);
  int64_t processed = 0;

  while (true) {
    if (cancel_atomic && cancel_atomic->load(std::memory_order_relaxed)) {
      std::fclose(fin);
      return RTK_ERR_CANCELLED;
    }
    const size_t nread = std::fread(in_buf.data(), 1, in_buf.size(), fin);
    if (nread == 0) {
      if (std::ferror(fin)) {
        std::fclose(fin);
        err_msg = "Failed reading IMU file";
        return RTK_ERR_IO;
      }
      break;
    }
    parser.feed_fn(in_buf.data(), nread, [&](const RtkImuFrame& f) {
      builder.add(f);
    });
    processed += static_cast<int64_t>(nread);
    if (processed_atomic) {
      processed_atomic->store(processed, std::memory_order_relaxed);
    }
  }
  std::fclose(fin);
  *out_result = builder.build();
  return RTK_OK;
}

}  // namespace

struct RtkImuFileJob {
  std::atomic<int32_t> state{RTK_JOB_RUNNING};
  std::atomic<int64_t> processed_bytes{0};
  std::atomic<int64_t> total_bytes{0};
  std::atomic<bool> cancel_requested{false};
  std::mutex mutex;
  std::string err_msg;
  RtkImuFileResult* result = nullptr;
  std::thread worker;
};

extern "C" {

RTK_API RtkImuFileBuilder* rtk_imu_file_builder_create(int32_t max_points) {
  try {
    return new RtkImuFileBuilder(max_points);
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_imu_file_builder_destroy(RtkImuFileBuilder* builder) {
  delete builder;
}

RTK_API void rtk_imu_file_builder_add_frame(
    RtkImuFileBuilder* builder, const RtkImuFrame* frame) {
  if (!builder || !frame) return;
  try {
    builder->add(*frame);
  } catch (...) {
  }
}

RTK_API RtkImuFileResult* rtk_imu_file_builder_build(
    RtkImuFileBuilder* builder) {
  if (!builder) return nullptr;
  try {
    return builder->build();
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_imu_file_result_free(RtkImuFileResult* result) {
  if (!result) return;
  for (int i = 0; i < 5; ++i) {
    rtk_free(result->series[i].time);
    rtk_free(result->series[i].v0);
    rtk_free(result->series[i].v1);
    rtk_free(result->series[i].v2);
    rtk_free(result->series[i].flags);
  }
  rtk_free(result);
}

RTK_API int32_t rtk_imu_file_load_sync(
    const char* path_utf8,
    int32_t max_points,
    RtkImuFileResult** out_result,
    char* err_buf,
    size_t err_cap) {
  try {
    std::string err;
    const int32_t rc = load_imu_file_impl(
        path_utf8, max_points, out_result, nullptr, nullptr, nullptr, err);
    if (rc != RTK_OK) rtk::write_err(err_buf, err_cap, err);
    return rc;
  } catch (const std::exception& e) {
    rtk::write_err(err_buf, err_cap, e.what());
    return RTK_ERR_INTERNAL;
  } catch (...) {
    rtk::write_err(err_buf, err_cap, "Unknown IMU file load error");
    return RTK_ERR_INTERNAL;
  }
}

RTK_API RtkImuFileJob* rtk_imu_file_job_start(
    const char* path_utf8, int32_t max_points) {
  if (!path_utf8) return nullptr;
  try {
    auto* job = new RtkImuFileJob();
    std::string path(path_utf8);
    job->worker = std::thread([job, path = std::move(path), max_points]() {
      std::string err;
      RtkImuFileResult* res = nullptr;
      try {
        const int32_t rc = load_imu_file_impl(
            path.c_str(), max_points, &res,
            &job->processed_bytes, &job->total_bytes,
            &job->cancel_requested, err);
        if (rc == RTK_OK) {
          {
            std::lock_guard<std::mutex> lock(job->mutex);
            job->result = res;
          }
          job->state.store(RTK_JOB_DONE, std::memory_order_release);
        } else if (rc == RTK_ERR_CANCELLED) {
          rtk_imu_file_result_free(res);
          job->state.store(RTK_JOB_CANCELLED, std::memory_order_release);
        } else {
          rtk_imu_file_result_free(res);
          {
            std::lock_guard<std::mutex> lock(job->mutex);
            job->err_msg = std::move(err);
          }
          job->state.store(RTK_JOB_ERROR, std::memory_order_release);
        }
      } catch (const std::exception& e) {
        rtk_imu_file_result_free(res);
        {
          std::lock_guard<std::mutex> lock(job->mutex);
          job->err_msg = e.what();
        }
        job->state.store(RTK_JOB_ERROR, std::memory_order_release);
      } catch (...) {
        rtk_imu_file_result_free(res);
        {
          std::lock_guard<std::mutex> lock(job->mutex);
          job->err_msg = "Unknown IMU file load error";
        }
        job->state.store(RTK_JOB_ERROR, std::memory_order_release);
      }
    });
    return job;
  } catch (...) {
    return nullptr;
  }
}

RTK_API int32_t rtk_imu_file_job_poll(
    RtkImuFileJob* job,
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

RTK_API RtkImuFileResult* rtk_imu_file_job_take_result(RtkImuFileJob* job) {
  if (!job) return nullptr;
  std::lock_guard<std::mutex> lock(job->mutex);
  RtkImuFileResult* res = job->result;
  job->result = nullptr;
  return res;
}

RTK_API void rtk_imu_file_job_cancel(RtkImuFileJob* job) {
  if (!job) return;
  job->cancel_requested.store(true, std::memory_order_relaxed);
}

RTK_API void rtk_imu_file_job_destroy(RtkImuFileJob* job) {
  if (!job) return;
  job->cancel_requested.store(true, std::memory_order_relaxed);
  if (job->worker.joinable()) job->worker.join();
  if (job->result) rtk_imu_file_result_free(job->result);
  delete job;
}

}  // extern "C"
