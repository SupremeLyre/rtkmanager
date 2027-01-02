#include "rtk_internal.hpp"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

namespace {

constexpr double kRadToDeg = 180.0 / rtk::kPi;

struct Quat {
  double w = 1.0, x = 0.0, y = 0.0, z = 0.0;

  Quat inverse() const { return Quat{w, -x, -y, -z}; }

  Quat operator*(const Quat& b) const {
    return Quat{
        w * b.w - x * b.x - y * b.y - z * b.z,
        w * b.x + x * b.w + y * b.z - z * b.y,
        w * b.y - x * b.z + y * b.w + z * b.x,
        w * b.z + x * b.y - y * b.x + z * b.w,
    };
  }

  static bool from_euler_opt(bool hr, double roll,
                             bool hp, double pitch,
                             bool hy, double yaw,
                             Quat& out) {
    if (!hr || !hp || !hy ||
        !std::isfinite(roll) || !std::isfinite(pitch) || !std::isfinite(yaw)) {
      return false;
    }
    const double r = roll * rtk::kPi / 360.0;
    const double p = pitch * rtk::kPi / 360.0;
    const double h = yaw * rtk::kPi / 360.0;
    const double cr = std::cos(r), sr = std::sin(r);
    const double cp = std::cos(p), sp = std::sin(p);
    const double ch = std::cos(h), sh = std::sin(h);
    out = Quat{
        cr * cp * ch + sr * sp * sh,
        sr * cp * ch - cr * sp * sh,
        cr * sp * ch + sr * cp * sh,
        cr * cp * sh - sr * sp * ch,
    };
    return true;
  }

  RtkVec3Opt to_euler() const {
    RtkVec3Opt v{};
    v.present = 7u;
    v.x = rtk::wrap_angle_180(
        std::atan2(2.0 * (w * x + y * z), 1.0 - 2.0 * (x * x + y * y)) *
        kRadToDeg);
    const double sp = std::clamp(2.0 * (w * y - z * x), -1.0, 1.0);
    v.y = std::asin(sp) * kRadToDeg;
    v.z = rtk::wrap_angle_180(
        std::atan2(2.0 * (w * z + x * y), 1.0 - 2.0 * (y * y + z * z)) *
        kRadToDeg);
    return v;
  }
};

struct TruthPt {
  int64_t utc_micros = 0;
  uint8_t flags = 0;
  double lat = 0.0, lon = 0.0, height = 0.0;
  double ve = 0.0, vn = 0.0, vu = 0.0;
  double roll = 0.0, pitch = 0.0, heading = 0.0;
};

struct Vec3Opt {
  uint8_t present = 0;
  double x = 0.0, y = 0.0, z = 0.0;

  bool has_horiz() const { return (present & 3u) == 3u; }
  bool has_all() const { return (present & 7u) == 7u; }
  double horiz() const { return std::sqrt(x * x + y * y); }
  double norm() const { return std::sqrt(x * x + y * y + z * z); }
};

inline Vec3Opt make_vec3(bool hx, double x, bool hy, double y, bool hz, double z) {
  Vec3Opt v{};
  if (hx && std::isfinite(x)) {
    v.present |= 1u;
    v.x = x;
  }
  if (hy && std::isfinite(y)) {
    v.present |= 2u;
    v.y = y;
  }
  if (hz && std::isfinite(z)) {
    v.present |= 4u;
    v.z = z;
  }
  return v;
}

inline Vec3Opt sub_vec(const Vec3Opt& a, const Vec3Opt& b) {
  Vec3Opt r{};
  if (a.present & 1u) {
    r.present |= 1u;
    r.x = a.x - ((b.present & 1u) ? b.x : 0.0);
  }
  if (a.present & 2u) {
    r.present |= 2u;
    r.y = a.y - ((b.present & 2u) ? b.y : 0.0);
  }
  if (a.present & 4u) {
    r.present |= 4u;
    r.z = a.z - ((b.present & 4u) ? b.z : 0.0);
  }
  return r;
}

inline Vec3Opt pos_error_enu(double lat, double lon, bool has_h, double h,
                             const TruthPt& t) {
  double e = 0.0, n = 0.0, u = 0.0;
  int32_t has_u = 0;
  rtk_position_error_enu(
      lat, lon, has_h ? 1 : 0, h,
      t.lat, t.lon, (t.flags & RTK_TRUTH_FLAG_HEIGHT) ? 1 : 0, t.height,
      &e, &n, &u, &has_u);
  return make_vec3(true, e, true, n, has_u != 0, u);
}

struct AxisAcc {
  int32_t count = 0;
  double mean = 0.0;
  double m2 = 0.0;
  double squares = 0.0;

  void add(bool present, double v) {
    if (!present || !std::isfinite(v)) return;
    ++count;
    const double delta = v - mean;
    mean += delta / static_cast<double>(count);
    m2 += delta * (v - mean);
    squares += v * v;
  }

  RtkAxisStats finish() const {
    RtkAxisStats s{};
    s.count = count;
    if (count > 0) {
      s.flags = 7;
      s.bias = mean;
      s.rmse = std::sqrt(squares / static_cast<double>(count));
      s.std_dev = std::sqrt(std::max(0.0, m2 / static_cast<double>(count)));
    }
    return s;
  }
};

struct StatAcc {
  AxisAcc x, y, z;
  double h_sq = 0.0, f_sq = 0.0;
  int32_t h_cnt = 0, f_cnt = 0;

  void add(const Vec3Opt& v) {
    x.add((v.present & 1u) != 0, v.x);
    y.add((v.present & 2u) != 0, v.y);
    z.add((v.present & 4u) != 0, v.z);
    if (v.has_horiz()) {
      h_sq += v.x * v.x + v.y * v.y;
      ++h_cnt;
      if (v.present & 4u) {
        f_sq += v.x * v.x + v.y * v.y + v.z * v.z;
        ++f_cnt;
      }
    }
  }

  RtkAccuracyStats finish() const {
    RtkAccuracyStats s{};
    s.x = x.finish();
    s.y = y.finish();
    s.z = z.finish();
    if (h_cnt > 0) {
      s.flags |= 1;
      s.horizontal_rmse = std::sqrt(h_sq / static_cast<double>(h_cnt));
    }
    if (f_cnt > 0) {
      s.flags |= 2;
      s.three_d_rmse = std::sqrt(f_sq / static_cast<double>(f_cnt));
    }
    return s;
  }
};

inline bool bracket_truth(const std::vector<TruthPt>& truth, int64_t time_us,
                          double max_gap_sec,
                          size_t& out_a, size_t& out_b, double& out_frac) {
  auto it = std::lower_bound(
      truth.begin(), truth.end(), time_us,
      [](const TruthPt& p, int64_t t) { return p.utc_micros < t; });
  const size_t low = static_cast<size_t>(it - truth.begin());
  if (low < truth.size() && truth[low].utc_micros == time_us) {
    out_a = low;
    out_b = low;
    out_frac = 0.0;
    return true;
  }
  if (low == 0 || low == truth.size()) return false;
  const int64_t ta = truth[low - 1].utc_micros;
  const int64_t tb = truth[low].utc_micros;
  const double gap = static_cast<double>(tb - ta) / 1e6;
  if (gap <= 0.0 || gap > max_gap_sec) return false;
  out_a = low - 1;
  out_b = low;
  out_frac = static_cast<double>(time_us - ta) / (gap * 1e6);
  return true;
}

inline bool interpolate_truth(const std::vector<TruthPt>& truth,
                              int64_t time_us, double max_gap_sec,
                              TruthPt& out) {
  size_t ia = 0, ib = 0;
  double f = 0.0;
  if (!bracket_truth(truth, time_us, max_gap_sec, ia, ib, f)) return false;
  if (ia == ib) {
    out = truth[ia];
    return true;
  }
  const TruthPt& a = truth[ia];
  const TruthPt& b = truth[ib];
  out = TruthPt{};
  out.utc_micros = time_us;
  out.lat = a.lat + (b.lat - a.lat) * f;
  out.lon = rtk::wrap_angle_180(a.lon + rtk::wrap_angle_180(b.lon - a.lon) * f);
  uint8_t fl = 0;
  auto mix_opt = [&](uint8_t bit, double va, double vb, double& dst) {
    if ((a.flags & bit) && (b.flags & bit)) {
      fl |= bit;
      dst = va + (vb - va) * f;
    }
  };
  auto ang_opt = [&](uint8_t bit, double va, double vb, double& dst) {
    if ((a.flags & bit) && (b.flags & bit)) {
      fl |= bit;
      dst = rtk::wrap_angle_180(va + rtk::wrap_angle_180(vb - va) * f);
    }
  };
  mix_opt(RTK_TRUTH_FLAG_HEIGHT, a.height, b.height, out.height);
  mix_opt(RTK_TRUTH_FLAG_VE, a.ve, b.ve, out.ve);
  mix_opt(RTK_TRUTH_FLAG_VN, a.vn, b.vn, out.vn);
  mix_opt(RTK_TRUTH_FLAG_VU, a.vu, b.vu, out.vu);
  ang_opt(RTK_TRUTH_FLAG_ROLL, a.roll, b.roll, out.roll);
  ang_opt(RTK_TRUTH_FLAG_PITCH, a.pitch, b.pitch, out.pitch);
  ang_opt(RTK_TRUTH_FLAG_HEADING, a.heading, b.heading, out.heading);
  out.flags = fl;
  return true;
}

inline bool is_stationary_truth(const TruthPt& sample,
                                const std::vector<TruthPt>& truth,
                                const RtkEvalOptions& opts) {
  constexpr uint8_t kVelMask =
      RTK_TRUTH_FLAG_VE | RTK_TRUTH_FLAG_VN | RTK_TRUTH_FLAG_VU;
  if ((sample.flags & kVelMask) == kVelMask &&
      std::isfinite(sample.ve) && std::isfinite(sample.vn) &&
      std::isfinite(sample.vu)) {
    const double speed =
        std::sqrt(sample.ve * sample.ve + sample.vn * sample.vn +
                  sample.vu * sample.vu);
    return speed <= opts.stationary_speed_threshold_mps;
  }

  auto it = std::lower_bound(
      truth.begin(), truth.end(), sample.utc_micros,
      [](const TruthPt& p, int64_t t) { return p.utc_micros < t; });
  const size_t low = static_cast<size_t>(it - truth.begin());
  std::pair<size_t, size_t> intervals[2];
  int n_int = 0;
  if (low > 0 && low < truth.size()) {
    intervals[n_int++] = {low - 1, low};
  }
  if (low + 1 < truth.size() && truth[low].utc_micros == sample.utc_micros) {
    intervals[n_int++] = {low, low + 1};
  }
  if (n_int == 0) return false;
  for (int i = 0; i < n_int; ++i) {
    const TruthPt& a = truth[intervals[i].first];
    const TruthPt& b = truth[intervals[i].second];
    const double sec = static_cast<double>(b.utc_micros - a.utc_micros) / 1e6;
    if (sec <= 0.0 || sec > opts.max_interpolation_gap_seconds) return false;
    const Vec3Opt delta = pos_error_enu(
        b.lat, b.lon, (b.flags & RTK_TRUTH_FLAG_HEIGHT) != 0, b.height, a);
    const double dist = delta.has_all() ? delta.norm() : delta.horiz();
    const double speed = dist / sec;
    if (!std::isfinite(speed) || speed > opts.stationary_speed_threshold_mps) {
      return false;
    }
  }
  return true;
}

struct TimedEntry {
  int32_t point_idx = 0;
  int32_t point_type = 0; /* 0=imu, 1=pppsol, 2=gga */
  int32_t status = 0;
  int32_t gnss_state = 0;
  int32_t fusion_state = 0;
  bool has_imu = false;
  bool horiz_ready = false;
  bool head_ready = false;
  bool has_lat = false;
  bool has_lon = false;
  bool has_alt = false;
  double lat = 0.0, lon = 0.0, alt = 0.0;
  bool has_abs = false;
  int64_t abs_micros = 0;
  double relative_sec = 0.0;
};

struct DraftEntry {
  int32_t timed_idx = 0;
  int32_t point_idx = 0;
  int64_t utc_micros = 0;
  TruthPt truth{};
  Vec3Opt position{};
  Vec3Opt velocity{};
  Vec3Opt attitude{};
  bool has_rotation = false;
  Quat rotation{};
  bool has_actual = false;
  Quat actual{};
};

struct ObsEntry {
  int32_t timed_idx = 0;
  int32_t draft_idx = -1; /* -1 if unmatched */
  int64_t utc_micros = 0;
};

struct GlobalRecord {
  int32_t point_idx;
  int64_t utc_micros;
  TruthPt truth;
  Vec3Opt raw_pos, cor_pos;
  Vec3Opt raw_vel, cor_vel;
  Vec3Opt raw_att, cor_att;
};

inline bool is_calibration_fix(const TimedEntry& e) {
  switch (e.point_type) {
    case 2: /* gga */
      return e.status == 4;
    case 0: /* imu */
      return e.has_imu && e.gnss_state == 4;
    case 1: /* pppsol */
      return e.status == 4;
    default:
      return false;
  }
}

static bool infer_day(const std::vector<TimedEntry>& timed,
                      const std::vector<TruthPt>& truth,
                      const RtkEvalOptions& opts,
                      int64_t& out_anchor_micros) {
  // timed contains relative entries (has_abs == false)
  double last_rel = 0.0;
  for (const auto& t : timed) {
    if (!t.has_abs) last_rel = t.relative_sec;
  }
  const int64_t start_day = rtk::floor_to_utc_day_micros(truth.front().utc_micros);
  const int64_t end_day = rtk::floor_to_utc_day_micros(truth.back().utc_micros);
  const int64_t span_days = static_cast<int64_t>(std::floor(last_rel / 86400.0));
  int64_t candidate = start_day - span_days * rtk::kMicrosPerDay;
  int64_t best = 0;
  int64_t best_count = 0;
  bool tied = false;
  size_t ia = 0, ib = 0;
  double f = 0.0;
  while (candidate <= end_day) {
    int64_t cnt = 0;
    for (const auto& p : timed) {
      if (p.has_abs) continue;
      const int64_t t =
          candidate +
          rtk::seconds_to_micros_rounded(p.relative_sec + opts.time_offset_seconds);
      if (bracket_truth(truth, t, opts.max_interpolation_gap_seconds, ia, ib, f)) {
        ++cnt;
      }
    }
    if (cnt > best_count) {
      best_count = cnt;
      best = candidate;
      tied = false;
    } else if (cnt != 0 && cnt == best_count) {
      tied = true;
    }
    candidate += rtk::kMicrosPerDay;
  }
  if (tied || best_count == 0) return false;
  out_anchor_micros = best;
  return true;
}

static int32_t evaluate_impl(const RtkEvalInput& in,
                             RtkEvalResult** out_result,
                             std::string& err_msg) {
  const auto& opts = in.options;
  if (!std::isfinite(opts.max_interpolation_gap_seconds) ||
      opts.max_interpolation_gap_seconds <= 0.0 ||
      !std::isfinite(opts.time_offset_seconds)) {
    err_msg = "时间匹配间隔必须大于零，时间偏移必须为有限数值。";
    return RTK_ERR_FORMAT;
  }
  if (!std::isfinite(opts.stable_rtk_min_duration_seconds) ||
      opts.stable_rtk_min_duration_seconds < 0.0 ||
      !std::isfinite(opts.stable_rtk_max_gap_seconds) ||
      opts.stable_rtk_max_gap_seconds <= 0.0) {
    err_msg = "连续静止最短时长须大于等于零，静态解最大间隔须大于零。";
    return RTK_ERR_FORMAT;
  }
  if (!std::isfinite(opts.stationary_speed_threshold_mps) ||
      opts.stationary_speed_threshold_mps < 0.0 ||
      !std::isfinite(opts.stable_position_threshold_meters) ||
      opts.stable_position_threshold_meters <= 0.0) {
    err_msg = "静止速度阈值须为非负数，稳定段位置变化上限须大于零。";
    return RTK_ERR_FORMAT;
  }
  if (opts.has_cal_start && opts.has_cal_end &&
      opts.cal_start_micros > opts.cal_end_micros) {
    err_msg = "标定起始时间不能晚于结束时间。";
    return RTK_ERR_FORMAT;
  }

  std::vector<TruthPt> truth;
  truth.reserve(static_cast<size_t>(std::max(0, in.truth_count)));
  for (int32_t i = 0; i < in.truth_count; ++i) {
    TruthPt p{};
    p.utc_micros = in.truth_utc_micros[i];
    p.flags = in.truth_flags[i];
    p.lat = in.truth_lat[i];
    p.lon = in.truth_lon[i];
    p.height = in.truth_height ? in.truth_height[i] : 0.0;
    p.ve = in.truth_ve ? in.truth_ve[i] : 0.0;
    p.vn = in.truth_vn ? in.truth_vn[i] : 0.0;
    p.vu = in.truth_vu ? in.truth_vu[i] : 0.0;
    p.roll = in.truth_roll ? in.truth_roll[i] : 0.0;
    p.pitch = in.truth_pitch ? in.truth_pitch[i] : 0.0;
    p.heading = in.truth_heading ? in.truth_heading[i] : 0.0;
    truth.push_back(p);
  }
  std::stable_sort(truth.begin(), truth.end(),
                   [](const TruthPt& a, const TruthPt& b) {
                     return a.utc_micros < b.utc_micros;
                   });

  // Group points by (source_index, point_type) preserving insertion order.
  struct GroupKey {
    int32_t src_idx;
    int32_t type;
  };
  std::vector<GroupKey> group_keys;
  std::vector<std::vector<int32_t>> groups;
  std::unordered_map<uint64_t, size_t> group_map;
  for (int32_t i = 0; i < in.point_count; ++i) {
    const int32_t src_idx = in.source_indices[i];
    const int32_t ptype = static_cast<int32_t>(in.type_status[i] & 0x3u);
    const uint64_t key =
        (static_cast<uint64_t>(static_cast<uint32_t>(src_idx)) << 32) |
        static_cast<uint32_t>(ptype);
    auto it = group_map.find(key);
    if (it == group_map.end()) {
      const size_t gid = groups.size();
      group_map.emplace(key, gid);
      group_keys.push_back(GroupKey{src_idx, ptype});
      groups.emplace_back();
      groups.back().push_back(i);
    } else {
      groups[it->second].push_back(i);
    }
  }

  std::vector<int32_t> unmatched_pts;
  std::vector<int32_t> unmatched_codes;
  auto reject = [&](int32_t pt_idx, int32_t reason_code) {
    unmatched_pts.push_back(pt_idx);
    unmatched_codes.push_back(reason_code);
  };

  struct LayerBuild {
    int32_t src_idx = 0;
    int32_t point_type = 0;
    RtkLayerCalibration cal{};
    RtkAccuracyStats stats[3]{};
    RtkAccuracyStats raw_stats[3]{};
    std::vector<int32_t> global_order; /* filled after global sort */
    std::vector<size_t> local_rec_indices;
  };

  std::vector<GlobalRecord> all_records;
  std::vector<size_t> rec_layer_id;
  std::vector<LayerBuild> layers;

  const int64_t time_offset_us =
      rtk::seconds_to_micros_rounded(opts.time_offset_seconds);

  for (size_t gid = 0; gid < groups.size(); ++gid) {
    const auto& pt_indices = groups[gid];
    const auto gkey = group_keys[gid];

    std::vector<TimedEntry> timed;
    timed.reserve(pt_indices.size());
    bool has_relative = false;
    int32_t day_offset = 0;
    bool has_prev_tod = false;
    double prev_tod = 0.0;

    for (int32_t idx : pt_indices) {
      const uint16_t pf = in.flags[idx];
      const uint16_t ts = in.type_status[idx];
      const int32_t ptype = static_cast<int32_t>(ts & 0x3u);
      const int32_t status = static_cast<int32_t>(ts >> 2);
      const bool has_abs = (pf & RTK_EVAL_PF_HAS_ABS) != 0;
      const bool has_tod = (ptype == 2) && ((pf & RTK_EVAL_PF_HAS_TOD) != 0);
      const double tod = (has_tod && in.tod) ? in.tod[idx] : 0.0;
      if (!has_abs &&
          (!has_tod || !std::isfinite(tod) || tod < 0.0 || tod >= 86400.0)) {
        reject(idx, 0); /* 缺少有效的 UTC 时间 */
        continue;
      }
      TimedEntry e{};
      e.point_idx = idx;
      e.point_type = ptype;
      e.status = status;
      e.has_imu = (pf & RTK_EVAL_PF_HAS_IMU) != 0;
      e.horiz_ready = (pf & RTK_EVAL_PF_HORIZ_READY) != 0;
      e.head_ready = (pf & RTK_EVAL_PF_HEAD_READY) != 0;
      e.gnss_state =
          ((pf & RTK_EVAL_PF_HAS_GNSS) && in.gnss_state) ? in.gnss_state[idx] : -1;
      e.fusion_state = ((pf & RTK_EVAL_PF_HAS_FUSION) && in.fusion_state)
                           ? in.fusion_state[idx]
                           : -1;
      e.has_lat = (pf & RTK_EVAL_PF_HAS_LAT) != 0;
      e.has_lon = (pf & RTK_EVAL_PF_HAS_LON) != 0;
      e.has_alt = (pf & RTK_EVAL_PF_HAS_ALT) != 0 && in.alt != nullptr;
      e.lat = e.has_lat ? in.lat[idx] : 0.0;
      e.lon = e.has_lon ? in.lon[idx] : 0.0;
      e.alt = e.has_alt ? in.alt[idx] : 0.0;
      e.has_abs = has_abs;
      e.abs_micros = (has_abs && in.abs_micros) ? in.abs_micros[idx] : 0;
      if (!has_abs) {
        has_relative = true;
        if (has_prev_tod && tod < prev_tod - 43200.0) ++day_offset;
        prev_tod = tod;
        has_prev_tod = true;
        e.relative_sec = static_cast<double>(day_offset) * 86400.0 + tod;
      }
      timed.push_back(e);
    }

    bool has_anchor = false;
    int64_t anchor_micros = 0;
    if (has_relative && !truth.empty()) {
      if (opts.has_gga_date) {
        has_anchor = true;
        anchor_micros = opts.gga_date_day_micros;
      } else {
        has_anchor = infer_day(timed, truth, opts, anchor_micros);
      }
    }

    std::vector<DraftEntry> drafts;
    std::vector<ObsEntry> observations;
    drafts.reserve(timed.size());
    observations.reserve(timed.size());

    for (size_t ti = 0; ti < timed.size(); ++ti) {
      const TimedEntry& e = timed[ti];
      if (!e.has_abs && !has_anchor) {
        reject(e.point_idx, truth.empty() ? 1 : 2);
        continue;
      }
      const int64_t time_us =
          e.has_abs ? (e.abs_micros + time_offset_us)
                    : (anchor_micros +
                       rtk::seconds_to_micros_rounded(e.relative_sec) +
                       time_offset_us);
      const size_t obs_pos = observations.size();
      observations.push_back(ObsEntry{static_cast<int32_t>(ti), -1, time_us});

      if (!e.has_lat || !e.has_lon || !std::isfinite(e.lat) ||
          !std::isfinite(e.lon) || std::abs(e.lat) > 90.0 ||
          std::abs(e.lon) > 180.0) {
        reject(e.point_idx, 3); /* 缺少有效的原始 WGS-84 经纬度 */
        continue;
      }

      TruthPt matched{};
      if (!interpolate_truth(truth, time_us, opts.max_interpolation_gap_seconds,
                             matched)) {
        reject(e.point_idx, 4); /* 超出真值时间范围或真值间隔过大 */
        continue;
      }

      const int32_t idx = e.point_idx;
      const uint16_t pf = in.flags[idx];
      const Vec3Opt pos_err = pos_error_enu(e.lat, e.lon, e.has_alt, e.alt, matched);
      auto diff_opt = [](bool ha, double a, bool hb, double b,
                         bool& h_out, double& v_out) {
        if (ha && hb && std::isfinite(a) && std::isfinite(b)) {
          h_out = true;
          v_out = a - b;
        } else {
          h_out = false;
          v_out = 0.0;
        }
      };
      bool hve = false, hvn = false, hvu = false;
      double dve = 0.0, dvn = 0.0, dvu = 0.0;
      diff_opt((pf & RTK_EVAL_PF_HAS_VE) && in.ve, in.ve ? in.ve[idx] : 0.0,
               (matched.flags & RTK_TRUTH_FLAG_VE) != 0, matched.ve, hve, dve);
      diff_opt((pf & RTK_EVAL_PF_HAS_VN) && in.vn, in.vn ? in.vn[idx] : 0.0,
               (matched.flags & RTK_TRUTH_FLAG_VN) != 0, matched.vn, hvn, dvn);
      diff_opt((pf & RTK_EVAL_PF_HAS_VU) && in.vu, in.vu ? in.vu[idx] : 0.0,
               (matched.flags & RTK_TRUTH_FLAG_VU) != 0, matched.vu, hvu, dvu);
      const Vec3Opt vel_err = make_vec3(hve, dve, hvn, dvn, hvu, dvu);

      const bool h_ready = e.has_imu && e.horiz_ready;
      const bool hd_ready = e.has_imu && e.head_ready;
      const bool has_r = (pf & RTK_EVAL_PF_HAS_ROLL) && in.roll;
      const bool has_p = (pf & RTK_EVAL_PF_HAS_PITCH) && in.pitch;
      const bool has_y = (pf & RTK_EVAL_PF_HAS_YAW) && in.yaw;
      const double rv = has_r ? in.roll[idx] : 0.0;
      const double pv = has_p ? in.pitch[idx] : 0.0;
      const double yv = has_y ? in.yaw[idx] : 0.0;

      Quat actual_q{}, ref_q{}, rot_q{};
      const bool has_actual = h_ready && hd_ready &&
                              Quat::from_euler_opt(has_r, rv, has_p, pv, has_y, yv, actual_q);
      const bool has_ref = Quat::from_euler_opt(
          (matched.flags & RTK_TRUTH_FLAG_ROLL) != 0, matched.roll,
          (matched.flags & RTK_TRUTH_FLAG_PITCH) != 0, matched.pitch,
          (matched.flags & RTK_TRUTH_FLAG_HEADING) != 0, matched.heading,
          ref_q);
      const bool has_rot = has_actual && has_ref;
      if (has_rot) rot_q = ref_q.inverse() * actual_q;

      auto ang_diff_opt = [](bool ready, bool ha, double a, bool hb, double b,
                             bool& h_out, double& v_out) {
        if (ready && ha && hb && std::isfinite(a) && std::isfinite(b)) {
          h_out = true;
          v_out = rtk::wrap_angle_180(a - b);
        } else {
          h_out = false;
          v_out = 0.0;
        }
      };
      bool har = false, hap = false, hay = false;
      double dar = 0.0, dap = 0.0, day = 0.0;
      ang_diff_opt(h_ready, has_r, rv, (matched.flags & RTK_TRUTH_FLAG_ROLL) != 0,
                   matched.roll, har, dar);
      ang_diff_opt(h_ready, has_p, pv, (matched.flags & RTK_TRUTH_FLAG_PITCH) != 0,
                   matched.pitch, hap, dap);
      ang_diff_opt(hd_ready, has_y, yv, (matched.flags & RTK_TRUTH_FLAG_HEADING) != 0,
                   matched.heading, hay, day);
      const Vec3Opt att_err = make_vec3(har, dar, hap, dap, hay, day);

      DraftEntry d{};
      d.timed_idx = static_cast<int32_t>(ti);
      d.point_idx = idx;
      d.utc_micros = time_us;
      d.truth = matched;
      d.position = pos_err;
      d.velocity = vel_err;
      d.attitude = att_err;
      d.has_rotation = has_rot;
      d.rotation = rot_q;
      d.has_actual = has_actual;
      d.actual = actual_q;
      observations[obs_pos].draft_idx = static_cast<int32_t>(drafts.size());
      drafts.push_back(d);
    }

    if (drafts.empty()) continue;

    // Stationary RTK/PPP calibration segment selection
    std::vector<int32_t> fitting;
    if (opts.calibrate) {
      std::stable_sort(observations.begin(), observations.end(),
                       [](const ObsEntry& a, const ObsEntry& b) {
                         return a.utc_micros < b.utc_micros;
                       });
      std::vector<int32_t> segment;
      bool has_prev = false;
      int64_t prev_t = 0;
      bool has_anchor_sol = false;
      TruthPt anchor_sol{};

      auto make_sol_truth = [&](const DraftEntry& d) {
        const TimedEntry& te = timed[d.timed_idx];
        TruthPt sp{};
        sp.utc_micros = d.utc_micros;
        sp.lat = te.lat;
        sp.lon = te.lon;
        sp.flags = te.has_alt ? RTK_TRUTH_FLAG_HEIGHT : 0;
        sp.height = te.alt;
        return sp;
      };

      auto finish_segment = [&]() -> bool {
        if (!segment.empty()) {
          const int64_t t0 = drafts[segment.front()].utc_micros;
          const int64_t t1 = drafts[segment.back()].utc_micros;
          if (t1 > t0 &&
              static_cast<double>(t1 - t0) / 1e6 >=
                  opts.stable_rtk_min_duration_seconds) {
            fitting = segment;
            return true;
          }
        }
        segment.clear();
        has_prev = false;
        has_anchor_sol = false;
        return false;
      };

      std::vector<int32_t> grp;
      for (size_t oi = 0; oi < observations.size();) {
        const int64_t t = observations[oi].utc_micros;
        size_t oend = oi + 1;
        while (oend < observations.size() && observations[oend].utc_micros == t) {
          ++oend;
        }
        grp.clear();
        bool eligible = true;
        for (size_t c = oi; c < oend; ++c) {
          const ObsEntry& obs = observations[c];
          const TimedEntry& te = timed[obs.timed_idx];
          if (!is_calibration_fix(te) || obs.draft_idx < 0 ||
              (opts.has_cal_start && t < opts.cal_start_micros) ||
              (opts.has_cal_end && t > opts.cal_end_micros) ||
              !is_stationary_truth(drafts[obs.draft_idx].truth, truth, opts)) {
            eligible = false;
          } else {
            grp.push_back(obs.draft_idx);
          }
        }
        auto exceeds_spread = [&](const TruthPt& ref) {
          for (int32_t di : grp) {
            const DraftEntry& d = drafts[di];
            const TimedEntry& te = timed[d.timed_idx];
            const Vec3Opt delta =
                pos_error_enu(te.lat, te.lon, te.has_alt, te.alt, ref);
            const double dist = delta.has_all() ? delta.norm() : delta.horiz();
            if (dist > opts.stable_position_threshold_meters) return true;
          }
          return false;
        };
        if (!grp.empty() && exceeds_spread(make_sol_truth(drafts[grp.front()]))) {
          eligible = false;
        }
        const bool spread_exceeded = has_anchor_sol && exceeds_spread(anchor_sol);
        const bool gap_exceeded =
            has_prev && static_cast<double>(t - prev_t) / 1e6 >
                            opts.stable_rtk_max_gap_seconds;
        if (!eligible || gap_exceeded || spread_exceeded) {
          if (finish_segment()) break;
        }
        if (eligible) {
          if (!has_anchor_sol) {
            has_anchor_sol = true;
            anchor_sol = make_sol_truth(drafts[grp.front()]);
          }
          segment.insert(segment.end(), grp.begin(), grp.end());
          has_prev = true;
          prev_t = t;
        }
        oi = oend;
      }
      if (fitting.empty()) finish_segment();
    }

    // Mean position and velocity offsets from fitting segment
    AxisAcc px, py, pz, vx, vy, vz;
    int32_t pos_count = 0, vel_count = 0;
    for (int32_t di : fitting) {
      const DraftEntry& d = drafts[di];
      px.add((d.position.present & 1u) != 0, d.position.x);
      py.add((d.position.present & 2u) != 0, d.position.y);
      pz.add((d.position.present & 4u) != 0, d.position.z);
      vx.add((d.velocity.present & 1u) != 0, d.velocity.x);
      vy.add((d.velocity.present & 2u) != 0, d.velocity.y);
      vz.add((d.velocity.present & 4u) != 0, d.velocity.z);
      if (d.position.has_horiz()) ++pos_count;
      if (d.velocity.present != 0) ++vel_count;
    }
    const Vec3Opt pos_offset = make_vec3(
        px.count > 0, px.mean, py.count > 0, py.mean, pz.count > 0, pz.mean);
    const Vec3Opt vel_offset = make_vec3(
        vx.count > 0, vx.mean, vy.count > 0, vy.mean, vz.count > 0, vz.mean);

    // Last fixed attitude reference
    int32_t att_ref_idx = -1;
    if (opts.calibrate) {
      int32_t full_idx = -1;
      int32_t horiz_idx = -1;
      for (size_t di = 0; di < drafts.size(); ++di) {
        const DraftEntry& d = drafts[di];
        const TimedEntry& te = timed[d.timed_idx];
        if (!te.has_imu || te.gnss_state != 4 || te.fusion_state == 5 ||
            !te.horiz_ready) {
          continue;
        }
        if (!(d.attitude.present & 3u)) continue;
        if (horiz_idx < 0 || d.utc_micros >= drafts[horiz_idx].utc_micros) {
          horiz_idx = static_cast<int32_t>(di);
        }
        if (d.has_rotation &&
            (full_idx < 0 || d.utc_micros >= drafts[full_idx].utc_micros)) {
          full_idx = static_cast<int32_t>(di);
        }
      }
      att_ref_idx = (full_idx >= 0) ? full_idx : horiz_idx;
    }

    const bool has_install =
        (att_ref_idx >= 0) && drafts[att_ref_idx].has_rotation;
    const Quat install_q =
        has_install ? drafts[att_ref_idx].rotation : Quat{};
    const Quat install_inv = install_q.inverse();
    const double tilt_x =
        (att_ref_idx >= 0 && (drafts[att_ref_idx].attitude.present & 1u))
            ? drafts[att_ref_idx].attitude.x
            : 0.0;
    const double tilt_y =
        (att_ref_idx >= 0 && (drafts[att_ref_idx].attitude.present & 2u))
            ? drafts[att_ref_idx].attitude.y
            : 0.0;

    LayerBuild lb{};
    lb.src_idx = gkey.src_idx;
    lb.point_type = gkey.type;
    lb.cal.pos_offset = RtkVec3Opt{pos_offset.present, 0,
                                   pos_offset.x, pos_offset.y, pos_offset.z};
    lb.cal.vel_offset = RtkVec3Opt{vel_offset.present, 0,
                                   vel_offset.x, vel_offset.y, vel_offset.z};
    if (has_install) {
      lb.cal.att_offset = install_q.to_euler();
    } else if (att_ref_idx >= 0) {
      lb.cal.att_offset.present = drafts[att_ref_idx].attitude.present & 3u;
      lb.cal.att_offset.x = tilt_x;
      lb.cal.att_offset.y = tilt_y;
    }
    lb.cal.position_count = pos_count;
    lb.cal.velocity_count = vel_count;
    lb.cal.attitude_count = has_install ? 1 : 0;
    lb.cal.tilt_count = (att_ref_idx >= 0) ? 1 : 0;
    lb.cal.heading_count = has_install ? 1 : 0;
    lb.cal.heading_bias_count = has_install ? 1 : 0;
    if (has_install && (drafts[att_ref_idx].attitude.present & 4u)) {
      lb.cal.has_heading_bias = 1;
      lb.cal.heading_bias = drafts[att_ref_idx].attitude.z;
    }
    if (att_ref_idx >= 0) {
      lb.cal.has_att_ref_time = 1;
      lb.cal.att_ref_time_micros = drafts[att_ref_idx].utc_micros;
    }
    lb.cal.stable_rtk_count = static_cast<int32_t>(fitting.size());
    if (!fitting.empty()) {
      lb.cal.has_interval_start = 1;
      lb.cal.has_interval_end = 1;
      lb.cal.interval_start_micros = drafts[fitting.front()].utc_micros;
      lb.cal.interval_end_micros = drafts[fitting.back()].utc_micros;
    }
    if (!opts.calibrate) {
      lb.cal.unavailable_reason_code = 1;
    } else if (!fitting.empty()) {
      lb.cal.unavailable_reason_code = 0;
    } else {
      lb.cal.unavailable_reason_code = (gkey.type == 1) ? 3 : 2;
    }

    // Build layer records sorted by UTC time
    std::vector<size_t> draft_order(drafts.size());
    for (size_t i = 0; i < drafts.size(); ++i) draft_order[i] = i;
    std::stable_sort(draft_order.begin(), draft_order.end(),
                     [&](size_t a, size_t b) {
                       return drafts[a].utc_micros < drafts[b].utc_micros;
                     });

    StatAcc raw_pos_s, raw_vel_s, raw_att_s;
    StatAcc cor_pos_s, cor_vel_s, cor_att_s;
    const size_t lid = layers.size();

    for (size_t di : draft_order) {
      const DraftEntry& d = drafts[di];
      const Vec3Opt cor_pos = sub_vec(d.position, pos_offset);
      const Vec3Opt cor_vel = sub_vec(d.velocity, vel_offset);
      Vec3Opt cor_att{};
      if (has_install && d.has_actual && d.has_rotation) {
        const RtkVec3Opt corr = (d.actual * install_inv).to_euler();
        cor_att = make_vec3(
            (d.truth.flags & RTK_TRUTH_FLAG_ROLL) != 0,
            rtk::wrap_angle_180(corr.x - d.truth.roll),
            (d.truth.flags & RTK_TRUTH_FLAG_PITCH) != 0,
            rtk::wrap_angle_180(corr.y - d.truth.pitch),
            (d.truth.flags & RTK_TRUTH_FLAG_HEADING) != 0,
            rtk::wrap_angle_180(corr.z - d.truth.heading));
      } else {
        cor_att = make_vec3(
            (d.attitude.present & 1u) != 0,
            rtk::wrap_angle_180(d.attitude.x - tilt_x),
            (d.attitude.present & 2u) != 0,
            rtk::wrap_angle_180(d.attitude.y - tilt_y),
            (d.attitude.present & 4u) != 0,
            d.attitude.z);
      }

      raw_pos_s.add(d.position);
      raw_vel_s.add(d.velocity);
      raw_att_s.add(d.attitude);
      cor_pos_s.add(cor_pos);
      cor_vel_s.add(cor_vel);
      cor_att_s.add(cor_att);

      lb.local_rec_indices.push_back(all_records.size());
      all_records.push_back(GlobalRecord{
          d.point_idx, d.utc_micros, d.truth,
          d.position, cor_pos,
          d.velocity, cor_vel,
          d.attitude, cor_att,
      });
      rec_layer_id.push_back(lid);
    }

    lb.stats[0] = cor_pos_s.finish();
    lb.stats[1] = cor_vel_s.finish();
    lb.stats[2] = cor_att_s.finish();
    lb.raw_stats[0] = raw_pos_s.finish();
    lb.raw_stats[1] = raw_vel_s.finish();
    lb.raw_stats[2] = raw_att_s.finish();
    layers.push_back(std::move(lb));
  }

  // Sort global records by UTC time and map old index -> new sorted index.
  const size_t nrec = all_records.size();
  std::vector<size_t> sort_perm(nrec);
  for (size_t i = 0; i < nrec; ++i) sort_perm[i] = i;
  std::stable_sort(sort_perm.begin(), sort_perm.end(),
                   [&](size_t a, size_t b) {
                     return all_records[a].utc_micros < all_records[b].utc_micros;
                   });
  std::vector<int32_t> old_to_new(nrec);
  for (size_t ni = 0; ni < nrec; ++ni) {
    old_to_new[sort_perm[ni]] = static_cast<int32_t>(ni);
  }

  auto* res = static_cast<RtkEvalResult*>(rtk_alloc(sizeof(RtkEvalResult)));
  std::memset(res, 0, sizeof(RtkEvalResult));
  res->record_count = static_cast<int32_t>(nrec);
  if (nrec > 0) {
    res->point_indices = rtk::alloc_array<int32_t>(nrec);
    res->utc_micros = rtk::alloc_array<int64_t>(nrec);
    res->truth_micros = rtk::alloc_array<int64_t>(nrec);
    res->truth_flags = rtk::alloc_array<uint8_t>(nrec);
    res->truth_values = rtk::alloc_array<double>(nrec * 9);
    res->vector_flags = rtk::alloc_array<uint8_t>(nrec * 6);
    res->vector_values = rtk::alloc_array<double>(nrec * 18);

    for (size_t ni = 0; ni < nrec; ++ni) {
      const GlobalRecord& r = all_records[sort_perm[ni]];
      res->point_indices[ni] = r.point_idx;
      res->utc_micros[ni] = r.utc_micros;
      res->truth_micros[ni] = r.truth.utc_micros;
      res->truth_flags[ni] = r.truth.flags;
      const size_t tb = ni * 9;
      res->truth_values[tb + 0] = r.truth.lat;
      res->truth_values[tb + 1] = r.truth.lon;
      res->truth_values[tb + 2] = r.truth.height;
      res->truth_values[tb + 3] = r.truth.ve;
      res->truth_values[tb + 4] = r.truth.vn;
      res->truth_values[tb + 5] = r.truth.vu;
      res->truth_values[tb + 6] = r.truth.roll;
      res->truth_values[tb + 7] = r.truth.pitch;
      res->truth_values[tb + 8] = r.truth.heading;

      const size_t fb = ni * 6;
      const size_t vb = ni * 18;
      auto pack_v = [&](size_t slot, const Vec3Opt& v) {
        res->vector_flags[fb + slot] = v.present;
        res->vector_values[vb + slot * 3 + 0] = v.x;
        res->vector_values[vb + slot * 3 + 1] = v.y;
        res->vector_values[vb + slot * 3 + 2] = v.z;
      };
      pack_v(0, r.raw_pos);
      pack_v(1, r.cor_pos);
      pack_v(2, r.raw_vel);
      pack_v(3, r.cor_vel);
      pack_v(4, r.raw_att);
      pack_v(5, r.cor_att);
    }
  }

  res->layer_count = static_cast<int32_t>(layers.size());
  if (!layers.empty()) {
    res->layers = rtk::alloc_array<RtkLayerResult>(layers.size());
    for (size_t li = 0; li < layers.size(); ++li) {
      const LayerBuild& lb = layers[li];
      RtkLayerResult& lr = res->layers[li];
      lr.source_index = lb.src_idx;
      lr.point_type = lb.point_type;
      lr.calibration = lb.cal;
      for (int k = 0; k < 3; ++k) {
        lr.stats[k] = lb.stats[k];
        lr.raw_stats[k] = lb.raw_stats[k];
      }
      lr.record_count = static_cast<int32_t>(lb.local_rec_indices.size());
      lr.record_indices = rtk::alloc_array<int32_t>(lb.local_rec_indices.size());
      for (size_t k = 0; k < lb.local_rec_indices.size(); ++k) {
        lr.record_indices[k] = old_to_new[lb.local_rec_indices[k]];
      }
    }
  }

  res->unmatched_total = in.point_count - static_cast<int32_t>(nrec);
  res->unmatched_count = static_cast<int32_t>(unmatched_pts.size());
  if (!unmatched_pts.empty()) {
    res->unmatched_point_indices = rtk::alloc_array<int32_t>(unmatched_pts.size());
    res->unmatched_reason_codes = rtk::alloc_array<int32_t>(unmatched_codes.size());
    std::memcpy(res->unmatched_point_indices, unmatched_pts.data(),
                unmatched_pts.size() * sizeof(int32_t));
    std::memcpy(res->unmatched_reason_codes, unmatched_codes.data(),
                unmatched_codes.size() * sizeof(int32_t));
  }

  *out_result = res;
  return RTK_OK;
}

}  // namespace

struct RtkAccuracyJob {
  std::atomic<int32_t> state{RTK_JOB_RUNNING};
  std::mutex mutex;
  std::string err_msg;
  RtkEvalResult* result = nullptr;
  std::thread worker;
};

struct OwnedEvalInput {
  std::vector<uint16_t> type_status;
  std::vector<int32_t> source_indices;
  std::vector<uint16_t> flags;
  std::vector<double> lat, lon, alt, ve, vn, vu, tod, roll, pitch, yaw;
  std::vector<int64_t> abs_micros;
  std::vector<int8_t> gnss_state, fusion_state;

  std::vector<int64_t> truth_utc_micros;
  std::vector<uint8_t> truth_flags;
  std::vector<double> truth_lat, truth_lon, truth_height;
  std::vector<double> truth_ve, truth_vn, truth_vu;
  std::vector<double> truth_roll, truth_pitch, truth_heading;
  RtkEvalOptions options{};

  template <typename T>
  static void copy_into(std::vector<T>& dst, const T* src, size_t n) {
    if (src && n > 0) dst.assign(src, src + n);
  }

  static OwnedEvalInput from_raw(const RtkEvalInput& in) {
    OwnedEvalInput o;
    const size_t pc = static_cast<size_t>(std::max(0, in.point_count));
    copy_into(o.type_status, in.type_status, pc);
    copy_into(o.source_indices, in.source_indices, pc);
    copy_into(o.flags, in.flags, pc);
    copy_into(o.lat, in.lat, pc);
    copy_into(o.lon, in.lon, pc);
    copy_into(o.alt, in.alt, pc);
    copy_into(o.ve, in.ve, pc);
    copy_into(o.vn, in.vn, pc);
    copy_into(o.vu, in.vu, pc);
    copy_into(o.abs_micros, in.abs_micros, pc);
    copy_into(o.tod, in.tod, pc);
    copy_into(o.roll, in.roll, pc);
    copy_into(o.pitch, in.pitch, pc);
    copy_into(o.yaw, in.yaw, pc);
    copy_into(o.gnss_state, in.gnss_state, pc);
    copy_into(o.fusion_state, in.fusion_state, pc);

    const size_t tc = static_cast<size_t>(std::max(0, in.truth_count));
    copy_into(o.truth_utc_micros, in.truth_utc_micros, tc);
    copy_into(o.truth_flags, in.truth_flags, tc);
    copy_into(o.truth_lat, in.truth_lat, tc);
    copy_into(o.truth_lon, in.truth_lon, tc);
    copy_into(o.truth_height, in.truth_height, tc);
    copy_into(o.truth_ve, in.truth_ve, tc);
    copy_into(o.truth_vn, in.truth_vn, tc);
    copy_into(o.truth_vu, in.truth_vu, tc);
    copy_into(o.truth_roll, in.truth_roll, tc);
    copy_into(o.truth_pitch, in.truth_pitch, tc);
    copy_into(o.truth_heading, in.truth_heading, tc);
    o.options = in.options;
    return o;
  }

  RtkEvalInput view() const {
    auto ptr = [](const auto& v) { return v.empty() ? nullptr : v.data(); };
    RtkEvalInput v{};
    v.point_count = static_cast<int32_t>(type_status.size());
    v.type_status = ptr(type_status);
    v.source_indices = ptr(source_indices);
    v.flags = ptr(flags);
    v.lat = ptr(lat);
    v.lon = ptr(lon);
    v.alt = ptr(alt);
    v.ve = ptr(ve);
    v.vn = ptr(vn);
    v.vu = ptr(vu);
    v.abs_micros = ptr(abs_micros);
    v.tod = ptr(tod);
    v.roll = ptr(roll);
    v.pitch = ptr(pitch);
    v.yaw = ptr(yaw);
    v.gnss_state = ptr(gnss_state);
    v.fusion_state = ptr(fusion_state);
    v.truth_count = static_cast<int32_t>(truth_utc_micros.size());
    v.truth_utc_micros = ptr(truth_utc_micros);
    v.truth_flags = ptr(truth_flags);
    v.truth_lat = ptr(truth_lat);
    v.truth_lon = ptr(truth_lon);
    v.truth_height = ptr(truth_height);
    v.truth_ve = ptr(truth_ve);
    v.truth_vn = ptr(truth_vn);
    v.truth_vu = ptr(truth_vu);
    v.truth_roll = ptr(truth_roll);
    v.truth_pitch = ptr(truth_pitch);
    v.truth_heading = ptr(truth_heading);
    v.options = options;
    return v;
  }
};

extern "C" {

RTK_API int32_t rtk_accuracy_evaluate(
    const RtkEvalInput* input,
    RtkEvalResult** out_result,
    char* err_buf,
    size_t err_cap) {
  if (!input || !out_result) return RTK_ERR_INVALID_ARG;
  try {
    std::string err;
    const int32_t rc = evaluate_impl(*input, out_result, err);
    if (rc != RTK_OK) rtk::write_err(err_buf, err_cap, err);
    return rc;
  } catch (const std::exception& e) {
    rtk::write_err(err_buf, err_cap, e.what());
    return RTK_ERR_INTERNAL;
  } catch (...) {
    rtk::write_err(err_buf, err_cap, "Unknown accuracy evaluation error");
    return RTK_ERR_INTERNAL;
  }
}

RTK_API void rtk_accuracy_result_free(RtkEvalResult* r) {
  if (!r) return;
  rtk_free(r->point_indices);
  rtk_free(r->utc_micros);
  rtk_free(r->truth_micros);
  rtk_free(r->truth_flags);
  rtk_free(r->truth_values);
  rtk_free(r->vector_flags);
  rtk_free(r->vector_values);
  if (r->layers) {
    for (int32_t i = 0; i < r->layer_count; ++i) {
      rtk_free(r->layers[i].record_indices);
    }
    rtk_free(r->layers);
  }
  rtk_free(r->unmatched_point_indices);
  rtk_free(r->unmatched_reason_codes);
  rtk_free(r);
}

RTK_API RtkAccuracyJob* rtk_accuracy_job_start(const RtkEvalInput* input) {
  if (!input) return nullptr;
  try {
    OwnedEvalInput owned = OwnedEvalInput::from_raw(*input);
    auto* job = new RtkAccuracyJob();
    job->worker = std::thread([job, owned = std::move(owned)]() {
      std::string err;
      RtkEvalResult* res = nullptr;
      try {
        const RtkEvalInput v = owned.view();
        const int32_t rc = evaluate_impl(v, &res, err);
        if (rc == RTK_OK) {
          {
            std::lock_guard<std::mutex> lock(job->mutex);
            job->result = res;
          }
          job->state.store(RTK_JOB_DONE, std::memory_order_release);
        } else {
          rtk_accuracy_result_free(res);
          {
            std::lock_guard<std::mutex> lock(job->mutex);
            job->err_msg = std::move(err);
          }
          job->state.store(RTK_JOB_ERROR, std::memory_order_release);
        }
      } catch (const std::exception& e) {
        rtk_accuracy_result_free(res);
        {
          std::lock_guard<std::mutex> lock(job->mutex);
          job->err_msg = e.what();
        }
        job->state.store(RTK_JOB_ERROR, std::memory_order_release);
      } catch (...) {
        rtk_accuracy_result_free(res);
        {
          std::lock_guard<std::mutex> lock(job->mutex);
          job->err_msg = "Unknown accuracy evaluation error";
        }
        job->state.store(RTK_JOB_ERROR, std::memory_order_release);
      }
    });
    return job;
  } catch (...) {
    return nullptr;
  }
}

RTK_API int32_t rtk_accuracy_job_poll(
    RtkAccuracyJob* job,
    char* err_buf,
    size_t err_cap) {
  if (!job) return RTK_JOB_ERROR;
  const int32_t st = job->state.load(std::memory_order_acquire);
  if (st == RTK_JOB_ERROR) {
    std::lock_guard<std::mutex> lock(job->mutex);
    rtk::write_err(err_buf, err_cap, job->err_msg);
  }
  return st;
}

RTK_API RtkEvalResult* rtk_accuracy_job_take_result(RtkAccuracyJob* job) {
  if (!job) return nullptr;
  std::lock_guard<std::mutex> lock(job->mutex);
  RtkEvalResult* res = job->result;
  job->result = nullptr;
  return res;
}

RTK_API void rtk_accuracy_job_destroy(RtkAccuracyJob* job) {
  if (!job) return;
  if (job->worker.joinable()) job->worker.join();
  if (job->result) rtk_accuracy_result_free(job->result);
  delete job;
}

}  // extern "C"
