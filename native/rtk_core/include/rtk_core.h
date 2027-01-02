#ifndef RTK_CORE_H_
#define RTK_CORE_H_

#include <stddef.h>
#include <stdint.h>

#ifdef _WIN32
  #ifdef RTK_CORE_EXPORTS
    #define RTK_API __declspec(dllexport)
  #else
    #define RTK_API __declspec(dllimport)
  #endif
#else
  #if __GNUC__ >= 4
    #define RTK_API __attribute__((visibility("default")))
  #else
    #define RTK_API
  #endif
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* --------------------------------------------------------------------------
 * Status codes & common memory management
 * -------------------------------------------------------------------------- */

typedef enum rtk_status_t {
  RTK_OK = 0,
  RTK_ERR_INVALID_ARG = 1,
  RTK_ERR_FORMAT = 2,
  RTK_ERR_IO = 3,
  RTK_ERR_CANCELLED = 4,
  RTK_ERR_OOM = 5,
  RTK_ERR_INTERNAL = 6,
} rtk_status_t;

typedef enum rtk_job_state_t {
  RTK_JOB_RUNNING = 0,
  RTK_JOB_DONE = 1,
  RTK_JOB_CANCELLED = 2,
  RTK_JOB_ERROR = 3,
} rtk_job_state_t;

RTK_API uint32_t rtk_core_version(void);
RTK_API void* rtk_alloc(size_t size);
RTK_API void rtk_free(void* ptr);

/* --------------------------------------------------------------------------
 * Coordinates & Map Projection
 * -------------------------------------------------------------------------- */

RTK_API void rtk_wgs84_to_gcj02(
    double lat,
    double lon,
    double* out_lat,
    double* out_lon);

RTK_API void rtk_wgs84_to_gcj02_batch(
    const double* lat,
    const double* lon,
    double* out_lat,
    double* out_lon,
    int32_t count);

RTK_API void rtk_wgs84_to_ecef(
    double lat,
    double lon,
    double height,
    double* out_x,
    double* out_y,
    double* out_z);

RTK_API void rtk_position_error_enu(
    double lat,
    double lon,
    int32_t has_height,
    double height,
    double ref_lat,
    double ref_lon,
    int32_t ref_has_height,
    double ref_height,
    double* out_e,
    double* out_n,
    double* out_u,
    int32_t* out_has_u);

RTK_API void rtk_epsg3857_project_batch(
    const double* lat,
    const double* lon,
    int32_t count,
    double zoom,
    double* out_x,
    double* out_y);

/* --------------------------------------------------------------------------
 * IMU Binary Protocol (0x59 0x53)
 * Bit masks match lib/imu_data_parser.dart verbatim.
 * -------------------------------------------------------------------------- */

#define RTK_IMU_BIT0_TEMP_IMU (1u << 0)
#define RTK_IMU_BIT0_AX       (1u << 1)
#define RTK_IMU_BIT0_AY       (1u << 2)
#define RTK_IMU_BIT0_AZ       (1u << 3)
#define RTK_IMU_BIT0_WX       (1u << 4)
#define RTK_IMU_BIT0_WY       (1u << 5)
#define RTK_IMU_BIT0_WZ       (1u << 6)
#define RTK_IMU_BIT0_MX       (1u << 7)
#define RTK_IMU_BIT0_MY       (1u << 8)
#define RTK_IMU_BIT0_MZ       (1u << 9)
#define RTK_IMU_BIT0_PITCH    (1u << 10)
#define RTK_IMU_BIT0_ROLL     (1u << 11)
#define RTK_IMU_BIT0_YAW      (1u << 12)
#define RTK_IMU_BIT0_Q0       (1u << 13)
#define RTK_IMU_BIT0_Q1       (1u << 14)
#define RTK_IMU_BIT0_Q2       (1u << 15)
#define RTK_IMU_BIT0_Q3       (1u << 16)
#define RTK_IMU_BIT0_LAT      (1u << 17)
#define RTK_IMU_BIT0_LON      (1u << 18)
#define RTK_IMU_BIT0_ALT      (1u << 19)
#define RTK_IMU_BIT0_VE       (1u << 20)
#define RTK_IMU_BIT0_VN       (1u << 21)
#define RTK_IMU_BIT0_VU       (1u << 22)

#define RTK_IMU_BIT1_TID           (1u << 0)
#define RTK_IMU_BIT1_GPS_WEEK      (1u << 1)
#define RTK_IMU_BIT1_GPS_TOW_NANOS (1u << 2)
#define RTK_IMU_BIT1_UTC_MSEC      (1u << 3)
#define RTK_IMU_BIT1_UTC_USEC      (1u << 4)
#define RTK_IMU_BIT1_UTC_YEAR      (1u << 5)
#define RTK_IMU_BIT1_UTC_MONTH     (1u << 6)
#define RTK_IMU_BIT1_UTC_DAY       (1u << 7)
#define RTK_IMU_BIT1_UTC_HOUR      (1u << 8)
#define RTK_IMU_BIT1_UTC_MIN       (1u << 9)
#define RTK_IMU_BIT1_UTC_SEC       (1u << 10)
#define RTK_IMU_BIT1_FUSION_STATE  (1u << 11)
#define RTK_IMU_BIT1_GNSS_STATE    (1u << 12)
#define RTK_IMU_BIT1_STARTUP_STAGE (1u << 13)

typedef struct RtkImuFrame {
  uint32_t bits0;
  uint32_t bits1;
  uint64_t gps_tow_nanos;
  double temp_imu;
  double ax, ay, az;
  double wx, wy, wz;
  double mx, my, mz;
  double pitch, roll, yaw;
  double q0, q1, q2, q3;
  double lat, lon, alt;
  double ve, vn, vu;
  uint32_t utc_msec;
  uint32_t utc_usec;
  int32_t tid;
  int32_t gps_week;
  int32_t utc_year;
  int32_t utc_month;
  int32_t utc_day;
  int32_t utc_hour;
  int32_t utc_min;
  int32_t utc_sec;
  int32_t fusion_state;
  int32_t gnss_state;
  int32_t startup_stage;
  int32_t _pad;
} RtkImuFrame;

typedef struct RtkImuParser RtkImuParser;

RTK_API RtkImuParser* rtk_imu_parser_create(void);
RTK_API void rtk_imu_parser_destroy(RtkImuParser* parser);
RTK_API void rtk_imu_parser_reset(RtkImuParser* parser);
RTK_API int32_t rtk_imu_parser_feed(
    RtkImuParser* parser,
    const uint8_t* data,
    size_t len,
    const RtkImuFrame** out_frames,
    int32_t* out_count);

/* --------------------------------------------------------------------------
 * IMU Bounded Realtime History
 * -------------------------------------------------------------------------- */

typedef struct RtkImuHistory RtkImuHistory;

typedef struct RtkImuHistoryMeta {
  int32_t count;
  int32_t has_latest_time;
  int64_t latest_time_us;
  int32_t time_basis_code; /* 0 = arrival, 1 = GPS, 2 = UTC */
  int32_t has_last_arrival;
  int64_t last_arrival_epoch_us;
} RtkImuHistoryMeta;

RTK_API RtkImuHistory* rtk_imu_history_create(
    int32_t max_points,
    int32_t retention_seconds);
RTK_API void rtk_imu_history_destroy(RtkImuHistory* hist);
RTK_API void rtk_imu_history_clear(RtkImuHistory* hist);
RTK_API void rtk_imu_history_add_frame(
    RtkImuHistory* hist,
    const RtkImuFrame* frame,
    int64_t arrival_us,
    int64_t now_epoch_us);
RTK_API void rtk_imu_history_add_sample(
    RtkImuHistory* hist,
    uint32_t bits0,
    uint32_t bits1,
    double ax, double ay, double az,
    double wx, double wy, double wz,
    double mx, double my, double mz,
    int32_t gps_week,
    uint64_t gps_tow_nanos,
    int64_t arrival_us,
    int64_t now_epoch_us);
RTK_API int32_t rtk_imu_history_query_window(
    RtkImuHistory* hist,
    int32_t kind, /* 0=acc, 1=gyro, 2=mag */
    int32_t seconds,
    const int64_t** out_time_us,
    const double** out_x,
    const double** out_y,
    const double** out_z,
    int32_t* out_count);
RTK_API double rtk_imu_history_rate(
    RtkImuHistory* hist,
    int32_t kind,
    int64_t now_epoch_us);
RTK_API void rtk_imu_history_meta(
    RtkImuHistory* hist,
    RtkImuHistoryMeta* out_meta);

/* --------------------------------------------------------------------------
 * IMU Batch Decode (.bin -> .csv)
 * -------------------------------------------------------------------------- */

typedef struct RtkImuDecodeOptions {
  int32_t decode_only_navigation_frames;
  int32_t use_tid_compensation;
  int32_t output_tid;
  int32_t output_euler;
  int32_t output_quat;
  int32_t output_pos;
  int32_t output_vel;
  int32_t output_status;
  int32_t output_temp;
  int32_t output_mag;
} RtkImuDecodeOptions;

typedef struct RtkDecodeJob RtkDecodeJob;

RTK_API int32_t rtk_imu_decode_file_sync(
    const char* input_path_utf8,
    const char* output_path_utf8,
    const RtkImuDecodeOptions* opts,
    char* err_buf,
    size_t err_cap);

RTK_API RtkDecodeJob* rtk_decode_job_start(
    const char* input_path_utf8,
    const char* output_path_utf8,
    const RtkImuDecodeOptions* opts);
RTK_API int32_t rtk_decode_job_poll(
    RtkDecodeJob* job,
    int64_t* out_processed_bytes,
    int64_t* out_total_bytes,
    char* err_buf,
    size_t err_cap);
RTK_API void rtk_decode_job_cancel(RtkDecodeJob* job);
RTK_API void rtk_decode_job_destroy(RtkDecodeJob* job);

/* --------------------------------------------------------------------------
 * IMU Offline File Dataset & Decimation Builder
 * -------------------------------------------------------------------------- */

#define RTK_SERIES_VAL0       (1u << 0)
#define RTK_SERIES_VAL1       (1u << 1)
#define RTK_SERIES_VAL2       (1u << 2)
#define RTK_SERIES_AXIS_BRK0  (1u << 3)
#define RTK_SERIES_AXIS_BRK1  (1u << 4)
#define RTK_SERIES_AXIS_BRK2  (1u << 5)
#define RTK_SERIES_BREAK_BEF  (1u << 6)

typedef struct RtkImuFileSeriesView {
  int32_t count;
  int32_t _pad;
  double* time;
  double* v0;
  double* v1;
  double* v2;
  uint16_t* flags;
} RtkImuFileSeriesView;

typedef struct RtkImuFileResult {
  int32_t frame_count;
  int32_t time_basis_code; /* 0 = frame index, 1 = GPS, 2 = UTC */
  double start;
  double end;
  RtkImuFileSeriesView series[5]; /* 0=acc, 1=gyro, 2=mag, 3=att, 4=vel */
} RtkImuFileResult;

typedef struct RtkImuFileBuilder RtkImuFileBuilder;
typedef struct RtkImuFileJob RtkImuFileJob;

RTK_API RtkImuFileBuilder* rtk_imu_file_builder_create(int32_t max_points);
RTK_API void rtk_imu_file_builder_destroy(RtkImuFileBuilder* builder);
RTK_API void rtk_imu_file_builder_add_frame(
    RtkImuFileBuilder* builder,
    const RtkImuFrame* frame);
RTK_API RtkImuFileResult* rtk_imu_file_builder_build(RtkImuFileBuilder* builder);
RTK_API void rtk_imu_file_result_free(RtkImuFileResult* result);

RTK_API int32_t rtk_imu_file_load_sync(
    const char* path_utf8,
    int32_t max_points,
    RtkImuFileResult** out_result,
    char* err_buf,
    size_t err_cap);
RTK_API RtkImuFileJob* rtk_imu_file_job_start(
    const char* path_utf8,
    int32_t max_points);
RTK_API int32_t rtk_imu_file_job_poll(
    RtkImuFileJob* job,
    int64_t* out_processed_bytes,
    int64_t* out_total_bytes,
    char* err_buf,
    size_t err_cap);
RTK_API RtkImuFileResult* rtk_imu_file_job_take_result(RtkImuFileJob* job);
RTK_API void rtk_imu_file_job_cancel(RtkImuFileJob* job);
RTK_API void rtk_imu_file_job_destroy(RtkImuFileJob* job);

/* --------------------------------------------------------------------------
 * GGA Sentence Extractor & NMEA / PPPSOL / Combined Position File Loader
 * -------------------------------------------------------------------------- */

typedef struct RtkGgaExtractor RtkGgaExtractor;

RTK_API RtkGgaExtractor* rtk_gga_extractor_create(void);
RTK_API void rtk_gga_extractor_destroy(RtkGgaExtractor* ext);
RTK_API void rtk_gga_extractor_reset(RtkGgaExtractor* ext);
RTK_API int32_t rtk_gga_extractor_feed(
    RtkGgaExtractor* ext,
    const uint8_t* data,
    size_t len,
    const char** out_buf,
    const int32_t** out_offsets,
    const int32_t** out_lengths,
    int32_t* out_count);

#define RTK_POS_FLAG_ELLIP    (1u << 0)
#define RTK_POS_FLAG_UTC_SEC  (1u << 1)
#define RTK_POS_FLAG_DIFF_AGE (1u << 2)
#define RTK_POS_FLAG_VEL_E    (1u << 2)
#define RTK_POS_FLAG_VEL_N    (1u << 3)
#define RTK_POS_FLAG_VEL_U    (1u << 4)
#define RTK_POS_FLAG_UTC_DT   (1u << 5)
#define RTK_POS_FLAG_RAW_UTC  (1u << 6)

typedef struct RtkParsedPosition {
  int32_t valid;
  int32_t kind; /* 0 = GGA, 1 = PPPSOL */
  int32_t status;
  int32_t satellites;
  uint32_t flags;
  int32_t frac_digits;
  double loc_lat;
  double loc_lon;
  double wgs_lat;
  double wgs_lon;
  double alt;
  double ellip_height;
  double ve, vn, vu;
  double speed;
  double pos_acc;
  double speed_acc;
  double dop1, dop2, dop3;
  double diff_age;
  double utc_sec;
  int64_t utc_micros;
  char raw_utc[64];
} RtkParsedPosition;

RTK_API int32_t rtk_parse_position_line(
    const char* line,
    size_t len,
    int32_t gga_only,
    RtkParsedPosition* out_pos);

typedef struct RtkNmeaParser RtkNmeaParser;

RTK_API RtkNmeaParser* rtk_nmea_parser_create(void);
RTK_API void rtk_nmea_parser_destroy(RtkNmeaParser* parser);
RTK_API void rtk_nmea_parser_reset(RtkNmeaParser* parser);
RTK_API int32_t rtk_nmea_parser_feed(
    RtkNmeaParser* parser,
    const uint8_t* data,
    size_t len,
    const char** out_buf,
    const int32_t** out_offsets,
    const int32_t** out_lengths,
    int32_t* out_count);

typedef struct RtkPositionFileResult {
  int32_t total_count;
  uint8_t* kinds; /* 0 = GGA, 1 = PPPSOL, 2 = IMU */

  int32_t gga_count;
  double* gga_loc_lat;
  double* gga_loc_lon;
  double* gga_wgs_lat;
  double* gga_wgs_lon;
  double* gga_alt;
  double* gga_ellip;
  double* gga_utc_sec;
  double* gga_hdop;
  double* gga_diff_age;
  int32_t* gga_status_sat;
  uint8_t* gga_flags;
  int8_t* gga_frac_digits;
  int32_t* gga_raw_utc_idx;

  int32_t ppp_count;
  double* ppp_loc_lat;
  double* ppp_loc_lon;
  double* ppp_wgs_lat;
  double* ppp_wgs_lon;
  double* ppp_alt;
  double* ppp_ellip;
  double* ppp_ve;
  double* ppp_vn;
  double* ppp_vu;
  double* ppp_speed;
  double* ppp_pos_acc;
  double* ppp_speed_acc;
  double* ppp_dop1;
  double* ppp_dop2;
  double* ppp_dop3;
  double* ppp_utc_sec;
  int64_t* ppp_utc_micros;
  int32_t* ppp_status_sat;
  uint8_t* ppp_flags;
  int8_t* ppp_frac_digits;
  int32_t* ppp_raw_utc_idx;

  int32_t raw_utc_count;
  char* raw_utc_buf;
  int32_t* raw_utc_offsets;
  int32_t* raw_utc_lengths;

  int32_t imu_count;
  RtkImuFrame* imu_frames;
  int32_t* imu_status;
  double* imu_gcj_lat;
  double* imu_gcj_lon;
  int64_t* imu_utc_micros;
  uint8_t* imu_has_utc;

  RtkImuFileResult* dataset;
} RtkPositionFileResult;

typedef struct RtkPositionFileJob RtkPositionFileJob;

RTK_API void rtk_position_file_result_free(RtkPositionFileResult* result);
RTK_API int32_t rtk_position_file_load_sync(
    const char* path_utf8,
    int32_t max_vis_points,
    RtkPositionFileResult** out_result,
    char* err_buf,
    size_t err_cap);
RTK_API RtkPositionFileJob* rtk_position_file_job_start(
    const char* path_utf8,
    int32_t max_vis_points);
RTK_API int32_t rtk_position_file_job_poll(
    RtkPositionFileJob* job,
    int64_t* out_processed_bytes,
    int64_t* out_total_bytes,
    char* err_buf,
    size_t err_cap);
RTK_API RtkPositionFileResult* rtk_position_file_job_take_result(
    RtkPositionFileJob* job);
RTK_API void rtk_position_file_job_cancel(RtkPositionFileJob* job);
RTK_API void rtk_position_file_job_destroy(RtkPositionFileJob* job);

/* --------------------------------------------------------------------------
 * Truth File Preview & Parser
 * Field indices match TruthField.index in lib/truth_data.dart.
 * -------------------------------------------------------------------------- */

#define RTK_TRUTH_FIELD_COUNT 12
#define RTK_TRUTH_FLAG_HEIGHT  (1u << 0)
#define RTK_TRUTH_FLAG_VE      (1u << 1)
#define RTK_TRUTH_FLAG_VN      (1u << 2)
#define RTK_TRUTH_FLAG_VU      (1u << 3)
#define RTK_TRUTH_FLAG_ROLL    (1u << 4)
#define RTK_TRUTH_FLAG_PITCH   (1u << 5)
#define RTK_TRUTH_FLAG_HEADING (1u << 6)

typedef struct RtkTruthMapping {
  int32_t columns[RTK_TRUTH_FIELD_COUNT]; /* -1 if absent */
  int32_t delimiter_code; /* 0 = auto, 1 = ',', 2 = '\t', 3 = whitespace */
} RtkTruthMapping;

typedef struct RtkTruthStringList {
  int32_t count;
  char* buf;
  int32_t* offsets;
  int32_t* lengths;
} RtkTruthStringList;

typedef struct RtkTruthPreviewResult {
  RtkTruthStringList headers;
  int32_t example_count;
  RtkTruthStringList examples[3];
  RtkTruthMapping mapping;
  int32_t has_header_line_index;
  int32_t header_line_index;
} RtkTruthPreviewResult;

typedef struct RtkTruthDatasetResult {
  RtkTruthStringList headers;
  RtkTruthMapping mapping;
  int32_t skipped_rows;
  int32_t count;
  int64_t* utc_micros;
  uint8_t* flags;
  double* lat;
  double* lon;
  double* height;
  double* ve;
  double* vn;
  double* vu;
  double* roll;
  double* pitch;
  double* heading;
} RtkTruthDatasetResult;

typedef struct RtkTruthJob RtkTruthJob;

RTK_API int32_t rtk_gps_time_to_utc_micros(
    int32_t week,
    double seconds,
    int32_t gps_utc_offset_seconds,
    int64_t* out_micros,
    char* err_buf,
    size_t err_cap);

RTK_API int32_t rtk_truth_preview_file(
    const char* path_utf8,
    RtkTruthPreviewResult** out_preview,
    char* err_buf,
    size_t err_cap);
RTK_API void rtk_truth_preview_free(RtkTruthPreviewResult* preview);

RTK_API int32_t rtk_truth_parse_text(
    const char* text_utf8,
    size_t len,
    const RtkTruthMapping* mapping_or_null,
    int32_t gps_utc_offset_seconds,
    RtkTruthDatasetResult** out_dataset,
    char* err_buf,
    size_t err_cap);

RTK_API int32_t rtk_truth_load_file_sync(
    const char* path_utf8,
    const RtkTruthMapping* mapping_or_null,
    int32_t gps_utc_offset_seconds,
    RtkTruthDatasetResult** out_dataset,
    char* err_buf,
    size_t err_cap);
RTK_API void rtk_truth_dataset_free(RtkTruthDatasetResult* dataset);

RTK_API RtkTruthJob* rtk_truth_job_start(
    const char* path_utf8,
    const RtkTruthMapping* mapping_or_null,
    int32_t gps_utc_offset_seconds);
RTK_API int32_t rtk_truth_job_poll(
    RtkTruthJob* job,
    int64_t* out_processed_bytes,
    int64_t* out_total_bytes,
    char* err_buf,
    size_t err_cap);
RTK_API RtkTruthDatasetResult* rtk_truth_job_take_result(RtkTruthJob* job);
RTK_API void rtk_truth_job_cancel(RtkTruthJob* job);
RTK_API void rtk_truth_job_destroy(RtkTruthJob* job);

/* --------------------------------------------------------------------------
 * Accuracy Evaluation Engine
 * -------------------------------------------------------------------------- */

#define RTK_EVAL_PF_HAS_LAT     (1u << 0)
#define RTK_EVAL_PF_HAS_LON     (1u << 1)
#define RTK_EVAL_PF_HAS_ALT     (1u << 2)
#define RTK_EVAL_PF_HAS_VE      (1u << 3)
#define RTK_EVAL_PF_HAS_VN      (1u << 4)
#define RTK_EVAL_PF_HAS_VU      (1u << 5)
#define RTK_EVAL_PF_HAS_ABS     (1u << 6)
#define RTK_EVAL_PF_HAS_TOD     (1u << 7)
#define RTK_EVAL_PF_HAS_IMU     (1u << 8)
#define RTK_EVAL_PF_HORIZ_READY (1u << 9)
#define RTK_EVAL_PF_HEAD_READY  (1u << 10)
#define RTK_EVAL_PF_HAS_ROLL    (1u << 11)
#define RTK_EVAL_PF_HAS_PITCH   (1u << 12)
#define RTK_EVAL_PF_HAS_YAW     (1u << 13)
#define RTK_EVAL_PF_HAS_GNSS    (1u << 14)
#define RTK_EVAL_PF_HAS_FUSION  (1u << 15)

typedef struct RtkEvalOptions {
  int32_t calibrate;
  int32_t has_gga_date;
  int64_t gga_date_day_micros;
  int32_t has_cal_start;
  int32_t has_cal_end;
  int64_t cal_start_micros;
  int64_t cal_end_micros;
  double max_interpolation_gap_seconds;
  double time_offset_seconds;
  double stable_rtk_min_duration_seconds;
  double stable_rtk_max_gap_seconds;
  double stationary_speed_threshold_mps;
  double stable_position_threshold_meters;
} RtkEvalOptions;

typedef struct RtkEvalInput {
  int32_t point_count;
  const uint16_t* type_status; /* type | (status << 2) */
  const int32_t* source_indices;
  const uint16_t* flags;
  const double* lat;
  const double* lon;
  const double* alt;
  const double* ve;
  const double* vn;
  const double* vu;
  const int64_t* abs_micros;
  const double* tod;
  const double* roll;
  const double* pitch;
  const double* yaw;
  const int8_t* gnss_state;
  const int8_t* fusion_state;

  int32_t truth_count;
  const int64_t* truth_utc_micros;
  const uint8_t* truth_flags;
  const double* truth_lat;
  const double* truth_lon;
  const double* truth_height;
  const double* truth_ve;
  const double* truth_vn;
  const double* truth_vu;
  const double* truth_roll;
  const double* truth_pitch;
  const double* truth_heading;

  RtkEvalOptions options;
} RtkEvalInput;

typedef struct RtkAxisStats {
  int32_t count;
  int32_t flags; /* bit0=bias, bit1=rmse, bit2=std */
  double bias;
  double rmse;
  double std_dev;
} RtkAxisStats;

typedef struct RtkAccuracyStats {
  RtkAxisStats x;
  RtkAxisStats y;
  RtkAxisStats z;
  int32_t flags; /* bit0=horiz_rmse, bit1=3d_rmse */
  int32_t _pad;
  double horizontal_rmse;
  double three_d_rmse;
} RtkAccuracyStats;

typedef struct RtkVec3Opt {
  uint32_t present; /* bit0=x, bit1=y, bit2=z */
  uint32_t _pad;
  double x, y, z;
} RtkVec3Opt;

typedef struct RtkLayerCalibration {
  RtkVec3Opt pos_offset;
  RtkVec3Opt vel_offset;
  RtkVec3Opt att_offset;
  int32_t position_count;
  int32_t velocity_count;
  int32_t attitude_count;
  int32_t tilt_count;
  int32_t heading_count;
  int32_t heading_bias_count;
  int32_t has_heading_bias;
  double heading_bias;
  int32_t has_att_ref_time;
  int32_t stable_rtk_count;
  int64_t att_ref_time_micros;
  int32_t has_interval_start;
  int32_t has_interval_end;
  int64_t interval_start_micros;
  int64_t interval_end_micros;
  int32_t unavailable_reason_code; /* 0=none, 1=disabled, 2=no_rtk, 3=no_ppp */
  int32_t _pad;
} RtkLayerCalibration;

typedef struct RtkLayerResult {
  int32_t source_index;
  int32_t point_type; /* 0=imu, 1=pppsol, 2=gga */
  RtkLayerCalibration calibration;
  RtkAccuracyStats stats[3];     /* 0=pos, 1=vel, 2=att */
  RtkAccuracyStats raw_stats[3]; /* 0=pos, 1=vel, 2=att */
  int32_t record_count;
  int32_t* record_indices;
} RtkLayerResult;

typedef struct RtkEvalResult {
  int32_t record_count;
  int32_t* point_indices;
  int64_t* utc_micros;
  int64_t* truth_micros;
  uint8_t* truth_flags;
  double* truth_values; /* 9 doubles per record */
  uint8_t* vector_flags; /* 6 bytes per record */
  double* vector_values; /* 18 doubles per record */

  int32_t layer_count;
  RtkLayerResult* layers;

  int32_t unmatched_total;
  int32_t unmatched_count;
  int32_t* unmatched_point_indices;
  int32_t* unmatched_reason_codes;
  /* Reason codes:
   * 0 = 缺少有效的 UTC 时间
   * 1 = 真值为空
   * 2 = GGA 日期不明确，请指定 GGA 日期
   * 3 = 缺少有效的原始 WGS-84 经纬度
   * 4 = 超出真值时间范围或真值间隔过大
   */
} RtkEvalResult;

typedef struct RtkAccuracyJob RtkAccuracyJob;

RTK_API int32_t rtk_accuracy_evaluate(
    const RtkEvalInput* input,
    RtkEvalResult** out_result,
    char* err_buf,
    size_t err_cap);
RTK_API void rtk_accuracy_result_free(RtkEvalResult* result);

RTK_API RtkAccuracyJob* rtk_accuracy_job_start(const RtkEvalInput* input);
RTK_API int32_t rtk_accuracy_job_poll(
    RtkAccuracyJob* job,
    char* err_buf,
    size_t err_cap);
RTK_API RtkEvalResult* rtk_accuracy_job_take_result(RtkAccuracyJob* job);
RTK_API void rtk_accuracy_job_destroy(RtkAccuracyJob* job);

/* --------------------------------------------------------------------------
 * Protocols: STM32 CRC32 / UART Mux / XMODEM CRC16 / BOOT Header / GSV
 * -------------------------------------------------------------------------- */

RTK_API uint32_t rtk_stm32f4_crc32(const uint8_t* data, size_t len);
RTK_API uint16_t rtk_uart_mux_crc16(const uint8_t* data, size_t len);
RTK_API int32_t rtk_uart_mux_encode(
    uint8_t type,
    uint8_t seq,
    const uint8_t* payload,
    size_t payload_len,
    uint8_t* out_frame,
    size_t out_cap,
    size_t* out_len);

typedef struct RtkUartMuxFrameMeta {
  uint8_t type;
  uint8_t seq;
  uint16_t _pad;
  int32_t offset;
  int32_t length;
} RtkUartMuxFrameMeta;

typedef struct RtkUartMuxParser RtkUartMuxParser;

RTK_API RtkUartMuxParser* rtk_uart_mux_parser_create(void);
RTK_API void rtk_uart_mux_parser_destroy(RtkUartMuxParser* parser);
RTK_API void rtk_uart_mux_parser_reset(RtkUartMuxParser* parser);
RTK_API int32_t rtk_uart_mux_parser_feed(
    RtkUartMuxParser* parser,
    const uint8_t* data,
    size_t len,
    const RtkUartMuxFrameMeta** out_frames,
    int32_t* out_count,
    const uint8_t** out_payload_buf);
RTK_API void rtk_uart_mux_parser_stats(
    RtkUartMuxParser* parser,
    int64_t* out_crc_errors,
    int64_t* out_sync_drops,
    int64_t* out_dropped_noise_bytes);

RTK_API uint16_t rtk_xmodem_crc16(const uint8_t* data, size_t len);

typedef struct RtkBootHeaderInfo {
  int32_t has_boot_header;
  int32_t baud_code;
  int32_t target_baud_rate;
  int32_t payload_offset;
  char header_string[32];
  char ack_string[32];
  char version_string[64];
} RtkBootHeaderInfo;

RTK_API int32_t rtk_map_boot_baud_code(int32_t code);
RTK_API int32_t rtk_parse_boot_header(
    const uint8_t* data,
    size_t len,
    RtkBootHeaderInfo* out_info);

typedef struct RtkSatelliteRecord {
  int32_t satellite_id;
  int32_t elevation;
  int32_t azimuth;
  int32_t snr;
  int32_t system; /* 0=gps,1=glonass,2=galileo,3=beidou,4=qzss,5=navic,6=unknown */
  int32_t is_used_in_fix;
} RtkSatelliteRecord;

typedef struct RtkGsvParseResult {
  int32_t valid;
  int32_t total_sentences;
  int32_t sentence_index;
  int32_t total_satellites;
  int32_t system;
  int32_t sat_count;
  char signal_id[16];
  RtkSatelliteRecord sats[16];
} RtkGsvParseResult;

RTK_API int32_t rtk_parse_gsv_sentence(
    const char* line,
    size_t len,
    RtkGsvParseResult* out_result);

typedef struct RtkSatelliteTracker RtkSatelliteTracker;

RTK_API RtkSatelliteTracker* rtk_satellite_tracker_create(void);
RTK_API void rtk_satellite_tracker_destroy(RtkSatelliteTracker* tracker);
RTK_API void rtk_satellite_tracker_clear(RtkSatelliteTracker* tracker);
RTK_API int32_t rtk_satellite_tracker_process_gsv(
    RtkSatelliteTracker* tracker,
    const char* line,
    size_t len,
    int64_t now_ms);
RTK_API int32_t rtk_satellite_tracker_prune_stale(
    RtkSatelliteTracker* tracker,
    int64_t now_ms,
    int64_t timeout_ms);
RTK_API int32_t rtk_satellite_tracker_snapshot(
    RtkSatelliteTracker* tracker,
    const RtkSatelliteRecord** out_sats,
    const int32_t* out_counts_per_system /* length 6 */,
    int32_t* out_total);

/* --------------------------------------------------------------------------
 * Trajectory Track Block AABB & Screen-Space Culler
 * -------------------------------------------------------------------------- */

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
    int32_t block_count);

RTK_API void rtk_track_rebuild_block_radii(
    const uint16_t* style_indices,
    int32_t length,
    const float* style_half_sizes,
    int32_t style_count,
    float* block_max_radius,
    int32_t block_count);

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
    int32_t* scratch_style);

/* --------------------------------------------------------------------------
 * Phase 2: Native Serial Engine (Win32 Overlapped / POSIX termios / Virtual)
 * -------------------------------------------------------------------------- */

#define RTK_SERIAL_CONSUMER_RAW         (1u << 0)
#define RTK_SERIAL_CONSUMER_LINE        (1u << 1)
#define RTK_SERIAL_CONSUMER_IMU_EVENTS  (1u << 2)
#define RTK_SERIAL_CONSUMER_IMU_HISTORY (1u << 3)
#define RTK_SERIAL_CONSUMER_SATELLITE   (1u << 4)

typedef struct RtkSerialPort RtkSerialPort;

typedef struct RtkSerialRxBatch {
  const uint8_t* raw_data;
  size_t raw_len;
  const char* line_buf;
  const int32_t* line_offsets;
  const int32_t* line_lengths;
  int32_t line_count;
  int32_t _pad0;
  const RtkImuFrame* imu_frames;
  int32_t imu_count;
  int32_t has_error;
  const char* error_msg;
  size_t error_len;
  int32_t port_closed;
  int32_t _pad1;
} RtkSerialRxBatch;

RTK_API int32_t rtk_serial_list_ports(
    char* out_buf,
    size_t out_cap,
    size_t* out_len);

RTK_API RtkSerialPort* rtk_serial_open(
    const char* port_name_utf8,
    int32_t baud_rate,
    int32_t rts,
    int32_t dtr,
    char* err_buf,
    size_t err_cap);
RTK_API RtkSerialPort* rtk_serial_create_virtual(int32_t baud_rate);
RTK_API void rtk_serial_close(RtkSerialPort* port);
RTK_API void rtk_serial_destroy(RtkSerialPort* port);
RTK_API int32_t rtk_serial_is_open(RtkSerialPort* port);
RTK_API int32_t rtk_serial_baud_rate(RtkSerialPort* port);
RTK_API int32_t rtk_serial_set_baud_rate(
    RtkSerialPort* port,
    int32_t new_baud,
    char* err_buf,
    size_t err_cap);
RTK_API int32_t rtk_serial_write(
    RtkSerialPort* port,
    const uint8_t* data,
    size_t len,
    int32_t* out_written,
    char* err_buf,
    size_t err_cap);
RTK_API int32_t rtk_serial_write_blocking(
    RtkSerialPort* port,
    const uint8_t* data,
    size_t len,
    int32_t timeout_ms,
    int32_t* out_written,
    char* err_buf,
    size_t err_cap);
RTK_API void rtk_serial_drain_tx(RtkSerialPort* port);
RTK_API void rtk_serial_flush_input(RtkSerialPort* port);
RTK_API void rtk_serial_stats(
    RtkSerialPort* port,
    int64_t* out_rx_bytes,
    int64_t* out_tx_bytes);
RTK_API void rtk_serial_reset_stats(RtkSerialPort* port);
RTK_API int32_t rtk_serial_start_save(
    RtkSerialPort* port,
    const char* path_utf8,
    char* err_buf,
    size_t err_cap);
RTK_API void rtk_serial_stop_save(RtkSerialPort* port);
RTK_API int32_t rtk_serial_is_saving(RtkSerialPort* port);
RTK_API int32_t rtk_serial_acquire_fw_lock(RtkSerialPort* port);
RTK_API void rtk_serial_release_fw_lock(RtkSerialPort* port);
RTK_API int32_t rtk_serial_is_fw_locked(RtkSerialPort* port);
RTK_API void rtk_serial_set_consumers(RtkSerialPort* port, uint32_t mask);
RTK_API void rtk_serial_inject_rx(
    RtkSerialPort* port,
    const uint8_t* data,
    size_t len);
RTK_API int32_t rtk_serial_poll_rx(
    RtkSerialPort* port,
    RtkSerialRxBatch* out_batch);

RTK_API void rtk_serial_imu_history_clear(RtkSerialPort* port);
RTK_API int32_t rtk_serial_imu_history_query(
    RtkSerialPort* port,
    int32_t kind,
    int32_t seconds,
    const int64_t** out_time_us,
    const double** out_x,
    const double** out_y,
    const double** out_z,
    int32_t* out_count);
RTK_API double rtk_serial_imu_history_rate(
    RtkSerialPort* port,
    int32_t kind,
    int64_t now_epoch_us);
RTK_API void rtk_serial_imu_history_meta(
    RtkSerialPort* port,
    RtkImuHistoryMeta* out_meta);

/* --------------------------------------------------------------------------
 * Phase 2: Native NTRIP Client & Zero-Hop RTCM/GGA Routing
 * -------------------------------------------------------------------------- */

RTK_API int32_t rtk_imu_format_gga(
    const RtkImuFrame* frame,
    char* out_buf,
    size_t out_cap);

typedef struct RtkNtripMpJob RtkNtripMpJob;

RTK_API RtkNtripMpJob* rtk_ntrip_mp_job_start(
    const char* host_utf8,
    int32_t port,
    int32_t timeout_ms);
RTK_API int32_t rtk_ntrip_mp_job_poll(
    RtkNtripMpJob* job,
    const char** out_mp_buf,
    const int32_t** out_mp_offsets,
    const int32_t** out_mp_lengths,
    int32_t* out_mp_count,
    const char** out_log_buf,
    const int32_t** out_log_offsets,
    const int32_t** out_log_lengths,
    int32_t* out_log_count);
RTK_API void rtk_ntrip_mp_job_destroy(RtkNtripMpJob* job);

typedef struct RtkNtripClient RtkNtripClient;

typedef struct RtkNtripPollResult {
  int32_t connected;
  int32_t connect_finished;
  int32_t connect_ok;
  int32_t _pad0;
  const char* connect_err;
  size_t connect_err_len;
  const char* log_buf;
  const int32_t* log_offsets;
  const int32_t* log_lengths;
  int32_t log_count;
  int32_t _pad1;
  const uint8_t* rtcm_data;
  size_t rtcm_len;
} RtkNtripPollResult;

RTK_API RtkNtripClient* rtk_ntrip_create(void);
RTK_API void rtk_ntrip_destroy(RtkNtripClient* client);
RTK_API int32_t rtk_ntrip_connect(
    RtkNtripClient* client,
    const char* host_utf8,
    int32_t port,
    const char* mountpoint_utf8,
    const char* user_utf8,
    const char* password_utf8,
    int32_t timeout_ms);
RTK_API void rtk_ntrip_disconnect(RtkNtripClient* client);
RTK_API int32_t rtk_ntrip_is_connected(RtkNtripClient* client);
RTK_API int32_t rtk_ntrip_send_gga(
    RtkNtripClient* client,
    const char* gga_utf8,
    size_t len);
RTK_API void rtk_ntrip_clear_routes(RtkNtripClient* client);
RTK_API void rtk_ntrip_add_output_serial(
    RtkNtripClient* client,
    RtkSerialPort* port);
RTK_API int32_t rtk_ntrip_set_output_file(
    RtkNtripClient* client,
    const char* path_utf8,
    char* err_buf,
    size_t err_cap);
RTK_API void rtk_ntrip_attach_gga_serial(
    RtkNtripClient* client,
    RtkSerialPort* port);
RTK_API void rtk_ntrip_attach_gga_imu_serial(
    RtkNtripClient* client,
    RtkSerialPort* port);
RTK_API void rtk_ntrip_set_emit_rtcm_to_dart(
    RtkNtripClient* client,
    int32_t enabled);
RTK_API int32_t rtk_ntrip_poll(
    RtkNtripClient* client,
    RtkNtripPollResult* out_result);

/* --------------------------------------------------------------------------
 * Phase 2: XMODEM-1K & 7-Step Firmware Update Engine
 * -------------------------------------------------------------------------- */

RTK_API int32_t rtk_xmodem_build_1k_packet(
    int32_t packet_number,
    const uint8_t* payload,
    size_t payload_len,
    size_t offset,
    size_t chunk_len,
    int32_t use_crc,
    uint8_t* out_frame,
    size_t out_cap,
    size_t* out_len);

RTK_API int32_t rtk_format_serial_monitor_bytes(
    const uint8_t* data,
    size_t len,
    int32_t is_send,
    char* out_buf,
    size_t out_cap,
    size_t* out_len);

typedef enum rtk_fw_action_type_t {
  RTK_FW_ACT_WRITE = 1,
  RTK_FW_ACT_DRAIN_TX = 2,
  RTK_FW_ACT_FLUSH_INPUT = 3,
  RTK_FW_ACT_SET_BAUD = 4,
} rtk_fw_action_type_t;

typedef struct RtkFwTimings {
  int32_t tick_interval_ms;
  int32_t auto_reset_period_ticks;
  int32_t auto_reset_burst_ticks;
  int32_t loader_start_delay_ticks;
  int32_t prompt_window_ticks;
  int32_t max_prompt_retries;
  int32_t wait_xmodem_timeout_ticks;
  int32_t flash_timeout_ticks;
  int32_t flash_progress_report_ticks;
  int32_t xmodem_byte_timeout_ms;
  int32_t xmodem_max_retries;
  int32_t rom_baud_rate;
} RtkFwTimings;

typedef struct RtkFwConfig {
  const uint8_t* loader_bytes;
  size_t loader_len;
  const uint8_t* firmware_bytes;
  size_t firmware_len;
  const char* header_string;
  const char* ack_string;
  int32_t fallback_target_baud;
  int32_t initial_baud_rate;
  int32_t auto_reset_enabled;
  int32_t mode; /* 0=receiverFirmware, 1=authorizationFile, 2=customCommand */
  const char* auto_reset_command;
  const char* bl_command;
  const char* auth_code;
  int32_t pad_exact_multiple;
  int32_t _pad;
} RtkFwConfig;

typedef struct RtkFwActionMeta {
  int32_t kind; /* rtk_fw_action_type_t */
  int32_t value; /* baud rate for SET_BAUD */
  int32_t offset; /* offset in tx_buf for WRITE */
  int32_t length; /* length in tx_buf for WRITE */
} RtkFwActionMeta;

typedef struct RtkFwProgressMeta {
  int32_t step; /* 0..7 */
  int32_t percent; /* 0..100 */
  int32_t dwell_ms;
  int32_t status_offset;
  int32_t status_length;
  int32_t _pad;
} RtkFwProgressMeta;

typedef struct RtkFwResultMeta {
  int32_t finished;
  int32_t succeeded;
  int32_t cancelled;
  int32_t final_step;
  int32_t final_percent;
  int32_t _pad;
  const char* error_msg;
  size_t error_len;
  RtkBootHeaderInfo boot_info;
} RtkFwResultMeta;

typedef struct RtkFwPollResult {
  const RtkFwActionMeta* actions;
  int32_t action_count;
  int32_t _pad0;
  const uint8_t* tx_buf;
  size_t tx_len;
  const RtkFwProgressMeta* progress;
  int32_t progress_count;
  int32_t _pad1;
  const char* log_buf;
  const int32_t* log_offsets;
  const int32_t* log_lengths;
  int32_t log_count;
  int32_t _pad2;
  const char* monitor_buf;
  const int32_t* monitor_offsets;
  const int32_t* monitor_lengths;
  int32_t monitor_count;
  int32_t _pad3;
  RtkFwResultMeta result;
} RtkFwPollResult;

typedef struct RtkFwStateMachine RtkFwStateMachine;
typedef struct RtkFwJob RtkFwJob;

RTK_API RtkFwStateMachine* rtk_fw_sm_create(
    const RtkFwConfig* config,
    const RtkFwTimings* timings);
RTK_API void rtk_fw_sm_feed_rx(
    RtkFwStateMachine* sm,
    const uint8_t* data,
    size_t len,
    int64_t now_ms);
RTK_API void rtk_fw_sm_set_error(
    RtkFwStateMachine* sm,
    const char* err_utf8,
    size_t len);
RTK_API void rtk_fw_sm_cancel(RtkFwStateMachine* sm);
RTK_API int32_t rtk_fw_sm_step(RtkFwStateMachine* sm, int64_t now_ms);
RTK_API int32_t rtk_fw_sm_poll(
    RtkFwStateMachine* sm,
    RtkFwPollResult* out_poll);
RTK_API void rtk_fw_sm_destroy(RtkFwStateMachine* sm);

RTK_API RtkFwJob* rtk_fw_job_start_serial(
    RtkSerialPort* port,
    const RtkFwConfig* config,
    const RtkFwTimings* timings,
    char* err_buf,
    size_t err_cap);
RTK_API int32_t rtk_fw_job_poll(
    RtkFwJob* job,
    RtkFwPollResult* out_poll);
RTK_API void rtk_fw_job_cancel(RtkFwJob* job);
RTK_API void rtk_fw_job_destroy(RtkFwJob* job);

/* --------------------------------------------------------------------------
 * Phase 2: MQTT Fix Parser (yyjson) & Native MQTT 3.1.1 Client (Schannel/OpenSSL)
 * -------------------------------------------------------------------------- */

typedef struct RtkMqttParsedFix {
  int32_t valid;
  int32_t has_send_time;
  int64_t send_time_micros;
  char device_id[132];
  char gga[1028];
  RtkParsedPosition pos;
} RtkMqttParsedFix;

RTK_API int32_t rtk_mqtt_parse_fix(
    const char* payload_utf8,
    size_t len,
    RtkMqttParsedFix* out_fix);

typedef enum rtk_mqtt_event_type_t {
  RTK_MQTT_EVT_SUBSCRIBED = 1,
  RTK_MQTT_EVT_SUBSCRIBE_FAILED = 2,
  RTK_MQTT_EVT_SUBSCRIBE_TIMEOUT = 3,
  RTK_MQTT_EVT_CONNECT_REJECTED = 4,
  RTK_MQTT_EVT_CONNECT_ERROR = 5,
  RTK_MQTT_EVT_DISCONNECTED = 6,
  RTK_MQTT_EVT_PONG = 7,
  RTK_MQTT_EVT_MESSAGE = 8,
} rtk_mqtt_event_type_t;

typedef struct RtkMqttEventMeta {
  int32_t type;
  int32_t code; /* CONNACK return code if CONNECT_REJECTED */
  int64_t wall_ms;
  int32_t data_offset;
  int32_t data_length;
} RtkMqttEventMeta;

typedef struct RtkMqttEventBatch {
  const RtkMqttEventMeta* events;
  int32_t count;
  int32_t _pad;
  const char* data_buf;
  size_t data_len;
} RtkMqttEventBatch;

typedef struct RtkMqttClient RtkMqttClient;

RTK_API RtkMqttClient* rtk_mqtt_client_create(void);
RTK_API void rtk_mqtt_client_destroy(RtkMqttClient* client);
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
    int32_t subscribe_timeout_ms);
RTK_API void rtk_mqtt_client_disconnect(RtkMqttClient* client);
RTK_API int32_t rtk_mqtt_client_poll(
    RtkMqttClient* client,
    RtkMqttEventBatch* out_batch);

/* --------------------------------------------------------------------------
 * Phase 2/3: Log Archives (MQTT JSONL / Daily GGA) & BLE / STM32 Helpers
 * -------------------------------------------------------------------------- */

RTK_API int32_t rtk_mqtt_format_record_jsonl(
    const char* device_id_utf8,
    const char* send_time_iso_or_null,
    const char* received_at_iso_utf8,
    const char* gga_utf8,
    char* out_buf,
    size_t out_cap,
    size_t* out_len);

RTK_API int32_t rtk_mqtt_archive_append_batch(
    const char* dir_utf8,
    const char* filename_utf8,
    const char* data_utf8,
    size_t len,
    char* err_buf,
    size_t err_cap);

typedef struct RtkGgaLogWriter RtkGgaLogWriter;

RTK_API RtkGgaLogWriter* rtk_gga_log_create(void);
RTK_API void rtk_gga_log_destroy(RtkGgaLogWriter* writer);
RTK_API int32_t rtk_gga_log_validate_filename(const char* name_utf8);
RTK_API int32_t rtk_gga_log_write(
    RtkGgaLogWriter* writer,
    const char* dir_utf8,
    const char* filename_utf8,
    const char* sentence_utf8,
    size_t len,
    char* err_buf,
    size_t err_cap);
RTK_API int32_t rtk_gga_log_flush(
    RtkGgaLogWriter* writer,
    char* err_buf,
    size_t err_cap);
RTK_API void rtk_gga_log_close_active(RtkGgaLogWriter* writer);
RTK_API int32_t rtk_gga_log_delete(
    RtkGgaLogWriter* writer,
    const char* dir_utf8,
    const char* filename_utf8,
    char* err_buf,
    size_t err_cap);

RTK_API int32_t rtk_ble_decode_gnss_notification(
    const uint8_t* bytes,
    size_t len,
    char* out_buf,
    size_t out_cap,
    int32_t* out_offsets,
    int32_t* out_lengths,
    int32_t max_sentences,
    int32_t* out_count);

typedef struct RtkStm32DeviceConfig {
  int32_t valid;
  int32_t four_g_enabled;
  int32_t mqtt_enabled;
  int32_t mqtt_port;
  int32_t mqtt_qos;
  int32_t nav_rate_hz;
  double leverarm_m[3];
  char ntrip_url[256];
  char apn[128];
  char net_mode[32];
  char wifi_ssid[128];
  char wifi_password[128];
  char mqtt_host[160];
  char mqtt_username[128];
  char mqtt_password[128];
  char mqtt_topic[160];
  char mqtt_client_id[128];
  char device_sn[128];
  char nav_fw_version[64];
} RtkStm32DeviceConfig;

RTK_API int32_t rtk_stm32_parse_config_json(
    const char* json_utf8,
    size_t len,
    RtkStm32DeviceConfig* out_config);

RTK_API int32_t rtk_stm32_preprocess_command(
    const char* raw_utf8,
    size_t len,
    char* out_buf,
    size_t out_cap,
    size_t* out_len);

RTK_API int32_t rtk_format_hex_bytes(
    const uint8_t* data,
    size_t len,
    char* out_buf,
    size_t out_cap,
    size_t* out_len);

/* --------------------------------------------------------------------------
 * Phase 3: STM32 Config Command Encoder & Streaming Response Parser
 * -------------------------------------------------------------------------- */

RTK_API int32_t rtk_stm32_describe_error(
    const char* code_utf8,
    size_t code_len,
    char* out_buf,
    size_t out_cap,
    size_t* out_len);

typedef struct RtkStm32EncodedCmd {
  uint32_t crc32;
  uint32_t payload_len;
  uint32_t line_len;
  uint32_t frame_len;
  char crc32_hex[12];
  char payload[512];
  char line_with_crc[528];
  uint8_t frame[544];
} RtkStm32EncodedCmd;

RTK_API int32_t rtk_stm32_encode_config_command(
    const char* raw_utf8,
    size_t raw_len,
    uint8_t seq,
    RtkStm32EncodedCmd* out_cmd,
    char* err_buf,
    size_t err_cap);

typedef enum rtk_stm32_evt_kind_t {
  RTK_STM32_EVT_OK = 0,
  RTK_STM32_EVT_ERROR = 1,
  RTK_STM32_EVT_CONFIG_SNAPSHOT = 2,
  RTK_STM32_EVT_PLATFORM = 3,
  RTK_STM32_EVT_SOURCETABLE_BEGIN = 4,
  RTK_STM32_EVT_SOURCETABLE_MOUNT = 5,
  RTK_STM32_EVT_SOURCETABLE_END_OK = 6,
  RTK_STM32_EVT_SOURCETABLE_END_ERROR = 7,
  RTK_STM32_EVT_INFO = 8,
} rtk_stm32_evt_kind_t;

typedef struct RtkStm32RespEventMeta {
  int32_t kind;
  int32_t has_config;
  int32_t config_index;
  int32_t raw_offset;
  int32_t raw_length;
  int32_t err_code_offset;
  int32_t err_code_length;
  int32_t err_hint_offset;
  int32_t err_hint_length;
  int32_t mount_offset;
  int32_t mount_length;
  int32_t display_first_line;
  int32_t display_line_count;
  int32_t _pad;
} RtkStm32RespEventMeta;

typedef struct RtkStm32RespBatch {
  const RtkStm32RespEventMeta* events;
  int32_t event_count;
  int32_t config_count;
  const RtkStm32DeviceConfig* configs;
  const char* text_buf;
  size_t text_len;
  const int32_t* line_offsets;
  const int32_t* line_lengths;
  int32_t line_count;
  int32_t _pad;
} RtkStm32RespBatch;

typedef struct RtkStm32RespParser RtkStm32RespParser;

RTK_API RtkStm32RespParser* rtk_stm32_resp_parser_create(void);
RTK_API void rtk_stm32_resp_parser_destroy(RtkStm32RespParser* parser);
RTK_API void rtk_stm32_resp_parser_reset(RtkStm32RespParser* parser);
RTK_API int32_t rtk_stm32_resp_parser_feed(
    RtkStm32RespParser* parser,
    const uint8_t* data,
    size_t len,
    RtkStm32RespBatch* out_batch);

/* --------------------------------------------------------------------------
 * Phase 3: Standalone Event-Driven XMODEM-1K State Machine
 * -------------------------------------------------------------------------- */

typedef struct RtkXmodemPollResult {
  const RtkFwActionMeta* actions;
  int32_t action_count;
  int32_t _pad0;
  const uint8_t* tx_buf;
  size_t tx_len;
  int32_t has_progress;
  int32_t progress_sent;
  int32_t progress_total;
  int32_t _pad1;
  const char* log_buf;
  const int32_t* log_offsets;
  const int32_t* log_lengths;
  int32_t log_count;
  int32_t finished;
  int32_t status_code; /* 0=ok,2=remoteCan,3=syncTimeout,4=eotFail,5=retryExceeded,6=handshakeFail,7=userCancel */
  int32_t has_deadline;
  int64_t next_deadline_ms;
} RtkXmodemPollResult;

typedef struct RtkXmodemSm RtkXmodemSm;

RTK_API RtkXmodemSm* rtk_xmodem_sm_create(
    const uint8_t* payload,
    size_t payload_len,
    int32_t byte_timeout_ms,
    int32_t max_retries,
    int32_t pad_exact_multiple);
RTK_API void rtk_xmodem_sm_feed_rx(
    RtkXmodemSm* sm,
    const uint8_t* data,
    size_t len,
    int64_t now_ms);
RTK_API void rtk_xmodem_sm_cancel(RtkXmodemSm* sm, int64_t now_ms);
RTK_API int32_t rtk_xmodem_sm_step(RtkXmodemSm* sm, int64_t now_ms);
RTK_API int32_t rtk_xmodem_sm_poll(
    RtkXmodemSm* sm,
    RtkXmodemPollResult* out_poll);
RTK_API void rtk_xmodem_sm_destroy(RtkXmodemSm* sm);

/* --------------------------------------------------------------------------
 * Phase 3: MQTT Bounded Device Track Store, Dedup & Eviction Engine
 * -------------------------------------------------------------------------- */

typedef struct RtkMqttStore RtkMqttStore;

typedef struct RtkMqttIngestSummary {
  int32_t accepted;
  int32_t total_points;
  int32_t device_count;
  int32_t received_messages;
  int32_t ignored_messages;
  int32_t evicted_points;
  int32_t evicted_devices;
  int32_t device_slot;
  int32_t is_new_device;
  int32_t moved_to_tail;
  int32_t has_evicted_device;
  int32_t evicted_slot;
  uint64_t device_revision;
  const char* device_id;
  size_t device_id_len;
  const char* jsonl_line;
  size_t jsonl_len;
} RtkMqttIngestSummary;

typedef struct RtkMqttStoredFix {
  int64_t received_at_us;
  int64_t send_time_us;
  int32_t has_send_time;
  int32_t gga_len;
  const char* gga_ptr;
  RtkParsedPosition pos;
} RtkMqttStoredFix;

RTK_API RtkMqttStore* rtk_mqtt_store_create(
    int32_t max_points_per_device,
    int32_t max_total_points,
    int32_t max_devices);
RTK_API void rtk_mqtt_store_destroy(RtkMqttStore* store);
RTK_API void rtk_mqtt_store_clear(RtkMqttStore* store);
RTK_API int32_t rtk_mqtt_store_ingest(
    RtkMqttStore* store,
    const char* payload_utf8,
    size_t payload_len,
    int64_t received_at_us,
    int32_t build_jsonl,
    RtkMqttIngestSummary* out_summary);
RTK_API int32_t rtk_mqtt_store_device_meta(
    const RtkMqttStore* store,
    int32_t slot,
    int32_t* out_length,
    uint64_t* out_revision);
RTK_API int32_t rtk_mqtt_store_device_latest(
    const RtkMqttStore* store,
    int32_t slot,
    RtkMqttStoredFix* out_fix);
RTK_API int32_t rtk_mqtt_store_device_points(
    const RtkMqttStore* store,
    int32_t slot,
    const RtkMqttStoredFix** out_fixes,
    int32_t* out_count);

/* --------------------------------------------------------------------------
 * Phase 3: Chart Decimation, Live IMU Decimation & Map Geometry Helpers
 * -------------------------------------------------------------------------- */

typedef struct RtkAccuracyChartSeries RtkAccuracyChartSeries;

typedef struct RtkChartPolylineResult {
  int32_t axis_count;
  int32_t _pad;
  const float* xs[4];
  const float* ys[4];
  const uint8_t* move_to[4];
  int32_t counts[4];
} RtkChartPolylineResult;

RTK_API RtkAccuracyChartSeries* rtk_accuracy_chart_series_create(
    int32_t count,
    const int64_t* utc_us,
    const double* c0,
    const double* c1,
    const double* c2,
    const double* c3_or_null);
RTK_API void rtk_accuracy_chart_series_destroy(RtkAccuracyChartSeries* series);
RTK_API int32_t rtk_accuracy_chart_series_bounds(
    const RtkAccuracyChartSeries* series,
    int32_t* out_has_value,
    double* out_min,
    double* out_max);
RTK_API int32_t rtk_accuracy_chart_series_decimate(
    RtkAccuracyChartSeries* series,
    double plot_left,
    double plot_top,
    double plot_width,
    double plot_height,
    double y_min,
    double y_max,
    RtkChartPolylineResult* out_result);
RTK_API int32_t rtk_accuracy_chart_series_nearest(
    const RtkAccuracyChartSeries* series,
    double x,
    double plot_left,
    double plot_width);

typedef struct RtkImuFileTraceSource RtkImuFileTraceSource;

typedef struct RtkImuFileTraceResult {
  int32_t segment_count;
  int32_t total_points;
  const int32_t* seg_offsets;
  const int32_t* seg_lengths;
  const double* xs;
  const double* ys;
} RtkImuFileTraceResult;

RTK_API RtkImuFileTraceSource* rtk_imu_file_trace_source_create(
    int32_t count,
    const double* times,
    const double* v0,
    const double* v1,
    const double* v2,
    const uint8_t* break_flags /* bit0=breakBefore, bit1=ax0, bit2=ax1, bit3=ax2 */);
RTK_API void rtk_imu_file_trace_source_destroy(RtkImuFileTraceSource* src);
RTK_API int32_t rtk_imu_file_trace_decimate(
    RtkImuFileTraceSource* src,
    int32_t axis,
    double start,
    double end,
    double pixel_width,
    int32_t wrap_degrees,
    RtkImuFileTraceResult* out_result);

typedef struct RtkLiveImuChartResult {
  int32_t sample_count;
  int32_t has_samples;
  double last_x;
  double last_y;
  double last_z;
  double y_low;
  double y_high;
  const float* xs[3];
  const float* ys[3];
  const uint8_t* connected[3];
  int32_t counts[3];
} RtkLiveImuChartResult;

RTK_API int32_t rtk_imu_history_decimate_chart(
    RtkImuHistory* hist,
    int32_t kind,
    int32_t seconds,
    double plot_left,
    double plot_top,
    double plot_width,
    double plot_height,
    RtkLiveImuChartResult* out_result);

RTK_API int32_t rtk_serial_imu_history_decimate_chart(
    RtkSerialPort* port,
    int32_t kind,
    int32_t seconds,
    double plot_left,
    double plot_top,
    double plot_width,
    double plot_height,
    RtkLiveImuChartResult* out_result);

RTK_API int32_t rtk_simplify_polyline_enu(
    const double* lat,
    const double* lon,
    int32_t count,
    double tolerance_meters,
    int32_t* out_keep_indices,
    int32_t* out_keep_count);

RTK_API int32_t rtk_find_nearest_map_point(
    const double* lat,
    const double* lon,
    const uint8_t* visible_mask_or_null,
    int32_t count,
    double zoom,
    double tap_x,
    double tap_y,
    double min_lat,
    double max_lat,
    int32_t filter_lon,
    double min_lon,
    double max_lon,
    double max_radius_px);

/* --------------------------------------------------------------------------
 * Phase 3: Direct Native Serial Satellite Pipeline
 * -------------------------------------------------------------------------- */

RTK_API void rtk_serial_satellite_clear(RtkSerialPort* port);
RTK_API int32_t rtk_serial_satellite_prune_stale(
    RtkSerialPort* port,
    int64_t now_ms,
    int64_t timeout_ms);
RTK_API int32_t rtk_serial_satellite_snapshot(
    RtkSerialPort* port,
    const RtkSatelliteRecord** out_sats,
    int32_t* out_counts_per_system /* length 6 */,
    int32_t* out_total,
    int64_t* out_revision,
    int64_t* out_last_update_ms);

/* --------------------------------------------------------------------------
 * Phase 3: Native Serial Debug Terminal Pipeline
 * -------------------------------------------------------------------------- */

typedef struct RtkSerialTerminal RtkSerialTerminal;

typedef struct RtkSerialTerminalSnapshot {
  int32_t changed;
  int32_t line_count;
  int64_t revision;
  int64_t filtered_rx_bytes;
  const char* text_buf;
  size_t text_len;
  const int32_t* line_offsets;
  const int32_t* line_lengths;
  const uint8_t* line_kinds; /* 0=normal,1=tx,2=configOk,3=configData,4=configError */
  const char* incomplete_line;
  size_t incomplete_len;
} RtkSerialTerminalSnapshot;

RTK_API RtkSerialTerminal* rtk_serial_terminal_create(int32_t max_lines);
RTK_API void rtk_serial_terminal_destroy(RtkSerialTerminal* term);
RTK_API void rtk_serial_terminal_set_options(
    RtkSerialTerminal* term,
    int32_t hex_mode,
    int32_t parse_imu,
    int32_t stm32_config_mode,
    int32_t filter_config_only);
RTK_API void rtk_serial_terminal_attach_serial(
    RtkSerialTerminal* term,
    RtkSerialPort* port_or_null);
RTK_API void rtk_serial_terminal_feed_rx(
    RtkSerialTerminal* term,
    const uint8_t* data,
    size_t len);
RTK_API void rtk_serial_terminal_append_line(
    RtkSerialTerminal* term,
    int32_t kind,
    const char* text_utf8,
    size_t len,
    int32_t flush_incomplete);
RTK_API void rtk_serial_terminal_clear(RtkSerialTerminal* term);
RTK_API void rtk_serial_terminal_reset_config_parsers(RtkSerialTerminal* term);
RTK_API int32_t rtk_serial_terminal_snapshot(
    RtkSerialTerminal* term,
    int64_t last_revision,
    RtkSerialTerminalSnapshot* out_snapshot);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* RTK_CORE_H_ */
