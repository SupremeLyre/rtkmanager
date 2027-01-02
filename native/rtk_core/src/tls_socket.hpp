#ifndef RTK_TLS_SOCKET_HPP_
#define RTK_TLS_SOCKET_HPP_

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <string>

namespace rtk {

class TlsSocket {
 public:
  TlsSocket();
  ~TlsSocket();

  TlsSocket(const TlsSocket&) = delete;
  TlsSocket& operator=(const TlsSocket&) = delete;

  bool connect(
      const std::string& host,
      int32_t port,
      bool use_tls,
      int32_t timeout_ms,
      std::string& out_err);

  // Interrupts any blocking connect/wait/send/recv promptly from another thread.
  void cancel();
  void close();

  bool is_open() const { return open_.load(std::memory_order_acquire); }
  bool is_cancelled() const { return cancelled_.load(std::memory_order_acquire); }
  bool has_buffered_plaintext() const;

  // Returns: >0 readable, 0 timeout, -1 error/cancelled.
  int wait_readable(int32_t timeout_ms);

  // Sends all `len` bytes. Returns true on success.
  bool send_all(const uint8_t* data, size_t len, int32_t timeout_ms, std::string& out_err);

  // Reads up to `cap` bytes into `buf`.
  // Returns: >0 bytes read, 0 EOF, -2 timeout, -1 error/cancelled.
  int recv_some(uint8_t* buf, size_t cap, int32_t timeout_ms, std::string& out_err);

 private:
  struct Impl;
  Impl* impl_;
  std::atomic<bool> open_{false};
  std::atomic<bool> cancelled_{false};
};

}  // namespace rtk

#endif  // RTK_TLS_SOCKET_HPP_
