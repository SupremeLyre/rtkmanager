#include "rtk_internal.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace {
constexpr int32_t kBlockSize = 256;
}  // namespace

extern "C" {

RTK_API void rtk_track_update_blocks(
    const double* x,
    const double* y,
    const uint16_t* style_indices,
    int32_t length,
    int32_t start_index,
    const float* style_half_sizes,
    int32_t style_count,
    double* block_min_x,
    double* block_max_x,
    double* block_min_y,
    double* block_max_y,
    float* block_max_radius,
    uint8_t* block_has_finite,
    int32_t block_count) {
  if (length <= 0 || block_count <= 0 || !x || !y || !style_indices ||
      !style_half_sizes || !block_min_x || !block_max_x || !block_min_y ||
      !block_max_y || !block_max_radius || !block_has_finite) {
    return;
  }
  const int32_t first_block = std::max(0, start_index / kBlockSize);
  for (int32_t b = first_block; b < block_count; ++b) {
    const int32_t start = b * kBlockSize;
    const int32_t end = std::min(start + kBlockSize, length);
    double min_x = INFINITY;
    double max_x = -INFINITY;
    double min_y = INFINITY;
    double max_y = -INFINITY;
    float max_r = 0.0f;
    uint8_t has_finite = 0;
    for (int32_t i = start; i < end; ++i) {
      const double px = x[i];
      const double py = y[i];
      if (!std::isfinite(px) || !std::isfinite(py)) continue;
      has_finite = 1;
      if (px < min_x) min_x = px;
      if (px > max_x) max_x = px;
      if (py < min_y) min_y = py;
      if (py > max_y) max_y = py;
      const uint16_t si = style_indices[i];
      if (si < style_count) {
        const float r = style_half_sizes[si];
        if (r > max_r) max_r = r;
      }
    }
    block_min_x[b] = min_x;
    block_max_x[b] = max_x;
    block_min_y[b] = min_y;
    block_max_y[b] = max_y;
    block_max_radius[b] = max_r;
    block_has_finite[b] = has_finite;
  }
}

RTK_API void rtk_track_rebuild_block_radii(
    const uint16_t* style_indices,
    int32_t length,
    const float* style_half_sizes,
    int32_t style_count,
    float* block_max_radius,
    int32_t block_count) {
  if (length <= 0 || block_count <= 0 || !style_indices ||
      !style_half_sizes || !block_max_radius) {
    return;
  }
  for (int32_t b = 0; b < block_count; ++b) {
    const int32_t start = b * kBlockSize;
    const int32_t end = std::min(start + kBlockSize, length);
    float max_r = 0.0f;
    for (int32_t i = start; i < end; ++i) {
      const uint16_t si = style_indices[i];
      if (si < style_count) {
        const float r = style_half_sizes[si];
        if (r > max_r) max_r = r;
      }
    }
    block_max_radius[b] = max_r;
  }
}

RTK_API int32_t rtk_track_cull_topmost(
    const double* x,
    const double* y,
    const uint16_t* style_indices,
    int32_t length,
    const double* block_min_x,
    const double* block_max_x,
    const double* block_min_y,
    const double* block_max_y,
    const float* block_max_radius,
    const uint8_t* block_has_finite,
    int32_t block_count,
    const float* style_half_sizes,
    int32_t style_count,
    double view_w,
    double view_h,
    double origin_x,
    double origin_y,
    double scale,
    double world_width,
    double cell_size,
    int32_t max_per_cell,
    int32_t max_symbols,
    int32_t max_grid_cells,
    int32_t abort_on_overflow,
    uint8_t* grid,
    int32_t grid_capacity,
    int32_t* touched_cells,
    float* scratch_x,
    float* scratch_y,
    int32_t* scratch_style) {
  if (length <= 0 || block_count <= 0 || !x || !y || !style_indices ||
      !block_min_x || !block_max_x || !block_min_y || !block_max_y ||
      !block_max_radius || !block_has_finite || !style_half_sizes ||
      !grid || !touched_cells || !scratch_x || !scratch_y || !scratch_style) {
    return 0;
  }
  double effective_cell = cell_size;
  int32_t cols = static_cast<int32_t>(std::ceil(view_w / effective_cell)) + 2;
  int32_t rows = static_cast<int32_t>(std::ceil(view_h / effective_cell)) + 2;
  const int32_t cell_limit =
      std::min(max_grid_cells, grid_capacity > 0 ? grid_capacity : max_grid_cells);
  if (static_cast<int64_t>(cols) * rows > cell_limit) {
    effective_cell = std::sqrt((view_w * view_h) / static_cast<double>(cell_limit));
    cols = static_cast<int32_t>(std::ceil(view_w / effective_cell)) + 2;
    rows = static_cast<int32_t>(std::ceil(view_h / effective_cell)) + 2;
    while (static_cast<int64_t>(cols) * rows > cell_limit) {
      effective_cell *= 1.05;
      cols = static_cast<int32_t>(std::ceil(view_w / effective_cell)) + 2;
      rows = static_cast<int32_t>(std::ceil(view_h / effective_cell)) + 2;
    }
  }
  const double inv_cell = 1.0 / effective_cell;
  const int32_t max_row = rows - 1;
  const int32_t max_col = cols - 1;

  int32_t touched_count = 0;
  int32_t kept = 0;
  bool overflowed = false;

  for (int32_t b = block_count - 1; b >= 0 && !overflowed; --b) {
    if (block_has_finite[b] == 0) continue;
    const double max_r = static_cast<double>(block_max_radius[b]);
    const double top_no_r = block_min_y[b] * scale - origin_y;
    const double bottom_no_r = block_max_y[b] * scale - origin_y;
    if (bottom_no_r + max_r < 0.0 || top_no_r - max_r > view_h) continue;

    const double left_no_r = block_min_x[b] * scale - origin_x;
    const double right_no_r = block_max_x[b] * scale - origin_x;
    const int32_t block_first =
        (world_width == 0.0)
            ? 0
            : static_cast<int32_t>(std::ceil((-max_r - right_no_r) / world_width));
    const int32_t block_last =
        (world_width == 0.0)
            ? 0
            : static_cast<int32_t>(
                  std::floor((view_w + max_r - left_no_r) / world_width));
    if (block_first > block_last) continue;

    if (block_first == block_last) {
      const double shift = static_cast<double>(block_first) * world_width;
      int32_t cx_min =
          std::clamp(static_cast<int32_t>(std::floor((left_no_r + shift) * inv_cell)) + 1,
                     0, max_col);
      int32_t cx_max =
          std::clamp(static_cast<int32_t>(std::floor((right_no_r + shift) * inv_cell)) + 1,
                     0, max_col);
      int32_t cy_min =
          std::clamp(static_cast<int32_t>(std::floor(top_no_r * inv_cell)) + 1,
                     0, max_row);
      int32_t cy_max =
          std::clamp(static_cast<int32_t>(std::floor(bottom_no_r * inv_cell)) + 1,
                     0, max_row);
      if (cx_min == cx_max && cy_min == cy_max &&
          grid[cy_min * cols + cx_min] >= max_per_cell) {
        continue;
      }
    }

    const int32_t start = b * kBlockSize;
    const int32_t end = std::min(start + kBlockSize, length);
    for (int32_t i = end - 1; i >= start && !overflowed; --i) {
      const double px = x[i] * scale - origin_x;
      const double py = y[i] * scale - origin_y;
      if (!std::isfinite(px) || !std::isfinite(py)) continue;
      const uint16_t si = style_indices[i];
      const double radius =
          (si < style_count) ? static_cast<double>(style_half_sizes[si]) : 0.0;
      if (py < -radius || py > view_h + radius) continue;

      const int32_t cy = std::clamp(
          static_cast<int32_t>(std::floor(py * inv_cell)) + 1, 0, max_row);
      const int32_t row_offset = cy * cols;

      const int32_t first =
          (world_width == 0.0)
              ? 0
              : static_cast<int32_t>(std::ceil((-radius - px) / world_width));
      const int32_t last =
          (world_width == 0.0)
              ? 0
              : static_cast<int32_t>(
                    std::floor((view_w + radius - px) / world_width));

      for (int32_t world = first; world <= last; ++world) {
        const double local_x = px + static_cast<double>(world) * world_width;
        if (local_x < -radius || local_x > view_w + radius) continue;
        const int32_t cx = std::clamp(
            static_cast<int32_t>(std::floor(local_x * inv_cell)) + 1,
            0, max_col);
        const int32_t cell = row_offset + cx;
        const uint8_t used = grid[cell];
        if (used >= max_per_cell) continue;
        if (kept >= max_symbols) {
          overflowed = true;
          break;
        }
        if (used == 0) touched_cells[touched_count++] = cell;
        grid[cell] = static_cast<uint8_t>(used + 1);
        scratch_x[kept] = static_cast<float>(local_x);
        scratch_y[kept] = static_cast<float>(py);
        scratch_style[kept] = static_cast<int32_t>(si);
        ++kept;
      }
    }
  }

  for (int32_t i = 0; i < touched_count; ++i) {
    grid[touched_cells[i]] = 0;
  }
  if (overflowed && abort_on_overflow) return -1;
  return kept;
}

}  // extern "C"
