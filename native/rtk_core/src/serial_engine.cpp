#include "rtk_internal.hpp"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#ifdef _WIN32
  #ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
  #endif
  #include <windows.h>
  #include <winreg.h>
#elif !defined(__ANDROID__)
  #include <cerrno>
  #include <dirent.h>
  #include <fcntl.h>
  #include <poll.h>
  #include <sys/ioctl.h>
  #include <termios.h>
  #include <unistd.h>
  #ifdef __APPLE__
    #include <IOKit/serial/ioss.h>
  #endif
  #ifdef __linux__
    #include <asm/termbits.h>
    // Avoid conflict between <termios.h> and <asm/termbits.h> on some glibc versions.
    #ifndef TCGETS2
      #define TCGETS2 _IOR('T', 0x2A, struct termios2)
    #endif
    #ifndef TCSETS2
      #define TCSETS2 _IOW('T', 0x2B, struct termios2)
    #endif
    #ifndef BOTHER
      #define BOTHER 0010000
    #endif
  #endif
#endif

namespace {

inline int64_t steady_us() {
  using namespace std::chrono;
  return duration_cast<microseconds>(steady_clock::now().time_since_epoch()).count();
}

inline int64_t wall_epoch_us() {
  using namespace std::chrono;
  return duration_cast<microseconds>(system_clock::now().time_since_epoch()).count();
}

struct HookEntry {
  void* owner = nullptr;
  rtk::SerialRawHook raw_cb = nullptr;
  rtk::SerialImuHook imu_cb = nullptr;
  void* ctx = nullptr;
};

#ifdef _WIN32
int parse_com_number(const std::string& name) {
  if (name.size() < 4) return -1;
  if ((name[0] != 'C' && name[0] != 'c') ||
      (name[1] != 'O' && name[1] != 'o') ||
      (name[2] != 'M' && name[2] != 'm')) {
    return -1;
  }
  int num = 0;
  for (size_t i = 3; i < name.size(); ++i) {
    if (name[i] < '0' || name[i] > '9') return -1;
    num = num * 10 + (name[i] - '0');
  }
  return num;
}

std::string wide_to_utf8(const wchar_t* w) {
  if (!w || !*w) return {};
  const int len = WideCharToMultiByte(CP_UTF8, 0, w, -1, nullptr, 0, nullptr, nullptr);
  if (len <= 1) return {};
  std::string out(static_cast<size_t>(len - 1), '\0');
  WideCharToMultiByte(CP_UTF8, 0, w, -1, out.data(), len, nullptr, nullptr);
  return out;
}

std::string format_win32_error(DWORD code) {
  char buf[256]{};
  DWORD n = FormatMessageA(
      FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
      nullptr, code, 0, buf, static_cast<DWORD>(sizeof(buf) - 1), nullptr);
  if (n == 0) return "Win32 error " + std::to_string(code);
  while (n > 0 && (buf[n - 1] == '\r' || buf[n - 1] == '\n' || buf[n - 1] == ' ')) --n;
  return std::string(buf, n);
}

bool apply_win32_dcb(HANDLE h, int32_t baud, bool rts, bool dtr, std::string& err) {
  DCB dcb{};
  dcb.DCBlength = sizeof(DCB);
  if (!GetCommState(h, &dcb)) {
    err = format_win32_error(GetLastError());
    return false;
  }
  dcb.BaudRate = static_cast<DWORD>(baud);
  dcb.ByteSize = 8;
  dcb.StopBits = ONESTOPBIT;
  dcb.Parity = NOPARITY;
  dcb.fBinary = TRUE;
  dcb.fParity = FALSE;
  dcb.fOutxCtsFlow = FALSE;
  dcb.fOutxDsrFlow = FALSE;
  dcb.fDsrSensitivity = FALSE;
  dcb.fOutX = FALSE;
  dcb.fInX = FALSE;
  dcb.fErrorChar = FALSE;
  dcb.fNull = FALSE;
  dcb.fAbortOnError = FALSE;
  dcb.fRtsControl = rts ? RTS_CONTROL_ENABLE : RTS_CONTROL_DISABLE;
  dcb.fDtrControl = dtr ? DTR_CONTROL_ENABLE : DTR_CONTROL_DISABLE;
  if (!SetCommState(h, &dcb)) {
    err = format_win32_error(GetLastError());
    return false;
  }
  return true;
}
#endif

}  // namespace

struct RtkSerialPort {
  std::atomic<bool> open{false};
  std::atomic<bool> is_virtual{false};
  std::atomic<bool> fw_locked{false};
  std::atomic<int32_t> baud_rate{115200};
  std::atomic<bool> rts{false};
  std::atomic<bool> dtr{false};
  std::atomic<uint32_t> consumers{0};
  std::atomic<int64_t> rx_bytes{0};
  std::atomic<int64_t> tx_bytes{0};
  std::atomic<bool> stop_reader{false};

  std::mutex hooks_mu;
  std::atomic<uint32_t> hook_count{0};
  std::vector<HookEntry> raw_hooks;
  std::vector<HookEntry> imu_hooks;
  rtk::SerialRawHook fw_rx_hook = nullptr;
  rtk::SerialErrHook fw_err_hook = nullptr;
  void* fw_ctx = nullptr;

  std::mutex save_mu;
  std::FILE* save_fp = nullptr;
  std::vector<char> save_buf;

  // Protected by rx_mu:
  std::mutex rx_mu;
  rtk::ImuParserCore imu_parser;
  RtkImuHistory* imu_history = nullptr;
  RtkSatelliteTracker* sat_tracker = nullptr;
  std::vector<uint8_t> sat_line_accum;
  int64_t sat_revision = 0;
  int64_t sat_last_update_ms = 0;
  std::vector<RtkSatelliteRecord> out_sats;
  int32_t out_sat_counts[6]{};
  std::vector<uint8_t> line_accum;
  std::vector<uint8_t> pending_raw;
  std::string pending_lines;
  std::vector<int32_t> pending_line_off;
  std::vector<int32_t> pending_line_len;
  std::vector<RtkImuFrame> pending_imu;
  bool has_pending_err = false;
  std::string pending_err;
  bool pending_port_closed = false;

  // Reusable poll-out buffers (owned by Dart caller thread during poll):
  std::vector<uint8_t> out_raw;
  std::string out_lines;
  std::vector<int32_t> out_line_off;
  std::vector<int32_t> out_line_len;
  std::vector<RtkImuFrame> out_imu;
  std::string out_err;

  // Reader thread & OS handle:
  std::thread reader_thread;
  std::mutex io_mu;

#ifdef _WIN32
  HANDLE handle = INVALID_HANDLE_VALUE;
  HANDLE cancel_event = nullptr;
#elif !defined(__ANDROID__)
  int fd = -1;
  int cancel_pipe[2] = {-1, -1};
#endif

  RtkSerialPort() {
    imu_history = rtk_imu_history_create(12000, 30);
    sat_tracker = rtk_satellite_tracker_create();
    pending_imu.reserve(512);
#ifdef _WIN32
    cancel_event = CreateEventW(nullptr, TRUE, FALSE, nullptr);
#elif !defined(__ANDROID__)
    if (::pipe(cancel_pipe) == 0) {
      ::fcntl(cancel_pipe[0], F_SETFL, O_NONBLOCK);
      ::fcntl(cancel_pipe[1], F_SETFL, O_NONBLOCK);
    }
#endif
  }

  ~RtkSerialPort() {
    close_internal();
    rtk_satellite_tracker_destroy(sat_tracker);
    rtk_imu_history_destroy(imu_history);
#ifdef _WIN32
    if (cancel_event) CloseHandle(cancel_event);
#elif !defined(__ANDROID__)
    if (cancel_pipe[0] >= 0) ::close(cancel_pipe[0]);
    if (cancel_pipe[1] >= 0) ::close(cancel_pipe[1]);
#endif
  }

  void stop_save_internal() {
    std::lock_guard<std::mutex> lock(save_mu);
    if (save_fp) {
      std::fflush(save_fp);
      std::fclose(save_fp);
      save_fp = nullptr;
    }
    save_buf.clear();
  }

  void process_lines_locked(const uint8_t* data, size_t len) {
    if (len == 0) return;
    line_accum.insert(line_accum.end(), data, data + len);
    size_t last = 0;
    const size_t total = line_accum.size();
    for (size_t i = 0; i < total; ++i) {
      if (line_accum[i] == '\n') {
        size_t s = last;
        size_t e = i + 1;
        while (s < e && (line_accum[s] == ' ' || line_accum[s] == '\t' ||
                         line_accum[s] == '\r' || line_accum[s] == '\n')) {
          ++s;
        }
        while (e > s && (line_accum[e - 1] == ' ' || line_accum[e - 1] == '\t' ||
                         line_accum[e - 1] == '\r' || line_accum[e - 1] == '\n')) {
          --e;
        }
        if (e > s) {
          pending_line_off.push_back(static_cast<int32_t>(pending_lines.size()));
          pending_line_len.push_back(static_cast<int32_t>(e - s));
          pending_lines.append(reinterpret_cast<const char*>(line_accum.data() + s), e - s);
        }
        last = i + 1;
      }
    }
    if (last > 0) {
      line_accum.erase(line_accum.begin(), line_accum.begin() + static_cast<ptrdiff_t>(last));
    }
    if (line_accum.size() > 4096) {
      line_accum.erase(line_accum.begin(), line_accum.end() - 1024);
    }
  }

  void process_satellite_lines_locked(const uint8_t* data, size_t len) {
    if (!sat_tracker || len == 0) return;
    sat_line_accum.insert(sat_line_accum.end(), data, data + len);
    size_t last = 0;
    const size_t total = sat_line_accum.size();
    int64_t now_ms = 0;
    for (size_t i = 0; i < total; ++i) {
      if (sat_line_accum[i] == '\n') {
        size_t s = last;
        size_t e = i + 1;
        while (s < e && (sat_line_accum[s] == ' ' || sat_line_accum[s] == '\t' ||
                         sat_line_accum[s] == '\r' || sat_line_accum[s] == '\n')) {
          ++s;
        }
        while (e > s && (sat_line_accum[e - 1] == ' ' || sat_line_accum[e - 1] == '\t' ||
                         sat_line_accum[e - 1] == '\r' || sat_line_accum[e - 1] == '\n')) {
          --e;
        }
        if (e > s + 3) {
          std::string_view line(reinterpret_cast<const char*>(sat_line_accum.data() + s), e - s);
          if (line.find("GSV") != std::string_view::npos) {
            if (now_ms == 0) now_ms = wall_epoch_us() / 1000LL;
            if (rtk_satellite_tracker_process_gsv(sat_tracker, line.data(), line.size(), now_ms) != 0) {
              ++sat_revision;
              sat_last_update_ms = now_ms;
            }
          }
        }
        last = i + 1;
      }
    }
    if (last > 0) {
      sat_line_accum.erase(sat_line_accum.begin(), sat_line_accum.begin() + static_cast<ptrdiff_t>(last));
    }
    if (sat_line_accum.size() > 4096) {
      sat_line_accum.erase(sat_line_accum.begin(), sat_line_accum.end() - 1024);
    }
  }

  void handle_rx_bytes(const uint8_t* data, size_t len) {
    if (!data || len == 0) return;
    rx_bytes.fetch_add(static_cast<int64_t>(len), std::memory_order_relaxed);

    if (fw_locked.load(std::memory_order_acquire)) {
      rtk::SerialRawHook cb = nullptr;
      void* ctx = nullptr;
      {
        std::lock_guard<std::mutex> lock(hooks_mu);
        cb = fw_rx_hook;
        ctx = fw_ctx;
      }
      if (cb) {
        cb(data, len, ctx);
        return;
      }
      // Dart-managed exclusive RX lock: only deliver raw bytes.
      std::lock_guard<std::mutex> lock(rx_mu);
      pending_raw.insert(pending_raw.end(), data, data + len);
      return;
    }

    // Direct C++ file save (zero Dart bounce).
    {
      std::lock_guard<std::mutex> lock(save_mu);
      if (save_fp) {
        if (std::fwrite(data, 1, len, save_fp) != len) {
          std::fclose(save_fp);
          save_fp = nullptr;
        }
      }
    }

    // Direct C++ raw hooks (e.g. NTRIP GGA extractor).
    std::vector<HookEntry> raw_copy;
    std::vector<HookEntry> imu_copy;
    if (hook_count.load(std::memory_order_acquire) != 0) {
      {
        std::lock_guard<std::mutex> lock(hooks_mu);
        raw_copy = raw_hooks;
        imu_copy = imu_hooks;
      }
      for (const auto& h : raw_copy) {
        if (h.raw_cb) h.raw_cb(data, len, h.ctx);
      }
    }

    const uint32_t mask = consumers.load(std::memory_order_acquire);
    const bool need_imu =
        (mask & (RTK_SERIAL_CONSUMER_IMU_EVENTS | RTK_SERIAL_CONSUMER_IMU_HISTORY)) != 0 ||
        !imu_copy.empty();

    std::vector<RtkImuFrame> parsed_frames;
    {
      std::lock_guard<std::mutex> lock(rx_mu);
      if (mask & RTK_SERIAL_CONSUMER_RAW) {
        if (pending_raw.size() < 32u * 1024u * 1024u) {
          pending_raw.insert(pending_raw.end(), data, data + len);
        }
      }
      if (mask & RTK_SERIAL_CONSUMER_LINE) {
        process_lines_locked(data, len);
      }
      if (mask & RTK_SERIAL_CONSUMER_SATELLITE) {
        process_satellite_lines_locked(data, len);
      }
      if (need_imu) {
        const int64_t arr_us = steady_us();
        const int64_t now_us = wall_epoch_us();
        imu_parser.feed_fn(data, len, [&](const RtkImuFrame& frame) {
          if (mask & RTK_SERIAL_CONSUMER_IMU_HISTORY) {
            rtk_imu_history_add_frame(imu_history, &frame, arr_us, now_us);
          }
          if (mask & RTK_SERIAL_CONSUMER_IMU_EVENTS) {
            if (pending_imu.size() < 100000) {
              pending_imu.push_back(frame);
            }
          }
          if (!imu_copy.empty()) {
            parsed_frames.push_back(frame);
          }
        });
      }
    }

    if (!parsed_frames.empty()) {
      for (const auto& frame : parsed_frames) {
        for (const auto& h : imu_copy) {
          if (h.imu_cb) h.imu_cb(frame, h.ctx);
        }
      }
    }
  }

  void handle_rx_error(const std::string& msg) {
    rtk::SerialErrHook fw_err = nullptr;
    void* ctx = nullptr;
    {
      std::lock_guard<std::mutex> lock(hooks_mu);
      fw_err = fw_err_hook;
      ctx = fw_ctx;
    }
    if (fw_err) {
      fw_err(msg.data(), msg.size(), ctx);
    }
    {
      std::lock_guard<std::mutex> lock(rx_mu);
      has_pending_err = true;
      pending_err = msg;
      pending_port_closed = true;
    }
    open.store(false, std::memory_order_release);
  }

  void reader_loop() {
#ifdef _WIN32
    uint8_t buf[16384];
    OVERLAPPED ov{};
    ov.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    while (!stop_reader.load(std::memory_order_acquire)) {
      DWORD bytes_read = 0;
      ResetEvent(ov.hEvent);
      BOOL ok = FALSE;
      {
        HANDLE h = handle;
        if (h == INVALID_HANDLE_VALUE) break;
        ok = ReadFile(h, buf, sizeof(buf), &bytes_read, &ov);
      }
      if (!ok) {
        const DWORD err = GetLastError();
        if (err == ERROR_IO_PENDING) {
          HANDLE waits[2] = {ov.hEvent, cancel_event};
          const DWORD w = WaitForMultipleObjects(2, waits, FALSE, INFINITE);
          if (w == WAIT_OBJECT_0 + 1) {
            CancelIoEx(handle, &ov);
            GetOverlappedResult(handle, &ov, &bytes_read, TRUE);
            break;
          }
          if (w == WAIT_OBJECT_0) {
            if (!GetOverlappedResult(handle, &ov, &bytes_read, FALSE)) {
              const DWORD oerr = GetLastError();
              if (oerr == ERROR_OPERATION_ABORTED) break;
              handle_rx_error(format_win32_error(oerr));
              break;
            }
          } else {
            break;
          }
        } else if (err == ERROR_OPERATION_ABORTED) {
          break;
        } else {
          handle_rx_error(format_win32_error(err));
          break;
        }
      }
      if (bytes_read > 0) {
        handle_rx_bytes(buf, bytes_read);
      }
    }
    if (ov.hEvent) CloseHandle(ov.hEvent);
#elif !defined(__ANDROID__)
    uint8_t buf[16384];
    while (!stop_reader.load(std::memory_order_acquire)) {
      struct pollfd pfds[2]{};
      pfds[0].fd = fd;
      pfds[0].events = POLLIN;
      pfds[1].fd = cancel_pipe[0];
      pfds[1].events = POLLIN;
      const int pr = ::poll(pfds, 2, -1);
      if (pr < 0) {
        if (errno == EINTR) continue;
        handle_rx_error(std::strerror(errno));
        break;
      }
      if (pfds[1].revents & POLLIN) break;
      if (pfds[0].revents & (POLLERR | POLLHUP | POLLNVAL)) {
        const ssize_t n = ::read(fd, buf, sizeof(buf));
        if (n > 0) {
          handle_rx_bytes(buf, static_cast<size_t>(n));
        } else {
          handle_rx_error("Serial port disconnected");
          break;
        }
      } else if (pfds[0].revents & POLLIN) {
        const ssize_t n = ::read(fd, buf, sizeof(buf));
        if (n > 0) {
          handle_rx_bytes(buf, static_cast<size_t>(n));
        } else if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
          handle_rx_error(std::strerror(errno));
          break;
        }
      }
    }
#endif
  }

  void close_internal() {
    stop_save_internal();
    stop_reader.store(true, std::memory_order_release);
#ifdef _WIN32
    if (cancel_event) SetEvent(cancel_event);
    if (handle != INVALID_HANDLE_VALUE) {
      CancelIoEx(handle, nullptr);
    }
    if (reader_thread.joinable()) {
      reader_thread.join();
    }
    std::lock_guard<std::mutex> io_lock(io_mu);
    if (handle != INVALID_HANDLE_VALUE) {
      CloseHandle(handle);
      handle = INVALID_HANDLE_VALUE;
    }
    if (cancel_event) ResetEvent(cancel_event);
#elif !defined(__ANDROID__)
    if (cancel_pipe[1] >= 0) {
      const char b = 1;
      (void)::write(cancel_pipe[1], &b, 1);
    }
    if (reader_thread.joinable()) {
      reader_thread.join();
    }
    std::lock_guard<std::mutex> io_lock(io_mu);
    if (fd >= 0) {
      ::close(fd);
      fd = -1;
    }
    char drain[32];
    while (cancel_pipe[0] >= 0 && ::read(cancel_pipe[0], drain, sizeof(drain)) > 0) {}
#endif
    open.store(false, std::memory_order_release);
    fw_locked.store(false, std::memory_order_release);
    {
      std::lock_guard<std::mutex> lock(rx_mu);
      imu_parser.reset();
      line_accum.clear();
      sat_line_accum.clear();
      if (line_accum.capacity() > 65536) line_accum.shrink_to_fit();
      if (sat_line_accum.capacity() > 65536) sat_line_accum.shrink_to_fit();
    }
  }
};

namespace rtk {

void internal_serial_add_raw_hook(RtkSerialPort* port, void* owner, SerialRawHook cb, void* ctx) {
  if (!port || !owner || !cb) return;
  std::lock_guard<std::mutex> lock(port->hooks_mu);
  port->raw_hooks.push_back(HookEntry{owner, cb, nullptr, ctx});
  port->hook_count.store(static_cast<uint32_t>(port->raw_hooks.size() + port->imu_hooks.size()),
                         std::memory_order_release);
}

void internal_serial_remove_raw_hook(RtkSerialPort* port, void* owner) {
  if (!port || !owner) return;
  std::lock_guard<std::mutex> lock(port->hooks_mu);
  port->raw_hooks.erase(
      std::remove_if(port->raw_hooks.begin(), port->raw_hooks.end(),
                     [&](const HookEntry& e) { return e.owner == owner; }),
      port->raw_hooks.end());
  port->hook_count.store(static_cast<uint32_t>(port->raw_hooks.size() + port->imu_hooks.size()),
                         std::memory_order_release);
}

void internal_serial_add_imu_hook(RtkSerialPort* port, void* owner, SerialImuHook cb, void* ctx) {
  if (!port || !owner || !cb) return;
  std::lock_guard<std::mutex> lock(port->hooks_mu);
  port->imu_hooks.push_back(HookEntry{owner, nullptr, cb, ctx});
  port->hook_count.store(static_cast<uint32_t>(port->raw_hooks.size() + port->imu_hooks.size()),
                         std::memory_order_release);
}

void internal_serial_remove_imu_hook(RtkSerialPort* port, void* owner) {
  if (!port || !owner) return;
  std::lock_guard<std::mutex> lock(port->hooks_mu);
  port->imu_hooks.erase(
      std::remove_if(port->imu_hooks.begin(), port->imu_hooks.end(),
                     [&](const HookEntry& e) { return e.owner == owner; }),
      port->imu_hooks.end());
  port->hook_count.store(static_cast<uint32_t>(port->raw_hooks.size() + port->imu_hooks.size()),
                         std::memory_order_release);
}

void internal_serial_set_fw_hooks(RtkSerialPort* port, SerialRawHook rx_cb, SerialErrHook err_cb, void* ctx) {
  if (!port) return;
  std::lock_guard<std::mutex> lock(port->hooks_mu);
  port->fw_rx_hook = rx_cb;
  port->fw_err_hook = err_cb;
  port->fw_ctx = ctx;
}

void internal_serial_clear_fw_hooks(RtkSerialPort* port) {
  if (!port) return;
  std::lock_guard<std::mutex> lock(port->hooks_mu);
  port->fw_rx_hook = nullptr;
  port->fw_err_hook = nullptr;
  port->fw_ctx = nullptr;
}

}  // namespace rtk

extern "C" {

RTK_API int32_t rtk_serial_list_ports(char* out_buf, size_t out_cap, size_t* out_len) {
  if (out_len) *out_len = 0;
  try {
    std::vector<std::string> ports;
#ifdef _WIN32
    HKEY key = nullptr;
    if (RegOpenKeyExW(HKEY_LOCAL_MACHINE, L"HARDWARE\\DEVICEMAP\\SERIALCOMM", 0, KEY_READ, &key) == ERROR_SUCCESS) {
      DWORD index = 0;
      wchar_t name_buf[256];
      wchar_t data_buf[256];
      for (;;) {
        DWORD name_len = static_cast<DWORD>(std::size(name_buf));
        DWORD data_bytes = static_cast<DWORD>(sizeof(data_buf));
        DWORD type = 0;
        const LONG rc = RegEnumValueW(
            key, index++, name_buf, &name_len, nullptr, &type,
            reinterpret_cast<LPBYTE>(data_buf), &data_bytes);
        if (rc == ERROR_NO_MORE_ITEMS) break;
        if (rc == ERROR_SUCCESS && type == REG_SZ) {
          data_buf[(data_bytes / sizeof(wchar_t)) < std::size(data_buf)
                       ? (data_bytes / sizeof(wchar_t))
                       : (std::size(data_buf) - 1)] = L'\0';
          auto s = wide_to_utf8(data_buf);
          if (!s.empty()) ports.push_back(std::move(s));
        }
      }
      RegCloseKey(key);
    }
    std::sort(ports.begin(), ports.end(), [](const std::string& a, const std::string& b) {
      const int na = parse_com_number(a);
      const int nb = parse_com_number(b);
      if (na >= 0 && nb >= 0) return na < nb;
      return a < b;
    });
#elif defined(__APPLE__)
    DIR* dir = ::opendir("/dev");
    if (dir) {
      while (auto* ent = ::readdir(dir)) {
        std::string_view name(ent->d_name);
        if (name.rfind("cu.", 0) == 0 && name != "cu.debug-console") {
          ports.emplace_back("/dev/" + std::string(name));
        }
      }
      ::closedir(dir);
    }
    std::sort(ports.begin(), ports.end());
#elif defined(__linux__) && !defined(__ANDROID__)
    DIR* dir = ::opendir("/sys/class/tty");
    if (dir) {
      while (auto* ent = ::readdir(dir)) {
        std::string_view name(ent->d_name);
        if (name == "." || name == "..") continue;
        const std::string dev_link = "/sys/class/tty/" + std::string(name) + "/device";
        if (::access(dev_link.c_str(), F_OK) == 0) {
          const std::string path = "/dev/" + std::string(name);
          if (::access(path.c_str(), F_OK) == 0) {
            ports.push_back(path);
          }
        }
      }
      ::closedir(dir);
    }
    std::sort(ports.begin(), ports.end());
#endif
    ports.erase(std::unique(ports.begin(), ports.end()), ports.end());
    std::string joined;
    for (size_t i = 0; i < ports.size(); ++i) {
      if (i > 0) joined.push_back('\n');
      joined.append(ports[i]);
    }
    if (out_len) *out_len = joined.size();
    if (out_buf && out_cap > 0) {
      const size_t n = std::min(joined.size(), out_cap - 1);
      if (n > 0) std::memcpy(out_buf, joined.data(), n);
      out_buf[n] = '\0';
    }
    return RTK_OK;
  } catch (...) {
    return RTK_ERR_INTERNAL;
  }
}

RTK_API RtkSerialPort* rtk_serial_open(
    const char* port_name_utf8,
    int32_t baud_rate,
    int32_t rts,
    int32_t dtr,
    char* err_buf,
    size_t err_cap) {
  if (!port_name_utf8 || !*port_name_utf8) {
    rtk::write_err(err_buf, err_cap, "串口名为空");
    return nullptr;
  }
#ifdef __ANDROID__
  rtk::write_err(err_buf, err_cap, "Android 平台不支持桌面串口");
  return nullptr;
#else
  try {
    auto* port = new RtkSerialPort();
    port->baud_rate.store(baud_rate > 0 ? baud_rate : 115200);
    port->rts.store(rts != 0);
    port->dtr.store(dtr != 0);

#ifdef _WIN32
    std::string full_name = port_name_utf8;
    if (full_name.rfind("\\\\.\\", 0) != 0) {
      full_name = "\\\\.\\" + full_name;
    }
    std::wstring wname = rtk::utf8_to_wide(full_name.c_str());
    HANDLE h = CreateFileW(
        wname.c_str(),
        GENERIC_READ | GENERIC_WRITE,
        0,
        nullptr,
        OPEN_EXISTING,
        FILE_FLAG_OVERLAPPED,
        nullptr);
    if (h == INVALID_HANDLE_VALUE) {
      rtk::write_err(err_buf, err_cap, format_win32_error(GetLastError()));
      delete port;
      return nullptr;
    }
    SetupComm(h, 65536, 65536);
    std::string err;
    if (!apply_win32_dcb(h, port->baud_rate.load(), rts != 0, dtr != 0, err)) {
      rtk::write_err(err_buf, err_cap, err);
      CloseHandle(h);
      delete port;
      return nullptr;
    }
    COMMTIMEOUTS to{};
    to.ReadIntervalTimeout = MAXDWORD;
    to.ReadTotalTimeoutMultiplier = MAXDWORD;
    to.ReadTotalTimeoutConstant = 50;
    to.WriteTotalTimeoutMultiplier = 0;
    to.WriteTotalTimeoutConstant = 0;
    SetCommTimeouts(h, &to);
    PurgeComm(h, PURGE_RXCLEAR | PURGE_TXCLEAR);
    port->handle = h;
#else
    int fd = ::open(port_name_utf8, O_RDWR | O_NOCTTY | O_NONBLOCK);
    if (fd < 0) {
      rtk::write_err(err_buf, err_cap, std::strerror(errno));
      delete port;
      return nullptr;
    }
    struct termios tio{};
    if (::tcgetattr(fd, &tio) != 0) {
      rtk::write_err(err_buf, err_cap, std::strerror(errno));
      ::close(fd);
      delete port;
      return nullptr;
    }
    ::cfmakeraw(&tio);
    tio.c_cflag |= (CLOCAL | CREAD);
    tio.c_cflag &= ~CSIZE;
    tio.c_cflag |= CS8;
    tio.c_cflag &= ~PARENB;
    tio.c_cflag &= ~CSTOPB;
    tio.c_cflag &= ~CRTSCTS;
    tio.c_iflag &= ~(IXON | IXOFF | IXANY);
    if (::tcsetattr(fd, TCSANOW, &tio) != 0) {
      rtk::write_err(err_buf, err_cap, std::strerror(errno));
      ::close(fd);
      delete port;
      return nullptr;
    }
    int modem = 0;
    if (::ioctl(fd, TIOCMGET, &modem) == 0) {
      if (rts != 0) modem |= TIOCM_RTS; else modem &= ~TIOCM_RTS;
      if (dtr != 0) modem |= TIOCM_DTR; else modem &= ~TIOCM_DTR;
      ::ioctl(fd, TIOCMSET, &modem);
    }
    port->fd = fd;
    char baud_err[128]{};
    if (rtk_serial_set_baud_rate(port, port->baud_rate.load(), baud_err, sizeof(baud_err)) != RTK_OK) {
      rtk::write_err(err_buf, err_cap, baud_err);
      ::close(fd);
      port->fd = -1;
      delete port;
      return nullptr;
    }
#endif
    port->stop_reader.store(false, std::memory_order_release);
    port->open.store(true, std::memory_order_release);
    port->reader_thread = std::thread([port]() { port->reader_loop(); });
    return port;
  } catch (...) {
    rtk::write_err(err_buf, err_cap, "打开串口失败");
    return nullptr;
  }
#endif
}

RTK_API RtkSerialPort* rtk_serial_create_virtual(int32_t baud_rate) {
  try {
    auto* port = new RtkSerialPort();
    port->is_virtual.store(true, std::memory_order_release);
    port->baud_rate.store(baud_rate > 0 ? baud_rate : 115200, std::memory_order_release);
    port->open.store(true, std::memory_order_release);
    return port;
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_serial_close(RtkSerialPort* port) {
  if (!port) return;
  port->close_internal();
}

RTK_API void rtk_serial_destroy(RtkSerialPort* port) {
  delete port;
}

RTK_API int32_t rtk_serial_is_open(RtkSerialPort* port) {
  return (port && port->open.load(std::memory_order_acquire)) ? 1 : 0;
}

RTK_API int32_t rtk_serial_baud_rate(RtkSerialPort* port) {
  return port ? port->baud_rate.load(std::memory_order_acquire) : 0;
}

RTK_API int32_t rtk_serial_set_baud_rate(
    RtkSerialPort* port,
    int32_t new_baud,
    char* err_buf,
    size_t err_cap) {
  if (!port || !port->open.load(std::memory_order_acquire)) {
    rtk::write_err(err_buf, err_cap, "串口未打开，无法切换波特率");
    return RTK_ERR_IO;
  }
  if (new_baud <= 0) {
    rtk::write_err(err_buf, err_cap, "无效波特率");
    return RTK_ERR_INVALID_ARG;
  }
  if (port->is_virtual.load(std::memory_order_acquire)) {
    port->baud_rate.store(new_baud, std::memory_order_release);
    return RTK_OK;
  }
#ifdef __ANDROID__
  return RTK_ERR_IO;
#else
  std::lock_guard<std::mutex> io_lock(port->io_mu);
#ifdef _WIN32
  FlushFileBuffers(port->handle);
  std::string err;
  if (!apply_win32_dcb(port->handle, new_baud, port->rts.load(), port->dtr.load(), err)) {
    rtk::write_err(err_buf, err_cap, err);
    return RTK_ERR_IO;
  }
#elif defined(__APPLE__)
  ::tcdrain(port->fd);
  speed_t spd = static_cast<speed_t>(new_baud);
  if (::ioctl(port->fd, IOSSIOSPEED, &spd) != 0) {
    rtk::write_err(err_buf, err_cap, std::strerror(errno));
    return RTK_ERR_IO;
  }
#elif defined(__linux__)
  ::tcdrain(port->fd);
  struct termios2 tio{};
  if (::ioctl(port->fd, TCGETS2, &tio) != 0) {
    rtk::write_err(err_buf, err_cap, std::strerror(errno));
    return RTK_ERR_IO;
  }
  tio.c_cflag &= ~CBAUD;
  tio.c_cflag |= BOTHER;
  tio.c_ispeed = static_cast<unsigned int>(new_baud);
  tio.c_ospeed = static_cast<unsigned int>(new_baud);
  if (::ioctl(port->fd, TCSETS2, &tio) != 0) {
    rtk::write_err(err_buf, err_cap, std::strerror(errno));
    return RTK_ERR_IO;
  }
#endif
  port->baud_rate.store(new_baud, std::memory_order_release);
  return RTK_OK;
#endif
}

RTK_API int32_t rtk_serial_write_blocking(
    RtkSerialPort* port,
    const uint8_t* data,
    size_t len,
    int32_t timeout_ms,
    int32_t* out_written,
    char* err_buf,
    size_t err_cap) {
  if (out_written) *out_written = 0;
  if (!port || !port->open.load(std::memory_order_acquire)) {
    rtk::write_err(err_buf, err_cap, "串口未打开，无法写入数据");
    return RTK_ERR_IO;
  }
  if (!data || len == 0) return RTK_OK;
  if (port->is_virtual.load(std::memory_order_acquire)) {
    port->tx_bytes.fetch_add(static_cast<int64_t>(len), std::memory_order_relaxed);
    if (out_written) *out_written = static_cast<int32_t>(len);
    return RTK_OK;
  }
#ifdef __ANDROID__
  return RTK_ERR_IO;
#else
  std::lock_guard<std::mutex> io_lock(port->io_mu);
  size_t total = 0;
#ifdef _WIN32
  OVERLAPPED ov{};
  ov.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  const DWORD wait_ms = timeout_ms > 0 ? static_cast<DWORD>(timeout_ms) : 1000;
  while (total < len) {
    ResetEvent(ov.hEvent);
    DWORD written = 0;
    const DWORD chunk = static_cast<DWORD>(std::min<size_t>(len - total, 65536));
    if (!WriteFile(port->handle, data + total, chunk, &written, &ov)) {
      const DWORD err = GetLastError();
      if (err == ERROR_IO_PENDING) {
        const DWORD w = WaitForSingleObject(ov.hEvent, wait_ms);
        if (w != WAIT_OBJECT_0) {
          CancelIoEx(port->handle, &ov);
          GetOverlappedResult(port->handle, &ov, &written, TRUE);
          CloseHandle(ov.hEvent);
          rtk::write_err(err_buf, err_cap, "串口写入超时");
          return RTK_ERR_IO;
        }
        if (!GetOverlappedResult(port->handle, &ov, &written, FALSE)) {
          const DWORD oerr = GetLastError();
          CloseHandle(ov.hEvent);
          rtk::write_err(err_buf, err_cap, format_win32_error(oerr));
          return RTK_ERR_IO;
        }
      } else {
        CloseHandle(ov.hEvent);
        rtk::write_err(err_buf, err_cap, format_win32_error(err));
        return RTK_ERR_IO;
      }
    }
    if (written == 0) {
      CloseHandle(ov.hEvent);
      rtk::write_err(err_buf, err_cap, "串口写入失败");
      return RTK_ERR_IO;
    }
    total += written;
  }
  CloseHandle(ov.hEvent);
#else
  const auto deadline = std::chrono::steady_clock::now() +
                        std::chrono::milliseconds(timeout_ms > 0 ? timeout_ms : 1000);
  while (total < len) {
    const ssize_t w = ::write(port->fd, data + total, len - total);
    if (w > 0) {
      total += static_cast<size_t>(w);
      continue;
    }
    if (w < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
      rtk::write_err(err_buf, err_cap, std::strerror(errno));
      return RTK_ERR_IO;
    }
    const auto now = std::chrono::steady_clock::now();
    if (now >= deadline) {
      rtk::write_err(err_buf, err_cap, "串口写入超时");
      return RTK_ERR_IO;
    }
    const auto rem_ms =
        std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count();
    struct pollfd pfd{port->fd, POLLOUT, 0};
    ::poll(&pfd, 1, static_cast<int>(std::max<int64_t>(rem_ms, 1)));
  }
#endif
  port->tx_bytes.fetch_add(static_cast<int64_t>(total), std::memory_order_relaxed);
  if (out_written) *out_written = static_cast<int32_t>(total);
  return RTK_OK;
#endif
}

RTK_API int32_t rtk_serial_write(
    RtkSerialPort* port,
    const uint8_t* data,
    size_t len,
    int32_t* out_written,
    char* err_buf,
    size_t err_cap) {
  if (!port || port->fw_locked.load(std::memory_order_acquire)) {
    if (out_written) *out_written = 0;
    return RTK_OK;
  }
  return rtk_serial_write_blocking(port, data, len, 500, out_written, err_buf, err_cap);
}

RTK_API void rtk_serial_drain_tx(RtkSerialPort* port) {
  if (!port || !port->open.load(std::memory_order_acquire) ||
      port->is_virtual.load(std::memory_order_acquire)) {
    return;
  }
#ifndef __ANDROID__
  std::lock_guard<std::mutex> io_lock(port->io_mu);
#ifdef _WIN32
  FlushFileBuffers(port->handle);
#else
  ::tcdrain(port->fd);
#endif
#endif
}

RTK_API void rtk_serial_flush_input(RtkSerialPort* port) {
  if (!port || !port->open.load(std::memory_order_acquire) ||
      port->is_virtual.load(std::memory_order_acquire)) {
    return;
  }
#ifndef __ANDROID__
  std::lock_guard<std::mutex> io_lock(port->io_mu);
#ifdef _WIN32
  PurgeComm(port->handle, PURGE_RXCLEAR);
#else
  ::tcflush(port->fd, TCIFLUSH);
#endif
#endif
}

RTK_API void rtk_serial_stats(
    RtkSerialPort* port,
    int64_t* out_rx_bytes,
    int64_t* out_tx_bytes) {
  if (out_rx_bytes) *out_rx_bytes = port ? port->rx_bytes.load(std::memory_order_relaxed) : 0;
  if (out_tx_bytes) *out_tx_bytes = port ? port->tx_bytes.load(std::memory_order_relaxed) : 0;
}

RTK_API void rtk_serial_reset_stats(RtkSerialPort* port) {
  if (!port) return;
  port->rx_bytes.store(0, std::memory_order_relaxed);
  port->tx_bytes.store(0, std::memory_order_relaxed);
}

RTK_API int32_t rtk_serial_start_save(
    RtkSerialPort* port,
    const char* path_utf8,
    char* err_buf,
    size_t err_cap) {
  if (!port || !path_utf8 || !*path_utf8) {
    rtk::write_err(err_buf, err_cap, "无效保存路径");
    return RTK_ERR_INVALID_ARG;
  }
  port->stop_save_internal();
  std::FILE* fp = rtk::open_file_utf8(path_utf8, "ab");
  if (!fp) {
    rtk::write_err(err_buf, err_cap, "无法打开保存文件");
    return RTK_ERR_IO;
  }
  std::lock_guard<std::mutex> lock(port->save_mu);
  port->save_buf.resize(65536);
  std::setvbuf(fp, port->save_buf.data(), _IOFBF, port->save_buf.size());
  port->save_fp = fp;
  return RTK_OK;
}

RTK_API void rtk_serial_stop_save(RtkSerialPort* port) {
  if (!port) return;
  port->stop_save_internal();
}

RTK_API int32_t rtk_serial_is_saving(RtkSerialPort* port) {
  if (!port) return 0;
  std::lock_guard<std::mutex> lock(port->save_mu);
  return port->save_fp != nullptr ? 1 : 0;
}

RTK_API int32_t rtk_serial_acquire_fw_lock(RtkSerialPort* port) {
  if (!port || !port->open.load(std::memory_order_acquire)) return 0;
  bool expected = false;
  return port->fw_locked.compare_exchange_strong(expected, true, std::memory_order_acq_rel) ? 1 : 0;
}

RTK_API void rtk_serial_release_fw_lock(RtkSerialPort* port) {
  if (!port) return;
  rtk::internal_serial_clear_fw_hooks(port);
  {
    std::lock_guard<std::mutex> lock(port->rx_mu);
    port->line_accum.clear();
    port->imu_parser.reset();
  }
  port->fw_locked.store(false, std::memory_order_release);
}

RTK_API int32_t rtk_serial_is_fw_locked(RtkSerialPort* port) {
  return (port && port->fw_locked.load(std::memory_order_acquire)) ? 1 : 0;
}

RTK_API void rtk_serial_set_consumers(RtkSerialPort* port, uint32_t mask) {
  if (!port) return;
  port->consumers.store(mask, std::memory_order_release);
}

RTK_API void rtk_serial_inject_rx(RtkSerialPort* port, const uint8_t* data, size_t len) {
  if (!port || !data || len == 0) return;
  port->handle_rx_bytes(data, len);
}

RTK_API int32_t rtk_serial_poll_rx(RtkSerialPort* port, RtkSerialRxBatch* out_batch) {
  if (!port || !out_batch) return RTK_ERR_INVALID_ARG;
  std::memset(out_batch, 0, sizeof(*out_batch));
  {
    std::lock_guard<std::mutex> lock(port->rx_mu);
    port->out_raw.swap(port->pending_raw);
    port->pending_raw.clear();

    port->out_lines.swap(port->pending_lines);
    port->pending_lines.clear();
    port->out_line_off.swap(port->pending_line_off);
    port->pending_line_off.clear();
    port->out_line_len.swap(port->pending_line_len);
    port->pending_line_len.clear();

    port->out_imu.swap(port->pending_imu);
    port->pending_imu.clear();

    out_batch->has_error = port->has_pending_err ? 1 : 0;
    if (port->has_pending_err) {
      port->out_err.swap(port->pending_err);
      port->pending_err.clear();
      port->has_pending_err = false;
    } else {
      port->out_err.clear();
    }
    out_batch->port_closed = port->pending_port_closed ? 1 : 0;
    port->pending_port_closed = false;
  }

  out_batch->raw_data = port->out_raw.empty() ? nullptr : port->out_raw.data();
  out_batch->raw_len = port->out_raw.size();
  out_batch->line_buf = port->out_lines.empty() ? nullptr : port->out_lines.data();
  out_batch->line_offsets = port->out_line_off.empty() ? nullptr : port->out_line_off.data();
  out_batch->line_lengths = port->out_line_len.empty() ? nullptr : port->out_line_len.data();
  out_batch->line_count = static_cast<int32_t>(port->out_line_len.size());
  out_batch->imu_frames = port->out_imu.empty() ? nullptr : port->out_imu.data();
  out_batch->imu_count = static_cast<int32_t>(port->out_imu.size());
  out_batch->error_msg = port->out_err.empty() ? nullptr : port->out_err.c_str();
  out_batch->error_len = port->out_err.size();
  return RTK_OK;
}

RTK_API void rtk_serial_imu_history_clear(RtkSerialPort* port) {
  if (!port) return;
  std::lock_guard<std::mutex> lock(port->rx_mu);
  rtk_imu_history_clear(port->imu_history);
}

RTK_API int32_t rtk_serial_imu_history_query(
    RtkSerialPort* port,
    int32_t kind,
    int32_t seconds,
    const int64_t** out_time_us,
    const double** out_x,
    const double** out_y,
    const double** out_z,
    int32_t* out_count) {
  if (!port) return RTK_ERR_INVALID_ARG;
  std::lock_guard<std::mutex> lock(port->rx_mu);
  return rtk_imu_history_query_window(
      port->imu_history, kind, seconds, out_time_us, out_x, out_y, out_z, out_count);
}

RTK_API double rtk_serial_imu_history_rate(
    RtkSerialPort* port,
    int32_t kind,
    int64_t now_epoch_us) {
  if (!port) return 0.0;
  std::lock_guard<std::mutex> lock(port->rx_mu);
  return rtk_imu_history_rate(port->imu_history, kind, now_epoch_us);
}

RTK_API void rtk_serial_imu_history_meta(
    RtkSerialPort* port,
    RtkImuHistoryMeta* out_meta) {
  if (!port || !out_meta) return;
  std::lock_guard<std::mutex> lock(port->rx_mu);
  rtk_imu_history_meta(port->imu_history, out_meta);
}

RTK_API int32_t rtk_serial_imu_history_decimate_chart(
    RtkSerialPort* port,
    int32_t kind,
    int32_t seconds,
    double plot_left,
    double plot_top,
    double plot_width,
    double plot_height,
    RtkLiveImuChartResult* out_result) {
  if (!port || !out_result || kind < 0 || kind > 2) return RTK_ERR_INVALID_ARG;
  std::lock_guard<std::mutex> lock(port->rx_mu);
  return rtk_imu_history_decimate_chart(
      port->imu_history, kind, seconds, plot_left, plot_top, plot_width, plot_height, out_result);
}

RTK_API void rtk_serial_satellite_clear(RtkSerialPort* port) {
  if (!port || !port->sat_tracker) return;
  std::lock_guard<std::mutex> lock(port->rx_mu);
  rtk_satellite_tracker_clear(port->sat_tracker);
  port->sat_line_accum.clear();
  ++port->sat_revision;
  port->sat_last_update_ms = 0;
}

RTK_API int32_t rtk_serial_satellite_prune_stale(
    RtkSerialPort* port,
    int64_t now_ms,
    int64_t timeout_ms) {
  if (!port || !port->sat_tracker) return 0;
  std::lock_guard<std::mutex> lock(port->rx_mu);
  const int32_t changed = rtk_satellite_tracker_prune_stale(port->sat_tracker, now_ms, timeout_ms);
  if (changed != 0) ++port->sat_revision;
  return changed;
}

RTK_API int32_t rtk_serial_satellite_snapshot(
    RtkSerialPort* port,
    const RtkSatelliteRecord** out_sats,
    int32_t* out_counts_per_system,
    int32_t* out_total,
    int64_t* out_revision,
    int64_t* out_last_update_ms) {
  if (!port || !port->sat_tracker) return RTK_ERR_INVALID_ARG;
  std::lock_guard<std::mutex> lock(port->rx_mu);
  if (out_revision) *out_revision = port->sat_revision;
  if (out_last_update_ms) *out_last_update_ms = port->sat_last_update_ms;
  const RtkSatelliteRecord* ptr = nullptr;
  int32_t total = 0;
  const int32_t rc = rtk_satellite_tracker_snapshot(
      port->sat_tracker, &ptr, port->out_sat_counts, &total);
  if (rc != RTK_OK) return rc;
  if (total > 0 && ptr) {
    port->out_sats.assign(ptr, ptr + total);
  } else {
    port->out_sats.clear();
  }
  if (out_sats) *out_sats = port->out_sats.empty() ? nullptr : port->out_sats.data();
  if (out_counts_per_system) std::memcpy(out_counts_per_system, port->out_sat_counts, sizeof(port->out_sat_counts));
  if (out_total) *out_total = total;
  return RTK_OK;
}

}  // extern "C"
