#include "rtk_internal.hpp"
#include "tls_socket.hpp"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstring>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

namespace {

inline int64_t steady_now_ms() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

inline int64_t wall_now_ms() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

void append_varint(std::vector<uint8_t>& out, size_t len) {
  do {
    uint8_t b = static_cast<uint8_t>(len & 0x7Fu);
    len >>= 7;
    if (len > 0) b |= 0x80u;
    out.push_back(b);
  } while (len > 0);
}

void append_utf8_field(std::vector<uint8_t>& out, std::string_view s) {
  const size_t n = std::min<size_t>(s.size(), 65535u);
  out.push_back(static_cast<uint8_t>((n >> 8) & 0xFFu));
  out.push_back(static_cast<uint8_t>(n & 0xFFu));
  out.insert(out.end(), s.data(), s.data() + n);
}

std::vector<uint8_t> build_connect_packet(
    const std::string& client_id,
    int32_t keep_alive_s,
    const std::string& username,
    const std::string& password) {
  std::vector<uint8_t> body;
  body.reserve(64 + client_id.size() + username.size() + password.size());
  static constexpr uint8_t kProto[] = {0x00, 0x04, 'M', 'Q', 'T', 'T', 0x04};
  body.insert(body.end(), std::begin(kProto), std::end(kProto));
  uint8_t flags = 0x02; // cleanSession
  const bool has_user = !username.empty();
  const bool has_pass = has_user && !password.empty(); // MQTT 3.1.1 §3.1.2.9
  if (has_user) flags |= 0x80;
  if (has_pass) flags |= 0x40;
  body.push_back(flags);
  const uint16_t ka = static_cast<uint16_t>(std::clamp(keep_alive_s, 0, 65535));
  body.push_back(static_cast<uint8_t>((ka >> 8) & 0xFFu));
  body.push_back(static_cast<uint8_t>(ka & 0xFFu));
  append_utf8_field(body, client_id);
  if (has_user) append_utf8_field(body, username);
  if (has_pass) append_utf8_field(body, password);

  std::vector<uint8_t> pkt;
  pkt.reserve(5 + body.size());
  pkt.push_back(0x10);
  append_varint(pkt, body.size());
  pkt.insert(pkt.end(), body.begin(), body.end());
  return pkt;
}

std::vector<uint8_t> build_subscribe_packet(uint16_t packet_id, const std::string& topic) {
  std::vector<uint8_t> body;
  body.reserve(8 + topic.size());
  body.push_back(static_cast<uint8_t>((packet_id >> 8) & 0xFFu));
  body.push_back(static_cast<uint8_t>(packet_id & 0xFFu));
  append_utf8_field(body, topic);
  body.push_back(0x00); // QoS 0

  std::vector<uint8_t> pkt;
  pkt.reserve(5 + body.size());
  pkt.push_back(0x82);
  append_varint(pkt, body.size());
  pkt.insert(pkt.end(), body.begin(), body.end());
  return pkt;
}

constexpr size_t kMaxMqttPacketBody = 65536u;

class BufferedSocketReader {
 public:
  explicit BufferedSocketReader(rtk::TlsSocket& s) : sock_(s) {}

  void reset() {
    off_ = 0;
    len_ = 0;
  }

  bool has_buffered() const { return off_ < len_; }

  // Returns: >0 byte value (0..255), 0 EOF, -2 timeout, -1 error/cancelled.
  int read_byte(int32_t timeout_ms, std::string& err) {
    if (off_ < len_) return buf_[off_++];
    const int got = sock_.recv_some(buf_, sizeof(buf_), timeout_ms, err);
    if (got <= 0) return got;
    off_ = 0;
    len_ = static_cast<size_t>(got);
    return buf_[off_++];
  }

  bool read_exact(uint8_t* dst, size_t n, int32_t timeout_ms, std::string& err) {
    const int64_t deadline = steady_now_ms() + std::max<int32_t>(timeout_ms, 1);
    size_t done = 0;
    while (done < n) {
      if (off_ < len_) {
        const size_t take = std::min(n - done, len_ - off_);
        std::memcpy(dst + done, buf_ + off_, take);
        off_ += take;
        done += take;
        continue;
      }
      const int64_t rem = deadline - steady_now_ms();
      if (rem <= 0) {
        err = "read timeout";
        return false;
      }
      const int got = sock_.recv_some(buf_, sizeof(buf_), static_cast<int32_t>(rem), err);
      if (got == 0) {
        err = "unexpected EOF";
        return false;
      }
      if (got < 0) {
        if (got == -2) err = "read timeout";
        return false;
      }
      off_ = 0;
      len_ = static_cast<size_t>(got);
    }
    return true;
  }

  bool drain_bytes(size_t n, int32_t timeout_ms, std::string& err) {
    uint8_t scratch[4096];
    size_t rem = n;
    while (rem > 0) {
      const size_t chunk = std::min(rem, sizeof(scratch));
      if (!read_exact(scratch, chunk, timeout_ms, err)) return false;
      rem -= chunk;
    }
    return true;
  }

  // Returns: 1 ok, 0 EOF, -2 timeout, -1 error/cancelled.
  int read_packet(
      uint8_t& out_type,
      uint8_t& out_flags,
      std::vector<uint8_t>& out_body,
      bool& out_oversized,
      int32_t first_byte_timeout_ms,
      std::string& err) {
    out_oversized = false;
    const int h = read_byte(first_byte_timeout_ms, err);
    if (h <= 0) return h;
    out_type = static_cast<uint8_t>((h >> 4) & 0x0F);
    out_flags = static_cast<uint8_t>(h & 0x0F);

    size_t mult = 1;
    size_t rem_len = 0;
    int digits = 0;
    for (;;) {
      const int b = read_byte(5000, err);
      if (b <= 0) {
        if (b == 0) err = "truncated remaining length";
        return -1;
      }
      ++digits;
      if (digits > 4) {
        err = "malformed remaining length";
        return -1;
      }
      rem_len += static_cast<size_t>(b & 0x7F) * mult;
      mult *= 128;
      if ((b & 0x80) == 0) break;
    }

    if (rem_len > kMaxMqttPacketBody) {
      out_oversized = true;
      out_body.clear();
      if (!drain_bytes(rem_len, 10000, err)) return -1;
      return 1;
    }

    out_body.resize(rem_len);
    if (rem_len > 0 && !read_exact(out_body.data(), rem_len, 5000, err)) {
      return -1;
    }
    return 1;
  }

 private:
  rtk::TlsSocket& sock_;
  uint8_t buf_[16384]{};
  size_t off_ = 0;
  size_t len_ = 0;
};

}  // namespace

struct RtkMqttClient {
  rtk::TlsSocket socket;
  std::thread worker;
  std::atomic<bool> stop_flag{false};

  std::mutex ev_mu;
  std::vector<RtkMqttEventMeta> pending_events;
  std::string pending_data;

  std::vector<RtkMqttEventMeta> out_events;
  std::string out_data;

  ~RtkMqttClient() {
    disconnect_internal();
  }

  void push_event(int32_t type, int32_t code = 0, std::string_view data = {}) {
    std::lock_guard<std::mutex> lock(ev_mu);
    RtkMqttEventMeta m{};
    m.type = type;
    m.code = code;
    m.wall_ms = wall_now_ms();
    m.data_offset = static_cast<int32_t>(pending_data.size());
    m.data_length = static_cast<int32_t>(data.size());
    if (!data.empty()) pending_data.append(data.data(), data.size());
    pending_events.push_back(m);
  }

  void disconnect_internal() {
    stop_flag.store(true, std::memory_order_release);
    if (socket.is_open()) {
      static constexpr uint8_t kDisc[2] = {0xE0, 0x00};
      std::string ignored;
      socket.send_all(kDisc, 2, 100, ignored);
    }
    socket.cancel();
    if (worker.joinable()) {
      worker.join();
    }
    socket.close();
  }
};

extern "C" {

RTK_API RtkMqttClient* rtk_mqtt_client_create(void) {
  try {
    return new RtkMqttClient();
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_mqtt_client_destroy(RtkMqttClient* client) {
  delete client;
}

RTK_API int32_t rtk_mqtt_client_connect(
    RtkMqttClient* client,
    const char* host_utf8,
    int32_t port,
    const char* client_id_utf8,
    const char* topic_utf8,
    const char* username_utf8,
    const char* password_utf8,
    int32_t tls,
    int32_t keep_alive_s,
    int32_t ping_timeout_s,
    int32_t connect_timeout_ms,
    int32_t subscribe_timeout_ms) {
  if (!client || !host_utf8 || !*host_utf8 || port <= 0 || !topic_utf8) {
    return RTK_ERR_INVALID_ARG;
  }
  client->disconnect_internal();
  {
    std::lock_guard<std::mutex> lock(client->ev_mu);
    client->pending_events.clear();
    client->pending_data.clear();
  }
  client->stop_flag.store(false, std::memory_order_release);

  const std::string host = host_utf8;
  const std::string client_id = client_id_utf8 ? client_id_utf8 : "";
  const std::string topic = topic_utf8;
  const std::string user = username_utf8 ? username_utf8 : "";
  const std::string pass = password_utf8 ? password_utf8 : "";
  const bool use_tls = tls != 0;
  const int32_t ka_ms = std::max<int32_t>(keep_alive_s, 1) * 1000;
  const int32_t ping_to_ms = std::max<int32_t>(ping_timeout_s, 1) * 1000;
  const int32_t conn_to_ms = std::max<int32_t>(connect_timeout_ms, 500);
  const int32_t sub_to_ms = std::max<int32_t>(subscribe_timeout_ms, 50);

  client->worker = std::thread([client, host, port, client_id, topic, user, pass,
                                use_tls, keep_alive_s, ka_ms, ping_to_ms, conn_to_ms, sub_to_ms]() {
    try {
      std::string err;
      if (!client->socket.connect(host, port, use_tls, conn_to_ms, err)) {
        if (!client->stop_flag.load(std::memory_order_acquire)) {
          client->push_event(RTK_MQTT_EVT_CONNECT_ERROR, 0, err);
        }
        return;
      }

      const auto conn_pkt = build_connect_packet(client_id, keep_alive_s, user, pass);
      if (!client->socket.send_all(conn_pkt.data(), conn_pkt.size(), conn_to_ms, err)) {
        client->socket.close();
        if (!client->stop_flag.load(std::memory_order_acquire)) {
          client->push_event(RTK_MQTT_EVT_CONNECT_ERROR, 0, err);
        }
        return;
      }

      BufferedSocketReader reader(client->socket);
      uint8_t ptype = 0, pflags = 0;
      std::vector<uint8_t> body;
      bool oversized = false;

      const int c_rc = reader.read_packet(ptype, pflags, body, oversized, conn_to_ms, err);
      if (c_rc <= 0 || oversized || ptype != 2 || body.size() < 2) {
        client->socket.close();
        if (!client->stop_flag.load(std::memory_order_acquire)) {
          client->push_event(
              RTK_MQTT_EVT_CONNECT_ERROR,
              0,
              err.empty() ? "MQTT CONNACK invalid or timeout" : err);
        }
        return;
      }
      const int32_t connack_code = body[1];
      if (connack_code != 0) {
        client->socket.close();
        if (!client->stop_flag.load(std::memory_order_acquire)) {
          client->push_event(RTK_MQTT_EVT_CONNECT_REJECTED, connack_code);
        }
        return;
      }

      const auto sub_pkt = build_subscribe_packet(1, topic);
      if (!client->socket.send_all(sub_pkt.data(), sub_pkt.size(), conn_to_ms, err)) {
        client->socket.close();
        if (!client->stop_flag.load(std::memory_order_acquire)) {
          client->push_event(RTK_MQTT_EVT_DISCONNECTED, 0, err);
        }
        return;
      }

      bool subscribed = false;
      const int64_t sub_deadline = steady_now_ms() + sub_to_ms;
      int64_t last_activity_ms = steady_now_ms();
      bool awaiting_pong = false;
      int64_t ping_sent_ms = 0;

      while (!client->stop_flag.load(std::memory_order_acquire)) {
        const int64_t now = steady_now_ms();
        int64_t wait_ms = 200;
        if (!subscribed) {
          const int64_t rem = sub_deadline - now;
          if (rem <= 0) {
            client->push_event(RTK_MQTT_EVT_SUBSCRIBE_TIMEOUT);
            break;
          }
          wait_ms = std::min(wait_ms, rem);
        } else if (awaiting_pong) {
          const int64_t rem = (ping_sent_ms + ping_to_ms) - now;
          if (rem <= 0) {
            client->push_event(RTK_MQTT_EVT_DISCONNECTED, 0, "心跳超时 (PINGRESP 未响应)");
            break;
          }
          wait_ms = std::min(wait_ms, rem);
        } else {
          const int64_t idle_rem = (last_activity_ms + ka_ms) - now;
          if (idle_rem <= 0) {
            static constexpr uint8_t kPing[2] = {0xC0, 0x00};
            if (!client->socket.send_all(kPing, 2, ping_to_ms, err)) {
              if (!client->stop_flag.load(std::memory_order_acquire)) {
                client->push_event(RTK_MQTT_EVT_DISCONNECTED, 0, err);
              }
              break;
            }
            awaiting_pong = true;
            ping_sent_ms = steady_now_ms();
            wait_ms = std::min<int64_t>(200, ping_to_ms);
          } else {
            wait_ms = std::min(wait_ms, idle_rem);
          }
        }

        const int rc = reader.read_packet(
            ptype, pflags, body, oversized, static_cast<int32_t>(std::max<int64_t>(wait_ms, 1)), err);
        if (rc == -2) continue;
        if (rc == 0) {
          if (!client->stop_flag.load(std::memory_order_acquire)) {
            client->push_event(RTK_MQTT_EVT_DISCONNECTED, 0, "连接断开");
          }
          break;
        }
        if (rc < 0) {
          if (!client->stop_flag.load(std::memory_order_acquire)) {
            client->push_event(RTK_MQTT_EVT_DISCONNECTED, 0, err);
          }
          break;
        }

        last_activity_ms = steady_now_ms();
        if (oversized) continue;

        if (ptype == 9) { // SUBACK
          if (body.size() >= 3 && body[2] != 0x80) {
            subscribed = true;
            client->push_event(RTK_MQTT_EVT_SUBSCRIBED);
          } else {
            client->push_event(RTK_MQTT_EVT_SUBSCRIBE_FAILED);
            break;
          }
        } else if (ptype == 13) { // PINGRESP
          awaiting_pong = false;
          client->push_event(RTK_MQTT_EVT_PONG);
        } else if (ptype == 3) { // PUBLISH
          if (body.size() < 2) continue;
          const uint16_t tlen = static_cast<uint16_t>((body[0] << 8) | body[1]);
          size_t off = 2 + tlen;
          if (off > body.size()) continue;
          const int qos = (pflags >> 1) & 0x03;
          uint16_t pkt_id = 0;
          if (qos > 0) {
            if (off + 2 > body.size()) continue;
            pkt_id = static_cast<uint16_t>((body[off] << 8) | body[off + 1]);
            off += 2;
            if (qos == 1) {
              const uint8_t puback[4] = {
                  0x40, 0x02, static_cast<uint8_t>(pkt_id >> 8), static_cast<uint8_t>(pkt_id & 0xFF)};
              client->socket.send_all(puback, 4, 1000, err);
            } else if (qos == 2) {
              const uint8_t pubrec[4] = {
                  0x50, 0x02, static_cast<uint8_t>(pkt_id >> 8), static_cast<uint8_t>(pkt_id & 0xFF)};
              client->socket.send_all(pubrec, 4, 1000, err);
            }
          }
          client->push_event(
              RTK_MQTT_EVT_MESSAGE,
              0,
              std::string_view(reinterpret_cast<const char*>(body.data() + off), body.size() - off));
        } else if (ptype == 6 && body.size() >= 2) { // PUBREL -> PUBCOMP
          const uint8_t pubcomp[4] = {0x70, 0x02, body[0], body[1]};
          client->socket.send_all(pubcomp, 4, 1000, err);
        }
      }
      client->socket.close();
    } catch (...) {
      client->socket.close();
      if (!client->stop_flag.load(std::memory_order_acquire)) {
        client->push_event(RTK_MQTT_EVT_CONNECT_ERROR, 0, "MQTT 线程异常");
      }
    }
  });
  return RTK_OK;
}

RTK_API void rtk_mqtt_client_disconnect(RtkMqttClient* client) {
  if (!client) return;
  client->disconnect_internal();
}

RTK_API int32_t rtk_mqtt_client_poll(
    RtkMqttClient* client,
    RtkMqttEventBatch* out_batch) {
  if (!client || !out_batch) return RTK_ERR_INVALID_ARG;
  std::memset(out_batch, 0, sizeof(*out_batch));
  {
    std::lock_guard<std::mutex> lock(client->ev_mu);
    client->out_events.swap(client->pending_events);
    client->pending_events.clear();
    client->out_data.swap(client->pending_data);
    client->pending_data.clear();
  }
  out_batch->events = client->out_events.empty() ? nullptr : client->out_events.data();
  out_batch->count = static_cast<int32_t>(client->out_events.size());
  out_batch->data_buf = client->out_data.empty() ? nullptr : client->out_data.data();
  out_batch->data_len = client->out_data.size();
  return RTK_OK;
}

}  // extern "C"
