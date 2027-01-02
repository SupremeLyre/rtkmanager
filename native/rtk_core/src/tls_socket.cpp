#include "tls_socket.hpp"
#include "rtk_internal.hpp"

#include <algorithm>
#include <chrono>
#include <cstring>
#include <mutex>
#include <vector>

#ifdef _WIN32
  #ifndef SECURITY_WIN32
    #define SECURITY_WIN32
  #endif
  #include <winsock2.h>
  #include <ws2tcpip.h>
  #include <security.h>
  #include <schannel.h>
  #include <cryptuiapi.h>
#else
  #include <arpa/inet.h>
  #include <cerrno>
  #include <fcntl.h>
  #include <netdb.h>
  #include <netinet/in.h>
  #include <netinet/tcp.h>
  #include <poll.h>
  #include <sys/socket.h>
  #include <sys/types.h>
  #include <unistd.h>
  #ifdef RTK_HAS_OPENSSL
    #include <openssl/err.h>
    #include <openssl/ssl.h>
  #endif
#endif

namespace rtk {

namespace {

inline int64_t steady_now_ms() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

#ifdef _WIN32
std::once_flag g_wsa_once;
bool g_wsa_ok = false;

bool ensure_wsa() {
  std::call_once(g_wsa_once, []() {
    WSADATA wsa{};
    g_wsa_ok = (WSAStartup(MAKEWORD(2, 2), &wsa) == 0);
  });
  return g_wsa_ok;
}

std::string format_wsa_error(int code) {
  char buf[256]{};
  DWORD n = FormatMessageA(
      FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
      nullptr,
      static_cast<DWORD>(code),
      0,
      buf,
      static_cast<DWORD>(sizeof(buf) - 1),
      nullptr);
  if (n == 0) {
    return "socket error " + std::to_string(code);
  }
  while (n > 0 && (buf[n - 1] == '\r' || buf[n - 1] == '\n' || buf[n - 1] == ' ')) {
    --n;
  }
  return std::string(buf, n);
}
#endif

}  // namespace

struct TlsSocket::Impl {
  bool use_tls = false;
  std::mutex send_mu;

#ifdef _WIN32
  SOCKET sock = INVALID_SOCKET;
  WSAEVENT sock_event = WSA_INVALID_EVENT;
  WSAEVENT cancel_event = WSA_INVALID_EVENT;

  bool cred_valid = false;
  CredHandle cred_handle{};
  bool ctx_valid = false;
  CtxtHandle ctx_handle{};
  SecPkgContext_StreamSizes stream_sizes{};

  std::vector<uint8_t> enc_in;
  std::vector<uint8_t> plain_in;
  size_t plain_off = 0;

  bool raw_send_all(const uint8_t* data, size_t len, int32_t timeout_ms, std::atomic<bool>& cancelled, std::string& err) {
    const int64_t deadline = steady_now_ms() + std::max<int32_t>(timeout_ms, 1);
    size_t off = 0;
    while (off < len) {
      if (cancelled.load(std::memory_order_acquire)) {
        err = "cancelled";
        return false;
      }
      const int sent = ::send(
          sock,
          reinterpret_cast<const char*>(data + off),
          static_cast<int>(std::min<size_t>(len - off, 65536)),
          0);
      if (sent > 0) {
        off += static_cast<size_t>(sent);
        continue;
      }
      const int werr = WSAGetLastError();
      if (werr != WSAEWOULDBLOCK) {
        err = format_wsa_error(werr);
        return false;
      }
      const int64_t rem = deadline - steady_now_ms();
      if (rem <= 0) {
        err = "send timeout";
        return false;
      }
      WSAEventSelect(sock, sock_event, FD_WRITE | FD_CLOSE);
      HANDLE events[2] = {sock_event, cancel_event};
      const DWORD wait = WSAWaitForMultipleEvents(
          2, events, FALSE, static_cast<DWORD>(std::min<int64_t>(rem, 1000)), FALSE);
      if (wait == WSA_WAIT_EVENT_0 + 1) {
        err = "cancelled";
        return false;
      }
      if (wait == WSA_WAIT_EVENT_0) {
        WSANETWORKEVENTS ne{};
        WSAEnumNetworkEvents(sock, sock_event, &ne);
        if (ne.lNetworkEvents & FD_CLOSE) {
          err = "connection closed";
          return false;
        }
      }
    }
    return true;
  }

  int raw_recv_once(uint8_t* buf, size_t cap, int32_t timeout_ms, std::atomic<bool>& cancelled, std::string& err) {
    const int64_t deadline = steady_now_ms() + std::max<int32_t>(timeout_ms, 0);
    for (;;) {
      if (cancelled.load(std::memory_order_acquire)) {
        err = "cancelled";
        return -1;
      }
      const int got = ::recv(sock, reinterpret_cast<char*>(buf), static_cast<int>(cap), 0);
      if (got > 0) return got;
      if (got == 0) return 0;
      const int werr = WSAGetLastError();
      if (werr != WSAEWOULDBLOCK) {
        err = format_wsa_error(werr);
        return -1;
      }
      const int64_t rem = deadline - steady_now_ms();
      if (rem <= 0) return -2;
      WSAEventSelect(sock, sock_event, FD_READ | FD_CLOSE);
      HANDLE events[2] = {sock_event, cancel_event};
      const DWORD wait = WSAWaitForMultipleEvents(
          2, events, FALSE, static_cast<DWORD>(std::min<int64_t>(rem, 5000)), FALSE);
      if (wait == WSA_WAIT_EVENT_0 + 1) {
        err = "cancelled";
        return -1;
      }
      if (wait == WSA_WAIT_EVENT_0) {
        WSANETWORKEVENTS ne{};
        WSAEnumNetworkEvents(sock, sock_event, &ne);
        if ((ne.lNetworkEvents & FD_READ) == 0 && (ne.lNetworkEvents & FD_CLOSE) != 0) {
          // One final recv to drain any remaining bytes before EOF.
          const int tail = ::recv(sock, reinterpret_cast<char*>(buf), static_cast<int>(cap), 0);
          return tail >= 0 ? tail : 0;
        }
      }
    }
  }

  bool schannel_handshake(const std::string& host, int32_t timeout_ms, std::atomic<bool>& cancelled, std::string& err) {
    SCHANNEL_CRED cred{};
    cred.dwVersion = SCHANNEL_CRED_VERSION;
    cred.dwFlags = SCH_CRED_NO_DEFAULT_CREDS | SCH_CRED_AUTO_CRED_VALIDATION | SCH_USE_STRONG_CRYPTO;
    TimeStamp expiry{};
    SECURITY_STATUS st = AcquireCredentialsHandleW(
        nullptr,
        const_cast<LPWSTR>(UNISP_NAME_W),
        SECPKG_CRED_OUTBOUND,
        nullptr,
        &cred,
        nullptr,
        nullptr,
        &cred_handle,
        &expiry);
    if (st != SEC_E_OK) {
      err = "TLS AcquireCredentialsHandle failed: " + std::to_string(st);
      return false;
    }
    cred_valid = true;

    std::wstring whost = utf8_to_wide(host.c_str());
    const DWORD req_flags = ISC_REQ_SEQUENCE_DETECT |
                            ISC_REQ_REPLAY_DETECT |
                            ISC_REQ_CONFIDENTIALITY |
                            ISC_RET_EXTENDED_ERROR |
                            ISC_REQ_ALLOCATE_MEMORY |
                            ISC_REQ_STREAM;

    SecBuffer out_bufs[1]{};
    out_bufs[0].BufferType = SECBUFFER_TOKEN;
    SecBufferDesc out_desc{SECBUFFER_VERSION, 1, out_bufs};
    DWORD out_flags = 0;

    st = InitializeSecurityContextW(
        &cred_handle,
        nullptr,
        whost.empty() ? nullptr : whost.data(),
        req_flags,
        0,
        SECURITY_NATIVE_DREP,
        nullptr,
        0,
        &ctx_handle,
        &out_desc,
        &out_flags,
        &expiry);
    if (st != SEC_I_CONTINUE_NEEDED && st != SEC_E_OK) {
      err = "TLS InitializeSecurityContext failed: " + std::to_string(st);
      return false;
    }
    ctx_valid = true;

    if (out_bufs[0].cbBuffer > 0 && out_bufs[0].pvBuffer) {
      const bool ok = raw_send_all(
          static_cast<const uint8_t*>(out_bufs[0].pvBuffer),
          out_bufs[0].cbBuffer,
          timeout_ms,
          cancelled,
          err);
      FreeContextBuffer(out_bufs[0].pvBuffer);
      if (!ok) return false;
    }

    const int64_t deadline = steady_now_ms() + std::max<int32_t>(timeout_ms, 1000);
    enc_in.clear();
    uint8_t tmp[16384];

    while (st == SEC_I_CONTINUE_NEEDED || st == SEC_E_INCOMPLETE_MESSAGE) {
      if (cancelled.load(std::memory_order_acquire)) {
        err = "cancelled";
        return false;
      }
      if (enc_in.empty() || st == SEC_E_INCOMPLETE_MESSAGE) {
        const int64_t rem = deadline - steady_now_ms();
        if (rem <= 0) {
          err = "TLS handshake timeout";
          return false;
        }
        const int got = raw_recv_once(tmp, sizeof(tmp), static_cast<int32_t>(rem), cancelled, err);
        if (got <= 0) {
          if (err.empty()) err = "TLS handshake EOF";
          return false;
        }
        enc_in.insert(enc_in.end(), tmp, tmp + got);
      }

      SecBuffer in_bufs[2]{};
      in_bufs[0].pvBuffer = enc_in.data();
      in_bufs[0].cbBuffer = static_cast<unsigned long>(enc_in.size());
      in_bufs[0].BufferType = SECBUFFER_TOKEN;
      in_bufs[1].BufferType = SECBUFFER_EMPTY;
      SecBufferDesc in_desc{SECBUFFER_VERSION, 2, in_bufs};

      out_bufs[0].pvBuffer = nullptr;
      out_bufs[0].cbBuffer = 0;
      out_bufs[0].BufferType = SECBUFFER_TOKEN;
      out_desc = {SECBUFFER_VERSION, 1, out_bufs};

      st = InitializeSecurityContextW(
          &cred_handle,
          &ctx_handle,
          whost.empty() ? nullptr : whost.data(),
          req_flags,
          0,
          SECURITY_NATIVE_DREP,
          &in_desc,
          0,
          nullptr,
          &out_desc,
          &out_flags,
          &expiry);

      if (st == SEC_E_OK || st == SEC_I_CONTINUE_NEEDED ||
          (FAILED(st) && (out_flags & ISC_RET_EXTENDED_ERROR))) {
        if (out_bufs[0].cbBuffer > 0 && out_bufs[0].pvBuffer) {
          const bool ok = raw_send_all(
              static_cast<const uint8_t*>(out_bufs[0].pvBuffer),
              out_bufs[0].cbBuffer,
              timeout_ms,
              cancelled,
              err);
          FreeContextBuffer(out_bufs[0].pvBuffer);
          if (!ok) return false;
        }
      }
      if (st == SEC_E_INCOMPLETE_MESSAGE) {
        continue;
      }
      if (st != SEC_E_OK && st != SEC_I_CONTINUE_NEEDED) {
        err = "TLS handshake failed: " + std::to_string(st);
        return false;
      }
      if (in_bufs[1].BufferType == SECBUFFER_EXTRA && in_bufs[1].cbBuffer > 0) {
        const size_t extra = in_bufs[1].cbBuffer;
        const size_t consumed = enc_in.size() - extra;
        enc_in.erase(enc_in.begin(), enc_in.begin() + static_cast<ptrdiff_t>(consumed));
      } else {
        enc_in.clear();
      }
    }

    st = QueryContextAttributesW(&ctx_handle, SECPKG_ATTR_STREAM_SIZES, &stream_sizes);
    if (st != SEC_E_OK) {
      err = "TLS QueryContextAttributes failed: " + std::to_string(st);
      return false;
    }
    return true;
  }

  void schannel_cleanup() {
    if (ctx_valid) {
      DeleteSecurityContext(&ctx_handle);
      ctx_valid = false;
    }
    if (cred_valid) {
      FreeCredentialsHandle(&cred_handle);
      cred_valid = false;
    }
    enc_in.clear();
    plain_in.clear();
    plain_off = 0;
  }
#else
  int fd = -1;
  int cancel_pipe[2] = {-1, -1};
  #ifdef RTK_HAS_OPENSSL
  SSL_CTX* ssl_ctx = nullptr;
  SSL* ssl = nullptr;
  #endif
#endif
};

TlsSocket::TlsSocket() : impl_(new Impl()) {
#ifdef _WIN32
  impl_->cancel_event = WSACreateEvent();
  impl_->sock_event = WSACreateEvent();
#else
  if (::pipe(impl_->cancel_pipe) == 0) {
    ::fcntl(impl_->cancel_pipe[0], F_SETFL, O_NONBLOCK);
    ::fcntl(impl_->cancel_pipe[1], F_SETFL, O_NONBLOCK);
  }
#endif
}

TlsSocket::~TlsSocket() {
  close();
#ifdef _WIN32
  if (impl_->cancel_event != WSA_INVALID_EVENT) WSACloseEvent(impl_->cancel_event);
  if (impl_->sock_event != WSA_INVALID_EVENT) WSACloseEvent(impl_->sock_event);
#else
  if (impl_->cancel_pipe[0] >= 0) ::close(impl_->cancel_pipe[0]);
  if (impl_->cancel_pipe[1] >= 0) ::close(impl_->cancel_pipe[1]);
#endif
  delete impl_;
}

bool TlsSocket::has_buffered_plaintext() const {
#ifdef _WIN32
  return impl_->plain_off < impl_->plain_in.size();
#elif defined(RTK_HAS_OPENSSL)
  return impl_->ssl && SSL_pending(impl_->ssl) > 0;
#else
  return false;
#endif
}

void TlsSocket::cancel() {
  cancelled_.store(true, std::memory_order_release);
#ifdef _WIN32
  if (impl_->cancel_event != WSA_INVALID_EVENT) {
    WSASetEvent(impl_->cancel_event);
  }
#else
  if (impl_->cancel_pipe[1] >= 0) {
    const char b = 1;
    (void)::write(impl_->cancel_pipe[1], &b, 1);
  }
#endif
}

void TlsSocket::close() {
  open_.store(false, std::memory_order_release);
  std::lock_guard<std::mutex> lock(impl_->send_mu);
#ifdef _WIN32
  impl_->schannel_cleanup();
  if (impl_->sock != INVALID_SOCKET) {
    ::closesocket(impl_->sock);
    impl_->sock = INVALID_SOCKET;
  }
#else
  #ifdef RTK_HAS_OPENSSL
  if (impl_->ssl) {
    SSL_shutdown(impl_->ssl);
    SSL_free(impl_->ssl);
    impl_->ssl = nullptr;
  }
  if (impl_->ssl_ctx) {
    SSL_CTX_free(impl_->ssl_ctx);
    impl_->ssl_ctx = nullptr;
  }
  #endif
  if (impl_->fd >= 0) {
    ::close(impl_->fd);
    impl_->fd = -1;
  }
#endif
}

bool TlsSocket::connect(
    const std::string& host,
    int32_t port,
    bool use_tls,
    int32_t timeout_ms,
    std::string& out_err) {
  close();
  cancelled_.store(false, std::memory_order_release);
  impl_->use_tls = use_tls;

#ifdef _WIN32
  WSAResetEvent(impl_->cancel_event);
  WSAResetEvent(impl_->sock_event);
  if (!ensure_wsa()) {
    out_err = "WSAStartup failed";
    return false;
  }
#else
  char drain[64];
  while (impl_->cancel_pipe[0] >= 0 && ::read(impl_->cancel_pipe[0], drain, sizeof(drain)) > 0) {}
#endif

  struct addrinfo hints{};
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_STREAM;
  struct addrinfo* res = nullptr;
  const std::string port_str = std::to_string(port);
  const int gai = ::getaddrinfo(host.c_str(), port_str.c_str(), &hints, &res);
  if (gai != 0 || !res) {
    out_err = "DNS lookup failed for " + host;
    return false;
  }

  const int64_t deadline = steady_now_ms() + std::max<int32_t>(timeout_ms, 500);
  bool connected = false;

  for (struct addrinfo* rp = res; rp != nullptr; rp = rp->ai_next) {
    if (cancelled_.load(std::memory_order_acquire)) {
      out_err = "cancelled";
      break;
    }
    const int64_t rem = deadline - steady_now_ms();
    if (rem <= 0) {
      out_err = "connect timeout";
      break;
    }

#ifdef _WIN32
    SOCKET s = ::socket(rp->ai_family, rp->ai_socktype, rp->ai_protocol);
    if (s == INVALID_SOCKET) continue;
    u_long nonblock = 1;
    ioctlsocket(s, FIONBIO, &nonblock);
    int nodelay = 1;
    setsockopt(s, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<const char*>(&nodelay), sizeof(nodelay));

    WSAEventSelect(s, impl_->sock_event, FD_CONNECT | FD_CLOSE);
    const int rc = ::connect(s, rp->ai_addr, static_cast<int>(rp->ai_addrlen));
    if (rc == 0) {
      impl_->sock = s;
      connected = true;
      break;
    }
    if (WSAGetLastError() == WSAEWOULDBLOCK) {
      HANDLE events[2] = {impl_->sock_event, impl_->cancel_event};
      const DWORD wait = WSAWaitForMultipleEvents(
          2, events, FALSE, static_cast<DWORD>(rem), FALSE);
      if (wait == WSA_WAIT_EVENT_0) {
        WSANETWORKEVENTS ne{};
        WSAEnumNetworkEvents(s, impl_->sock_event, &ne);
        if ((ne.lNetworkEvents & FD_CONNECT) && ne.iErrorCode[FD_CONNECT_BIT] == 0) {
          impl_->sock = s;
          connected = true;
          break;
        }
        out_err = format_wsa_error(ne.iErrorCode[FD_CONNECT_BIT]);
      } else if (wait == WSA_WAIT_EVENT_0 + 1) {
        out_err = "cancelled";
        ::closesocket(s);
        break;
      } else {
        out_err = "connect timeout";
      }
    } else {
      out_err = format_wsa_error(WSAGetLastError());
    }
    ::closesocket(s);
#else
    int s = ::socket(rp->ai_family, rp->ai_socktype, rp->ai_protocol);
    if (s < 0) continue;
    ::fcntl(s, F_SETFL, O_NONBLOCK);
    int nodelay = 1;
    ::setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay));

    const int rc = ::connect(s, rp->ai_addr, rp->ai_addrlen);
    if (rc == 0) {
      impl_->fd = s;
      connected = true;
      break;
    }
    if (errno == EINPROGRESS) {
      struct pollfd pfds[2]{};
      pfds[0].fd = s;
      pfds[0].events = POLLOUT;
      pfds[1].fd = impl_->cancel_pipe[0];
      pfds[1].events = POLLIN;
      const int pr = ::poll(pfds, 2, static_cast<int>(rem));
      if (pr > 0 && (pfds[1].revents & POLLIN)) {
        out_err = "cancelled";
        ::close(s);
        break;
      }
      if (pr > 0 && (pfds[0].revents & (POLLOUT | POLLERR | POLLHUP))) {
        int so_err = 0;
        socklen_t len = sizeof(so_err);
        if (::getsockopt(s, SOL_SOCKET, SO_ERROR, &so_err, &len) == 0 && so_err == 0) {
          impl_->fd = s;
          connected = true;
          break;
        }
        out_err = std::strerror(so_err ? so_err : ECONNREFUSED);
      } else if (pr == 0) {
        out_err = "connect timeout";
      }
    } else {
      out_err = std::strerror(errno);
    }
    ::close(s);
#endif
  }

  ::freeaddrinfo(res);
  if (!connected) {
    if (out_err.empty()) out_err = "connection failed";
    return false;
  }

  if (use_tls) {
#ifdef _WIN32
    if (!impl_->schannel_handshake(host, timeout_ms, cancelled_, out_err)) {
      close();
      return false;
    }
#elif defined(RTK_HAS_OPENSSL)
    impl_->ssl_ctx = SSL_CTX_new(TLS_client_method());
    if (!impl_->ssl_ctx) {
      out_err = "SSL_CTX_new failed";
      close();
      return false;
    }
    SSL_CTX_set_default_verify_paths(impl_->ssl_ctx);
    SSL_CTX_set_verify(impl_->ssl_ctx, SSL_VERIFY_PEER, nullptr);
    impl_->ssl = SSL_new(impl_->ssl_ctx);
    if (!impl_->ssl) {
      out_err = "SSL_new failed";
      close();
      return false;
    }
    SSL_set_tlsext_host_name(impl_->ssl, host.c_str());
    SSL_set1_host(impl_->ssl, host.c_str());
    SSL_set_fd(impl_->ssl, impl_->fd);
    const int64_t tls_deadline = steady_now_ms() + std::max<int32_t>(timeout_ms, 1000);
    for (;;) {
      const int hr = SSL_connect(impl_->ssl);
      if (hr == 1) break;
      const int ssl_err = SSL_get_error(impl_->ssl, hr);
      if (ssl_err != SSL_ERROR_WANT_READ && ssl_err != SSL_ERROR_WANT_WRITE) {
        out_err = "OpenSSL TLS handshake failed";
        close();
        return false;
      }
      const int64_t rem = tls_deadline - steady_now_ms();
      if (rem <= 0 || cancelled_.load(std::memory_order_acquire)) {
        out_err = cancelled_.load() ? "cancelled" : "TLS handshake timeout";
        close();
        return false;
      }
      struct pollfd pfds[2]{};
      pfds[0].fd = impl_->fd;
      pfds[0].events = (ssl_err == SSL_ERROR_WANT_READ) ? POLLIN : POLLOUT;
      pfds[1].fd = impl_->cancel_pipe[0];
      pfds[1].events = POLLIN;
      ::poll(pfds, 2, static_cast<int>(rem));
    }
#else
    out_err = "TLS not compiled in on this platform";
    close();
    return false;
#endif
  }

  open_.store(true, std::memory_order_release);
  return true;
}

int TlsSocket::wait_readable(int32_t timeout_ms) {
  if (!open_.load(std::memory_order_acquire) || cancelled_.load(std::memory_order_acquire)) {
    return -1;
  }
  if (has_buffered_plaintext()) return 1;

#ifdef _WIN32
  if (impl_->use_tls && !impl_->enc_in.empty()) return 1;
  u_long avail = 0;
  if (ioctlsocket(impl_->sock, FIONREAD, &avail) == 0 && avail > 0) return 1;
  WSAEventSelect(impl_->sock, impl_->sock_event, FD_READ | FD_CLOSE);
  HANDLE events[2] = {impl_->sock_event, impl_->cancel_event};
  const DWORD wait = WSAWaitForMultipleEvents(
      2, events, FALSE, static_cast<DWORD>(std::max<int32_t>(timeout_ms, 0)), FALSE);
  if (wait == WSA_WAIT_TIMEOUT) return 0;
  if (wait == WSA_WAIT_EVENT_0) return 1;
  return -1;
#else
  struct pollfd pfds[2]{};
  pfds[0].fd = impl_->fd;
  pfds[0].events = POLLIN;
  pfds[1].fd = impl_->cancel_pipe[0];
  pfds[1].events = POLLIN;
  const int pr = ::poll(pfds, 2, std::max<int32_t>(timeout_ms, 0));
  if (pr == 0) return 0;
  if (pr < 0 || (pfds[1].revents & POLLIN)) return -1;
  return 1;
#endif
}

bool TlsSocket::send_all(const uint8_t* data, size_t len, int32_t timeout_ms, std::string& out_err) {
  if (!open_.load(std::memory_order_acquire)) {
    out_err = "socket closed";
    return false;
  }
  std::lock_guard<std::mutex> lock(impl_->send_mu);
  if (!open_.load(std::memory_order_acquire)) {
    out_err = "socket closed";
    return false;
  }
#ifdef _WIN32
  if (!impl_->use_tls) {
    return impl_->raw_send_all(data, len, timeout_ms, cancelled_, out_err);
  }
  size_t off = 0;
  std::vector<uint8_t> pkt;
  while (off < len) {
    const size_t chunk = std::min<size_t>(len - off, impl_->stream_sizes.cbMaximumMessage);
    pkt.resize(impl_->stream_sizes.cbHeader + chunk + impl_->stream_sizes.cbTrailer);
    std::memcpy(pkt.data() + impl_->stream_sizes.cbHeader, data + off, chunk);

    SecBuffer bufs[4]{};
    bufs[0] = {impl_->stream_sizes.cbHeader, SECBUFFER_STREAM_HEADER, pkt.data()};
    bufs[1] = {static_cast<unsigned long>(chunk), SECBUFFER_DATA, pkt.data() + impl_->stream_sizes.cbHeader};
    bufs[2] = {impl_->stream_sizes.cbTrailer, SECBUFFER_STREAM_TRAILER, pkt.data() + impl_->stream_sizes.cbHeader + chunk};
    bufs[3] = {0, SECBUFFER_EMPTY, nullptr};
    SecBufferDesc desc{SECBUFFER_VERSION, 4, bufs};

    const SECURITY_STATUS st = EncryptMessage(&impl_->ctx_handle, 0, &desc, 0);
    if (st != SEC_E_OK) {
      out_err = "TLS EncryptMessage failed: " + std::to_string(st);
      return false;
    }
    const size_t total = static_cast<size_t>(bufs[0].cbBuffer) + bufs[1].cbBuffer + bufs[2].cbBuffer;
    if (!impl_->raw_send_all(pkt.data(), total, timeout_ms, cancelled_, out_err)) {
      return false;
    }
    off += chunk;
  }
  return true;
#else
  const int64_t deadline = steady_now_ms() + std::max<int32_t>(timeout_ms, 1);
  size_t off = 0;
  while (off < len) {
    if (cancelled_.load(std::memory_order_acquire)) {
      out_err = "cancelled";
      return false;
    }
  #ifdef RTK_HAS_OPENSSL
    if (impl_->use_tls && impl_->ssl) {
      const int sent = SSL_write(impl_->ssl, data + off, static_cast<int>(len - off));
      if (sent > 0) {
        off += static_cast<size_t>(sent);
        continue;
      }
      const int ssl_err = SSL_get_error(impl_->ssl, sent);
      if (ssl_err != SSL_ERROR_WANT_WRITE && ssl_err != SSL_ERROR_WANT_READ) {
        out_err = "SSL_write failed";
        return false;
      }
      const int64_t rem = deadline - steady_now_ms();
      if (rem <= 0) {
        out_err = "send timeout";
        return false;
      }
      struct pollfd pfds[2]{{impl_->fd, static_cast<short>(ssl_err == SSL_ERROR_WANT_READ ? POLLIN : POLLOUT), 0},
                            {impl_->cancel_pipe[0], POLLIN, 0}};
      ::poll(pfds, 2, static_cast<int>(std::min<int64_t>(rem, 1000)));
      continue;
    }
  #endif
    const ssize_t sent = ::send(impl_->fd, data + off, len - off,
  #ifdef MSG_NOSIGNAL
                                MSG_NOSIGNAL
  #else
                                0
  #endif
    );
    if (sent > 0) {
      off += static_cast<size_t>(sent);
      continue;
    }
    if (sent < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
      out_err = std::strerror(errno);
      return false;
    }
    const int64_t rem = deadline - steady_now_ms();
    if (rem <= 0) {
      out_err = "send timeout";
      return false;
    }
    struct pollfd pfds[2]{{impl_->fd, POLLOUT, 0}, {impl_->cancel_pipe[0], POLLIN, 0}};
    ::poll(pfds, 2, static_cast<int>(std::min<int64_t>(rem, 1000)));
  }
  return true;
#endif
}

int TlsSocket::recv_some(uint8_t* buf, size_t cap, int32_t timeout_ms, std::string& out_err) {
  if (!open_.load(std::memory_order_acquire)) {
    out_err = "socket closed";
    return -1;
  }
#ifdef _WIN32
  if (!impl_->use_tls) {
    return impl_->raw_recv_once(buf, cap, timeout_ms, cancelled_, out_err);
  }
  if (impl_->plain_off < impl_->plain_in.size()) {
    const size_t n = std::min(cap, impl_->plain_in.size() - impl_->plain_off);
    std::memcpy(buf, impl_->plain_in.data() + impl_->plain_off, n);
    impl_->plain_off += n;
    if (impl_->plain_off >= impl_->plain_in.size()) {
      impl_->plain_in.clear();
      impl_->plain_off = 0;
    }
    return static_cast<int>(n);
  }

  const int64_t deadline = steady_now_ms() + std::max<int32_t>(timeout_ms, 0);
  uint8_t tmp[16384];
  for (;;) {
    if (!impl_->enc_in.empty()) {
      SecBuffer bufs[4]{};
      bufs[0] = {static_cast<unsigned long>(impl_->enc_in.size()), SECBUFFER_DATA, impl_->enc_in.data()};
      bufs[1].BufferType = SECBUFFER_EMPTY;
      bufs[2].BufferType = SECBUFFER_EMPTY;
      bufs[3].BufferType = SECBUFFER_EMPTY;
      SecBufferDesc desc{SECBUFFER_VERSION, 4, bufs};
      const SECURITY_STATUS st = DecryptMessage(&impl_->ctx_handle, &desc, 0, nullptr);
      if (st == SEC_E_OK) {
        size_t extra_len = 0;
        const uint8_t* extra_ptr = nullptr;
        for (int i = 1; i < 4; ++i) {
          if (bufs[i].BufferType == SECBUFFER_DATA && bufs[i].cbBuffer > 0) {
            const auto* p = static_cast<const uint8_t*>(bufs[i].pvBuffer);
            impl_->plain_in.insert(impl_->plain_in.end(), p, p + bufs[i].cbBuffer);
          } else if (bufs[i].BufferType == SECBUFFER_EXTRA && bufs[i].cbBuffer > 0) {
            extra_len = bufs[i].cbBuffer;
            extra_ptr = static_cast<const uint8_t*>(bufs[i].pvBuffer);
          }
        }
        if (extra_len > 0 && extra_ptr) {
          std::memmove(impl_->enc_in.data(), extra_ptr, extra_len);
          impl_->enc_in.resize(extra_len);
        } else {
          impl_->enc_in.clear();
        }
        if (!impl_->plain_in.empty()) {
          const size_t n = std::min(cap, impl_->plain_in.size());
          std::memcpy(buf, impl_->plain_in.data(), n);
          impl_->plain_off = n;
          if (impl_->plain_off >= impl_->plain_in.size()) {
            impl_->plain_in.clear();
            impl_->plain_off = 0;
          }
          return static_cast<int>(n);
        }
        continue;
      }
      if (st == SEC_I_CONTEXT_EXPIRED) {
        return 0;
      }
      if (st != SEC_E_INCOMPLETE_MESSAGE && st != SEC_I_RENEGOTIATE) {
        out_err = "TLS DecryptMessage failed: " + std::to_string(st);
        return -1;
      }
    }

    const int64_t rem = deadline - steady_now_ms();
    if (rem <= 0 && !impl_->enc_in.empty()) return -2;
    const int got = impl_->raw_recv_once(
        tmp, sizeof(tmp), static_cast<int32_t>(std::max<int64_t>(rem, 0)), cancelled_, out_err);
    if (got <= 0) return got;
    impl_->enc_in.insert(impl_->enc_in.end(), tmp, tmp + got);
  }
#else
  const int64_t deadline = steady_now_ms() + std::max<int32_t>(timeout_ms, 0);
  for (;;) {
    if (cancelled_.load(std::memory_order_acquire)) {
      out_err = "cancelled";
      return -1;
    }
  #ifdef RTK_HAS_OPENSSL
    if (impl_->use_tls && impl_->ssl) {
      const int got = SSL_read(impl_->ssl, buf, static_cast<int>(cap));
      if (got > 0) return got;
      const int ssl_err = SSL_get_error(impl_->ssl, got);
      if (ssl_err == SSL_ERROR_ZERO_RETURN) return 0;
      if (ssl_err != SSL_ERROR_WANT_READ && ssl_err != SSL_ERROR_WANT_WRITE) {
        out_err = "SSL_read failed";
        return -1;
      }
      const int64_t rem = deadline - steady_now_ms();
      if (rem <= 0) return -2;
      struct pollfd pfds[2]{{impl_->fd, static_cast<short>(ssl_err == SSL_ERROR_WANT_READ ? POLLIN : POLLOUT), 0},
                            {impl_->cancel_pipe[0], POLLIN, 0}};
      ::poll(pfds, 2, static_cast<int>(std::min<int64_t>(rem, 5000)));
      continue;
    }
  #endif
    const ssize_t got = ::recv(impl_->fd, buf, cap, 0);
    if (got > 0) return static_cast<int>(got);
    if (got == 0) return 0;
    if (errno != EAGAIN && errno != EWOULDBLOCK) {
      out_err = std::strerror(errno);
      return -1;
    }
    const int64_t rem = deadline - steady_now_ms();
    if (rem <= 0) return -2;
    struct pollfd pfds[2]{{impl_->fd, POLLIN, 0}, {impl_->cancel_pipe[0], POLLIN, 0}};
    const int pr = ::poll(pfds, 2, static_cast<int>(std::min<int64_t>(rem, 5000)));
    if (pr == 0) return -2;
    if (pr > 0 && (pfds[1].revents & POLLIN)) {
      out_err = "cancelled";
      return -1;
    }
  }
#endif
}

}  // namespace rtk
