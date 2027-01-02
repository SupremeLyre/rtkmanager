#include "rtk_internal.hpp"

#include <algorithm>
#include <cmath>

namespace {

constexpr double kGcjA = 6378245.0;
constexpr double kGcjEE = 0.00669342162296594323;

constexpr double kWgs84A = 6378137.0;
constexpr double kWgs84E2 = 6.6943799901413165e-3;

constexpr double kMercMaxLat = 85.0511287798;
constexpr double kMercScale = 0.5 / (rtk::kPi * kWgs84A);
constexpr double kDegToRad = rtk::kPi / 180.0;

inline bool out_of_china(double lat, double lon) {
  return lon < 72.004 || lon > 137.8347 || lat < 0.8293 || lat > 55.8271;
}

inline double transform_lat(double x, double y) {
  double ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y +
               0.2 * std::sqrt(std::abs(x));
  ret += (20.0 * std::sin(6.0 * x * rtk::kPi) +
          20.0 * std::sin(2.0 * x * rtk::kPi)) *
         2.0 / 3.0;
  ret += (20.0 * std::sin(y * rtk::kPi) +
          40.0 * std::sin(y / 3.0 * rtk::kPi)) *
         2.0 / 3.0;
  ret += (160.0 * std::sin(y / 12.0 * rtk::kPi) +
          320.0 * std::sin(y * rtk::kPi / 30.0)) *
         2.0 / 3.0;
  return ret;
}

inline double transform_lon(double x, double y) {
  double ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y +
               0.1 * std::sqrt(std::abs(x));
  ret += (20.0 * std::sin(6.0 * x * rtk::kPi) +
          20.0 * std::sin(2.0 * x * rtk::kPi)) *
         2.0 / 3.0;
  ret += (20.0 * std::sin(x * rtk::kPi) +
          40.0 * std::sin(x / 3.0 * rtk::kPi)) *
         2.0 / 3.0;
  ret += (150.0 * std::sin(x / 12.0 * rtk::kPi) +
          300.0 * std::sin(x / 30.0 * rtk::kPi)) *
         2.0 / 3.0;
  return ret;
}

inline void wgs84_to_gcj02_impl(double lat, double lon,
                                double& out_lat, double& out_lon) {
  if (out_of_china(lat, lon)) {
    out_lat = lat;
    out_lon = lon;
    return;
  }
  double d_lat = transform_lat(lon - 105.0, lat - 35.0);
  double d_lon = transform_lon(lon - 105.0, lat - 35.0);
  const double rad_lat = lat * kDegToRad;
  double magic = std::sin(rad_lat);
  magic = 1.0 - kGcjEE * magic * magic;
  const double sqrt_magic = std::sqrt(magic);
  d_lat = (d_lat * 180.0) /
          ((kGcjA * (1.0 - kGcjEE)) / (magic * sqrt_magic) * rtk::kPi);
  d_lon = (d_lon * 180.0) / (kGcjA / sqrt_magic * std::cos(rad_lat) * rtk::kPi);
  out_lat = lat + d_lat;
  out_lon = lon + d_lon;
}

inline void wgs84_to_ecef_impl(double lat, double lon, double height,
                               double& out_x, double& out_y, double& out_z) {
  const double rlat = lat * kDegToRad;
  const double rlon = lon * kDegToRad;
  const double sin_lat = std::sin(rlat);
  const double cos_lat = std::cos(rlat);
  const double radius = kWgs84A / std::sqrt(1.0 - kWgs84E2 * sin_lat * sin_lat);
  out_x = (radius + height) * cos_lat * std::cos(rlon);
  out_y = (radius + height) * cos_lat * std::sin(rlon);
  out_z = (radius * (1.0 - kWgs84E2) + height) * sin_lat;
}

}  // namespace

extern "C" {

RTK_API void rtk_wgs84_to_gcj02(
    double lat, double lon, double* out_lat, double* out_lon) {
  double glat = lat;
  double glon = lon;
  wgs84_to_gcj02_impl(lat, lon, glat, glon);
  if (out_lat) *out_lat = glat;
  if (out_lon) *out_lon = glon;
}

RTK_API void rtk_wgs84_to_gcj02_batch(
    const double* lat, const double* lon,
    double* out_lat, double* out_lon, int32_t count) {
  if (!lat || !lon || !out_lat || !out_lon || count <= 0) return;
  for (int32_t i = 0; i < count; ++i) {
    wgs84_to_gcj02_impl(lat[i], lon[i], out_lat[i], out_lon[i]);
  }
}

RTK_API void rtk_wgs84_to_ecef(
    double lat, double lon, double height,
    double* out_x, double* out_y, double* out_z) {
  double x = 0.0, y = 0.0, z = 0.0;
  wgs84_to_ecef_impl(lat, lon, height, x, y, z);
  if (out_x) *out_x = x;
  if (out_y) *out_y = y;
  if (out_z) *out_z = z;
}

RTK_API void rtk_position_error_enu(
    double lat, double lon, int32_t has_height, double height,
    double ref_lat, double ref_lon, int32_t ref_has_height, double ref_height,
    double* out_e, double* out_n, double* out_u, int32_t* out_has_u) {
  const bool both_h = has_height && ref_has_height &&
                      std::isfinite(height) && std::isfinite(ref_height);
  double ax = 0.0, ay = 0.0, az = 0.0;
  double ex = 0.0, ey = 0.0, ez = 0.0;
  wgs84_to_ecef_impl(lat, lon, both_h ? height : 0.0, ax, ay, az);
  wgs84_to_ecef_impl(ref_lat, ref_lon, both_h ? ref_height : 0.0, ex, ey, ez);
  const double dx = ax - ex;
  const double dy = ay - ey;
  const double dz = az - ez;
  const double rlat = ref_lat * kDegToRad;
  const double rlon = ref_lon * kDegToRad;
  const double slat = std::sin(rlat);
  const double clat = std::cos(rlat);
  const double slon = std::sin(rlon);
  const double clon = std::cos(rlon);
  if (out_e) *out_e = -slon * dx + clon * dy;
  if (out_n) *out_n = -slat * clon * dx - slat * slon * dy + clat * dz;
  if (out_u) *out_u = both_h ? (clat * clon * dx + clat * slon * dy + slat * dz) : 0.0;
  if (out_has_u) *out_has_u = both_h ? 1 : 0;
}

RTK_API void rtk_epsg3857_project_batch(
    const double* lat, const double* lon, int32_t count, double zoom,
    double* out_x, double* out_y) {
  if (!lat || !lon || !out_x || !out_y || count <= 0) return;
  const double s = 256.0 * std::pow(2.0, zoom);
  const double x_factor = s * kMercScale * (kWgs84A * kDegToRad);
  const double y_factor = -s * kMercScale * (kWgs84A * 0.5);
  const double half_s = s * 0.5;
  for (int32_t i = 0; i < count; ++i) {
    out_x[i] = x_factor * lon[i] + half_s;
    double clat = lat[i];
    if (clat < -kMercMaxLat) {
      clat = -kMercMaxLat;
    } else if (clat > kMercMaxLat) {
      clat = kMercMaxLat;
    }
    const double sin_lat = std::sin(clat * kDegToRad);
    out_y[i] = y_factor * std::log((1.0 + sin_lat) / (1.0 - sin_lat)) + half_s;
  }
}

}  // extern "C"
