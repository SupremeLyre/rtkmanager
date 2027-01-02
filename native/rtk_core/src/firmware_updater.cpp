#include "rtk_internal.hpp"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

namespace {

constexpr uint8_t kXmodemStx = 0x02;
constexpr uint8_t kXmodemEot = 0x04;
constexpr uint8_t kXmodemAck = 0x06;
constexpr uint8_t kXmodemNak = 0x15;
constexpr uint8_t kXmodemCan = 0x18;
constexpr uint8_t kXmodemCtrlZ = 0x1A;
constexpr uint8_t kXmodemCrcReq = 0x43;
constexpr size_t kXmodemBlockSize = 1024;
constexpr size_t kMaxFwBytes = 16u * 1024u * 1024u;

constexpr const char* kXmodemReadyPrompt = "Waiting for XMODEM transfer ...";
constexpr const char* kFlashSuccessText = "Download and flash success";
constexpr const char* kFlashFailedText = "Download and flash failed";
constexpr const char* kFlashXmodemErrorText = "Error XMODEM";

inline int64_t steady_now_ms() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

std::string format_sec(int32_t ms) {
  char buf[32];
  std::snprintf(buf, sizeof(buf), "%.2f", ms / 1000.0);
  return std::string(buf);
}

std::string format_hex_byte(uint8_t b) {
  static constexpr char kHex[] = "0123456789ABCDEF";
  std::string s = "0x00";
  s[2] = kHex[(b >> 4) & 0x0F];
  s[3] = kHex[b & 0x0F];
  return s;
}

const char* xmodem_err_desc(int status) {
  switch (status) {
    case 2: return "远端发送 CAN 取消传输";
    case 3: return "等待 XMODEM 握手字节超时";
    case 4: return "发送 EOT 未收到 ACK 确认";
    case 5: return "数据包重传次数超限";
    case 6: return "XMODEM 握手失败";
    case 7: return "用户取消传输";
    default: return "未知错误";
  }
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

  void swap(StrList& o) {
    buf.swap(o.buf);
    off.swap(o.off);
    len.swap(o.len);
  }
};

struct ProgressItem {
  int32_t step = 0;
  int32_t percent = 0;
  int32_t dwell_ms = 0;
  std::string status;
};

enum class Step {
  Init,
  WaitReset,
  TransferLoader,
  WaitLoaderStartDelay,
  WaitLoaderPrompt,
  WaitPkgPrompt,
  TransferPackage,
  WaitFlash,
  Done,
};

enum class XmPhase {
  Handshake,
  WaitBlockResp,
  WaitEotResp,
};

}  // namespace

struct RtkFwStateMachine {
  std::vector<uint8_t> loader_bytes;
  std::vector<uint8_t> firmware_bytes;
  std::string header_string;
  std::string ack_string;
  std::string auto_reset_cmd;
  std::string bl_command;
  std::string auth_code;
  int32_t fallback_target_baud = 115200;
  int32_t initial_baud_rate = 115200;
  bool auto_reset_enabled = false;
  int32_t mode = 0;
  bool pad_exact_multiple = false;

  RtkFwTimings timings{};
  RtkBootHeaderInfo boot_info{};
  std::string effective_header;
  std::string effective_ack;
  int32_t effective_target_baud = 115200;
  size_t loader_payload_off = 0;

  Step phase = Step::Init;
  int32_t current_step = 0;
  int32_t current_percent = 0;
  bool finished = false;
  bool succeeded = false;
  bool cancelled = false;
  std::string error_msg;

  std::atomic<bool> cancel_req{false};
  bool has_rx_error = false;
  std::string rx_error_msg;

  int64_t step_start_ms = 0;
  bool step_start_valid = false;
  int32_t tick = 0;
  int32_t sub_tick = 0;
  int32_t prompt_retry = 0;
  std::string rx_text;
  bool capture_text = true;

  // XMODEM state
  std::deque<uint8_t> xm_queue;
  bool xm_is_package = false;
  XmPhase xm_phase = XmPhase::Handshake;
  bool xm_use_crc = true;
  int32_t xm_attempt = 0;
  int32_t xm_pkt_num = 1;
  size_t xm_offset = 0;
  size_t xm_chunk_len = 0;
  bool xm_send_empty_trailer = false;
  int64_t xm_wait_deadline_ms = 0;
  std::vector<uint8_t> xm_frame_buf;
  const uint8_t* xm_src_ptr = nullptr;
  size_t xm_src_len = 0;

  // Outgoing events (cleared on poll):
  std::vector<RtkFwActionMeta> pending_actions;
  std::vector<uint8_t> pending_tx;
  std::vector<ProgressItem> pending_progress;
  std::string pending_status_buf;
  std::vector<RtkFwProgressMeta> pending_progress_meta;
  StrList pending_logs;
  StrList pending_monitors;

  // Snapshot buffers kept alive until next poll:
  std::vector<RtkFwActionMeta> out_actions;
  std::vector<uint8_t> out_tx;
  std::string out_status_buf;
  std::vector<RtkFwProgressMeta> out_progress_meta;
  StrList out_logs;
  StrList out_monitors;
  std::string out_err;

  explicit RtkFwStateMachine(const RtkFwConfig& cfg, const RtkFwTimings& t) : timings(t) {
    if (cfg.loader_bytes && cfg.loader_len > 0) {
      loader_bytes.assign(cfg.loader_bytes, cfg.loader_bytes + std::min(cfg.loader_len, kMaxFwBytes + 1));
    }
    if (cfg.firmware_bytes && cfg.firmware_len > 0) {
      firmware_bytes.assign(cfg.firmware_bytes, cfg.firmware_bytes + std::min(cfg.firmware_len, kMaxFwBytes + 1));
    }
    if (cfg.header_string) header_string = cfg.header_string;
    if (cfg.ack_string) ack_string = cfg.ack_string;
    if (cfg.auto_reset_command) auto_reset_cmd = std::string(rtk::trim_ascii(cfg.auto_reset_command));
    if (cfg.bl_command) bl_command = std::string(rtk::trim_ascii(cfg.bl_command));
    if (cfg.auth_code) auth_code = cfg.auth_code;
    fallback_target_baud = cfg.fallback_target_baud > 0 ? cfg.fallback_target_baud : 115200;
    initial_baud_rate = cfg.initial_baud_rate > 0 ? cfg.initial_baud_rate : 115200;
    auto_reset_enabled = cfg.auto_reset_enabled != 0;
    mode = cfg.mode;
    pad_exact_multiple = cfg.pad_exact_multiple != 0;

    if (timings.rom_baud_rate <= 0) timings.rom_baud_rate = 115200;
    if (timings.xmodem_byte_timeout_ms <= 0) timings.xmodem_byte_timeout_ms = 2000;
    if (timings.xmodem_max_retries <= 0) timings.xmodem_max_retries = 10;
    if (timings.auto_reset_period_ticks <= 0) timings.auto_reset_period_ticks = 100;

    std::memset(&boot_info, 0, sizeof(boot_info));
    if (!loader_bytes.empty()) {
      rtk_parse_boot_header(loader_bytes.data(), loader_bytes.size(), &boot_info);
    }
  }

  void push_action(int32_t kind, int32_t value = 0, const uint8_t* data = nullptr, size_t len = 0) {
    RtkFwActionMeta m{};
    m.kind = kind;
    m.value = value;
    if (kind == RTK_FW_ACT_WRITE && data && len > 0) {
      m.offset = static_cast<int32_t>(pending_tx.size());
      m.length = static_cast<int32_t>(len);
      pending_tx.insert(pending_tx.end(), data, data + len);
    }
    pending_actions.push_back(m);
  }

  void emit_write(const uint8_t* data, size_t len) { push_action(RTK_FW_ACT_WRITE, 0, data, len); }
  void emit_write_str(std::string_view sv) {
    emit_write(reinterpret_cast<const uint8_t*>(sv.data()), sv.size());
  }
  void emit_drain() { push_action(RTK_FW_ACT_DRAIN_TX); }
  void emit_flush() { push_action(RTK_FW_ACT_FLUSH_INPUT); }
  void emit_baud(int32_t baud) { push_action(RTK_FW_ACT_SET_BAUD, baud); }

  void emit_log(std::string_view msg) { pending_logs.add(msg); }

  void emit_progress(int32_t step, int32_t percent, int32_t dwell_ms, std::string_view status = {}) {
    current_step = step;
    current_percent = std::clamp(percent, 0, 100);
    RtkFwProgressMeta pm{};
    pm.step = step;
    pm.percent = current_percent;
    pm.dwell_ms = dwell_ms;
    pm.status_offset = static_cast<int32_t>(pending_status_buf.size());
    pm.status_length = static_cast<int32_t>(status.size());
    if (!status.empty()) pending_status_buf.append(status.data(), status.size());
    pending_progress_meta.push_back(pm);
  }

  int32_t take_dwell(int64_t now_ms) {
    if (!step_start_valid) {
      step_start_ms = now_ms;
      step_start_valid = true;
      return 0;
    }
    const int32_t d = static_cast<int32_t>(std::max<int64_t>(0, now_ms - step_start_ms));
    step_start_ms = now_ms;
    return d;
  }

  void finish_cancelled(bool restore_baud = true) {
    if (finished) return;
    emit_log("升级已取消");
    finished = true;
    succeeded = false;
    cancelled = true;
    error_msg = "用户取消升级";
    phase = Step::Done;
    if (restore_baud) {
      emit_drain();
      emit_baud(initial_baud_rate);
    }
  }

  void finish_fail(std::string_view msg, bool restore_baud = true) {
    if (finished) return;
    emit_log(msg);
    finished = true;
    succeeded = false;
    cancelled = false;
    error_msg.assign(msg.data(), msg.size());
    phase = Step::Done;
    if (restore_baud) {
      emit_drain();
      emit_baud(initial_baud_rate);
    }
  }

  void send_abort_can() {
    const uint8_t can = kXmodemCan;
    for (int i = 0; i < 3; ++i) {
      emit_write(&can, 1);
      emit_drain();
    }
  }

  void send_ack() {
    const uint8_t ack = kXmodemAck;
    emit_write(&ack, 1);
    emit_drain();
  }

  void start_xmodem(bool is_pkg, int64_t now_ms) {
    xm_is_package = is_pkg;
    xm_phase = XmPhase::Handshake;
    xm_attempt = 0;
    xm_pkt_num = 1;
    xm_offset = 0;
    xm_queue.clear();
    if (is_pkg) {
      xm_src_ptr = firmware_bytes.data();
      xm_src_len = firmware_bytes.size();
    } else {
      xm_src_ptr = loader_bytes.data() + loader_payload_off;
      xm_src_len = loader_bytes.size() - loader_payload_off;
    }
    xm_send_empty_trailer = (xm_src_len == 0) || pad_exact_multiple;
    emit_flush();
    xm_wait_deadline_ms = now_ms + timings.xmodem_byte_timeout_ms;
  }

  void send_current_xm_block(int64_t now_ms) {
    const size_t remaining = (xm_offset < xm_src_len) ? (xm_src_len - xm_offset) : 0;
    xm_chunk_len = std::min<size_t>(remaining, kXmodemBlockSize);
    xm_frame_buf.resize(xm_use_crc ? (kXmodemBlockSize + 5) : (kXmodemBlockSize + 4));
    size_t out_len = 0;
    rtk_xmodem_build_1k_packet(
        xm_pkt_num, xm_src_ptr, xm_src_len, xm_offset, xm_chunk_len,
        xm_use_crc ? 1 : 0, xm_frame_buf.data(), xm_frame_buf.size(), &out_len);
    xm_queue.clear();
    emit_write(xm_frame_buf.data(), out_len);
    xm_wait_deadline_ms = now_ms + timings.xmodem_byte_timeout_ms;
  }

  void send_xm_eot(int64_t now_ms) {
    const uint8_t eot = kXmodemEot;
    emit_write(&eot, 1);
    emit_drain();
    xm_wait_deadline_ms = now_ms + timings.xmodem_byte_timeout_ms;
  }

  void drain_xm_tail_to_rx_text() {
    while (!xm_queue.empty()) {
      rx_text.push_back(static_cast<char>(xm_queue.front()));
      xm_queue.pop_front();
    }
  }

  void on_xm_success(int64_t now_ms) {
    const int32_t dwell = take_dwell(now_ms);
    if (!xm_is_package) {
      capture_text = true;
      rx_text.clear();
      drain_xm_tail_to_rx_text();
      phase = (effective_target_baud != timings.rom_baud_rate)
                  ? Step::WaitLoaderStartDelay
                  : Step::WaitLoaderPrompt;
      sub_tick = 0;
      prompt_retry = 0;
      emit_progress(
          3, 15, dwell,
          "3. Loader 传输完成，等待启动并匹配 \"" + effective_ack + "\"，耗时 " + format_sec(dwell) + "s");
      emit_log("3. Loader 传输完成，等待启动，耗时 " + format_sec(dwell) + "s");
    } else {
      capture_text = true;
      rx_text.clear();
      drain_xm_tail_to_rx_text();
      phase = Step::WaitFlash;
      sub_tick = 0;
      emit_progress(
          6, 90, dwell,
          "6. 固件传输完成，等待芯片擦写 Flash，耗时 " + format_sec(dwell) + "s");
      emit_log("6. 传输完成，等待芯片擦写 Flash，耗时 " + format_sec(dwell) + "s");
    }
  }

  void on_xm_fail(int status_code) {
    const std::string prefix = xm_is_package ? "步骤 5 失败：固件包传输异常 (" : "步骤 2 失败：Loader 传输异常 (";
    finish_fail(prefix + xmodem_err_desc(status_code) + ")");
  }

  void step_xmodem(int64_t now_ms) {
    if (cancel_req.load(std::memory_order_acquire)) {
      send_abort_can();
      finish_cancelled();
      return;
    }

    if (xm_phase == XmPhase::Handshake) {
      while (!xm_queue.empty()) {
        const uint8_t b = xm_queue.front();
        xm_queue.pop_front();
        if (b == kXmodemCrcReq) {
          xm_use_crc = true;
          emit_log("XMODEM 协商模式: CRC-16 (1K)");
          xm_phase = XmPhase::WaitBlockResp;
          xm_attempt = 0;
          send_current_xm_block(now_ms);
          return;
        }
        if (b == kXmodemNak) {
          xm_use_crc = false;
          emit_log("XMODEM 协商模式: 8位校验和 (1K)");
          xm_phase = XmPhase::WaitBlockResp;
          xm_attempt = 0;
          send_current_xm_block(now_ms);
          return;
        }
        if (b == kXmodemCan) {
          send_ack();
          on_xm_fail(2);
          return;
        }
        xm_attempt++;
        if (xm_attempt >= timings.xmodem_max_retries) {
          on_xm_fail(6);
          return;
        }
        emit_log("XMODEM 握手重试 (" + std::to_string(xm_attempt) + "/" +
                 std::to_string(timings.xmodem_max_retries) + ")");
        xm_wait_deadline_ms = now_ms + timings.xmodem_byte_timeout_ms;
      }
      if (now_ms >= xm_wait_deadline_ms) {
        send_abort_can();
        on_xm_fail(3);
      }
      return;
    }

    if (xm_phase == XmPhase::WaitBlockResp) {
      bool got_byte = false;
      uint8_t resp = 0;
      if (!xm_queue.empty()) {
        resp = xm_queue.front();
        xm_queue.pop_front();
        got_byte = true;
      } else if (now_ms < xm_wait_deadline_ms) {
        return;
      }

      if (got_byte && resp == kXmodemAck) {
        xm_offset += xm_chunk_len;
        xm_pkt_num = (xm_pkt_num + 1) & 0xFF;
        const size_t reported = std::min(xm_offset, xm_src_len);
        const double ratio = xm_src_len > 0 ? static_cast<double>(reported) / xm_src_len : 1.0;
        if (!xm_is_package) {
          const int32_t pct = std::clamp(5 + static_cast<int32_t>(std::floor(10.0 * ratio)), 5, 15);
          emit_progress(2, pct, 0);
        } else {
          const int32_t pct = std::clamp(20 + static_cast<int32_t>(std::floor(70.0 * ratio)), 20, 90);
          emit_progress(5, pct, 0);
        }

        const bool done_blocks =
            (xm_chunk_len == 0) ||
            (!xm_send_empty_trailer && xm_offset >= xm_src_len) ||
            (xm_send_empty_trailer && xm_chunk_len < kXmodemBlockSize && xm_offset >= xm_src_len);
        if (done_blocks) {
          xm_phase = XmPhase::WaitEotResp;
          xm_attempt = 0;
          send_xm_eot(now_ms);
        } else {
          xm_attempt = 0;
          send_current_xm_block(now_ms);
        }
        return;
      }

      if (got_byte && resp == kXmodemCan) {
        send_ack();
        on_xm_fail(2);
        return;
      }

      xm_attempt++;
      emit_log("XMODEM 第 " + std::to_string(xm_pkt_num) + " 帧未确认 (" +
               (got_byte ? format_hex_byte(resp) : std::string("超时")) + ")，重试 " +
               std::to_string(xm_attempt) + "/" + std::to_string(timings.xmodem_max_retries));
      if (xm_attempt >= timings.xmodem_max_retries) {
        send_abort_can();
        on_xm_fail(5);
        return;
      }
      send_current_xm_block(now_ms);
      return;
    }

    if (xm_phase == XmPhase::WaitEotResp) {
      bool got_byte = false;
      uint8_t resp = 0;
      if (!xm_queue.empty()) {
        resp = xm_queue.front();
        xm_queue.pop_front();
        got_byte = true;
      } else if (now_ms < xm_wait_deadline_ms) {
        return;
      }
      if (got_byte && resp == kXmodemAck) {
        on_xm_success(now_ms);
        return;
      }
      if (!got_byte) {
        on_xm_fail(4);
        return;
      }
      xm_attempt++;
      if (xm_attempt >= timings.xmodem_max_retries) {
        on_xm_fail(4);
        return;
      }
      emit_log("XMODEM EOT 重试 (" + std::to_string(xm_attempt) + "/" +
               std::to_string(timings.xmodem_max_retries) + ")");
      send_xm_eot(now_ms);
    }
  }

  void feed_rx(const uint8_t* data, size_t len, int64_t now_ms) {
    if (!data || len == 0 || finished) return;
    if (capture_text) {
      rx_text.append(reinterpret_cast<const char*>(data), len);
      if (rx_text.size() > 4096) {
        rx_text.erase(0, rx_text.size() - 1024);
      }
    } else {
      for (size_t i = 0; i < len; ++i) {
        xm_queue.push_back(data[i]);
      }
    }
  }

  void step(int64_t now_ms) {
    if (finished) return;
    if (has_rx_error) {
      finish_fail("串口通信异常: " + rx_error_msg, phase != Step::Init);
      return;
    }
    if (cancel_req.load(std::memory_order_acquire) && phase != Step::TransferLoader &&
        phase != Step::TransferPackage) {
      finish_cancelled(phase != Step::Init);
      return;
    }

    switch (phase) {
      case Step::Init: {
        // Pre-flight validation.
        if (mode == 1 && auth_code != "auth") {
          finish_fail("授权码校验失败，请输入正确的授权码", false);
          return;
        }
        if (loader_bytes.empty()) {
          finish_fail("Loader 文件为空，无法开始升级", false);
          return;
        }
        if (loader_bytes.size() > kMaxFwBytes) {
          finish_fail("Loader 文件超过 16 MiB 上限", false);
          return;
        }
        if (firmware_bytes.empty()) {
          finish_fail("固件包文件为空，无法开始升级", false);
          return;
        }
        if (firmware_bytes.size() > kMaxFwBytes) {
          finish_fail("固件包文件超过 16 MiB 上限", false);
          return;
        }

        if (boot_info.has_boot_header) {
          effective_header = boot_info.header_string;
          effective_ack = boot_info.ack_string;
          effective_target_baud =
              boot_info.target_baud_rate > 0 ? boot_info.target_baud_rate : timings.rom_baud_rate;
          loader_payload_off = static_cast<size_t>(boot_info.payload_offset);
        } else {
          effective_header = header_string;
          effective_ack = ack_string;
          effective_target_baud = fallback_target_baud;
          loader_payload_off = 0;
        }

        if (effective_header.empty()) {
          finish_fail("缺少 ROM 握手头 (Header)", false);
          return;
        }
        if (effective_ack.empty()) {
          finish_fail("缺少二阶段提示符 (Ack)", false);
          return;
        }
        if (bl_command.empty()) {
          finish_fail("缺少二阶段烧录命令 (BL Cmd)", false);
          return;
        }

        if (boot_info.has_boot_header) {
          std::string msg = "解析到 BOOT 头: header=\"" + effective_header +
                            "\", baud=" + std::to_string(effective_target_baud) +
                            ", ack=\"" + effective_ack + "\"";
          if (boot_info.version_string[0] != '\0') {
            msg += std::string(", version=\"") + boot_info.version_string + "\"";
          }
          msg += ", payload=" + std::to_string(loader_bytes.size() - loader_payload_off) + " B";
          emit_log(msg);
        }

        emit_baud(timings.rom_baud_rate);
        emit_flush();
        rx_text.clear();
        capture_text = true;
        step_start_ms = now_ms;
        step_start_valid = true;
        tick = 0;
        phase = Step::WaitReset;
        emit_progress(1, 0, 0, "1. 等待复位与 ROM 握手 (\"" + effective_header + "\" → \"CCC\")");
        emit_log("1. 等待复位与 ROM 握手");
        // Fall through to emit first handshake tick immediately.
        step(now_ms);
        return;
      }

      case Step::WaitReset: {
        if (rx_text.find("CCC") != std::string::npos) {
          emit_baud(timings.rom_baud_rate);
          const int32_t dwell = take_dwell(now_ms);
          capture_text = false;
          rx_text.clear();
          emit_progress(
              2, 5, dwell,
              "2. 检测到 CCC，开始传输 Loader (" +
                  std::to_string(loader_bytes.size() - loader_payload_off) +
                  " B)，耗时 " + format_sec(dwell) + "s");
          emit_log("2. 检测到 CCC，传输 Loader，耗时 " + format_sec(dwell) + "s");
          phase = Step::TransferLoader;
          start_xmodem(false, now_ms);
          return;
        }
        tick++;
        const bool use_reset = auto_reset_enabled && !auto_reset_cmd.empty() &&
                               ((tick % timings.auto_reset_period_ticks) < timings.auto_reset_burst_ticks);
        if (use_reset) {
          emit_baud(initial_baud_rate);
          emit_write_str(auto_reset_cmd + "\r\n");
          if ((tick % timings.auto_reset_period_ticks) == timings.auto_reset_burst_ticks - 1) {
            emit_drain();
            emit_baud(timings.rom_baud_rate);
          }
        } else {
          emit_write_str(effective_header);
        }
        if (rx_text.size() > 1024) {
          rx_text.erase(0, rx_text.size() - 4);
        }
        return;
      }

      case Step::TransferLoader:
      case Step::TransferPackage:
        step_xmodem(now_ms);
        return;

      case Step::WaitLoaderStartDelay: {
        sub_tick++;
        if (sub_tick >= timings.loader_start_delay_ticks) {
          rx_text.clear();
          emit_baud(effective_target_baud);
          emit_flush();
          sub_tick = 0;
          prompt_retry = 0;
          phase = Step::WaitLoaderPrompt;
        }
        return;
      }

      case Step::WaitLoaderPrompt: {
        if (rx_text.find(effective_ack) != std::string::npos) {
          const int32_t dwell = take_dwell(now_ms);
          rx_text.clear();
          emit_progress(
              4, 20, dwell,
              "4. Loader 已启动，发送 \"" + bl_command + "\"，耗时 " + format_sec(dwell) + "s");
          emit_log("4. Loader 已启动，发送 \"" + bl_command + "\"，耗时 " + format_sec(dwell) + "s");
          emit_write_str(bl_command + "\r\n");
          emit_drain();
          sub_tick = 0;
          phase = Step::WaitPkgPrompt;
          return;
        }
        sub_tick++;
        if (sub_tick >= timings.prompt_window_ticks) {
          sub_tick = 0;
          prompt_retry++;
          if (prompt_retry >= timings.max_prompt_retries) {
            finish_fail("步骤 3 失败：未检测到二阶段提示符 \"" + effective_ack + "\"");
            return;
          }
          rx_text.clear();
          emit_log("未检测到 \"" + effective_ack + "\"，发送 \"no\\r\\n\" 唤醒提示符 (" +
                   std::to_string(prompt_retry) + "/" + std::to_string(timings.max_prompt_retries) + ")");
          emit_write_str("no\r\n");
          emit_drain();
        }
        return;
      }

      case Step::WaitPkgPrompt: {
        if (rx_text.find(kXmodemReadyPrompt) != std::string::npos) {
          const int32_t dwell = take_dwell(now_ms);
          capture_text = false;
          rx_text.clear();
          emit_progress(
              5, 20, dwell,
              "5. 开始传输固件包 (" + std::to_string(firmware_bytes.size()) +
                  " B)，耗时 " + format_sec(dwell) + "s");
          emit_log("5. 开始传输固件包，耗时 " + format_sec(dwell) + "s");
          phase = Step::TransferPackage;
          start_xmodem(true, now_ms);
          return;
        }
        sub_tick++;
        if (sub_tick >= timings.wait_xmodem_timeout_ticks) {
          finish_fail(std::string("步骤 4 失败：等待 \"") + kXmodemReadyPrompt + "\" 超时");
        }
        return;
      }

      case Step::WaitFlash: {
        if (rx_text.find(kFlashSuccessText) != std::string::npos) {
          const int32_t dwell = take_dwell(now_ms);
          emit_progress(7, 100, dwell, "7. 升级完成，耗时 " + format_sec(dwell) + "s");
          emit_log("7. 升级完成，耗时 " + format_sec(dwell) + "s");
          finished = true;
          succeeded = true;
          cancelled = false;
          phase = Step::Done;
          emit_drain();
          emit_baud(initial_baud_rate);
          return;
        }
        if (rx_text.find(kFlashFailedText) != std::string::npos ||
            rx_text.find(kFlashXmodemErrorText) != std::string::npos) {
          const auto trimmed = rtk::trim_ascii(rx_text);
          finish_fail("步骤 6 失败：设备报告烧录错误 (" + std::string(trimmed) + ")");
          return;
        }
        sub_tick++;
        if (timings.flash_progress_report_ticks > 0 &&
            (sub_tick % timings.flash_progress_report_ticks) == 0) {
          const double elapsed_sec = sub_tick * timings.tick_interval_ms / 1000.0;
          const double frac =
              firmware_bytes.empty()
                  ? 1.0
                  : std::min(1.0, (elapsed_sec * 128.0 * 1024.0) / firmware_bytes.size());
          const int32_t pct = std::clamp(90 + static_cast<int32_t>(std::floor(9.0 * frac)), 90, 99);
          emit_progress(6, pct, 0);
        }
        if (sub_tick >= timings.flash_timeout_ticks) {
          finish_fail("步骤 6 失败：等待芯片擦写完成超时");
        }
        return;
      }

      case Step::Done:
        return;
    }
  }

  void fill_poll(RtkFwPollResult* out) {
    std::memset(out, 0, sizeof(*out));
    out_actions.swap(pending_actions);
    pending_actions.clear();
    out_tx.swap(pending_tx);
    pending_tx.clear();
    out_status_buf.swap(pending_status_buf);
    pending_status_buf.clear();
    out_progress_meta.swap(pending_progress_meta);
    pending_progress_meta.clear();
    out_logs.swap(pending_logs);
    pending_logs.clear();
    out_monitors.swap(pending_monitors);
    pending_monitors.clear();
    out_err = error_msg;

    // Fix status offsets into out_status_buf (already contiguous).
    out->actions = out_actions.empty() ? nullptr : out_actions.data();
    out->action_count = static_cast<int32_t>(out_actions.size());
    out->tx_buf = out_tx.empty() ? nullptr : out_tx.data();
    out->tx_len = out_tx.size();
    out->progress = out_progress_meta.empty() ? nullptr : out_progress_meta.data();
    out->progress_count = static_cast<int32_t>(out_progress_meta.size());
    out->log_buf = out_logs.buf.empty() ? nullptr : out_logs.buf.data();
    out->log_offsets = out_logs.off.empty() ? nullptr : out_logs.off.data();
    out->log_lengths = out_logs.len.empty() ? nullptr : out_logs.len.data();
    out->log_count = static_cast<int32_t>(out_logs.len.size());
    out->monitor_buf = out_monitors.buf.empty() ? nullptr : out_monitors.buf.data();
    out->monitor_offsets = out_monitors.off.empty() ? nullptr : out_monitors.off.data();
    out->monitor_lengths = out_monitors.len.empty() ? nullptr : out_monitors.len.data();
    out->monitor_count = static_cast<int32_t>(out_monitors.len.size());

    out->result.finished = finished ? 1 : 0;
    out->result.succeeded = succeeded ? 1 : 0;
    out->result.cancelled = cancelled ? 1 : 0;
    out->result.final_step = current_step;
    out->result.final_percent = current_percent;
    out->result.error_msg = out_err.empty() ? nullptr : out_err.c_str();
    out->result.error_len = out_err.size();
    out->result.boot_info = boot_info;
  }
};

struct RtkFwJob {
  RtkSerialPort* port = nullptr;
  RtkFwStateMachine sm;
  std::thread worker;
  std::mutex mu;
  std::vector<uint8_t> rx_staging;
  std::string rx_err_staging;
  bool has_rx_err_staging = false;

  std::string out_status_buf;
  std::vector<RtkFwProgressMeta> out_progress_meta;
  StrList out_logs;
  StrList out_monitors;
  std::string out_err;
  RtkFwResultMeta out_result{};

  // Protected by mu:
  std::vector<RtkFwProgressMeta> q_progress;
  std::string q_status_buf;
  StrList q_logs;
  StrList q_monitors;
  RtkFwResultMeta q_result{};
  std::string q_err;

  RtkFwJob(RtkSerialPort* p, const RtkFwConfig& cfg, const RtkFwTimings& t)
      : port(p), sm(cfg, t) {
    q_result.boot_info = sm.boot_info;
  }

  ~RtkFwJob() {
    sm.cancel_req.store(true, std::memory_order_release);
    if (worker.joinable()) worker.join();
  }

  void add_monitor(const uint8_t* data, size_t len, bool is_send) {
    char buf[128];
    size_t n = 0;
    if (rtk_format_serial_monitor_bytes(data, len, is_send ? 1 : 0, buf, sizeof(buf), &n) == RTK_OK && n > 0) {
      std::lock_guard<std::mutex> lock(mu);
      q_monitors.add(std::string_view(buf, n));
    }
  }

  void add_monitor_text(std::string_view sv) {
    std::lock_guard<std::mutex> lock(mu);
    q_monitors.add(sv);
  }

  void flush_sm_events() {
    std::lock_guard<std::mutex> lock(mu);
    if (!sm.pending_progress_meta.empty()) {
      const int32_t base = static_cast<int32_t>(q_status_buf.size());
      q_status_buf.append(sm.pending_status_buf);
      for (auto m : sm.pending_progress_meta) {
        m.status_offset += base;
        q_progress.push_back(m);
      }
      sm.pending_progress_meta.clear();
      sm.pending_status_buf.clear();
    }
    for (size_t i = 0; i < sm.pending_logs.len.size(); ++i) {
      q_logs.add(std::string_view(
          sm.pending_logs.buf.data() + sm.pending_logs.off[i],
          static_cast<size_t>(sm.pending_logs.len[i])));
    }
    sm.pending_logs.clear();
    q_result.finished = sm.finished ? 1 : 0;
    q_result.succeeded = sm.succeeded ? 1 : 0;
    q_result.cancelled = sm.cancelled ? 1 : 0;
    q_result.final_step = sm.current_step;
    q_result.final_percent = sm.current_percent;
    q_result.boot_info = sm.boot_info;
    q_err = sm.error_msg;
  }

  static void on_rx_hook(const uint8_t* data, size_t len, void* ctx) {
    auto* self = static_cast<RtkFwJob*>(ctx);
    self->add_monitor(data, len, false);
    std::lock_guard<std::mutex> lock(self->mu);
    self->rx_staging.insert(self->rx_staging.end(), data, data + len);
  }

  static void on_err_hook(const char* msg, size_t len, void* ctx) {
    auto* self = static_cast<RtkFwJob*>(ctx);
    std::lock_guard<std::mutex> lock(self->mu);
    self->has_rx_err_staging = true;
    self->rx_err_staging.assign(msg, len);
  }

  void run() {
    const int32_t tick_ms = std::max<int32_t>(sm.timings.tick_interval_ms, 1);
    int32_t current_baud = rtk_serial_baud_rate(port);

    while (!sm.finished) {
      const int64_t now_ms = steady_now_ms();
      std::vector<uint8_t> rx;
      bool has_err = false;
      std::string err_copy;
      {
        std::lock_guard<std::mutex> lock(mu);
        rx.swap(rx_staging);
        rx_staging.clear();
        if (has_rx_err_staging) {
          has_err = true;
          err_copy.swap(rx_err_staging);
          has_rx_err_staging = false;
        }
      }
      if (has_err) {
        sm.has_rx_error = true;
        sm.rx_error_msg = std::move(err_copy);
      } else if (!rx.empty()) {
        sm.feed_rx(rx.data(), rx.size(), now_ms);
      }

      sm.step(now_ms);

      // Execute emitted actions directly on RtkSerialPort.
      auto actions = std::move(sm.pending_actions);
      sm.pending_actions.clear();
      auto tx_buf = std::move(sm.pending_tx);
      sm.pending_tx.clear();

      for (const auto& a : actions) {
        if (a.kind == RTK_FW_ACT_WRITE && a.length > 0) {
          int32_t written = 0;
          char err[256]{};
          const uint8_t* ptr = tx_buf.data() + a.offset;
          if (rtk_serial_write_blocking(port, ptr, static_cast<size_t>(a.length), 1000, &written, err, sizeof(err)) != RTK_OK) {
            sm.has_rx_error = true;
            sm.rx_error_msg = err[0] ? err : "串口写入失败";
            break;
          }
          add_monitor(ptr, static_cast<size_t>(a.length), true);
        } else if (a.kind == RTK_FW_ACT_DRAIN_TX) {
          rtk_serial_drain_tx(port);
        } else if (a.kind == RTK_FW_ACT_FLUSH_INPUT) {
          rtk_serial_flush_input(port);
          std::lock_guard<std::mutex> lock(mu);
          rx_staging.clear();
        } else if (a.kind == RTK_FW_ACT_SET_BAUD) {
          if (a.value != current_baud) {
            char err[256]{};
            if (rtk_serial_set_baud_rate(port, a.value, err, sizeof(err)) != RTK_OK) {
              sm.has_rx_error = true;
              sm.rx_error_msg = err[0] ? err : "切换波特率失败";
              break;
            }
            current_baud = a.value;
            add_monitor_text("[Baud]" + std::to_string(a.value));
          }
        }
      }

      flush_sm_events();
      if (!sm.finished) {
        std::this_thread::sleep_for(std::chrono::milliseconds(tick_ms));
      }
    }

    rtk_serial_release_fw_lock(port);
  }
};

extern "C" {

RTK_API int32_t rtk_xmodem_build_1k_packet(
    int32_t packet_number,
    const uint8_t* payload,
    size_t payload_len,
    size_t offset,
    size_t chunk_len,
    int32_t use_crc,
    uint8_t* out_frame,
    size_t out_cap,
    size_t* out_len) {
  if (!out_frame || chunk_len > kXmodemBlockSize) return RTK_ERR_INVALID_ARG;
  if (chunk_len > 0 && (!payload || offset + chunk_len > payload_len)) {
    return RTK_ERR_INVALID_ARG;
  }
  const size_t frame_len = use_crc ? (kXmodemBlockSize + 5) : (kXmodemBlockSize + 4);
  if (out_cap < frame_len) return RTK_ERR_INVALID_ARG;

  std::memset(out_frame, 0, frame_len);
  const uint8_t pkt = static_cast<uint8_t>(packet_number & 0xFF);
  out_frame[0] = kXmodemStx;
  out_frame[1] = pkt;
  out_frame[2] = static_cast<uint8_t>((~pkt) & 0xFF);
  if (chunk_len > 0) {
    std::memcpy(out_frame + 3, payload + offset, chunk_len);
  }
  if (chunk_len < kXmodemBlockSize) {
    out_frame[3 + chunk_len] = kXmodemCtrlZ;
  }
  if (use_crc) {
    const uint16_t crc = rtk_xmodem_crc16(out_frame + 3, kXmodemBlockSize);
    out_frame[3 + kXmodemBlockSize] = static_cast<uint8_t>((crc >> 8) & 0xFF);
    out_frame[4 + kXmodemBlockSize] = static_cast<uint8_t>(crc & 0xFF);
  } else {
    uint32_t sum = 0;
    for (size_t i = 3; i < 3 + kXmodemBlockSize; ++i) {
      sum += out_frame[i];
    }
    out_frame[3 + kXmodemBlockSize] = static_cast<uint8_t>(sum & 0xFF);
  }
  if (out_len) *out_len = frame_len;
  return RTK_OK;
}

RTK_API int32_t rtk_format_serial_monitor_bytes(
    const uint8_t* data,
    size_t len,
    int32_t is_send,
    char* out_buf,
    size_t out_cap,
    size_t* out_len) {
  if (!out_buf || out_cap == 0) return RTK_ERR_INVALID_ARG;
  std::string s;
  if (!is_send && data && len == 1) {
    const uint8_t b = data[0];
    switch (b) {
      case 0x02: s = "[Recv]1Byte: STX"; break;
      case 0x04: s = "[Recv]1Byte: EOT"; break;
      case 0x06: s = "[Recv]1Byte: ACK"; break;
      case 0x15: s = "[Recv]1Byte: NAK"; break;
      case 0x18: s = "[Recv]1Byte: CAN"; break;
      case 0x1A: s = "[Recv]1Byte: CTRLZ"; break;
      default: s = "[Recv]1Byte: " + format_hex_byte(b); break;
    }
  } else {
    s = is_send ? "[Send]" : "[Recv]";
    s += std::to_string(len) + "Bytes: ";
    const size_t preview = std::min<size_t>(len, 8);
    static constexpr char kHex[] = "0123456789ABCDEF";
    for (size_t i = 0; i < preview; ++i) {
      const uint8_t b = data ? data[i] : 0;
      if (b >= 0x20 && b <= 0x7E) {
        s.push_back(static_cast<char>(b));
      } else {
        s += "\\x";
        s.push_back(kHex[(b >> 4) & 0x0F]);
        s.push_back(kHex[b & 0x0F]);
      }
    }
    if (len > 8) s += "...";
  }
  const size_t n = std::min(s.size(), out_cap - 1);
  if (n > 0) std::memcpy(out_buf, s.data(), n);
  out_buf[n] = '\0';
  if (out_len) *out_len = n;
  return RTK_OK;
}

RTK_API RtkFwStateMachine* rtk_fw_sm_create(
    const RtkFwConfig* config,
    const RtkFwTimings* timings) {
  if (!config || !timings) return nullptr;
  try {
    return new RtkFwStateMachine(*config, *timings);
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_fw_sm_feed_rx(
    RtkFwStateMachine* sm,
    const uint8_t* data,
    size_t len,
    int64_t now_ms) {
  if (!sm) return;
  sm->feed_rx(data, len, now_ms);
}

RTK_API void rtk_fw_sm_set_error(
    RtkFwStateMachine* sm,
    const char* err_utf8,
    size_t len) {
  if (!sm) return;
  sm->has_rx_error = true;
  if (err_utf8 && len > 0) sm->rx_error_msg.assign(err_utf8, len);
}

RTK_API void rtk_fw_sm_cancel(RtkFwStateMachine* sm) {
  if (!sm) return;
  sm->cancel_req.store(true, std::memory_order_release);
}

RTK_API int32_t rtk_fw_sm_step(RtkFwStateMachine* sm, int64_t now_ms) {
  if (!sm) return 1;
  try {
    sm->step(now_ms);
    return sm->finished ? 1 : 0;
  } catch (...) {
    sm->finish_fail("升级状态机异常");
    return 1;
  }
}

RTK_API int32_t rtk_fw_sm_poll(RtkFwStateMachine* sm, RtkFwPollResult* out_poll) {
  if (!sm || !out_poll) return RTK_ERR_INVALID_ARG;
  sm->fill_poll(out_poll);
  return RTK_OK;
}

RTK_API void rtk_fw_sm_destroy(RtkFwStateMachine* sm) {
  delete sm;
}

RTK_API RtkFwJob* rtk_fw_job_start_serial(
    RtkSerialPort* port,
    const RtkFwConfig* config,
    const RtkFwTimings* timings,
    char* err_buf,
    size_t err_cap) {
  if (!port || !config || !timings) {
    rtk::write_err(err_buf, err_cap, "无效参数");
    return nullptr;
  }
  if (!rtk_serial_acquire_fw_lock(port)) {
    rtk::write_err(err_buf, err_cap, "无法锁定串口进行固件升级（串口未打开或正在升级中）");
    return nullptr;
  }
  try {
    auto* job = new RtkFwJob(port, *config, *timings);
    rtk::internal_serial_set_fw_hooks(port, &RtkFwJob::on_rx_hook, &RtkFwJob::on_err_hook, job);
    job->worker = std::thread([job]() { job->run(); });
    return job;
  } catch (...) {
    rtk_serial_release_fw_lock(port);
    rtk::write_err(err_buf, err_cap, "启动升级线程失败");
    return nullptr;
  }
}

RTK_API int32_t rtk_fw_job_poll(RtkFwJob* job, RtkFwPollResult* out_poll) {
  if (!job || !out_poll) return RTK_ERR_INVALID_ARG;
  std::memset(out_poll, 0, sizeof(*out_poll));
  {
    std::lock_guard<std::mutex> lock(job->mu);
    job->out_progress_meta.swap(job->q_progress);
    job->q_progress.clear();
    job->out_status_buf.swap(job->q_status_buf);
    job->q_status_buf.clear();
    job->out_logs.swap(job->q_logs);
    job->q_logs.clear();
    job->out_monitors.swap(job->q_monitors);
    job->q_monitors.clear();
    job->out_result = job->q_result;
    job->out_err = job->q_err;
  }
  out_poll->progress = job->out_progress_meta.empty() ? nullptr : job->out_progress_meta.data();
  out_poll->progress_count = static_cast<int32_t>(job->out_progress_meta.size());
  out_poll->log_buf = job->out_logs.buf.empty() ? nullptr : job->out_logs.buf.data();
  out_poll->log_offsets = job->out_logs.off.empty() ? nullptr : job->out_logs.off.data();
  out_poll->log_lengths = job->out_logs.len.empty() ? nullptr : job->out_logs.len.data();
  out_poll->log_count = static_cast<int32_t>(job->out_logs.len.size());
  out_poll->monitor_buf = job->out_monitors.buf.empty() ? nullptr : job->out_monitors.buf.data();
  out_poll->monitor_offsets = job->out_monitors.off.empty() ? nullptr : job->out_monitors.off.data();
  out_poll->monitor_lengths = job->out_monitors.len.empty() ? nullptr : job->out_monitors.len.data();
  out_poll->monitor_count = static_cast<int32_t>(job->out_monitors.len.size());
  out_poll->result = job->out_result;
  out_poll->result.error_msg = job->out_err.empty() ? nullptr : job->out_err.c_str();
  out_poll->result.error_len = job->out_err.size();
  return RTK_OK;
}

RTK_API void rtk_fw_job_cancel(RtkFwJob* job) {
  if (!job) return;
  job->sm.cancel_req.store(true, std::memory_order_release);
}

RTK_API void rtk_fw_job_destroy(RtkFwJob* job) {
  delete job;
}

}  // extern "C"

/* --------------------------------------------------------------------------
 * Phase 3: Standalone Event-Driven XMODEM-1K State Machine
 * -------------------------------------------------------------------------- */

struct RtkXmodemSm {
  std::vector<uint8_t> payload;
  int32_t byte_timeout_ms = 2000;
  int32_t max_retries = 10;
  bool pad_exact_multiple = false;

  enum class State {
    Init,
    Handshake,
    WaitBlockResp,
    WaitEotResp,
    Done,
  };

  State state = State::Init;
  bool use_crc = true;
  int32_t attempt = 0;
  int32_t pkt_num = 1;
  size_t offset = 0;
  size_t chunk_len = 0;
  bool send_empty_trailer = false;
  bool has_deadline = false;
  int64_t deadline_ms = 0;
  bool cancel_req = false;
  bool finished = false;
  int32_t status_code = 0;

  std::deque<uint8_t> rx_queue;
  std::vector<uint8_t> frame_buf;

  // Pending events (swapped out on poll):
  std::vector<RtkFwActionMeta> pending_actions;
  std::vector<uint8_t> pending_tx;
  bool pending_has_progress = false;
  int32_t pending_sent = 0;
  int32_t pending_total = 0;
  StrList pending_logs;

  // Snapshot buffers kept alive until next poll:
  std::vector<RtkFwActionMeta> out_actions;
  std::vector<uint8_t> out_tx;
  StrList out_logs;

  RtkXmodemSm(const uint8_t* data, size_t len, int32_t timeout_ms, int32_t retries, bool pad_exact)
      : byte_timeout_ms(timeout_ms > 0 ? timeout_ms : 2000),
        max_retries(retries > 0 ? retries : 10),
        pad_exact_multiple(pad_exact),
        send_empty_trailer(len == 0 || pad_exact) {
    if (data && len > 0) payload.assign(data, data + len);
    frame_buf.resize(kXmodemBlockSize + 5);
  }

  void push_action(int32_t kind, const uint8_t* data = nullptr, size_t len = 0) {
    RtkFwActionMeta m{};
    m.kind = kind;
    if (kind == RTK_FW_ACT_WRITE && data && len > 0) {
      m.offset = static_cast<int32_t>(pending_tx.size());
      m.length = static_cast<int32_t>(len);
      pending_tx.insert(pending_tx.end(), data, data + len);
    }
    pending_actions.push_back(m);
  }

  void emit_abort_can() {
    static constexpr uint8_t kCan = kXmodemCan;
    for (int i = 0; i < 3; ++i) {
      push_action(RTK_FW_ACT_WRITE, &kCan, 1);
      push_action(RTK_FW_ACT_DRAIN_TX);
    }
  }

  void emit_ack() {
    static constexpr uint8_t kAck = kXmodemAck;
    push_action(RTK_FW_ACT_WRITE, &kAck, 1);
    push_action(RTK_FW_ACT_DRAIN_TX);
  }

  void emit_eot() {
    static constexpr uint8_t kEot = kXmodemEot;
    push_action(RTK_FW_ACT_WRITE, &kEot, 1);
    push_action(RTK_FW_ACT_DRAIN_TX);
  }

  void finish(int32_t code) {
    state = State::Done;
    finished = true;
    status_code = code;
    has_deadline = false;
  }

  void send_current_block(int64_t now_ms) {
    const size_t rem = payload.size() - offset;
    chunk_len = rem > kXmodemBlockSize ? kXmodemBlockSize : rem;
    size_t flen = 0;
    rtk_xmodem_build_1k_packet(
        pkt_num,
        payload.empty() ? nullptr : payload.data(),
        payload.size(),
        offset,
        chunk_len,
        use_crc ? 1 : 0,
        frame_buf.data(),
        frame_buf.size(),
        &flen);
    rx_queue.clear();
    push_action(RTK_FW_ACT_WRITE, frame_buf.data(), flen);
    has_deadline = true;
    deadline_ms = now_ms + byte_timeout_ms;
  }

  void start_next_block_or_eot(int64_t now_ms) {
    if (offset < payload.size() || (send_empty_trailer && offset == payload.size())) {
      attempt = 0;
      state = State::WaitBlockResp;
      send_current_block(now_ms);
    } else {
      attempt = 0;
      state = State::WaitEotResp;
      emit_eot();
      has_deadline = true;
      deadline_ms = now_ms + byte_timeout_ms;
    }
  }

  void step(int64_t now_ms) {
    if (finished) return;
    if (cancel_req) {
      emit_abort_can();
      finish(7);  // cancelledByUser
      return;
    }

    if (state == State::Init) {
      push_action(RTK_FW_ACT_FLUSH_INPUT);
      rx_queue.clear();
      attempt = 0;
      state = State::Handshake;
      has_deadline = true;
      deadline_ms = now_ms + byte_timeout_ms;
    }

    for (;;) {
      if (finished) return;
      if (cancel_req) {
        emit_abort_can();
        finish(7);
        return;
      }

      if (state == State::Handshake) {
        if (!rx_queue.empty()) {
          const uint8_t b = rx_queue.front();
          rx_queue.pop_front();
          if (b == kXmodemCrcReq) {
            use_crc = true;
            pending_logs.add("XMODEM 协商模式: CRC-16 (1K)");
            start_next_block_or_eot(now_ms);
            continue;
          }
          if (b == kXmodemNak) {
            use_crc = false;
            pending_logs.add("XMODEM 协商模式: 8位校验和 (1K)");
            start_next_block_or_eot(now_ms);
            continue;
          }
          if (b == kXmodemCan) {
            emit_ack();
            finish(2);  // cancelledByRemote
            return;
          }
          ++attempt;
          if (attempt >= max_retries) {
            finish(6);  // handshakeFailed
            return;
          }
          pending_logs.add("XMODEM 握手重试 (" + std::to_string(attempt) + "/" +
                           std::to_string(max_retries) + ")");
          has_deadline = true;
          deadline_ms = now_ms + byte_timeout_ms;
          continue;
        }
        if (has_deadline && now_ms >= deadline_ms) {
          emit_abort_can();
          finish(3);  // syncTimeout
          return;
        }
        return;
      }

      if (state == State::WaitBlockResp) {
        if (!rx_queue.empty()) {
          const uint8_t b = rx_queue.front();
          rx_queue.pop_front();
          if (b == kXmodemAck) {
            offset += chunk_len;
            pkt_num = (pkt_num + 1) & 0xFF;
            pending_has_progress = true;
            pending_sent = static_cast<int32_t>(std::min(offset, payload.size()));
            pending_total = static_cast<int32_t>(payload.size());
            const bool done_blocks =
                (chunk_len == 0) ||
                (!send_empty_trailer && offset >= payload.size()) ||
                (send_empty_trailer && chunk_len < kXmodemBlockSize && offset >= payload.size());
            if (done_blocks) {
              attempt = 0;
              state = State::WaitEotResp;
              emit_eot();
              has_deadline = true;
              deadline_ms = now_ms + byte_timeout_ms;
            } else {
              start_next_block_or_eot(now_ms);
            }
            continue;
          }
          if (b == kXmodemCan) {
            emit_ack();
            finish(2);  // cancelledByRemote
            return;
          }
          pending_logs.add("XMODEM 第 " + std::to_string(pkt_num) + " 帧未确认 (" +
                           format_hex_byte(b) + ")，重试 " + std::to_string(attempt + 1) +
                           "/" + std::to_string(max_retries));
          ++attempt;
          if (attempt >= max_retries) {
            emit_abort_can();
            finish(5);  // packetRetryExceeded
            return;
          }
          send_current_block(now_ms);
          continue;
        }
        if (has_deadline && now_ms >= deadline_ms) {
          pending_logs.add("XMODEM 第 " + std::to_string(pkt_num) + " 帧未确认 (超时)，重试 " +
                           std::to_string(attempt + 1) + "/" + std::to_string(max_retries));
          ++attempt;
          if (attempt >= max_retries) {
            emit_abort_can();
            finish(5);  // packetRetryExceeded
            return;
          }
          send_current_block(now_ms);
          continue;
        }
        return;
      }

      if (state == State::WaitEotResp) {
        if (!rx_queue.empty()) {
          const uint8_t b = rx_queue.front();
          rx_queue.pop_front();
          if (b == kXmodemAck) {
            finish(0);  // success
            return;
          }
          ++attempt;
          if (attempt >= max_retries) {
            finish(4);  // eotFailed
            return;
          }
          pending_logs.add("XMODEM EOT 重试 (" + std::to_string(attempt) + "/" +
                           std::to_string(max_retries) + ")");
          emit_eot();
          has_deadline = true;
          deadline_ms = now_ms + byte_timeout_ms;
          continue;
        }
        if (has_deadline && now_ms >= deadline_ms) {
          finish(4);  // eotFailed
          return;
        }
        return;
      }
      return;
    }
  }
};

extern "C" {

RTK_API RtkXmodemSm* rtk_xmodem_sm_create(
    const uint8_t* payload,
    size_t payload_len,
    int32_t byte_timeout_ms,
    int32_t max_retries,
    int32_t pad_exact_multiple) {
  try {
    return new RtkXmodemSm(payload, payload_len, byte_timeout_ms, max_retries,
                           pad_exact_multiple != 0);
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_xmodem_sm_feed_rx(
    RtkXmodemSm* sm,
    const uint8_t* data,
    size_t len,
    int64_t now_ms) {
  if (!sm || !data || len == 0 || sm->finished) return;
  for (size_t i = 0; i < len; ++i) {
    sm->rx_queue.push_back(data[i]);
  }
  sm->step(now_ms);
}

RTK_API void rtk_xmodem_sm_cancel(RtkXmodemSm* sm, int64_t now_ms) {
  if (!sm || sm->finished) return;
  sm->cancel_req = true;
  sm->step(now_ms);
}

RTK_API int32_t rtk_xmodem_sm_step(RtkXmodemSm* sm, int64_t now_ms) {
  if (!sm) return 1;
  sm->step(now_ms);
  return sm->finished ? 1 : 0;
}

RTK_API int32_t rtk_xmodem_sm_poll(
    RtkXmodemSm* sm,
    RtkXmodemPollResult* out_poll) {
  if (!sm || !out_poll) return RTK_ERR_INVALID_ARG;
  std::memset(out_poll, 0, sizeof(*out_poll));
  sm->out_actions.swap(sm->pending_actions);
  sm->pending_actions.clear();
  sm->out_tx.swap(sm->pending_tx);
  sm->pending_tx.clear();
  sm->out_logs.swap(sm->pending_logs);
  sm->pending_logs.clear();

  out_poll->actions = sm->out_actions.empty() ? nullptr : sm->out_actions.data();
  out_poll->action_count = static_cast<int32_t>(sm->out_actions.size());
  out_poll->tx_buf = sm->out_tx.empty() ? nullptr : sm->out_tx.data();
  out_poll->tx_len = sm->out_tx.size();
  out_poll->has_progress = sm->pending_has_progress ? 1 : 0;
  out_poll->progress_sent = sm->pending_sent;
  out_poll->progress_total = sm->pending_total;
  sm->pending_has_progress = false;
  out_poll->log_buf = sm->out_logs.buf.empty() ? nullptr : sm->out_logs.buf.data();
  out_poll->log_offsets = sm->out_logs.off.empty() ? nullptr : sm->out_logs.off.data();
  out_poll->log_lengths = sm->out_logs.len.empty() ? nullptr : sm->out_logs.len.data();
  out_poll->log_count = static_cast<int32_t>(sm->out_logs.len.size());
  out_poll->finished = sm->finished ? 1 : 0;
  out_poll->status_code = sm->status_code;
  out_poll->has_deadline = sm->has_deadline ? 1 : 0;
  out_poll->next_deadline_ms = sm->deadline_ms;
  return RTK_OK;
}

RTK_API void rtk_xmodem_sm_destroy(RtkXmodemSm* sm) {
  delete sm;
}

}  // extern "C"
