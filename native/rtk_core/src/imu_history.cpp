#include "rtk_internal.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <vector>

namespace {

// Contiguous ring buffer eliminating MSVC std::deque's per-2-element heap allocations.
struct HistorySeries {
  std::vector<int64_t> time_us;
  std::vector<double> x;
  std::vector<double> y;
  std::vector<double> z;
  size_t head = 0;
  size_t count = 0;
  size_t cap = 0;
  bool has_arrival = false;
  int64_t last_arrival_us = 0;

  std::vector<int64_t> q_time;
  std::vector<double> q_x;
  std::vector<double> q_y;
  std::vector<double> q_z;

  void clear() {
    head = 0;
    count = 0;
    has_arrival = false;
    last_arrival_us = 0;
  }

  void ensure_grow(int32_t max_points) {
    if (count < cap) return;
    const size_t max_cap = max_points > 0 ? static_cast<size_t>(max_points) : 12000u;
    const size_t next_cap = std::min<size_t>(
        max_cap, cap == 0 ? std::min<size_t>(max_cap, 256u) : cap * 2u);
    if (next_cap <= cap) return;
    std::vector<int64_t> nt(next_cap);
    std::vector<double> nx(next_cap), ny(next_cap), nz(next_cap);
    if (count > 0) {
      const size_t first = std::min(count, cap - head);
      const size_t second = count - first;
      std::memcpy(nt.data(), time_us.data() + head, first * sizeof(int64_t));
      std::memcpy(nx.data(), x.data() + head, first * sizeof(double));
      std::memcpy(ny.data(), y.data() + head, first * sizeof(double));
      std::memcpy(nz.data(), z.data() + head, first * sizeof(double));
      if (second > 0) {
        std::memcpy(nt.data() + first, time_us.data(), second * sizeof(int64_t));
        std::memcpy(nx.data() + first, x.data(), second * sizeof(double));
        std::memcpy(ny.data() + first, y.data(), second * sizeof(double));
        std::memcpy(nz.data() + first, z.data(), second * sizeof(double));
      }
    }
    time_us.swap(nt);
    x.swap(nx);
    y.swap(ny);
    z.swap(nz);
    head = 0;
    cap = next_cap;
  }

  inline int64_t time_at(size_t logical_idx) const noexcept {
    const size_t idx = head + logical_idx;
    return time_us[idx >= cap ? idx - cap : idx];
  }

  void push(int64_t t, double vx, double vy, double vz, int64_t now_us, int32_t max_points) {
    if (count > 0 && t < time_at(count - 1)) return;
    const size_t max_cap = max_points > 0 ? static_cast<size_t>(max_points) : 12000u;
    if (count >= max_cap && cap > 0) {
      time_us[head] = t;
      x[head] = vx;
      y[head] = vy;
      z[head] = vz;
      head = (head + 1 == cap) ? 0 : (head + 1);
    } else {
      ensure_grow(max_points);
      size_t tail = head + count;
      if (tail >= cap) tail -= cap;
      time_us[tail] = t;
      x[tail] = vx;
      y[tail] = vy;
      z[tail] = vz;
      ++count;
    }
    has_arrival = true;
    last_arrival_us = now_us;
  }

  void prune(int32_t max_points, int64_t cutoff) {
    const size_t max_cap = max_points > 0 ? static_cast<size_t>(max_points) : 12000u;
    while (count > max_cap) {
      head = (head + 1 == cap) ? 0 : (head + 1);
      --count;
    }
    while (count > 0 && time_us[head] < cutoff) {
      head = (head + 1 == cap) ? 0 : (head + 1);
      --count;
    }
  }

  size_t lower_bound_time(int64_t cutoff) const noexcept {
    size_t lo = 0;
    size_t hi = count;
    while (lo < hi) {
      const size_t mid = lo + ((hi - lo) >> 1);
      if (time_at(mid) < cutoff) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }
};

}  // namespace

struct RtkImuHistory {
  int32_t max_points = 12000;
  int32_t retention_seconds = 30;
  HistorySeries series[3];
  int32_t count = 0;
  bool has_latest = false;
  int64_t latest_time_us = 0;
  int32_t time_basis_code = 0; /* 0=arrival, 1=GPS, 2=UTC */
  bool has_last_arrival = false;
  int64_t last_arrival_epoch_us = 0;

  void clear() {
    for (auto& s : series) s.clear();
    count = 0;
    has_latest = false;
    latest_time_us = 0;
    has_last_arrival = false;
    last_arrival_epoch_us = 0;
  }

  inline void commit_sample(
      uint32_t bits0,
      int64_t time,
      int32_t basis,
      double ax, double ay, double az,
      double wx, double wy, double wz,
      double mx, double my, double mz,
      int64_t now_epoch_us) {
    const bool has_acc =
        ((bits0 & (RTK_IMU_BIT0_AX | RTK_IMU_BIT0_AY | RTK_IMU_BIT0_AZ)) ==
         (RTK_IMU_BIT0_AX | RTK_IMU_BIT0_AY | RTK_IMU_BIT0_AZ)) &&
        std::isfinite(ax) && std::isfinite(ay) && std::isfinite(az);
    const bool has_gyro =
        ((bits0 & (RTK_IMU_BIT0_WX | RTK_IMU_BIT0_WY | RTK_IMU_BIT0_WZ)) ==
         (RTK_IMU_BIT0_WX | RTK_IMU_BIT0_WY | RTK_IMU_BIT0_WZ)) &&
        std::isfinite(wx) && std::isfinite(wy) && std::isfinite(wz);
    const bool has_mag =
        ((bits0 & (RTK_IMU_BIT0_MX | RTK_IMU_BIT0_MY | RTK_IMU_BIT0_MZ)) ==
         (RTK_IMU_BIT0_MX | RTK_IMU_BIT0_MY | RTK_IMU_BIT0_MZ)) &&
        std::isfinite(mx) && std::isfinite(my) && std::isfinite(mz);
    if (!has_acc && !has_gyro && !has_mag) return;

    if (has_latest &&
        (basis != time_basis_code ||
         time < latest_time_us - rtk::kMicrosPerSecond)) {
      clear();
    }
    time_basis_code = basis;
    if (!has_latest || time > latest_time_us) {
      latest_time_us = time;
      has_latest = true;
    }
    count++;
    has_last_arrival = true;
    last_arrival_epoch_us = now_epoch_us;

    if (has_acc) series[0].push(time, ax, ay, az, now_epoch_us, max_points);
    if (has_gyro) series[1].push(time, wx, wy, wz, now_epoch_us, max_points);
    if (has_mag) series[2].push(time, mx, my, mz, now_epoch_us, max_points);

    const int64_t cutoff =
        latest_time_us -
        static_cast<int64_t>(retention_seconds) * rtk::kMicrosPerSecond;
    for (auto& s : series) {
      s.prune(max_points, cutoff);
    }
  }
};

extern "C" {

RTK_API RtkImuHistory* rtk_imu_history_create(
    int32_t max_points, int32_t retention_seconds) {
  try {
    auto* h = new RtkImuHistory();
    h->max_points = max_points > 0 ? max_points : 12000;
    h->retention_seconds = retention_seconds > 0 ? retention_seconds : 30;
    return h;
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_imu_history_destroy(RtkImuHistory* hist) {
  delete hist;
}

RTK_API void rtk_imu_history_clear(RtkImuHistory* hist) {
  if (!hist) return;
  hist->clear();
}

RTK_API void rtk_imu_history_add_sample(
    RtkImuHistory* hist,
    uint32_t bits0,
    uint32_t bits1,
    double ax, double ay, double az,
    double wx, double wy, double wz,
    double mx, double my, double mz,
    int32_t gps_week,
    uint64_t gps_tow_nanos,
    int64_t arrival_us,
    int64_t now_epoch_us) {
  if (!hist) return;
  const bool has_gps =
      (bits1 & RTK_IMU_BIT1_GPS_WEEK) &&
      (bits1 & RTK_IMU_BIT1_GPS_TOW_NANOS) &&
      gps_week >= 0 && gps_week <= 65535 &&
      gps_tow_nanos < rtk::kNanosPerWeek;
  int64_t time = arrival_us;
  int32_t basis = 0;
  if (has_gps) {
    time = static_cast<int64_t>(gps_week) * 604800000000LL +
           static_cast<int64_t>(gps_tow_nanos / 1000ULL);
    basis = 1;
  }
  hist->commit_sample(bits0, time, basis, ax, ay, az, wx, wy, wz, mx, my, mz, now_epoch_us);
}

RTK_API void rtk_imu_history_add_frame(
    RtkImuHistory* hist,
    const RtkImuFrame* f,
    int64_t arrival_us,
    int64_t now_epoch_us) {
  if (!hist || !f) return;
  const bool has_gps =
      (f->bits1 & RTK_IMU_BIT1_GPS_WEEK) &&
      (f->bits1 & RTK_IMU_BIT1_GPS_TOW_NANOS) &&
      f->gps_week >= 0 && f->gps_week <= 65535 &&
      f->gps_tow_nanos < rtk::kNanosPerWeek;

  if (!has_gps && (f->bits1 & RTK_IMU_BIT1_UTC_YEAR) && f->utc_year <= 2000) {
    return;
  }

  int64_t time = arrival_us;
  int32_t basis = 0;
  if (has_gps) {
    time = static_cast<int64_t>(f->gps_week) * 604800000000LL +
           static_cast<int64_t>(f->gps_tow_nanos / 1000ULL);
    basis = 1;
  } else {
    constexpr uint32_t kUtcNeed =
        RTK_IMU_BIT1_UTC_YEAR | RTK_IMU_BIT1_UTC_MONTH | RTK_IMU_BIT1_UTC_DAY |
        RTK_IMU_BIT1_UTC_HOUR | RTK_IMU_BIT1_UTC_MIN | RTK_IMU_BIT1_UTC_SEC;
    if ((f->bits1 & kUtcNeed) == kUtcNeed) {
      int64_t sub = rtk::imu_utc_subsecond_usec(*f);
      if (sub < 0) sub = 0;
      time = rtk::utc_to_micros(
          f->utc_year, f->utc_month, f->utc_day,
          f->utc_hour, f->utc_min, f->utc_sec, sub);
      basis = 2;
    }
  }

  hist->commit_sample(
      f->bits0, time, basis,
      f->ax, f->ay, f->az,
      f->wx, f->wy, f->wz,
      f->mx, f->my, f->mz,
      now_epoch_us);
}

RTK_API int32_t rtk_imu_history_query_window(
    RtkImuHistory* hist,
    int32_t kind,
    int32_t seconds,
    const int64_t** out_time_us,
    const double** out_x,
    const double** out_y,
    const double** out_z,
    int32_t* out_count) {
  if (!hist || kind < 0 || kind > 2 || !out_time_us || !out_x || !out_y ||
      !out_z || !out_count) {
    return RTK_ERR_INVALID_ARG;
  }
  auto& s = hist->series[kind];
  s.q_time.clear();
  s.q_x.clear();
  s.q_y.clear();
  s.q_z.clear();
  if (hist->has_latest && s.count > 0) {
    const int64_t cutoff =
        hist->latest_time_us -
        static_cast<int64_t>(seconds) * rtk::kMicrosPerSecond;
    if (s.time_at(s.count - 1) >= cutoff) {
      const size_t start = s.lower_bound_time(cutoff);
      const size_t n = s.count - start;
      if (n > 0) {
        s.q_time.resize(n);
        s.q_x.resize(n);
        s.q_y.resize(n);
        s.q_z.resize(n);
        size_t phys = s.head + start;
        if (phys >= s.cap) phys -= s.cap;
        const size_t first = std::min(n, s.cap - phys);
        const size_t second = n - first;
        std::memcpy(s.q_time.data(), s.time_us.data() + phys, first * sizeof(int64_t));
        std::memcpy(s.q_x.data(), s.x.data() + phys, first * sizeof(double));
        std::memcpy(s.q_y.data(), s.y.data() + phys, first * sizeof(double));
        std::memcpy(s.q_z.data(), s.z.data() + phys, first * sizeof(double));
        if (second > 0) {
          std::memcpy(s.q_time.data() + first, s.time_us.data(), second * sizeof(int64_t));
          std::memcpy(s.q_x.data() + first, s.x.data(), second * sizeof(double));
          std::memcpy(s.q_y.data() + first, s.y.data(), second * sizeof(double));
          std::memcpy(s.q_z.data() + first, s.z.data(), second * sizeof(double));
        }
      }
    }
  }
  *out_count = static_cast<int32_t>(s.q_time.size());
  *out_time_us = s.q_time.empty() ? nullptr : s.q_time.data();
  *out_x = s.q_x.empty() ? nullptr : s.q_x.data();
  *out_y = s.q_y.empty() ? nullptr : s.q_y.data();
  *out_z = s.q_z.empty() ? nullptr : s.q_z.data();
  return RTK_OK;
}

RTK_API double rtk_imu_history_rate(
    RtkImuHistory* hist, int32_t kind, int64_t now_epoch_us) {
  if (!hist || kind < 0 || kind > 2) return 0.0;
  const auto& s = hist->series[kind];
  if (!s.has_arrival || (now_epoch_us - s.last_arrival_us) > 2000000LL ||
      s.count < 2) {
    return 0.0;
  }
  const int64_t last_time = s.time_at(s.count - 1);
  const int64_t cutoff = last_time - 2000000LL;
  const size_t start = s.lower_bound_time(cutoff);
  const size_t recent_count = s.count - start;
  if (recent_count < 2) return 0.0;
  const int64_t first_time = s.time_at(start);
  if (last_time <= first_time) return 0.0;
  return static_cast<double>(recent_count - 1) * 1000000.0 /
         static_cast<double>(last_time - first_time);
}

RTK_API void rtk_imu_history_meta(
    RtkImuHistory* hist, RtkImuHistoryMeta* out_meta) {
  if (!hist || !out_meta) return;
  out_meta->count = hist->count;
  out_meta->has_latest_time = hist->has_latest ? 1 : 0;
  out_meta->latest_time_us = hist->latest_time_us;
  out_meta->time_basis_code = hist->time_basis_code;
  out_meta->has_last_arrival = hist->has_last_arrival ? 1 : 0;
  out_meta->last_arrival_epoch_us = hist->last_arrival_epoch_us;
}

}  // extern "C"
