#include "rtk_internal.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <limits>
#include <vector>

namespace {

inline constexpr double kEpsg3857MaxLat = 85.05112877980659;
inline constexpr double kDegToRad = rtk::kPi / 180.0;
inline constexpr double kInvTwoPi = 0.5 / rtk::kPi;

inline void project_epsg3857(double lat, double lon, double scale, double& out_x, double& out_y) {
  const double clat = std::clamp(lat, -kEpsg3857MaxLat, kEpsg3857MaxLat);
  const double sin_lat = std::sin(clat * kDegToRad);
  out_x = scale * (lon / 360.0 + 0.5);
  out_y = scale * (0.5 - 0.5 * std::log((1.0 + sin_lat) / (1.0 - sin_lat)) * kInvTwoPi);
}

struct TraceBucket {
  double first_x = 0.0, first_y = 0.0;
  double last_x = 0.0, last_y = 0.0;
  double min_x = 0.0, min_y = 0.0;
  double max_x = 0.0, max_y = 0.0;
  bool used = false;
  bool connected_from_prev = false;
  bool discontinuous = false;

  void init(double x, double y, bool connected) {
    first_x = last_x = min_x = max_x = x;
    first_y = last_y = min_y = max_y = y;
    used = true;
    connected_from_prev = connected;
    discontinuous = false;
  }

  void add(double x, double y, bool connected) {
    if (!connected) discontinuous = true;
    last_x = x;
    last_y = y;
    if (y < min_y) {
      min_x = x;
      min_y = y;
    }
    if (y > max_y) {
      max_x = x;
      max_y = y;
    }
  }

  int emit_samples(double ox[4], double oy[4]) const {
    int n = 0;
    ox[n] = first_x;
    oy[n] = first_y;
    ++n;

    double ax, ay, bx, by;
    if (min_x <= max_x) {
      ax = min_x; ay = min_y;
      bx = max_x; by = max_y;
    } else {
      ax = max_x; ay = max_y;
      bx = min_x; by = min_y;
    }

    auto add_unique = [&](double px, double py) {
      for (int i = 0; i < n; ++i) {
        if (ox[i] == px && oy[i] == py) return;
      }
      ox[n] = px;
      oy[n] = py;
      ++n;
    };

    add_unique(ax, ay);
    add_unique(bx, by);
    add_unique(last_x, last_y);

    if (n > 2) {
      for (int i = 1; i < n; ++i) {
        const double kx = ox[i];
        const double ky = oy[i];
        int j = i - 1;
        while (j >= 0 && ox[j] > kx) {
          ox[j + 1] = ox[j];
          oy[j + 1] = oy[j];
          --j;
        }
        ox[j + 1] = kx;
        oy[j + 1] = ky;
      }
    }
    return n;
  }
};

}  // namespace

struct RtkAccuracyChartSeries {
  int32_t count = 0;
  int32_t axis_count = 3;
  std::vector<int64_t> utc_us;
  std::vector<double> cols[4];
  bool has_value = false;
  double min_val = 0.0;
  double max_val = 0.0;

  std::vector<float> out_x[4];
  std::vector<float> out_y[4];
  std::vector<uint8_t> out_move[4];
};

struct RtkImuFileTraceSource {
  int32_t count = 0;
  std::vector<double> times;
  std::vector<double> v[3];
  std::vector<uint8_t> break_flags;

  std::vector<TraceBucket> buckets;
  std::vector<int32_t> seg_offsets;
  std::vector<int32_t> seg_lengths;
  std::vector<double> out_x;
  std::vector<double> out_y;
};

namespace {

thread_local std::vector<float> g_live_x[3];
thread_local std::vector<float> g_live_y[3];
thread_local std::vector<uint8_t> g_live_conn[3];

}  // namespace

namespace rtk {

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
    RtkLiveImuChartResult* out) {
  std::memset(out, 0, sizeof(*out));
  for (int a = 0; a < 3; ++a) {
    g_live_x[a].clear();
    g_live_y[a].clear();
    g_live_conn[a].clear();
  }
  out->sample_count = count;
  out->has_samples = count > 0 ? 1 : 0;

  double low = std::numeric_limits<double>::infinity();
  double high = -std::numeric_limits<double>::infinity();
  if (count > 0 && t_ptr && x_ptr && y_ptr && z_ptr) {
    out->last_x = x_ptr[count - 1];
    out->last_y = y_ptr[count - 1];
    out->last_z = z_ptr[count - 1];
    for (int32_t i = 0; i < count; ++i) {
      const double vx = x_ptr[i], vy = y_ptr[i], vz = z_ptr[i];
      if (vx < low) low = vx;
      if (vx > high) high = vx;
      if (vy < low) low = vy;
      if (vy > high) high = vy;
      if (vz < low) low = vz;
      if (vz > high) high = vz;
    }
  } else {
    low = -1.0;
    high = 1.0;
  }
  const double pad = std::max((high - low) * 0.12, std::max(std::fabs(high) * 0.01, 0.01));
  low -= pad;
  high += pad;
  out->y_low = low;
  out->y_high = high;

  if (count <= 0 || !has_latest || plot_width <= 0.0 || plot_height <= 0.0 || seconds <= 0) {
    return RTK_OK;
  }

  const double rect_right = plot_left + plot_width;
  const double rect_bottom = plot_top + plot_height;
  const double inv_span = 1.0 / (static_cast<double>(seconds) * 1000000.0);
  const double inv_range = 1.0 / (high - low);
  const bool decimate = static_cast<double>(count) > plot_width * 2.0;

  const double* axes[3] = {x_ptr, y_ptr, z_ptr};
  for (int a = 0; a < 3; ++a) {
    const double* vals = axes[a];
    auto& ox = g_live_x[a];
    auto& oy = g_live_y[a];
    auto& oc = g_live_conn[a];
    if (!decimate) {
      ox.reserve(static_cast<size_t>(count));
      oy.reserve(static_cast<size_t>(count));
      oc.reserve(static_cast<size_t>(count));
      bool has_prev = false;
      int64_t prev_t = 0;
      for (int32_t i = 0; i < count; ++i) {
        const int64_t t = t_ptr[i];
        const float px = static_cast<float>(rect_right - static_cast<double>(end_us - t) * inv_span * plot_width);
        const float py = static_cast<float>(rect_bottom - (vals[i] - low) * inv_range * plot_height);
        const uint8_t conn = (has_prev && (t - prev_t) <= 500000LL) ? 1 : 0;
        ox.push_back(px);
        oy.push_back(py);
        oc.push_back(conn);
        has_prev = true;
        prev_t = t;
      }
    } else {
      bool has_prev = false;
      bool has_bucket = false;
      int64_t prev_t = 0;
      int64_t bucket = 0;
      float b_px = 0.0f, b_first = 0.0f, b_min = 0.0f, b_max = 0.0f, b_last = 0.0f;
      bool b_conn = false;

      auto flush = [&]() {
        if (!has_bucket) return;
        ox.push_back(b_px);
        oy.push_back(b_first);
        oc.push_back((b_conn && !ox.empty() && ox.size() > 0) ? 1 : 0);
        if (b_min != b_first) {
          ox.push_back(b_px);
          oy.push_back(b_min);
          oc.push_back(1);
        }
        if (b_max != b_min && b_max != b_first) {
          ox.push_back(b_px);
          oy.push_back(b_max);
          oc.push_back(1);
        }
        if (b_last != b_max && b_last != b_min) {
          ox.push_back(b_px);
          oy.push_back(b_last);
          oc.push_back(1);
        }
      };

      for (int32_t i = 0; i < count; ++i) {
        const int64_t t = t_ptr[i];
        const double px = rect_right - static_cast<double>(end_us - t) * inv_span * plot_width;
        const float py = static_cast<float>(rect_bottom - (vals[i] - low) * inv_range * plot_height);
        const int64_t nb = static_cast<int64_t>(std::floor(px - plot_left));
        const bool gap = !has_prev || (t - prev_t) > 500000LL;
        if (!has_bucket || nb != bucket || gap) {
          flush();
          has_bucket = true;
          bucket = nb;
          b_px = static_cast<float>(plot_left + static_cast<double>(nb));
          b_first = b_min = b_max = b_last = py;
          b_conn = !gap && !ox.empty();
        } else {
          b_last = py;
          if (py < b_min) b_min = py;
          if (py > b_max) b_max = py;
        }
        has_prev = true;
        prev_t = t;
      }
      flush();
    }
    // Fix first point connected flag strictly to 0.
    if (!oc.empty()) oc[0] = 0;
    out->xs[a] = ox.empty() ? nullptr : ox.data();
    out->ys[a] = oy.empty() ? nullptr : oy.data();
    out->connected[a] = oc.empty() ? nullptr : oc.data();
    out->counts[a] = static_cast<int32_t>(ox.size());
  }
  return RTK_OK;
}

}  // namespace rtk

extern "C" {

RTK_API RtkAccuracyChartSeries* rtk_accuracy_chart_series_create(
    int32_t count,
    const int64_t* utc_us,
    const double* c0,
    const double* c1,
    const double* c2,
    const double* c3_or_null) {
  try {
    auto* s = new RtkAccuracyChartSeries();
    s->count = count > 0 ? count : 0;
    s->axis_count = c3_or_null ? 4 : 3;
    if (s->count > 0 && utc_us && c0 && c1 && c2) {
      s->utc_us.assign(utc_us, utc_us + s->count);
      s->cols[0].assign(c0, c0 + s->count);
      s->cols[1].assign(c1, c1 + s->count);
      s->cols[2].assign(c2, c2 + s->count);
      if (c3_or_null) s->cols[3].assign(c3_or_null, c3_or_null + s->count);

      double min_v = 0.0;
      double max_v = 0.0;
      bool has_v = false;
      for (int a = 0; a < s->axis_count; ++a) {
        const auto& col = s->cols[a];
        for (double v : col) {
          if (!std::isfinite(v)) continue;
          has_v = true;
          if (v < min_v) min_v = v;
          if (v > max_v) max_v = v;
        }
      }
      s->has_value = has_v;
      s->min_val = min_v;
      s->max_val = max_v;
    }
    return s;
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_accuracy_chart_series_destroy(RtkAccuracyChartSeries* series) {
  delete series;
}

RTK_API int32_t rtk_accuracy_chart_series_bounds(
    const RtkAccuracyChartSeries* series,
    int32_t* out_has_value,
    double* out_min,
    double* out_max) {
  if (!series) return RTK_ERR_INVALID_ARG;
  if (out_has_value) *out_has_value = series->has_value ? 1 : 0;
  if (out_min) *out_min = series->min_val;
  if (out_max) *out_max = series->max_val;
  return RTK_OK;
}

RTK_API int32_t rtk_accuracy_chart_series_decimate(
    RtkAccuracyChartSeries* series,
    double plot_left,
    double plot_top,
    double plot_width,
    double plot_height,
    double y_min,
    double y_max,
    RtkChartPolylineResult* out_result) {
  if (!series || !out_result) return RTK_ERR_INVALID_ARG;
  std::memset(out_result, 0, sizeof(*out_result));
  out_result->axis_count = series->axis_count;
  if (series->count <= 0 || plot_width <= 0.0 || plot_height <= 0.0 || y_max <= y_min) {
    return RTK_OK;
  }

  const int64_t first = series->utc_us.front();
  const int64_t last = series->utc_us.back();
  const double inv_span = 1.0 / static_cast<double>(std::max<int64_t>(1, last - first));
  const double bottom = plot_top + plot_height;
  const double inv_y = plot_height / (y_max - y_min);
  const auto y_px = [&](double v) -> float {
    return static_cast<float>(bottom - (v - y_min) * inv_y);
  };

  for (int a = 0; a < series->axis_count; ++a) {
    auto& ox = series->out_x[a];
    auto& oy = series->out_y[a];
    auto& om = series->out_move[a];
    ox.clear();
    oy.clear();
    om.clear();

    const auto& col = series->cols[a];
    bool has_bucket = false;
    int64_t bucket = 0;
    double b_first = 0.0, b_last = 0.0, b_min = 0.0, b_max = 0.0;
    bool connected = false;

    auto flush = [&]() {
      if (!has_bucket) return;
      const float px = static_cast<float>(plot_left + static_cast<double>(bucket));
      ox.push_back(px); oy.push_back(y_px(b_first)); om.push_back(connected ? 0 : 1);
      ox.push_back(px); oy.push_back(y_px(b_min));   om.push_back(0);
      ox.push_back(px); oy.push_back(y_px(b_max));   om.push_back(0);
      ox.push_back(px); oy.push_back(y_px(b_last));  om.push_back(0);
      connected = true;
    };

    for (int32_t i = 0; i < series->count; ++i) {
      const double v = col[static_cast<size_t>(i)];
      if (!std::isfinite(v)) {
        flush();
        has_bucket = false;
        connected = false;
        continue;
      }
      const int64_t nb = static_cast<int64_t>(std::floor(
          static_cast<double>(series->utc_us[static_cast<size_t>(i)] - first) * inv_span * plot_width));
      if (!has_bucket || nb != bucket) {
        flush();
        has_bucket = true;
        bucket = nb;
        b_first = b_last = b_min = b_max = v;
      } else {
        b_last = v;
        if (v < b_min) b_min = v;
        if (v > b_max) b_max = v;
      }
    }
    flush();

    out_result->xs[a] = ox.empty() ? nullptr : ox.data();
    out_result->ys[a] = oy.empty() ? nullptr : oy.data();
    out_result->move_to[a] = om.empty() ? nullptr : om.data();
    out_result->counts[a] = static_cast<int32_t>(ox.size());
  }
  return RTK_OK;
}

RTK_API int32_t rtk_accuracy_chart_series_nearest(
    const RtkAccuracyChartSeries* series,
    double x,
    double plot_left,
    double plot_width) {
  if (!series || series->count <= 0) return -1;
  if (series->count == 1) return 0;
  const int64_t left = series->utc_us.front();
  const int64_t right = series->utc_us.back();
  const double w = plot_width > 1.0 ? plot_width : 1.0;
  const double frac = std::clamp((x - plot_left) / w, 0.0, 1.0);
  const double target = static_cast<double>(left) + static_cast<double>(right - left) * frac;
  int32_t lo = 0;
  int32_t hi = series->count - 1;
  while (lo < hi) {
    const int32_t mid = lo + ((hi - lo) >> 1);
    if (static_cast<double>(series->utc_us[static_cast<size_t>(mid)]) < target) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  if (lo > 0) {
    const double d_prev = std::fabs(static_cast<double>(series->utc_us[static_cast<size_t>(lo - 1)]) - target);
    const double d_curr = std::fabs(static_cast<double>(series->utc_us[static_cast<size_t>(lo)]) - target);
    if (d_prev <= d_curr) --lo;
  }
  return lo;
}

RTK_API RtkImuFileTraceSource* rtk_imu_file_trace_source_create(
    int32_t count,
    const double* times,
    const double* v0,
    const double* v1,
    const double* v2,
    const uint8_t* break_flags) {
  try {
    auto* src = new RtkImuFileTraceSource();
    src->count = count > 0 ? count : 0;
    if (src->count > 0 && times && v0 && v1 && v2 && break_flags) {
      src->times.assign(times, times + src->count);
      src->v[0].assign(v0, v0 + src->count);
      src->v[1].assign(v1, v1 + src->count);
      src->v[2].assign(v2, v2 + src->count);
      src->break_flags.assign(break_flags, break_flags + src->count);
    }
    return src;
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_imu_file_trace_source_destroy(RtkImuFileTraceSource* src) {
  delete src;
}

RTK_API int32_t rtk_imu_file_trace_decimate(
    RtkImuFileTraceSource* src,
    int32_t axis,
    double start,
    double end,
    double pixel_width,
    int32_t wrap_degrees,
    RtkImuFileTraceResult* out_result) {
  if (!src || !out_result || axis < 0 || axis > 2) return RTK_ERR_INVALID_ARG;
  std::memset(out_result, 0, sizeof(*out_result));
  src->seg_offsets.clear();
  src->seg_lengths.clear();
  src->out_x.clear();
  src->out_y.clear();

  const int32_t pixels = std::max<int32_t>(1, static_cast<int32_t>(std::ceil(pixel_width)));
  const size_t nbuckets = static_cast<size_t>(pixels) + 1;
  src->buckets.assign(nbuckets, TraceBucket{});

  const double span = end - start;
  const uint8_t axis_bit = static_cast<uint8_t>(1u << (axis + 1));
  const auto& times = src->times;
  const auto& vals = src->v[axis];
  const auto& flags = src->break_flags;

  bool has_prev = false;
  double prev_t = 0.0;
  double prev_v = 0.0;
  int32_t prev_bucket = -1;

  for (int32_t i = 0; i < src->count; ++i) {
    const double t = times[static_cast<size_t>(i)];
    const double v = vals[static_cast<size_t>(i)];
    if (!std::isfinite(t) || t < start || t > end || !std::isfinite(v)) {
      has_prev = false;
      prev_bucket = -1;
      continue;
    }
    const uint8_t fl = flags[static_cast<size_t>(i)];
    const bool connected = has_prev &&
                           ((fl & 1u) == 0) &&
                           ((fl & axis_bit) == 0) &&
                           t > prev_t &&
                           (!wrap_degrees || std::fabs(v - prev_v) <= 180.0);
    int32_t bi = span > 0.0
                     ? static_cast<int32_t>(std::floor((t - start) / span * static_cast<double>(pixels)))
                     : (pixels / 2);
    bi = std::clamp<int32_t>(bi, 0, pixels);

    TraceBucket& b = src->buckets[static_cast<size_t>(bi)];
    if (!b.used) {
      b.init(t, v, connected);
    } else {
      b.add(t, v, connected && prev_bucket == bi);
    }
    has_prev = true;
    prev_t = t;
    prev_v = v;
    prev_bucket = bi;
  }

  int32_t active_start = -1;
  int32_t active_len = 0;
  auto flush = [&]() {
    if (active_len > 0) {
      src->seg_offsets.push_back(active_start);
      src->seg_lengths.push_back(active_len);
      active_start = -1;
      active_len = 0;
    }
  };

  double sx[4], sy[4];
  for (size_t bi = 0; bi < nbuckets; ++bi) {
    const TraceBucket& b = src->buckets[bi];
    if (!b.used) continue;
    const int n = b.emit_samples(sx, sy);
    if (b.discontinuous) {
      flush();
      for (int k = 0; k < n; ++k) {
        src->seg_offsets.push_back(static_cast<int32_t>(src->out_x.size()));
        src->seg_lengths.push_back(1);
        src->out_x.push_back(sx[k]);
        src->out_y.push_back(sy[k]);
      }
    } else {
      if (!b.connected_from_prev) flush();
      if (active_len == 0) active_start = static_cast<int32_t>(src->out_x.size());
      for (int k = 0; k < n; ++k) {
        src->out_x.push_back(sx[k]);
        src->out_y.push_back(sy[k]);
      }
      active_len += n;
    }
  }
  flush();

  out_result->segment_count = static_cast<int32_t>(src->seg_lengths.size());
  out_result->total_points = static_cast<int32_t>(src->out_x.size());
  out_result->seg_offsets = src->seg_offsets.empty() ? nullptr : src->seg_offsets.data();
  out_result->seg_lengths = src->seg_lengths.empty() ? nullptr : src->seg_lengths.data();
  out_result->xs = src->out_x.empty() ? nullptr : src->out_x.data();
  out_result->ys = src->out_y.empty() ? nullptr : src->out_y.data();
  return RTK_OK;
}

RTK_API int32_t rtk_imu_history_decimate_chart(
    RtkImuHistory* hist,
    int32_t kind,
    int32_t seconds,
    double plot_left,
    double plot_top,
    double plot_width,
    double plot_height,
    RtkLiveImuChartResult* out_result) {
  if (!hist || !out_result || kind < 0 || kind > 2) return RTK_ERR_INVALID_ARG;
  const int64_t* t_ptr = nullptr;
  const double* x_ptr = nullptr;
  const double* y_ptr = nullptr;
  const double* z_ptr = nullptr;
  int32_t count = 0;
  const int32_t rc = rtk_imu_history_query_window(
      hist, kind, seconds, &t_ptr, &x_ptr, &y_ptr, &z_ptr, &count);
  if (rc != RTK_OK) return rc;
  RtkImuHistoryMeta meta{};
  rtk_imu_history_meta(hist, &meta);
  return rtk::decimate_live_imu_series(
      t_ptr, x_ptr, y_ptr, z_ptr, count,
      meta.has_latest_time != 0, meta.latest_time_us,
      seconds, plot_left, plot_top, plot_width, plot_height, out_result);
}

RTK_API int32_t rtk_simplify_polyline_enu(
    const double* lat,
    const double* lon,
    int32_t count,
    double tolerance_meters,
    int32_t* out_keep_indices,
    int32_t* out_keep_count) {
  if (!out_keep_count) return RTK_ERR_INVALID_ARG;
  *out_keep_count = 0;
  if (count <= 0 || !lat || !lon) return RTK_OK;
  if (count <= 2) {
    for (int32_t i = 0; i < count; ++i) {
      if (out_keep_indices) out_keep_indices[i] = i;
    }
    *out_keep_count = count;
    return RTK_OK;
  }

  try {
    const double ref_lat = lat[0];
    const double ref_lon = lon[0];
    constexpr double kMetersPerDegLat = 111320.0;
    const double meters_per_deg_lon = kMetersPerDegLat * std::cos(ref_lat * kDegToRad);

    std::vector<double> xs(static_cast<size_t>(count));
    std::vector<double> ys(static_cast<size_t>(count));
    for (int32_t i = 0; i < count; ++i) {
      xs[static_cast<size_t>(i)] = (lon[i] - ref_lon) * meters_per_deg_lon;
      ys[static_cast<size_t>(i)] = (lat[i] - ref_lat) * kMetersPerDegLat;
    }

    std::vector<uint8_t> keep(static_cast<size_t>(count), 0);
    keep[0] = 1;
    keep[static_cast<size_t>(count - 1)] = 1;
    const double tol_sq = tolerance_meters * tolerance_meters;

    std::vector<int32_t> stack;
    stack.reserve(128);
    stack.push_back(0);
    stack.push_back(count - 1);

    while (!stack.empty()) {
      const int32_t end = stack.back();
      stack.pop_back();
      const int32_t start = stack.back();
      stack.pop_back();
      if (end - start <= 1) continue;

      const double x1 = xs[static_cast<size_t>(start)];
      const double y1 = ys[static_cast<size_t>(start)];
      const double dx = xs[static_cast<size_t>(end)] - x1;
      const double dy = ys[static_cast<size_t>(end)] - y1;
      const double len_sq = dx * dx + dy * dy;
      double max_dist_sq = -1.0;
      int32_t split = -1;

      for (int32_t i = start + 1; i < end; ++i) {
        const double px = xs[static_cast<size_t>(i)] - x1;
        const double py = ys[static_cast<size_t>(i)] - y1;
        double dist_sq;
        if (len_sq == 0.0) {
          dist_sq = px * px + py * py;
        } else {
          double t = (px * dx + py * dy) / len_sq;
          if (t < 0.0) t = 0.0;
          else if (t > 1.0) t = 1.0;
          const double proj_x = t * dx - px;
          const double proj_y = t * dy - py;
          dist_sq = proj_x * proj_x + proj_y * proj_y;
        }
        if (dist_sq > max_dist_sq) {
          max_dist_sq = dist_sq;
          split = i;
        }
      }

      if (max_dist_sq > tol_sq && split != -1) {
        keep[static_cast<size_t>(split)] = 1;
        stack.push_back(start);
        stack.push_back(split);
        stack.push_back(split);
        stack.push_back(end);
      }
    }

    int32_t k = 0;
    for (int32_t i = 0; i < count; ++i) {
      if (keep[static_cast<size_t>(i)] != 0) {
        if (out_keep_indices) out_keep_indices[k] = i;
        ++k;
      }
    }
    *out_keep_count = k;
    return RTK_OK;
  } catch (...) {
    return RTK_ERR_INTERNAL;
  }
}

RTK_API int32_t rtk_find_nearest_map_point(
    const double* lat,
    const double* lon,
    const uint8_t* visible_mask_or_null,
    int32_t count,
    double zoom,
    double tap_x,
    double tap_y,
    double min_lat,
    double max_lat,
    int32_t filter_lon,
    double min_lon,
    double max_lon,
    double max_radius_px) {
  if (!lat || !lon || count <= 0) return -1;
  const double scale = 256.0 * std::pow(2.0, zoom);
  double best_dist_sq = max_radius_px * max_radius_px;
  int32_t best = -1;
  for (int32_t i = 0; i < count; ++i) {
    const double la = lat[i];
    if (la < min_lat || la > max_lat) continue;
    const double lo = lon[i];
    if (filter_lon && (lo < min_lon || lo > max_lon)) continue;
    if (visible_mask_or_null && visible_mask_or_null[i] == 0) continue;
    double px = 0.0, py = 0.0;
    project_epsg3857(la, lo, scale, px, py);
    const double dx = px - tap_x;
    const double dy = py - tap_y;
    const double d2 = dx * dx + dy * dy;
    if (d2 < best_dist_sq) {
      best_dist_sq = d2;
      best = i;
    }
  }
  return best;
}

}  // extern "C"
