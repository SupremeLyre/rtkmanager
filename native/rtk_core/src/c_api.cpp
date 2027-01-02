#include "rtk_core.h"

#include <cstdlib>

extern "C" {

RTK_API uint32_t rtk_core_version(void) {
  // 0x00MMmmpp -> 0.3.0 (Phase 3 pure-UI Flutter thinning & native pipelines)
  return 0x00000300u;
}

RTK_API void* rtk_alloc(size_t size) {
  return std::malloc(size == 0 ? 1 : size);
}

RTK_API void rtk_free(void* ptr) {
  std::free(ptr);
}

}  // extern "C"
