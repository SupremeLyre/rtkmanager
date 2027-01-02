#include "serial_linux_baud.hpp"

#if defined(__linux__) && !defined(__ANDROID__)

#include <cerrno>
#include <sys/ioctl.h>
#include <asm/ioctls.h>
#include <asm/termbits.h>

namespace rtk {

int linux_serial_set_baud(int fd, int baud_rate, int* out_errno) {
  if (baud_rate <= 0) {
    if (out_errno) *out_errno = EINVAL;
    return -1;
  }
#if defined(TCGETS2) && defined(TCSETS2) && defined(BOTHER)
  struct termios2 tio{};
  if (::ioctl(fd, TCGETS2, &tio) != 0) {
    if (out_errno) *out_errno = errno;
    return -1;
  }
#ifdef CBAUD
  tio.c_cflag &= ~static_cast<tcflag_t>(CBAUD);
#endif
#ifdef CIBAUD
  tio.c_cflag &= ~static_cast<tcflag_t>(CIBAUD);
#endif
  tio.c_cflag |= static_cast<tcflag_t>(BOTHER);
  tio.c_ispeed = static_cast<speed_t>(baud_rate);
  tio.c_ospeed = static_cast<speed_t>(baud_rate);
  if (::ioctl(fd, TCSETS2, &tio) != 0) {
    if (out_errno) *out_errno = errno;
    return -1;
  }
  return 0;
#else
  (void)fd;
  if (out_errno) *out_errno = ENOTSUP;
  return -1;
#endif
}

}  // namespace rtk

#endif
