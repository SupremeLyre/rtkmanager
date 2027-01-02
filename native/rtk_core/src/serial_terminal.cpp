#include "rtk_internal.hpp"

#include <algorithm>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <string_view>
#include <vector>

namespace {

struct TerminalLine {
  uint8_t kind = 0;
  std::string text;
};

}  // namespace

struct RtkSerialTerminal {
  std::mutex mu;
  int32_t max_lines = 1000;
  bool hex_mode = false;
  bool parse_imu = false;
  bool stm32_config_mode = false;
  bool filter_config_only = false;

  RtkUartMuxParser* mux_parser = nullptr;
  RtkStm32RespParser* resp_parser = nullptr;
  rtk::ImuParserCore imu_parser;
  int64_t non_cmd_mux_bytes = 0;

  std::deque<TerminalLine> lines;
  std::string incomplete_line;
  int64_t revision = 0;

  RtkSerialPort* attached_port = nullptr;

  // Scratch buffers used inside feed_rx (protected by mu):
  std::string tmp_text;
  std::string tmp_hex;

  // Poll-out snapshot buffers (owned by Dart caller thread during snapshot):
  std::string out_text;
  std::vector<int32_t> out_off;
  std::vector<int32_t> out_len;
  std::vector<uint8_t> out_kind;
  std::string out_incomplete;

  explicit RtkSerialTerminal(int32_t max_l)
      : max_lines(max_l > 0 ? max_l : 1000),
        mux_parser(rtk_uart_mux_parser_create()),
        resp_parser(rtk_stm32_resp_parser_create()) {}

  ~RtkSerialTerminal() {
    detach_locked();
    rtk_uart_mux_parser_destroy(mux_parser);
    rtk_stm32_resp_parser_destroy(resp_parser);
  }

  void detach_locked() {
    if (attached_port) {
      rtk::internal_serial_remove_raw_hook(attached_port, this);
      attached_port = nullptr;
    }
  }

  void push_line_locked(uint8_t kind, std::string_view text) {
    lines.push_back(TerminalLine{kind, std::string(text)});
    while (static_cast<int32_t>(lines.size()) > max_lines) {
      lines.pop_front();
    }
    ++revision;
  }

  void reset_config_locked() {
    if (mux_parser) rtk_uart_mux_parser_reset(mux_parser);
    if (resp_parser) rtk_stm32_resp_parser_reset(resp_parser);
    non_cmd_mux_bytes = 0;
  }

  void append_stream_text_locked(std::string_view incoming) {
    if (incoming.empty()) return;
    const size_t max_line_len = (hex_mode && !parse_imu) ? 90u : 10240u;
    std::string combined;
    if (incomplete_line.empty()) {
      combined.assign(incoming.data(), incoming.size());
    } else {
      combined.reserve(incomplete_line.size() + incoming.size());
      combined.append(incomplete_line);
      combined.append(incoming);
    }

    size_t start = 0;
    const size_t len = combined.size();
    while (start < len) {
      const size_t nl = combined.find('\n', start);
      if (nl != std::string::npos && (nl - start) <= max_line_len) {
        size_t end = (nl > start && combined[nl - 1] == '\r') ? (nl - 1) : nl;
        push_line_locked(0, std::string_view(combined.data() + start, end - start));
        start = nl + 1;
      } else if ((len - start) > max_line_len) {
        push_line_locked(0, std::string_view(combined.data() + start, max_line_len));
        start += max_line_len;
      } else {
        break;
      }
    }
    if (start == 0) {
      incomplete_line.swap(combined);
    } else if (start >= len) {
      incomplete_line.clear();
    } else {
      incomplete_line.assign(combined.data() + start, len - start);
    }
    ++revision;
  }

  void feed_rx_internal(const uint8_t* data, size_t len) {
    if (!data || len == 0) return;
    std::lock_guard<std::mutex> lock(mu);

    if (stm32_config_mode || filter_config_only) {
      const RtkUartMuxFrameMeta* metas = nullptr;
      int32_t fcount = 0;
      const uint8_t* pbuf = nullptr;
      if (mux_parser &&
          rtk_uart_mux_parser_feed(mux_parser, data, len, &metas, &fcount, &pbuf) == RTK_OK &&
          fcount > 0 && metas) {
        for (int32_t i = 0; i < fcount; ++i) {
          const auto& fm = metas[i];
          if (fm.type == 0x01 && resp_parser) {
            RtkStm32RespBatch rb{};
            if (rtk_stm32_resp_parser_feed(
                    resp_parser,
                    fm.length > 0 && pbuf ? (pbuf + fm.offset) : nullptr,
                    static_cast<size_t>(fm.length > 0 ? fm.length : 0),
                    &rb) == RTK_OK &&
                rb.event_count > 0 && rb.events) {
              for (int32_t ei = 0; ei < rb.event_count; ++ei) {
                const auto& ev = rb.events[ei];
                uint8_t kind = 3;  // configData
                if (ev.kind == RTK_STM32_EVT_OK || ev.kind == RTK_STM32_EVT_SOURCETABLE_END_OK) {
                  kind = 2;  // configOk
                } else if (ev.kind == RTK_STM32_EVT_ERROR || ev.kind == RTK_STM32_EVT_SOURCETABLE_END_ERROR) {
                  kind = 4;  // configError
                }
                if (!incomplete_line.empty()) {
                  push_line_locked(0, incomplete_line);
                  incomplete_line.clear();
                }
                for (int32_t li = 0; li < ev.display_line_count; ++li) {
                  const int32_t lidx = ev.display_first_line + li;
                  if (lidx >= 0 && lidx < rb.line_count && rb.text_buf) {
                    push_line_locked(
                        kind,
                        std::string_view(
                            rb.text_buf + rb.line_offsets[lidx],
                            static_cast<size_t>(rb.line_lengths[lidx])));
                  }
                }
              }
            }
          } else {
            non_cmd_mux_bytes += 7 + fm.length + 2;
          }
        }
      }
      if (filter_config_only) {
        ++revision;
        return;
      }
    }

    if (hex_mode && parse_imu) {
      imu_parser.feed_fn(data, len, [&](const RtkImuFrame& frame) {
        rtk::format_imu_data_summary(frame, tmp_text);
        tmp_text.push_back('\n');
        append_stream_text_locked(tmp_text);
      });
    } else if (hex_mode) {
      const size_t needed = len * 3;
      if (tmp_hex.size() < needed) tmp_hex.resize(needed);
      size_t hex_len = 0;
      if (rtk_format_hex_bytes(data, len, tmp_hex.data(), tmp_hex.size(), &hex_len) == RTK_OK) {
        append_stream_text_locked(std::string_view(tmp_hex.data(), hex_len));
      }
    } else {
      tmp_text.clear();
      tmp_text.reserve(len);
      rtk::append_utf8_sanitized(tmp_text, data, len);
      append_stream_text_locked(tmp_text);
    }
  }

  static void raw_hook(const uint8_t* data, size_t len, void* ctx) {
    static_cast<RtkSerialTerminal*>(ctx)->feed_rx_internal(data, len);
  }
};

extern "C" {

RTK_API RtkSerialTerminal* rtk_serial_terminal_create(int32_t max_lines) {
  try {
    return new RtkSerialTerminal(max_lines);
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_serial_terminal_destroy(RtkSerialTerminal* term) {
  delete term;
}

RTK_API void rtk_serial_terminal_set_options(
    RtkSerialTerminal* term,
    int32_t hex_mode,
    int32_t parse_imu,
    int32_t stm32_config_mode,
    int32_t filter_config_only) {
  if (!term) return;
  std::lock_guard<std::mutex> lock(term->mu);
  const bool next_filter = filter_config_only != 0;
  const bool next_cfg = stm32_config_mode != 0;
  term->hex_mode = hex_mode != 0;
  term->parse_imu = parse_imu != 0;
  term->stm32_config_mode = next_cfg;
  if (next_filter && !term->filter_config_only) {
    term->incomplete_line.clear();
    term->reset_config_locked();
  }
  term->filter_config_only = next_filter;
  ++term->revision;
}

RTK_API void rtk_serial_terminal_attach_serial(
    RtkSerialTerminal* term,
    RtkSerialPort* port_or_null) {
  if (!term) return;
  RtkSerialPort* old_port = nullptr;
  {
    std::lock_guard<std::mutex> lock(term->mu);
    if (term->attached_port == port_or_null) return;
    old_port = term->attached_port;
    term->attached_port = port_or_null;
  }
  // Remove old hook outside term->mu to prevent lock inversion with serial hooks_mu.
  if (old_port) {
    rtk::internal_serial_remove_raw_hook(old_port, term);
  }
  if (port_or_null) {
    rtk::internal_serial_add_raw_hook(port_or_null, term, &RtkSerialTerminal::raw_hook, term);
  }
}

RTK_API void rtk_serial_terminal_feed_rx(
    RtkSerialTerminal* term,
    const uint8_t* data,
    size_t len) {
  if (!term) return;
  term->feed_rx_internal(data, len);
}

RTK_API void rtk_serial_terminal_append_line(
    RtkSerialTerminal* term,
    int32_t kind,
    const char* text_utf8,
    size_t len,
    int32_t flush_incomplete) {
  if (!term) return;
  std::lock_guard<std::mutex> lock(term->mu);
  if (flush_incomplete && !term->incomplete_line.empty()) {
    term->push_line_locked(0, term->incomplete_line);
    term->incomplete_line.clear();
  }
  if (text_utf8 && len > 0) {
    term->push_line_locked(static_cast<uint8_t>(kind & 0xFF), std::string_view(text_utf8, len));
  } else if (len == 0) {
    term->push_line_locked(static_cast<uint8_t>(kind & 0xFF), std::string_view());
  }
}

RTK_API void rtk_serial_terminal_clear(RtkSerialTerminal* term) {
  if (!term) return;
  std::lock_guard<std::mutex> lock(term->mu);
  term->lines.clear();
  term->incomplete_line.clear();
  term->imu_parser.reset();
  term->reset_config_locked();
  ++term->revision;
}

RTK_API void rtk_serial_terminal_reset_config_parsers(RtkSerialTerminal* term) {
  if (!term) return;
  std::lock_guard<std::mutex> lock(term->mu);
  term->reset_config_locked();
  ++term->revision;
}

RTK_API int32_t rtk_serial_terminal_snapshot(
    RtkSerialTerminal* term,
    int64_t last_revision,
    RtkSerialTerminalSnapshot* out_snapshot) {
  if (!term || !out_snapshot) return RTK_ERR_INVALID_ARG;
  std::memset(out_snapshot, 0, sizeof(*out_snapshot));
  std::lock_guard<std::mutex> lock(term->mu);
  int64_t dropped_noise = 0;
  if (term->mux_parser) {
    int64_t c = 0, s = 0;
    rtk_uart_mux_parser_stats(term->mux_parser, &c, &s, &dropped_noise);
  }
  out_snapshot->filtered_rx_bytes = dropped_noise + term->non_cmd_mux_bytes;
  out_snapshot->revision = term->revision;
  if (term->revision == last_revision) {
    out_snapshot->changed = 0;
    return RTK_OK;
  }

  term->out_text.clear();
  term->out_off.clear();
  term->out_len.clear();
  term->out_kind.clear();
  term->out_off.reserve(term->lines.size());
  term->out_len.reserve(term->lines.size());
  term->out_kind.reserve(term->lines.size());
  for (const auto& l : term->lines) {
    term->out_off.push_back(static_cast<int32_t>(term->out_text.size()));
    term->out_len.push_back(static_cast<int32_t>(l.text.size()));
    term->out_kind.push_back(l.kind);
    term->out_text.append(l.text);
  }
  term->out_incomplete = term->incomplete_line;

  out_snapshot->changed = 1;
  out_snapshot->line_count = static_cast<int32_t>(term->out_len.size());
  out_snapshot->text_buf = term->out_text.empty() ? nullptr : term->out_text.data();
  out_snapshot->text_len = term->out_text.size();
  out_snapshot->line_offsets = term->out_off.empty() ? nullptr : term->out_off.data();
  out_snapshot->line_lengths = term->out_len.empty() ? nullptr : term->out_len.data();
  out_snapshot->line_kinds = term->out_kind.empty() ? nullptr : term->out_kind.data();
  out_snapshot->incomplete_line =
      term->out_incomplete.empty() ? nullptr : term->out_incomplete.data();
  out_snapshot->incomplete_len = term->out_incomplete.size();
  return RTK_OK;
}

}  // extern "C"
