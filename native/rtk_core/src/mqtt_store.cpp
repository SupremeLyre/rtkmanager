#include "rtk_internal.hpp"

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <functional>
#include <list>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

namespace rtk {

void format_iso8601_utc_from_micros(int64_t micros, std::string& out) {
  const int64_t days = floor_div(micros, kMicrosPerDay);
  const int64_t rem_us = micros - days * kMicrosPerDay;
  const int64_t secs = rem_us / kMicrosPerSecond;
  const int64_t sub_us = rem_us % kMicrosPerSecond;
  int y = 0, mo = 0, d = 0;
  civil_from_days(days, y, mo, d);
  const int h = static_cast<int>(secs / 3600);
  const int mi = static_cast<int>((secs % 3600) / 60);
  const int s = static_cast<int>(secs % 60);
  char buf[48];
  if (sub_us % 1000 == 0) {
    std::snprintf(buf, sizeof(buf), "%04d-%02d-%02dT%02d:%02d:%02d.%03lldZ",
                  y, mo, d, h, mi, s, static_cast<long long>(sub_us / 1000));
  } else {
    std::snprintf(buf, sizeof(buf), "%04d-%02d-%02dT%02d:%02d:%02d.%06lldZ",
                  y, mo, d, h, mi, s, static_cast<long long>(sub_us));
  }
  out.assign(buf);
}

}  // namespace rtk

namespace {

struct TransparentStringHash {
  using is_transparent = void;
  size_t operator()(std::string_view sv) const noexcept {
    return std::hash<std::string_view>{}(sv);
  }
  size_t operator()(const std::string& s) const noexcept {
    return std::hash<std::string_view>{}(s);
  }
};

struct StoredFix {
  std::string gga;
  int64_t received_at_us = 0;
  int64_t send_time_us = 0;
  bool has_send_time = false;
  RtkParsedPosition pos{};
};

struct DeviceSlot {
  bool alive = false;
  std::string device_id;
  std::vector<StoredFix> ring;
  size_t head = 0;
  size_t count = 0;
  uint64_t revision = 0;
  std::list<int32_t>::iterator lru_it;

  bool empty() const noexcept { return count == 0; }
  StoredFix& back() { return ring[(head + count - 1) % ring.size()]; }
  const StoredFix& back() const { return ring[(head + count - 1) % ring.size()]; }
  StoredFix& front() { return ring[head]; }
  const StoredFix& front() const { return ring[head]; }
  StoredFix& at_logical(size_t i) { return ring[(head + i) % ring.size()]; }
  const StoredFix& at_logical(size_t i) const { return ring[(head + i) % ring.size()]; }

  void pop_front() {
    if (count == 0) return;
    head = (head + 1) % ring.size();
    --count;
    ++revision;
  }

  void ensure_grow(int32_t max_cap) {
    if (count < ring.size()) return;
    const size_t target = std::min<size_t>(
        static_cast<size_t>(max_cap),
        ring.empty() ? std::min<size_t>(static_cast<size_t>(max_cap), 16u) : ring.size() * 2u);
    if (target <= ring.size()) return;
    std::vector<StoredFix> next(target);
    for (size_t i = 0; i < count; ++i) {
      next[i] = std::move(ring[(head + i) % ring.size()]);
    }
    ring.swap(next);
    head = 0;
  }

  // Returns true if an old element was overwritten (device cap reached).
  bool push_back(std::string_view gga, int64_t recv_us, bool has_st, int64_t st_us,
                 const RtkParsedPosition& pos, int32_t max_cap) {
    bool evicted = false;
    if (static_cast<int32_t>(count) >= max_cap) {
      // Overwrite oldest slot in-place, reusing its gga std::string capacity.
      StoredFix& dst = ring[head];
      dst.gga.assign(gga.data(), gga.size());
      dst.received_at_us = recv_us;
      dst.has_send_time = has_st;
      dst.send_time_us = st_us;
      dst.pos = pos;
      head = (head + 1) % ring.size();
      evicted = true;
    } else {
      ensure_grow(max_cap);
      StoredFix& dst = ring[(head + count) % ring.size()];
      dst.gga.assign(gga.data(), gga.size());
      dst.received_at_us = recv_us;
      dst.has_send_time = has_st;
      dst.send_time_us = st_us;
      dst.pos = pos;
      ++count;
    }
    ++revision;
    return evicted;
  }
};

}  // namespace

struct RtkMqttStore {
  int32_t max_points_per_device = 5000;
  int32_t max_total_points = 20000;
  int32_t max_devices = 64;

  std::vector<DeviceSlot> slots;
  std::vector<int32_t> free_slots;
  std::list<int32_t> lru_order;  // front = oldest active slot, back = newest
  std::unordered_map<std::string, int32_t, TransparentStringHash, std::equal_to<>> by_id;

  int32_t total_points = 0;
  int32_t received_messages = 0;
  int32_t ignored_messages = 0;
  int32_t evicted_points = 0;
  int32_t evicted_devices = 0;

  // Scratch output buffers kept alive until next call:
  std::string jsonl_buf;
  std::string recv_iso;
  std::string send_iso;
  mutable std::vector<RtkMqttStoredFix> snapshot_fixes;

  int32_t alloc_slot(std::string_view dev_id) {
    int32_t slot = -1;
    if (!free_slots.empty()) {
      slot = free_slots.back();
      free_slots.pop_back();
    } else {
      slot = static_cast<int32_t>(slots.size());
      slots.emplace_back();
    }
    DeviceSlot& ds = slots[static_cast<size_t>(slot)];
    ds.alive = true;
    ds.device_id.assign(dev_id.data(), dev_id.size());
    ds.head = 0;
    ds.count = 0;
    ds.revision++;
    lru_order.push_back(slot);
    ds.lru_it = std::prev(lru_order.end());
    by_id.emplace(ds.device_id, slot);
    return slot;
  }

  void clear() {
    for (int32_t slot : lru_order) {
      DeviceSlot& ds = slots[static_cast<size_t>(slot)];
      ds.head = 0;
      ds.count = 0;
      ds.revision++;
    }
    total_points = 0;
    received_messages = 0;
    ignored_messages = 0;
    evicted_points = 0;
    evicted_devices = 0;
    jsonl_buf.clear();
  }
};

extern "C" {

RTK_API RtkMqttStore* rtk_mqtt_store_create(
    int32_t max_points_per_device,
    int32_t max_total_points,
    int32_t max_devices) {
  try {
    auto* s = new RtkMqttStore();
    s->max_points_per_device = max_points_per_device > 0 ? max_points_per_device : 5000;
    s->max_total_points = max_total_points > 0 ? max_total_points : 20000;
    s->max_devices = max_devices > 0 ? max_devices : 64;
    s->slots.reserve(static_cast<size_t>(std::min<int32_t>(s->max_devices + 2, 256)));
    return s;
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_mqtt_store_destroy(RtkMqttStore* store) {
  delete store;
}

RTK_API void rtk_mqtt_store_clear(RtkMqttStore* store) {
  if (store) store->clear();
}

RTK_API int32_t rtk_mqtt_store_ingest(
    RtkMqttStore* store,
    const char* payload_utf8,
    size_t payload_len,
    int64_t received_at_us,
    int32_t build_jsonl,
    RtkMqttIngestSummary* out) {
  if (!store || !out) return RTK_ERR_INVALID_ARG;
  out->accepted = 0;
  out->device_slot = -1;
  out->is_new_device = 0;
  out->moved_to_tail = 0;
  out->has_evicted_device = 0;
  out->evicted_slot = -1;
  out->device_revision = 0;
  out->device_id = nullptr;
  out->device_id_len = 0;
  out->jsonl_line = nullptr;
  out->jsonl_len = 0;

  store->received_messages++;

  auto fill_stats = [&]() {
    out->total_points = store->total_points;
    out->device_count = static_cast<int32_t>(store->by_id.size());
    out->received_messages = store->received_messages;
    out->ignored_messages = store->ignored_messages;
    out->evicted_points = store->evicted_points;
    out->evicted_devices = store->evicted_devices;
  };

  if (!payload_utf8 || payload_len == 0) {
    store->ignored_messages++;
    fill_stats();
    return RTK_OK;
  }

  RtkParsedPosition pos;
  std::string_view dev_id;
  std::string_view gga_sv;
  bool has_st = false;
  int64_t st_us = 0;
  void* doc = nullptr;
  bool from_pool = false;
  if (!rtk::parse_mqtt_fix_fast(
          payload_utf8, payload_len, pos,
          dev_id, gga_sv, has_st, st_us, doc, from_pool)) {
    store->ignored_messages++;
    fill_stats();
    return RTK_OK;
  }

  struct DocGuard {
    void* doc;
    bool from_pool;
    ~DocGuard() { rtk::free_yyjson_doc(doc, from_pool); }
  } guard{doc, from_pool};

  try {
    auto it = store->by_id.find(dev_id);
    if (it != store->by_id.end()) {
      const DeviceSlot& ds = store->slots[static_cast<size_t>(it->second)];
      if (!ds.empty()) {
        const StoredFix& prev = ds.back();
        const bool dup = (prev.gga == gga_sv && prev.has_send_time == has_st &&
                          (!has_st || prev.send_time_us == st_us));
        const bool out_of_order = (prev.has_send_time && has_st && st_us < prev.send_time_us);
        if (dup || out_of_order) {
          store->ignored_messages++;
          fill_stats();
          return RTK_OK;
        }
      }
    }

    if (build_jsonl != 0) {
      rtk::format_iso8601_utc_from_micros(received_at_us, store->recv_iso);
      const char* send_ptr = nullptr;
      if (has_st) {
        rtk::format_iso8601_utc_from_micros(st_us, store->send_iso);
        send_ptr = store->send_iso.c_str();
      }
      // Need NUL-terminated id & gga for yyjson_mut_strcpy.
      std::string id_z(dev_id);
      std::string gga_z(gga_sv);
      const size_t cap = 256 + id_z.size() * 4 + gga_z.size() * 4 + store->recv_iso.size() * 2;
      store->jsonl_buf.resize(cap);
      size_t jlen = 0;
      if (rtk_mqtt_format_record_jsonl(
              id_z.c_str(), send_ptr, store->recv_iso.c_str(), gga_z.c_str(),
              store->jsonl_buf.data(), store->jsonl_buf.size(), &jlen) == RTK_OK) {
        store->jsonl_buf.resize(jlen);
        out->jsonl_line = store->jsonl_buf.data();
        out->jsonl_len = jlen;
      } else {
        store->jsonl_buf.clear();
      }
    }

    int32_t slot = -1;
    if (it == store->by_id.end()) {
      slot = store->alloc_slot(dev_id);
      out->is_new_device = 1;
      const DeviceSlot& ds = store->slots[static_cast<size_t>(slot)];
      out->device_id = ds.device_id.data();
      out->device_id_len = ds.device_id.size();
    } else {
      slot = it->second;
      DeviceSlot& ds = store->slots[static_cast<size_t>(slot)];
      if (store->lru_order.back() != slot) {
        store->lru_order.splice(store->lru_order.end(), store->lru_order, ds.lru_it);
        out->moved_to_tail = 1;
      }
    }

    DeviceSlot& ds = store->slots[static_cast<size_t>(slot)];
    if (ds.push_back(gga_sv, received_at_us, has_st, st_us, pos, store->max_points_per_device)) {
      store->evicted_points++;
    } else {
      store->total_points++;
    }

    if (static_cast<int32_t>(store->by_id.size()) > store->max_devices) {
      const int32_t oldest_slot = store->lru_order.front();
      store->lru_order.pop_front();
      DeviceSlot& ods = store->slots[static_cast<size_t>(oldest_slot)];
      const int32_t removed_n = static_cast<int32_t>(ods.count);
      store->total_points -= removed_n;
      store->evicted_points += removed_n;
      store->evicted_devices++;
      store->by_id.erase(ods.device_id);
      ods.alive = false;
      ods.head = 0;
      ods.count = 0;
      ods.revision++;
      store->free_slots.push_back(oldest_slot);
      out->has_evicted_device = 1;
      out->evicted_slot = oldest_slot;
    }

    while (store->total_points > store->max_total_points) {
      int32_t oldest_slot = -1;
      int64_t oldest_recv = 0;
      for (int32_t s : store->lru_order) {
        const DeviceSlot& cand = store->slots[static_cast<size_t>(s)];
        if (cand.empty()) continue;
        const int64_t t = cand.front().received_at_us;
        if (oldest_slot < 0 || t < oldest_recv) {
          oldest_slot = s;
          oldest_recv = t;
        }
      }
      if (oldest_slot < 0) break;
      store->slots[static_cast<size_t>(oldest_slot)].pop_front();
      store->total_points--;
      store->evicted_points++;
    }

    out->accepted = 1;
    out->device_slot = slot;
    out->device_revision = store->slots[static_cast<size_t>(slot)].revision;
    fill_stats();
    return RTK_OK;
  } catch (...) {
    return RTK_ERR_INTERNAL;
  }
}

RTK_API int32_t rtk_mqtt_store_device_meta(
    const RtkMqttStore* store,
    int32_t slot,
    int32_t* out_length,
    uint64_t* out_revision) {
  if (!store || slot < 0 || static_cast<size_t>(slot) >= store->slots.size()) {
    if (out_length) *out_length = 0;
    if (out_revision) *out_revision = 0;
    return RTK_ERR_INVALID_ARG;
  }
  const DeviceSlot& ds = store->slots[static_cast<size_t>(slot)];
  if (!ds.alive) {
    if (out_length) *out_length = 0;
    if (out_revision) *out_revision = ds.revision;
    return RTK_OK;
  }
  if (out_length) *out_length = static_cast<int32_t>(ds.count);
  if (out_revision) *out_revision = ds.revision;
  return RTK_OK;
}

RTK_API int32_t rtk_mqtt_store_device_latest(
    const RtkMqttStore* store,
    int32_t slot,
    RtkMqttStoredFix* out_fix) {
  if (!store || !out_fix || slot < 0 || static_cast<size_t>(slot) >= store->slots.size()) {
    return RTK_ERR_INVALID_ARG;
  }
  const DeviceSlot& ds = store->slots[static_cast<size_t>(slot)];
  if (!ds.alive || ds.empty()) return RTK_ERR_FORMAT;
  const StoredFix& f = ds.back();
  out_fix->received_at_us = f.received_at_us;
  out_fix->send_time_us = f.send_time_us;
  out_fix->has_send_time = f.has_send_time ? 1 : 0;
  out_fix->gga_len = static_cast<int32_t>(f.gga.size());
  out_fix->gga_ptr = f.gga.data();
  out_fix->pos = f.pos;
  return RTK_OK;
}

RTK_API int32_t rtk_mqtt_store_device_points(
    const RtkMqttStore* store,
    int32_t slot,
    const RtkMqttStoredFix** out_fixes,
    int32_t* out_count) {
  if (!store || !out_fixes || !out_count || slot < 0 ||
      static_cast<size_t>(slot) >= store->slots.size()) {
    if (out_fixes) *out_fixes = nullptr;
    if (out_count) *out_count = 0;
    return RTK_ERR_INVALID_ARG;
  }
  const DeviceSlot& ds = store->slots[static_cast<size_t>(slot)];
  if (!ds.alive || ds.empty()) {
    *out_fixes = nullptr;
    *out_count = 0;
    return RTK_OK;
  }
  store->snapshot_fixes.resize(ds.count);
  for (size_t i = 0; i < ds.count; ++i) {
    const StoredFix& src = ds.at_logical(i);
    RtkMqttStoredFix& dst = store->snapshot_fixes[i];
    dst.received_at_us = src.received_at_us;
    dst.send_time_us = src.send_time_us;
    dst.has_send_time = src.has_send_time ? 1 : 0;
    dst.gga_len = static_cast<int32_t>(src.gga.size());
    dst.gga_ptr = src.gga.data();
    dst.pos = src.pos;
  }
  *out_fixes = store->snapshot_fixes.data();
  *out_count = static_cast<int32_t>(store->snapshot_fixes.size());
  return RTK_OK;
}

}  // extern "C"
