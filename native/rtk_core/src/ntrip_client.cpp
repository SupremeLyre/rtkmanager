#include "rtk_internal.hpp"
#include "tls_socket.hpp"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

namespace {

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

struct StrList {
  std::string buf;
  std::vector<int32_t> off;
  std::vector<int32_t> len;

  void add(std::string_view s) {
    off.push_back(static_cast<int32_t>(buf.size()));
    len.push_back(static_cast<int32_t>(s.size()));
    buf.append(s.data(), s.size());
  }

  void clear() {
    buf.clear();
    off.clear();
    len.clear();
  }

  void swap(StrList& other) {
    buf.swap(other.buf);
    off.swap(other.off);
    len.swap(other.len);
  }
};

std::string build_ntrip_request(
    const std::string& mountpoint,
    const std::string& user,
    const std::string& password) {
  std::string req;
  req.reserve(128 + mountpoint.size() + user.size() + password.size());
  req += "GET /" + mountpoint + " HTTP/1.0\r\n";
  req += "User-Agent: NTRIP FlutterClient/1.0\r\n";
  if (!user.empty()) {
    req += "Authorization: Basic " + base64_encode(user + ":" + password) + "\r\n";
  }
  req += "\r\n";
  return req;
}

bool is_whole_second_gga(const char* gga, size_t len, std::string& out_time) {
  std::string_view sv(gga, len);
  if (sv.find('*') == std::string_view::npos) return false;
  const size_t c1 = sv.find(',');
  if (c1 == std::string_view::npos) return false;
  const size_t c2 = sv.find(',', c1 + 1);
  if (c2 == std::string_view::npos) return false;
  const std::string_view t = sv.substr(c1 + 1, c2 - c1 - 1);
  if (t.empty()) return false;
  const size_t dot = t.find('.');
  if (dot != std::string_view::npos) {
    if (dot + 1 >= t.size()) return false;
    for (size_t i = dot + 1; i < t.size(); ++i) {
      if (t[i] != '0') return false;
    }
  }
  out_time.assign(t.data(), t.size());
  return true;
}

}  // namespace

struct RtkNtripMpJob {
  std::atomic<int32_t> state{RTK_JOB_RUNNING};
  rtk::TlsSocket socket;
  std::thread worker;
  std::mutex mu;
  StrList mountpoints;
  StrList logs;
  StrList out_mp;
  StrList out_logs;
  bool took_done = false;

  void log(std::string_view msg) {
    std::lock_guard<std::mutex> lock(mu);
    logs.add(msg);
  }
};

struct RtkNtripClient {
  rtk::TlsSocket socket;
  std::thread worker;
  std::atomic<bool> stop_flag{false};
  std::atomic<bool> connected{false};
  std::atomic<bool> emit_rtcm_to_dart{false};

  std::mutex route_mu;
  std::vector<RtkSerialPort*> output_serials;
  std::FILE* output_fp = nullptr;
  std::vector<char> output_buf;
  RtkSerialPort* gga_serial = nullptr;
  RtkSerialPort* gga_imu_serial = nullptr;

  // Protected by gga_mu:
  std::mutex gga_mu;
  RtkGgaExtractor* gga_extractor = nullptr;
  std::string last_gga_time;
  std::string last_imu_gga_time;

  std::mutex out_mu;
  bool connect_finished = false;
  bool connect_ok = false;
  std::string connect_err;
  StrList pending_logs;
  std::vector<uint8_t> pending_rtcm;

  // Reusable poll buffers:
  StrList out_logs;
  std::vector<uint8_t> out_rtcm;
  std::string out_connect_err;

  RtkNtripClient() {
    gga_extractor = rtk_gga_extractor_create();
  }

  ~RtkNtripClient() {
    disconnect_internal();
    clear_routes_internal();
    rtk_gga_extractor_destroy(gga_extractor);
  }

  void push_log(std::string_view msg) {
    std::lock_guard<std::mutex> lock(out_mu);
    pending_logs.add(msg);
  }

  void close_output_file_locked() {
    if (output_fp) {
      std::fflush(output_fp);
      std::fclose(output_fp);
      output_fp = nullptr;
    }
    output_buf.clear();
  }

  void detach_gga_hooks() {
    RtkSerialPort* gs = nullptr;
    RtkSerialPort* is = nullptr;
    {
      std::lock_guard<std::mutex> lock(route_mu);
      gs = gga_serial;
      is = gga_imu_serial;
      gga_serial = nullptr;
      gga_imu_serial = nullptr;
    }
    if (gs) rtk::internal_serial_remove_raw_hook(gs, this);
    if (is) rtk::internal_serial_remove_imu_hook(is, this);
  }

  void clear_routes_internal() {
    detach_gga_hooks();
    std::lock_guard<std::mutex> lock(route_mu);
    output_serials.clear();
    close_output_file_locked();
  }

  void route_rtcm(const uint8_t* data, size_t len) {
    if (len == 0) return;
    std::vector<RtkSerialPort*> targets;
    {
      std::lock_guard<std::mutex> lock(route_mu);
      targets = output_serials;
      if (output_fp) {
        if (std::fwrite(data, 1, len, output_fp) != len) {
          push_log("写入数据失败: RTCM 文件写入异常");
          close_output_file_locked();
        }
      }
    }
    for (RtkSerialPort* port : targets) {
      if (port && rtk_serial_is_open(port) && !rtk_serial_is_fw_locked(port)) {
        int32_t written = 0;
        char err[128]{};
        if (rtk_serial_write(port, data, len, &written, err, sizeof(err)) != RTK_OK && err[0]) {
          push_log(std::string("写入数据失败: ") + err);
        }
      }
    }
    if (emit_rtcm_to_dart.load(std::memory_order_acquire)) {
      std::lock_guard<std::mutex> lock(out_mu);
      if (pending_rtcm.size() < 4u * 1024u * 1024u) {
        pending_rtcm.insert(pending_rtcm.end(), data, data + len);
      }
    }
  }

  static void on_gga_raw(const uint8_t* data, size_t len, void* ctx) {
    auto* self = static_cast<RtkNtripClient*>(ctx);
    if (!self->connected.load(std::memory_order_acquire)) return;
    std::vector<std::string> to_send;
    {
      std::lock_guard<std::mutex> lock(self->gga_mu);
      const char* buf = nullptr;
      const int32_t* offs = nullptr;
      const int32_t* lens = nullptr;
      int32_t count = 0;
      if (rtk_gga_extractor_feed(self->gga_extractor, data, len, &buf, &offs, &lens, &count) == RTK_OK) {
        for (int32_t i = 0; i < count; ++i) {
          std::string t;
          if (is_whole_second_gga(buf + offs[i], static_cast<size_t>(lens[i]), t) &&
              t != self->last_gga_time) {
            self->last_gga_time = std::move(t);
            to_send.emplace_back(buf + offs[i], static_cast<size_t>(lens[i]));
          }
        }
      }
    }
    for (const auto& gga : to_send) {
      rtk_ntrip_send_gga(self, gga.data(), gga.size());
    }
  }

  static void on_gga_imu(const RtkImuFrame& frame, void* ctx) {
    auto* self = static_cast<RtkNtripClient*>(ctx);
    if (!self->connected.load(std::memory_order_acquire)) return;
    if ((frame.bits0 & (RTK_IMU_BIT0_LAT | RTK_IMU_BIT0_LON)) !=
        (RTK_IMU_BIT0_LAT | RTK_IMU_BIT0_LON)) {
      return;
    }
    if (frame.lat == 0.0 || frame.lon == 0.0) return;
    const int64_t sub = rtk::imu_utc_subsecond_usec(frame);
    const bool whole_sec = (sub == 0) || (sub < 0 && (frame.bits1 & RTK_IMU_BIT1_UTC_SEC));
    if (!whole_sec) return;
    const std::string key = std::to_string(frame.utc_hour) + ":" +
                            std::to_string(frame.utc_min) + ":" +
                            std::to_string(frame.utc_sec);
    {
      std::lock_guard<std::mutex> lock(self->gga_mu);
      if (key == self->last_imu_gga_time) return;
      self->last_imu_gga_time = key;
    }
    char gga[256]{};
    const int32_t n = rtk_imu_format_gga(&frame, gga, sizeof(gga));
    if (n > 0) {
      rtk_ntrip_send_gga(self, gga, static_cast<size_t>(n));
    }
  }

  void disconnect_internal() {
    stop_flag.store(true, std::memory_order_release);
    socket.cancel();
    if (worker.joinable()) {
      worker.join();
    }
    socket.close();
    const bool was_connected = connected.exchange(false, std::memory_order_acq_rel);
    if (was_connected) {
      push_log("已断开连接");
    }
  }
};

extern "C" {

RTK_API int32_t rtk_imu_format_gga(
    const RtkImuFrame* frame,
    char* out_buf,
    size_t out_cap) {
  if (!frame || !out_buf || out_cap < 128) return 0;
  if ((frame->bits0 & (RTK_IMU_BIT0_LAT | RTK_IMU_BIT0_LON)) !=
      (RTK_IMU_BIT0_LAT | RTK_IMU_BIT0_LON)) {
    out_buf[0] = '\0';
    return 0;
  }
  const int hh = (frame->bits1 & RTK_IMU_BIT1_UTC_HOUR) ? frame->utc_hour : 0;
  const int mm = (frame->bits1 & RTK_IMU_BIT1_UTC_MIN) ? frame->utc_min : 0;
  const int ss = (frame->bits1 & RTK_IMU_BIT1_UTC_SEC) ? frame->utc_sec : 0;
  const int64_t sub = rtk::imu_utc_subsecond_usec(*frame);
  const int cs = sub >= 0 ? static_cast<int>(sub / 10000) : 0;

  const double abs_lat = std::fabs(frame->lat);
  const int lat_deg = static_cast<int>(std::floor(abs_lat));
  const double lat_min = (abs_lat - lat_deg) * 60.0;
  const char ns = frame->lat >= 0.0 ? 'N' : 'S';

  const double abs_lon = std::fabs(frame->lon);
  const int lon_deg = static_cast<int>(std::floor(abs_lon));
  const double lon_min = (abs_lon - lon_deg) * 60.0;
  const char ew = frame->lon >= 0.0 ? 'E' : 'W';

  int status = (frame->bits1 & RTK_IMU_BIT1_GNSS_STATE) ? frame->gnss_state : 0;
  if ((status < 1 || status > 5) && (frame->bits1 & RTK_IMU_BIT1_FUSION_STATE) &&
      frame->fusion_state == 5) {
    status = 6;
  } else if (status == 0) {
    status = 6;
  }
  const double alt = (frame->bits0 & RTK_IMU_BIT0_ALT) ? frame->alt : 0.0;

  char core[192];
  const int core_len = std::snprintf(
      core, sizeof(core),
      "GNGGA,%02d%02d%02d.%02d,%02d%010.7f,%c,%03d%010.7f,%c,%d,12,1.0,%.3f,M,0.0,M,,",
      hh, mm, ss, cs, lat_deg, lat_min, ns, lon_deg, lon_min, ew, status, alt);
  if (core_len <= 0 || static_cast<size_t>(core_len) >= sizeof(core)) return 0;

  uint8_t ck = 0;
  for (int i = 0; i < core_len; ++i) {
    ck ^= static_cast<uint8_t>(core[i]);
  }
  const int full_len = std::snprintf(out_buf, out_cap, "$%s*%02X\r\n", core, ck);
  if (full_len <= 0 || static_cast<size_t>(full_len) >= out_cap) return 0;
  return full_len;
}

RTK_API RtkNtripMpJob* rtk_ntrip_mp_job_start(
    const char* host_utf8,
    int32_t port,
    int32_t timeout_ms) {
  if (!host_utf8 || !*host_utf8 || port <= 0) return nullptr;
  try {
    auto* job = new RtkNtripMpJob();
    const std::string host = host_utf8;
    const int32_t to = timeout_ms > 0 ? timeout_ms : 5000;
    job->worker = std::thread([job, host, port, to]() {
      try {
        job->log("正在连接 " + host + ":" + std::to_string(port) + " 获取挂载点列表...");
        std::string err;
        if (!job->socket.connect(host, port, false, to, err)) {
          job->log("获取挂载点失败: " + err);
          job->state.store(RTK_JOB_ERROR, std::memory_order_release);
          return;
        }
        const std::string req =
            "GET / HTTP/1.0\r\n"
            "User-Agent: NTRIP FlutterClient/1.0\r\n"
            "Accept: */*\r\n"
            "Connection: close\r\n\r\n";
        job->log("发送请求:\n" + req.substr(0, req.size() - 4));
        if (!job->socket.send_all(reinterpret_cast<const uint8_t*>(req.data()), req.size(), to, err)) {
          job->log("获取挂载点失败: " + err);
          job->socket.close();
          job->state.store(RTK_JOB_ERROR, std::memory_order_release);
          return;
        }
        std::string resp;
        uint8_t buf[8192];
        while (resp.size() < 2u * 1024u * 1024u) {
          const int got = job->socket.recv_some(buf, sizeof(buf), to, err);
          if (got > 0) {
            resp.append(reinterpret_cast<const char*>(buf), static_cast<size_t>(got));
            continue;
          }
          break;
        }
        job->socket.close();
        job->log("收到响应 (原始数据):\n" + resp);
        int count = 0;
        size_t pos = 0;
        while (pos < resp.size()) {
          size_t nl = resp.find('\n', pos);
          if (nl == std::string::npos) nl = resp.size();
          size_t end = nl;
          if (end > pos && resp[end - 1] == '\r') --end;
          std::string_view line(resp.data() + pos, end - pos);
          if (line.rfind("STR;", 0) == 0) {
            const size_t s1 = line.find(';');
            const size_t s2 = line.find(';', s1 + 1);
            if (s1 != std::string_view::npos) {
              const std::string_view mp =
                  (s2 == std::string_view::npos) ? line.substr(s1 + 1) : line.substr(s1 + 1, s2 - s1 - 1);
              std::lock_guard<std::mutex> lock(job->mu);
              job->mountpoints.add(mp);
              ++count;
            }
          }
          pos = nl + 1;
        }
        job->log("解析成功: 找到 " + std::to_string(count) + " 个挂载点");
        job->state.store(RTK_JOB_DONE, std::memory_order_release);
      } catch (...) {
        job->log("获取挂载点失败: 内部异常");
        job->state.store(RTK_JOB_ERROR, std::memory_order_release);
      }
    });
    return job;
  } catch (...) {
    return nullptr;
  }
}

RTK_API int32_t rtk_ntrip_mp_job_poll(
    RtkNtripMpJob* job,
    const char** out_mp_buf,
    const int32_t** out_mp_offsets,
    const int32_t** out_mp_lengths,
    int32_t* out_mp_count,
    const char** out_log_buf,
    const int32_t** out_log_offsets,
    const int32_t** out_log_lengths,
    int32_t* out_log_count) {
  if (!job) return RTK_JOB_ERROR;
  const int32_t st = job->state.load(std::memory_order_acquire);
  {
    std::lock_guard<std::mutex> lock(job->mu);
    job->out_logs.swap(job->logs);
    job->logs.clear();
    if (st != RTK_JOB_RUNNING && !job->took_done) {
      job->out_mp.swap(job->mountpoints);
      job->mountpoints.clear();
      job->took_done = true;
    } else {
      job->out_mp.clear();
    }
  }
  if (out_mp_buf) *out_mp_buf = job->out_mp.buf.empty() ? nullptr : job->out_mp.buf.data();
  if (out_mp_offsets) *out_mp_offsets = job->out_mp.off.empty() ? nullptr : job->out_mp.off.data();
  if (out_mp_lengths) *out_mp_lengths = job->out_mp.len.empty() ? nullptr : job->out_mp.len.data();
  if (out_mp_count) *out_mp_count = static_cast<int32_t>(job->out_mp.len.size());

  if (out_log_buf) *out_log_buf = job->out_logs.buf.empty() ? nullptr : job->out_logs.buf.data();
  if (out_log_offsets) *out_log_offsets = job->out_logs.off.empty() ? nullptr : job->out_logs.off.data();
  if (out_log_lengths) *out_log_lengths = job->out_logs.len.empty() ? nullptr : job->out_logs.len.data();
  if (out_log_count) *out_log_count = static_cast<int32_t>(job->out_logs.len.size());
  return st;
}

RTK_API void rtk_ntrip_mp_job_destroy(RtkNtripMpJob* job) {
  if (!job) return;
  job->socket.cancel();
  if (job->worker.joinable()) job->worker.join();
  delete job;
}

RTK_API RtkNtripClient* rtk_ntrip_create(void) {
  try {
    return new RtkNtripClient();
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_ntrip_destroy(RtkNtripClient* client) {
  delete client;
}

RTK_API int32_t rtk_ntrip_connect(
    RtkNtripClient* client,
    const char* host_utf8,
    int32_t port,
    const char* mountpoint_utf8,
    const char* user_utf8,
    const char* password_utf8,
    int32_t timeout_ms) {
  if (!client || !host_utf8 || !*host_utf8 || port <= 0) return RTK_ERR_INVALID_ARG;
  if (client->connected.load(std::memory_order_acquire)) return RTK_OK;
  client->disconnect_internal();

  const std::string host = host_utf8;
  const std::string mp = mountpoint_utf8 ? mountpoint_utf8 : "";
  const std::string user = user_utf8 ? user_utf8 : "";
  const std::string pass = password_utf8 ? password_utf8 : "";
  const int32_t to = timeout_ms > 0 ? timeout_ms : 5000;

  client->stop_flag.store(false, std::memory_order_release);
  {
    std::lock_guard<std::mutex> lock(client->out_mu);
    client->connect_finished = false;
    client->connect_ok = false;
    client->connect_err.clear();
  }
  client->push_log("正在连接到 " + mp + " (" + host + ":" + std::to_string(port) + ")...");

  client->worker = std::thread([client, host, port, mp, user, pass, to]() {
    try {
      std::string err;
      if (!client->socket.connect(host, port, false, to, err)) {
        client->push_log("连接异常: " + err);
        std::lock_guard<std::mutex> lock(client->out_mu);
        client->connect_finished = true;
        client->connect_ok = false;
        client->connect_err = err;
        return;
      }
      client->push_log("发送登录请求...");
      const std::string req = build_ntrip_request(mp, user, pass);
      if (!client->socket.send_all(reinterpret_cast<const uint8_t*>(req.data()), req.size(), to, err)) {
        client->push_log("NTRIP 连接错误: " + err);
        client->socket.close();
        std::lock_guard<std::mutex> lock(client->out_mu);
        client->connect_finished = true;
        client->connect_ok = false;
        client->connect_err = err;
        return;
      }

      uint8_t buf[16384];
      std::string header;
      bool authed = false;
      while (!client->stop_flag.load(std::memory_order_acquire)) {
        const int got = client->socket.recv_some(buf, sizeof(buf), 500, err);
        if (got == -2) continue;
        if (got == 0) {
          client->push_log("NTRIP 连接已关闭");
          break;
        }
        if (got < 0) {
          if (!client->stop_flag.load(std::memory_order_acquire)) {
            client->push_log("NTRIP 连接错误: " + err);
          }
          break;
        }
        if (!authed) {
          header.append(reinterpret_cast<const char*>(buf), static_cast<size_t>(got));
          if (header.find("ICY 200 OK") != std::string::npos ||
              header.find("HTTP/1.0 200 OK") != std::string::npos ||
              header.find("HTTP/1.1 200 OK") != std::string::npos) {
            authed = true;
            client->connected.store(true, std::memory_order_release);
            {
              std::lock_guard<std::mutex> lock(client->out_mu);
              client->connect_finished = true;
              client->connect_ok = true;
            }
            client->push_log("登录成功 (200 OK)");
            const size_t sep = header.find("\r\n\r\n");
            if (sep != std::string::npos && sep + 4 < header.size()) {
              client->route_rtcm(
                  reinterpret_cast<const uint8_t*>(header.data() + sep + 4),
                  header.size() - (sep + 4));
            }
            header.clear();
          } else if (header.find("\r\n\r\n") != std::string::npos || header.size() >= 4096) {
            client->push_log("登录失败，服务器响应:\n" + header);
            std::lock_guard<std::mutex> lock(client->out_mu);
            client->connect_finished = true;
            client->connect_ok = false;
            client->connect_err = "登录失败";
            break;
          }
        } else {
          client->route_rtcm(buf, static_cast<size_t>(got));
        }
      }
      client->socket.close();
      if (client->connected.exchange(false, std::memory_order_acq_rel)) {
        client->push_log("已断开连接");
      }
      std::lock_guard<std::mutex> lock(client->out_mu);
      if (!client->connect_finished) {
        client->connect_finished = true;
        client->connect_ok = false;
        client->connect_err = "连接已关闭";
      }
    } catch (...) {
      client->socket.close();
      client->connected.store(false, std::memory_order_release);
      client->push_log("NTRIP 连接异常");
      std::lock_guard<std::mutex> lock(client->out_mu);
      client->connect_finished = true;
      client->connect_ok = false;
      client->connect_err = "NTRIP 连接异常";
    }
  });
  return RTK_OK;
}

RTK_API void rtk_ntrip_disconnect(RtkNtripClient* client) {
  if (!client) return;
  client->disconnect_internal();
}

RTK_API int32_t rtk_ntrip_is_connected(RtkNtripClient* client) {
  return (client && client->connected.load(std::memory_order_acquire)) ? 1 : 0;
}

RTK_API int32_t rtk_ntrip_send_gga(
    RtkNtripClient* client,
    const char* gga_utf8,
    size_t len) {
  if (!client || !gga_utf8 || len == 0) return RTK_ERR_INVALID_ARG;
  if (!client->connected.load(std::memory_order_acquire)) return RTK_ERR_IO;
  std::string msg(gga_utf8, len);
  std::string display = msg;
  while (!display.empty() && (display.back() == '\r' || display.back() == '\n')) {
    display.pop_back();
  }
  if (msg.size() < 2 || msg[msg.size() - 2] != '\r' || msg[msg.size() - 1] != '\n') {
    msg += "\r\n";
  }
  std::string err;
  if (!client->socket.send_all(reinterpret_cast<const uint8_t*>(msg.data()), msg.size(), 2000, err)) {
    client->push_log("GGA 发送失败: " + err);
    return RTK_ERR_IO;
  }
  client->push_log("GGA 发送成功: " + display);
  return RTK_OK;
}

RTK_API void rtk_ntrip_clear_routes(RtkNtripClient* client) {
  if (!client) return;
  client->clear_routes_internal();
}

RTK_API void rtk_ntrip_add_output_serial(RtkNtripClient* client, RtkSerialPort* port) {
  if (!client || !port) return;
  std::lock_guard<std::mutex> lock(client->route_mu);
  if (std::find(client->output_serials.begin(), client->output_serials.end(), port) ==
      client->output_serials.end()) {
    client->output_serials.push_back(port);
  }
}

RTK_API int32_t rtk_ntrip_set_output_file(
    RtkNtripClient* client,
    const char* path_utf8,
    char* err_buf,
    size_t err_cap) {
  if (!client) return RTK_ERR_INVALID_ARG;
  std::lock_guard<std::mutex> lock(client->route_mu);
  client->close_output_file_locked();
  if (!path_utf8 || !*path_utf8) return RTK_OK;
  std::FILE* fp = rtk::open_file_utf8(path_utf8, "ab");
  if (!fp) {
    rtk::write_err(err_buf, err_cap, "无法打开输出文件");
    return RTK_ERR_IO;
  }
  client->output_buf.resize(65536);
  std::setvbuf(fp, client->output_buf.data(), _IOFBF, client->output_buf.size());
  client->output_fp = fp;
  return RTK_OK;
}

RTK_API void rtk_ntrip_attach_gga_serial(RtkNtripClient* client, RtkSerialPort* port) {
  if (!client) return;
  RtkSerialPort* prev = nullptr;
  {
    std::lock_guard<std::mutex> lock(client->route_mu);
    prev = client->gga_serial;
    client->gga_serial = port;
  }
  if (prev) rtk::internal_serial_remove_raw_hook(prev, client);
  {
    std::lock_guard<std::mutex> lock(client->gga_mu);
    rtk_gga_extractor_reset(client->gga_extractor);
    client->last_gga_time.clear();
  }
  if (port) {
    rtk::internal_serial_add_raw_hook(port, client, &RtkNtripClient::on_gga_raw, client);
  }
}

RTK_API void rtk_ntrip_attach_gga_imu_serial(RtkNtripClient* client, RtkSerialPort* port) {
  if (!client) return;
  RtkSerialPort* prev = nullptr;
  {
    std::lock_guard<std::mutex> lock(client->route_mu);
    prev = client->gga_imu_serial;
    client->gga_imu_serial = port;
  }
  if (prev) rtk::internal_serial_remove_imu_hook(prev, client);
  {
    std::lock_guard<std::mutex> lock(client->gga_mu);
    client->last_imu_gga_time.clear();
  }
  if (port) {
    rtk::internal_serial_add_imu_hook(port, client, &RtkNtripClient::on_gga_imu, client);
  }
}

RTK_API void rtk_ntrip_set_emit_rtcm_to_dart(RtkNtripClient* client, int32_t enabled) {
  if (!client) return;
  client->emit_rtcm_to_dart.store(enabled != 0, std::memory_order_release);
}

RTK_API int32_t rtk_ntrip_poll(RtkNtripClient* client, RtkNtripPollResult* out_result) {
  if (!client || !out_result) return RTK_ERR_INVALID_ARG;
  std::memset(out_result, 0, sizeof(*out_result));
  out_result->connected = client->connected.load(std::memory_order_acquire) ? 1 : 0;
  {
    std::lock_guard<std::mutex> lock(client->out_mu);
    if (client->connect_finished) {
      out_result->connect_finished = 1;
      out_result->connect_ok = client->connect_ok ? 1 : 0;
      client->out_connect_err.swap(client->connect_err);
      client->connect_err.clear();
      client->connect_finished = false;
    } else {
      client->out_connect_err.clear();
    }
    client->out_logs.swap(client->pending_logs);
    client->pending_logs.clear();
    client->out_rtcm.swap(client->pending_rtcm);
    client->pending_rtcm.clear();
  }
  out_result->connect_err = client->out_connect_err.empty() ? nullptr : client->out_connect_err.c_str();
  out_result->connect_err_len = client->out_connect_err.size();
  out_result->log_buf = client->out_logs.buf.empty() ? nullptr : client->out_logs.buf.data();
  out_result->log_offsets = client->out_logs.off.empty() ? nullptr : client->out_logs.off.data();
  out_result->log_lengths = client->out_logs.len.empty() ? nullptr : client->out_logs.len.data();
  out_result->log_count = static_cast<int32_t>(client->out_logs.len.size());
  out_result->rtcm_data = client->out_rtcm.empty() ? nullptr : client->out_rtcm.data();
  out_result->rtcm_len = client->out_rtcm.size();
  return RTK_OK;
}

}  // extern "C"
