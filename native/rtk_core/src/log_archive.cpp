#include "rtk_internal.hpp"
#include "yyjson.h"

#include <cstdio>
#include <cstring>
#include <string>
#include <string_view>

#ifdef _WIN32
  #include <io.h>
  #include <windows.h>
#else
  #include <cerrno>
  #include <sys/stat.h>
  #include <unistd.h>
#endif

namespace rtk {

bool ensure_dir_utf8(const char* dir_utf8) {
  if (!dir_utf8 || !*dir_utf8) return false;
#ifdef _WIN32
  std::wstring w = utf8_to_wide(dir_utf8);
  if (w.empty()) return false;
  if (CreateDirectoryW(w.c_str(), nullptr) || GetLastError() == ERROR_ALREADY_EXISTS) {
    return true;
  }
  // Create parents recursively.
  for (size_t i = 0; i < w.size(); ++i) {
    if (w[i] == L'\\' || w[i] == L'/') {
      if (i == 0 || (i == 2 && w[1] == L':')) continue;
      std::wstring sub = w.substr(0, i);
      CreateDirectoryW(sub.c_str(), nullptr);
    }
  }
  return CreateDirectoryW(w.c_str(), nullptr) || GetLastError() == ERROR_ALREADY_EXISTS;
#else
  std::string path(dir_utf8);
  for (size_t i = 1; i < path.size(); ++i) {
    if (path[i] == '/') {
      std::string sub = path.substr(0, i);
      ::mkdir(sub.c_str(), 0755);
    }
  }
  return ::mkdir(path.c_str(), 0755) == 0 || errno == EEXIST;
#endif
}

}  // namespace rtk

namespace {

std::string join_path(const char* dir_utf8, const char* filename_utf8) {
  std::string p(dir_utf8);
  if (!p.empty() && p.back() != '/' && p.back() != '\\') {
#ifdef _WIN32
    p.push_back('\\');
#else
    p.push_back('/');
#endif
  }
  p.append(filename_utf8);
  return p;
}

bool remove_file_utf8(const char* path_utf8) {
#ifdef _WIN32
  std::wstring w = rtk::utf8_to_wide(path_utf8);
  if (w.empty()) return false;
  return _wremove(w.c_str()) == 0;
#else
  return std::remove(path_utf8) == 0;
#endif
}

bool is_valid_gga_filename(std::string_view name) {
  // Matches ^GGA\d{8}\.txt$
  if (name.size() != 15) return false;
  if (name.substr(0, 3) != "GGA" || name.substr(11, 4) != ".txt") return false;
  for (size_t i = 3; i < 11; ++i) {
    if (name[i] < '0' || name[i] > '9') return false;
  }
  return true;
}

bool is_safe_filename(std::string_view name) {
  if (name.empty()) return false;
  if (name.find('/') != std::string_view::npos ||
      name.find('\\') != std::string_view::npos ||
      name.find("..") != std::string_view::npos) {
    return false;
  }
  return true;
}

}  // namespace

struct RtkGgaLogWriter {
  std::FILE* fp = nullptr;
  std::string active_dir;
  std::string active_name;

  ~RtkGgaLogWriter() { close_active(); }

  void close_active() {
    if (fp) {
      std::fflush(fp);
      std::fclose(fp);
      fp = nullptr;
    }
    active_dir.clear();
    active_name.clear();
  }
};

extern "C" {

RTK_API int32_t rtk_mqtt_format_record_jsonl(
    const char* device_id_utf8,
    const char* send_time_iso_or_null,
    const char* received_at_iso_utf8,
    const char* gga_utf8,
    char* out_buf,
    size_t out_cap,
    size_t* out_len) {
  if (!device_id_utf8 || !received_at_iso_utf8 || !gga_utf8) return RTK_ERR_INVALID_ARG;
  try {
    yyjson_mut_doc* doc = yyjson_mut_doc_new(nullptr);
    if (!doc) return RTK_ERR_OOM;
    yyjson_mut_val* root = yyjson_mut_obj(doc);
    yyjson_mut_doc_set_root(doc, root);
    yyjson_mut_obj_add_str(doc, root, "device_id", device_id_utf8);
    if (send_time_iso_or_null && *send_time_iso_or_null) {
      yyjson_mut_obj_add_str(doc, root, "send_time", send_time_iso_or_null);
    } else {
      yyjson_mut_obj_add_null(doc, root, "send_time");
    }
    yyjson_mut_obj_add_str(doc, root, "received_at", received_at_iso_utf8);
    yyjson_mut_obj_add_str(doc, root, "gga", gga_utf8);

    size_t json_len = 0;
    char* json_str = yyjson_mut_write(doc, 0, &json_len);
    yyjson_mut_doc_free(doc);
    if (!json_str) return RTK_ERR_OOM;

    const size_t total = json_len + 1; // +\n
    if (out_len) *out_len = total;
    if (!out_buf || out_cap <= total) {
      std::free(json_str);
      return out_buf ? RTK_ERR_INVALID_ARG : RTK_OK;
    }
    std::memcpy(out_buf, json_str, json_len);
    out_buf[json_len] = '\n';
    out_buf[total] = '\0';
    std::free(json_str);
    return RTK_OK;
  } catch (...) {
    return RTK_ERR_INTERNAL;
  }
}

RTK_API int32_t rtk_mqtt_archive_append_batch(
    const char* dir_utf8,
    const char* filename_utf8,
    const char* data_utf8,
    size_t len,
    char* err_buf,
    size_t err_cap) {
  if (!dir_utf8 || !filename_utf8 || !is_safe_filename(filename_utf8)) {
    rtk::write_err(err_buf, err_cap, "无效日志路径");
    return RTK_ERR_INVALID_ARG;
  }
  if (!rtk::ensure_dir_utf8(dir_utf8)) {
    rtk::write_err(err_buf, err_cap, "无法创建 MQTT 日志目录");
    return RTK_ERR_IO;
  }
  const std::string full = join_path(dir_utf8, filename_utf8);
  std::FILE* fp = rtk::open_file_utf8(full.c_str(), "ab");
  if (!fp) {
    rtk::write_err(err_buf, err_cap, "无法打开 MQTT 日志文件");
    return RTK_ERR_IO;
  }
  int64_t orig_len = rtk::file_size_utf8(full.c_str());
  if (orig_len < 0) orig_len = 0;

  bool ok = true;
  if (data_utf8 && len > 0) {
    ok = (std::fwrite(data_utf8, 1, len, fp) == len);
  }
  if (ok) {
    ok = (std::fflush(fp) == 0);
  }
  if (!ok) {
#ifdef _WIN32
    _chsize_s(_fileno(fp), orig_len);
#else
    (void)::ftruncate(fileno(fp), static_cast<off_t>(orig_len));
#endif
    std::fclose(fp);
    rtk::write_err(err_buf, err_cap, "MQTT 日志写入失败");
    return RTK_ERR_IO;
  }
  std::fclose(fp);
  return RTK_OK;
}

RTK_API RtkGgaLogWriter* rtk_gga_log_create(void) {
  try {
    return new RtkGgaLogWriter();
  } catch (...) {
    return nullptr;
  }
}

RTK_API void rtk_gga_log_destroy(RtkGgaLogWriter* writer) {
  delete writer;
}

RTK_API int32_t rtk_gga_log_validate_filename(const char* name_utf8) {
  if (!name_utf8) return 0;
  return is_valid_gga_filename(name_utf8) ? 1 : 0;
}

RTK_API int32_t rtk_gga_log_write(
    RtkGgaLogWriter* writer,
    const char* dir_utf8,
    const char* filename_utf8,
    const char* sentence_utf8,
    size_t len,
    char* err_buf,
    size_t err_cap) {
  if (!writer || !dir_utf8 || !filename_utf8 || !sentence_utf8) {
    rtk::write_err(err_buf, err_cap, "无效参数");
    return RTK_ERR_INVALID_ARG;
  }
  if (!is_valid_gga_filename(filename_utf8)) {
    rtk::write_err(err_buf, err_cap, "无效的 GGA 日志文件名");
    return RTK_ERR_INVALID_ARG;
  }
  if (!rtk::ensure_dir_utf8(dir_utf8)) {
    rtk::write_err(err_buf, err_cap, "无法创建 GGA 日志目录");
    return RTK_ERR_IO;
  }
  if (!writer->fp || writer->active_dir != dir_utf8 || writer->active_name != filename_utf8) {
    writer->close_active();
    const std::string full = join_path(dir_utf8, filename_utf8);
    writer->fp = rtk::open_file_utf8(full.c_str(), "ab");
    if (!writer->fp) {
      rtk::write_err(err_buf, err_cap, "无法打开 GGA 日志文件");
      return RTK_ERR_IO;
    }
    writer->active_dir = dir_utf8;
    writer->active_name = filename_utf8;
  }
  const bool ok =
      (len == 0 || std::fwrite(sentence_utf8, 1, len, writer->fp) == len) &&
      (std::fwrite("\r\n", 1, 2, writer->fp) == 2);
  if (!ok) {
    writer->close_active();
    rtk::write_err(err_buf, err_cap, "写入 GGA 日志失败");
    return RTK_ERR_IO;
  }
  return RTK_OK;
}

RTK_API int32_t rtk_gga_log_flush(
    RtkGgaLogWriter* writer,
    char* err_buf,
    size_t err_cap) {
  if (!writer || !writer->fp) return RTK_OK;
  if (std::fflush(writer->fp) != 0) {
    writer->close_active();
    rtk::write_err(err_buf, err_cap, "刷新 GGA 日志失败");
    return RTK_ERR_IO;
  }
  return RTK_OK;
}

RTK_API void rtk_gga_log_close_active(RtkGgaLogWriter* writer) {
  if (!writer) return;
  writer->close_active();
}

RTK_API int32_t rtk_gga_log_delete(
    RtkGgaLogWriter* writer,
    const char* dir_utf8,
    const char* filename_utf8,
    char* err_buf,
    size_t err_cap) {
  if (!writer || !dir_utf8 || !filename_utf8) {
    rtk::write_err(err_buf, err_cap, "无效参数");
    return RTK_ERR_INVALID_ARG;
  }
  if (!is_valid_gga_filename(filename_utf8)) {
    rtk::write_err(err_buf, err_cap, "无效的 GGA 日志文件名");
    return RTK_ERR_INVALID_ARG;
  }
  if (writer->active_dir == dir_utf8 && writer->active_name == filename_utf8) {
    writer->close_active();
  }
  const std::string full = join_path(dir_utf8, filename_utf8);
  if (rtk::file_size_utf8(full.c_str()) >= 0) {
    if (!remove_file_utf8(full.c_str())) {
      rtk::write_err(err_buf, err_cap, "删除 GGA 日志失败");
      return RTK_ERR_IO;
    }
  }
  return RTK_OK;
}

}  // extern "C"
