#ifndef RTK_SERIAL_LINUX_BAUD_HPP_
#define RTK_SERIAL_LINUX_BAUD_HPP_

#if defined(__linux__) && !defined(__ANDROID__)

namespace rtk {

// Isolates Linux kernel UAPI <asm/termbits.h> (struct termios2 / TCGETS2 / TCSETS2)
// in its own translation unit so it never collides with glibc's <termios.h>.
int linux_serial_set_baud(int fd, int baud_rate, int* out_errno);

}  // namespace rtk

#endif

#endif  // RTK_SERIAL_LINUX_BAUD_HPP_
