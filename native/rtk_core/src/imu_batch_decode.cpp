#include "rtk_internal.hpp"

#include <atomic>
#include <charconv>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace {

constexpr uint32_t kRawImuMask =
    RTK_IMU_BIT0_AX | RTK_IMU_BIT0_AY | RTK_IMU_BIT0_AZ |
    RTK_IMU_BIT0_WX | RTK_IMU_BIT0_WY | RTK_IMU_BIT0_WZ;
constexpr uint32_t kMagMask =
    RTK_IMU_BIT0_MX | RTK_IMU_BIT0_MY | RTK_IMU_BIT0_MZ;

inline bool has_nav_payload(const RtkImuFrame& d) {
  return (d.bits1 & RTK_IMU_BIT1_FUSION_STATE) ||
         (d.bits1 & RTK_IMU_BIT1_GNSS_STATE) ||
         (d.bits0 & (RTK_IMU_BIT0_LAT | RTK_IMU_BIT0_LON | RTK_IMU_BIT0_ALT |
                     RTK_IMU_BIT0_VE | RTK_IMU_BIT0_VN | RTK_IMU_BIT0_VU |
                     RTK_IMU_BIT0_PITCH | RTK_IMU_BIT0_ROLL | RTK_IMU_BIT0_YAW |
                     RTK_IMU_BIT0_Q0 | RTK_IMU_BIT0_Q1 | RTK_IMU_BIT0_Q2 |
                     RTK_IMU_BIT0_Q3));
}

inline void append_cstr(std::string& out, const char* s) {
  out.append(s, std::strlen(s));
}

inline void append_u64(std::string& out, uint64_t v) {
  char buf[24];
  auto [ptr, ec] = std::to_chars(buf, buf + sizeof(buf), v);
  if (ec == std::errc()) out.append(buf, static_cast<size_t>(ptr - buf));
}

inline void append_u64_padded(std::string& out, uint64_t v, int width) {
  char buf[24];
  auto [ptr, ec] = std::to_chars(buf, buf + sizeof(buf), v);
  if (ec != std::errc()) return;
  const int len = static_cast<int>(ptr - buf);
  if (len < width) out.append(static_cast<size_t>(width - len), '0');
  out.append(buf, static_cast<size_t>(len));
}

inline void append_int(std::string& out, int64_t v) {
  char buf[24];
  auto [ptr, ec] = std::to_chars(buf, buf + sizeof(buf), v);
  if (ec == std::errc()) out.append(buf, static_cast<size_t>(ptr - buf));
}

/* Locale-independent fast fixed-decimal formatter matching Dart's
 * `val.toStringAsFixed(precision).padLeft(min_width)` without printf overhead. */
inline void append_fixed_fast(std::string& out, double val, int precision,
                              int min_width) {
  static constexpr uint64_t kPow10[] = {
      1ULL, 10ULL, 100ULL, 1000ULL, 10000ULL, 100000ULL,
      1000000ULL, 10000000ULL, 100000000ULL, 1000000000ULL, 10000000000ULL};
  if (std::isfinite(val) && precision >= 0 && precision <= 10 &&
      std::abs(val) < 1e8) {
    char tmp[64];
    char* p = tmp;
    const bool neg = std::signbit(val);
    const double abs_val = neg ? -val : val;
    const uint64_t scale = kPow10[precision];
    // Fast round-half-away-from-zero matching Dart/snprintf decimal semantics closely
    const double scaled = abs_val * static_cast<double>(scale);
    if (scaled < 9e18) {
      const uint64_t rounded = static_cast<uint64_t>(std::floor(scaled + 0.5));
      const uint64_t ipart = rounded / scale;
      const uint64_t fpart = rounded % scale;
      if (neg) *p++ = '-';
      auto [iptr, iec] = std::to_chars(p, tmp + sizeof(tmp), ipart);
      if (iec == std::errc()) {
        p = iptr;
        if (precision > 0) {
          *p++ = '.';
          char fbuf[16];
          auto [fptr, fec] = std::to_chars(fbuf, fbuf + sizeof(fbuf), fpart);
          if (fec == std::errc()) {
            const int flen = static_cast<int>(fptr - fbuf);
            for (int z = flen; z < precision; ++z) *p++ = '0';
            std::memcpy(p, fbuf, static_cast<size_t>(flen));
            p += flen;
          }
        }
        const int total_len = static_cast<int>(p - tmp);
        if (total_len < min_width) {
          out.append(static_cast<size_t>(min_width - total_len), ' ');
        }
        out.append(tmp, static_cast<size_t>(total_len));
        return;
      }
    }
  }
  // Fallback for huge / non-finite / high-precision edge cases.
  char fmt[24];
  std::snprintf(fmt, sizeof(fmt), "%%%d.%df", min_width, precision);
  char buf[96];
  const int n = std::snprintf(buf, sizeof(buf), fmt, val);
  if (n > 0) out.append(buf, static_cast<size_t>(n));
}

inline void append_fixed_opt(std::string& out, bool present, double v) {
  out.push_back(',');
  if (present) append_fixed_fast(out, v, 6, 10);
}

static int32_t run_decode_impl(
    const char* input_path,
    const char* output_path,
    const RtkImuDecodeOptions& opts,
    std::atomic<int64_t>* processed_atomic,
    std::atomic<int64_t>* total_atomic,
    std::atomic<bool>* cancel_atomic,
    std::string& err_msg) {
  if (!input_path || !output_path) {
    err_msg = "Invalid path argument";
    return RTK_ERR_INVALID_ARG;
  }

  const int64_t total_bytes = rtk::file_size_utf8(input_path);
  if (total_atomic) total_atomic->store(total_bytes > 0 ? total_bytes : 0);

  std::FILE* fin = rtk::open_file_utf8(input_path, "rb");
  if (!fin) {
    err_msg = std::string("Cannot open input file: ") + input_path;
    return RTK_ERR_IO;
  }
  std::FILE* fout = rtk::open_file_utf8(output_path, "wb");
  if (!fout) {
    std::fclose(fin);
    err_msg = std::string("Cannot open output file: ") + output_path;
    return RTK_ERR_IO;
  }

  std::vector<uint8_t> in_buf(256 * 1024);
  std::string out_buf;
  out_buf.reserve(512 * 1024 + 4096);

  append_cstr(out_buf, opts.decode_only_navigation_frames
                           ? "GPSWeek,GPSSow"
                           : "GPSWeek,GPSSow,gx,gy,gz,ax,ay,az");
  if (opts.output_tid) append_cstr(out_buf, ",tid");
  if (opts.output_euler) append_cstr(out_buf, ",pitch,roll,yaw");
  if (opts.output_quat) append_cstr(out_buf, ",q0,q1,q2,q3");
  if (opts.output_pos) append_cstr(out_buf, ",lat,lon,alt");
  if (opts.output_vel) append_cstr(out_buf, ",ve,vn,vu");
  if (opts.output_status) append_cstr(out_buf, ",fusionState,gnssState");
  if (opts.output_temp) append_cstr(out_buf, ",tempImu");
  if (opts.output_mag) append_cstr(out_buf, ",mx_uT,my_uT,mz_uT");
  out_buf.push_back('\n');

  rtk::ImuParserCore parser;
  bool is_compensating = false;
  int recovery_frames = 0;
  int32_t last_tid = -1;
  bool has_last_dt = false;
  int64_t last_orig_us = 0;
  int64_t last_comp_us = 0;
  int64_t processed = 0;
  bool io_error = false;
  bool cancelled = false;

  auto flush_out = [&]() -> bool {
    if (out_buf.empty()) return true;
    const size_t written = std::fwrite(out_buf.data(), 1, out_buf.size(), fout);
    const bool ok = (written == out_buf.size());
    out_buf.clear();
    return ok;
  };

  while (true) {
    if (cancel_atomic && cancel_atomic->load(std::memory_order_relaxed)) {
      cancelled = true;
      break;
    }
    const size_t nread = std::fread(in_buf.data(), 1, in_buf.size(), fin);
    if (nread == 0) {
      if (std::ferror(fin)) {
        err_msg = "Failed reading input file";
        io_error = true;
      }
      break;
    }

    parser.feed_fn(in_buf.data(), nread, [&](const RtkImuFrame& d) {
      const bool has_raw_imu = (d.bits0 & kRawImuMask) != 0;
      const bool has_mag = (d.bits0 & kMagMask) == kMagMask;
      const bool has_nav = has_nav_payload(d);

      if (opts.decode_only_navigation_frames) {
        if (!has_nav && !(opts.output_mag && has_mag)) return;
      } else {
        if (!has_raw_imu && !(opts.output_mag && has_mag)) return;
      }

      const int year = (d.bits1 & RTK_IMU_BIT1_UTC_YEAR) ? d.utc_year : 0;
      const int month = (d.bits1 & RTK_IMU_BIT1_UTC_MONTH) ? d.utc_month : 0;
      const int day = (d.bits1 & RTK_IMU_BIT1_UTC_DAY) ? d.utc_day : 0;
      const int hour = (d.bits1 & RTK_IMU_BIT1_UTC_HOUR) ? d.utc_hour : 0;
      const int min = (d.bits1 & RTK_IMU_BIT1_UTC_MIN) ? d.utc_min : 0;
      const int sec = (d.bits1 & RTK_IMU_BIT1_UTC_SEC) ? d.utc_sec : 0;
      const int64_t sub_raw = rtk::imu_utc_subsecond_usec(d);
      const int64_t sub_us = sub_raw >= 0 ? sub_raw : 0;

      const bool has_gps_time = (d.bits1 & RTK_IMU_BIT1_GPS_WEEK) &&
                                (d.bits1 & RTK_IMU_BIT1_GPS_TOW_NANOS);
      if (!has_gps_time &&
          (year < 1980 || month < 1 || month > 12 || day < 1 || day > 31)) {
        return;
      }

      int64_t orig_us = 0;
      int64_t comp_us = 0;
      if (!has_gps_time || has_raw_imu) {
        orig_us = rtk::utc_to_micros(year, month, day, hour, min, sec, sub_us);
        comp_us = orig_us;
      }

      if (has_raw_imu && !has_gps_time && opts.use_tid_compensation &&
          last_tid != -1 && has_last_dt) {
        const int32_t cur_tid = (d.bits1 & RTK_IMU_BIT1_TID) ? d.tid : 0;
        int32_t diff_tid = (cur_tid - last_tid) % 60000;
        if (diff_tid < 0) diff_tid += 60000;

        const double elapsed_sec = diff_tid / 100.0;
        const double orig_diff_sec =
            static_cast<double>(orig_us - last_orig_us) / 1000000.0;
        const int32_t fs =
            (d.bits1 & RTK_IMU_BIT1_FUSION_STATE) ? d.fusion_state : 0;

        if (!is_compensating) {
          if (fs == 5 && std::abs(orig_diff_sec - elapsed_sec) > 0.5) {
            is_compensating = true;
            recovery_frames = 0;
          }
        } else {
          if (fs == 4 && std::abs(orig_diff_sec - elapsed_sec) < 0.5) {
            ++recovery_frames;
            if (recovery_frames >= 1100) {
              is_compensating = false;
              recovery_frames = 0;
            }
          } else {
            recovery_frames = 0;
          }
        }
        if (is_compensating) {
          comp_us =
              last_comp_us + static_cast<int64_t>(std::llround(elapsed_sec * 1e6));
        }
      }

      if (has_raw_imu) {
        last_tid = (d.bits1 & RTK_IMU_BIT1_TID) ? d.tid : 0;
        last_orig_us = orig_us;
        last_comp_us = comp_us;
        has_last_dt = true;
      }

      if (has_gps_time) {
        const uint64_t tow = d.gps_tow_nanos;
        append_int(out_buf, d.gps_week);
        out_buf.push_back(',');
        append_u64(out_buf, tow / 1000000000ULL);
        out_buf.push_back('.');
        append_u64_padded(out_buf, tow % 1000000000ULL, 9);
      } else {
        const int64_t gps_us = comp_us + 18LL * rtk::kMicrosPerSecond;
        const int64_t diff_us = gps_us - rtk::kGpsEpochUnixMicros;
        const int64_t diff_days = diff_us / rtk::kMicrosPerDay;
        const int64_t gps_week = diff_days / 7;
        const int64_t sow_us = diff_us - gps_week * 7LL * rtk::kMicrosPerDay;
        append_int(out_buf, gps_week);
        out_buf.push_back(',');
        if (sow_us >= 0) {
          append_u64(out_buf, static_cast<uint64_t>(sow_us) / 1000000ULL);
          out_buf.push_back('.');
          append_u64_padded(out_buf, static_cast<uint64_t>(sow_us) % 1000000ULL, 6);
        } else {
          append_fixed_fast(out_buf, static_cast<double>(sow_us) / 1e6, 6, 0);
        }
      }

      if (!opts.decode_only_navigation_frames) {
        append_fixed_opt(out_buf, (d.bits0 & RTK_IMU_BIT0_WX) != 0, d.wx);
        append_fixed_opt(out_buf, (d.bits0 & RTK_IMU_BIT0_WY) != 0, d.wy);
        append_fixed_opt(out_buf, (d.bits0 & RTK_IMU_BIT0_WZ) != 0, d.wz);
        append_fixed_opt(out_buf, (d.bits0 & RTK_IMU_BIT0_AX) != 0, d.ax);
        append_fixed_opt(out_buf, (d.bits0 & RTK_IMU_BIT0_AY) != 0, d.ay);
        append_fixed_opt(out_buf, (d.bits0 & RTK_IMU_BIT0_AZ) != 0, d.az);
      }
      if (opts.output_tid) {
        out_buf.push_back(',');
        const int32_t tid = (d.bits1 & RTK_IMU_BIT1_TID) ? d.tid : 0;
        if (tid >= 0) {
          append_u64_padded(out_buf, static_cast<uint64_t>(tid), 5);
        } else {
          append_int(out_buf, tid);
        }
      }
      if (opts.output_euler) {
        out_buf.push_back(',');
        append_fixed_fast(out_buf, (d.bits0 & RTK_IMU_BIT0_PITCH) ? d.pitch : 0.0, 5, 11);
        out_buf.push_back(',');
        append_fixed_fast(out_buf, (d.bits0 & RTK_IMU_BIT0_ROLL) ? d.roll : 0.0, 5, 11);
        out_buf.push_back(',');
        append_fixed_fast(out_buf, (d.bits0 & RTK_IMU_BIT0_YAW) ? d.yaw : 0.0, 5, 11);
      }
      if (opts.output_quat) {
        out_buf.push_back(',');
        append_fixed_fast(out_buf, (d.bits0 & RTK_IMU_BIT0_Q0) ? d.q0 : 0.0, 6, 9);
        out_buf.push_back(',');
        append_fixed_fast(out_buf, (d.bits0 & RTK_IMU_BIT0_Q1) ? d.q1 : 0.0, 6, 9);
        out_buf.push_back(',');
        append_fixed_fast(out_buf, (d.bits0 & RTK_IMU_BIT0_Q2) ? d.q2 : 0.0, 6, 9);
        out_buf.push_back(',');
        append_fixed_fast(out_buf, (d.bits0 & RTK_IMU_BIT0_Q3) ? d.q3 : 0.0, 6, 9);
      }
      if (opts.output_pos) {
        out_buf.push_back(',');
        append_fixed_fast(out_buf, (d.bits0 & RTK_IMU_BIT0_LAT) ? d.lat : 0.0, 10, 16);
        out_buf.push_back(',');
        append_fixed_fast(out_buf, (d.bits0 & RTK_IMU_BIT0_LON) ? d.lon : 0.0, 10, 15);
        out_buf.push_back(',');
        append_fixed_fast(out_buf, (d.bits0 & RTK_IMU_BIT0_ALT) ? d.alt : 0.0, 3, 9);
      }
      if (opts.output_vel) {
        out_buf.push_back(',');
        append_fixed_fast(out_buf, (d.bits0 & RTK_IMU_BIT0_VE) ? d.ve : 0.0, 3, 7);
        out_buf.push_back(',');
        append_fixed_fast(out_buf, (d.bits0 & RTK_IMU_BIT0_VN) ? d.vn : 0.0, 3, 7);
        out_buf.push_back(',');
        append_fixed_fast(out_buf, (d.bits0 & RTK_IMU_BIT0_VU) ? d.vu : 0.0, 3, 7);
      }
      if (opts.output_status) {
        out_buf.push_back(',');
        append_int(out_buf, (d.bits1 & RTK_IMU_BIT1_FUSION_STATE)
                                ? d.fusion_state
                                : 0);
        out_buf.push_back(',');
        append_int(out_buf,
                   (d.bits1 & RTK_IMU_BIT1_GNSS_STATE) ? d.gnss_state : 0);
      }
      if (opts.output_temp) {
        out_buf.push_back(',');
        append_fixed_fast(out_buf, (d.bits0 & RTK_IMU_BIT0_TEMP_IMU) ? d.temp_imu : 0.0, 2, 7);
      }
      if (opts.output_mag) {
        append_fixed_opt(out_buf, (d.bits0 & RTK_IMU_BIT0_MX) != 0, d.mx);
        append_fixed_opt(out_buf, (d.bits0 & RTK_IMU_BIT0_MY) != 0, d.my);
        append_fixed_opt(out_buf, (d.bits0 & RTK_IMU_BIT0_MZ) != 0, d.mz);
      }
      out_buf.push_back('\n');
    });

    processed += static_cast<int64_t>(nread);
    if (out_buf.size() >= 512 * 1024) {
      if (!flush_out()) {
        err_msg = "Failed writing output CSV";
        io_error = true;
        break;
      }
    }
    if (processed_atomic) {
      processed_atomic->store(processed, std::memory_order_relaxed);
    }
  }

  if (!io_error && !cancelled) {
    if (!flush_out() || std::fflush(fout) != 0) {
      err_msg = "Failed flushing output CSV";
      io_error = true;
    }
  }

  std::fclose(fin);
  std::fclose(fout);

  if (cancelled) return RTK_ERR_CANCELLED;
  if (io_error) return RTK_ERR_IO;
  return RTK_OK;
}

}  // namespace

struct RtkDecodeJob {
  std::atomic<int32_t> state{RTK_JOB_RUNNING};
  std::atomic<int64_t> processed_bytes{0};
  std::atomic<int64_t> total_bytes{0};
  std::atomic<bool> cancel_requested{false};
  std::mutex err_mutex;
  std::string err_msg;
  std::thread worker;
};

extern "C" {

RTK_API int32_t rtk_imu_decode_file_sync(
    const char* input_path_utf8,
    const char* output_path_utf8,
    const RtkImuDecodeOptions* opts,
    char* err_buf,
    size_t err_cap) {
  if (!opts) {
    rtk::write_err(err_buf, err_cap, "Null decode options");
    return RTK_ERR_INVALID_ARG;
  }
  try {
    std::string err;
    const int32_t rc = run_decode_impl(
        input_path_utf8, output_path_utf8, *opts,
        nullptr, nullptr, nullptr, err);
    if (rc != RTK_OK) rtk::write_err(err_buf, err_cap, err);
    return rc;
  } catch (const std::exception& e) {
    rtk::write_err(err_buf, err_cap, e.what());
    return RTK_ERR_INTERNAL;
  } catch (...) {
    rtk::write_err(err_buf, err_cap, "Unknown decode error");
    return RTK_ERR_INTERNAL;
  }
}

RTK_API RtkDecodeJob* rtk_decode_job_start(
    const char* input_path_utf8,
    const char* output_path_utf8,
    const RtkImuDecodeOptions* opts) {
  if (!input_path_utf8 || !output_path_utf8 || !opts) return nullptr;
  try {
    auto* job = new RtkDecodeJob();
    std::string in_path(input_path_utf8);
    std::string out_path(output_path_utf8);
    RtkImuDecodeOptions opt_copy = *opts;
    job->worker = std::thread([job, in_path = std::move(in_path),
                               out_path = std::move(out_path), opt_copy]() {
      std::string err;
      try {
        const int32_t rc = run_decode_impl(
            in_path.c_str(), out_path.c_str(), opt_copy,
            &job->processed_bytes, &job->total_bytes,
            &job->cancel_requested, err);
        if (rc == RTK_OK) {
          job->state.store(RTK_JOB_DONE, std::memory_order_release);
        } else if (rc == RTK_ERR_CANCELLED) {
          job->state.store(RTK_JOB_CANCELLED, std::memory_order_release);
        } else {
          {
            std::lock_guard<std::mutex> lock(job->err_mutex);
            job->err_msg = std::move(err);
          }
          job->state.store(RTK_JOB_ERROR, std::memory_order_release);
        }
      } catch (const std::exception& e) {
        {
          std::lock_guard<std::mutex> lock(job->err_mutex);
          job->err_msg = e.what();
        }
        job->state.store(RTK_JOB_ERROR, std::memory_order_release);
      } catch (...) {
        {
          std::lock_guard<std::mutex> lock(job->err_mutex);
          job->err_msg = "Unknown decode error";
        }
        job->state.store(RTK_JOB_ERROR, std::memory_order_release);
      }
    });
    return job;
  } catch (...) {
    return nullptr;
  }
}

RTK_API int32_t rtk_decode_job_poll(
    RtkDecodeJob* job,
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
    std::lock_guard<std::mutex> lock(job->err_mutex);
    rtk::write_err(err_buf, err_cap, job->err_msg);
  }
  return st;
}

RTK_API void rtk_decode_job_cancel(RtkDecodeJob* job) {
  if (!job) return;
  job->cancel_requested.store(true, std::memory_order_relaxed);
}

RTK_API void rtk_decode_job_destroy(RtkDecodeJob* job) {
  if (!job) return;
  job->cancel_requested.store(true, std::memory_order_relaxed);
  if (job->worker.joinable()) job->worker.join();
  delete job;
}

}  // extern "C"
