import 'dart:ffi';

import 'rtk_core_loader.dart';

// ---------------------------------------------------------------------------
// Opaque Handles
// ---------------------------------------------------------------------------

final class RtkImuParserHandle extends Opaque {}
final class RtkImuHistoryHandle extends Opaque {}
final class RtkDecodeJobHandle extends Opaque {}
final class RtkImuFileBuilderHandle extends Opaque {}
final class RtkImuFileJobHandle extends Opaque {}
final class RtkGgaExtractorHandle extends Opaque {}
final class RtkNmeaParserHandle extends Opaque {}
final class RtkPositionFileJobHandle extends Opaque {}
final class RtkTruthJobHandle extends Opaque {}
final class RtkAccuracyJobHandle extends Opaque {}
final class RtkUartMuxParserHandle extends Opaque {}
final class RtkSatelliteTrackerHandle extends Opaque {}
final class RtkSerialPortHandle extends Opaque {}
final class RtkNtripMpJobHandle extends Opaque {}
final class RtkNtripClientHandle extends Opaque {}
final class RtkFwStateMachineHandle extends Opaque {}
final class RtkFwJobHandle extends Opaque {}
final class RtkMqttClientHandle extends Opaque {}
final class RtkGgaLogWriterHandle extends Opaque {}
final class RtkStm32RespParserHandle extends Opaque {}
final class RtkXmodemSmHandle extends Opaque {}
final class RtkMqttStoreHandle extends Opaque {}
final class RtkAccuracyChartSeriesHandle extends Opaque {}
final class RtkImuFileTraceSourceHandle extends Opaque {}
final class RtkSerialTerminalHandle extends Opaque {}

// ---------------------------------------------------------------------------
// Constants matching native/rtk_core/include/rtk_core.h
// ---------------------------------------------------------------------------

abstract final class RtkStatus {
  static const int ok = 0;
  static const int errInvalidArg = 1;
  static const int errFormat = 2;
  static const int errIo = 3;
  static const int errCancelled = 4;
  static const int errOom = 5;
  static const int errInternal = 6;
}

abstract final class RtkJobState {
  static const int running = 0;
  static const int done = 1;
  static const int cancelled = 2;
  static const int error = 3;
}

abstract final class RtkSerialConsumer {
  static const int raw = 1 << 0;
  static const int line = 1 << 1;
  static const int imuEvents = 1 << 2;
  static const int imuHistory = 1 << 3;
  static const int satellite = 1 << 4;
}

abstract final class RtkFwActionType {
  static const int write = 1;
  static const int drainTx = 2;
  static const int flushInput = 3;
  static const int setBaud = 4;
}

abstract final class RtkMqttEventType {
  static const int subscribed = 1;
  static const int subscribeFailed = 2;
  static const int subscribeTimeout = 3;
  static const int connectRejected = 4;
  static const int connectError = 5;
  static const int disconnected = 6;
  static const int pong = 7;
  static const int message = 8;
}

abstract final class RtkStm32EvtKind {
  static const int ok = 0;
  static const int error = 1;
  static const int configSnapshot = 2;
  static const int platform = 3;
  static const int sourcetableBegin = 4;
  static const int sourcetableMount = 5;
  static const int sourcetableEndOk = 6;
  static const int sourcetableEndError = 7;
  static const int info = 8;
}

// ---------------------------------------------------------------------------
// POD Structs (field order and sizes match rtk_core.h exactly)
// ---------------------------------------------------------------------------

final class RtkImuFrameStruct extends Struct {
  @Uint32()
  external int bits0;
  @Uint32()
  external int bits1;
  @Uint64()
  external int gpsTowNanos;
  @Double()
  external double tempImu;
  @Double()
  external double ax;
  @Double()
  external double ay;
  @Double()
  external double az;
  @Double()
  external double wx;
  @Double()
  external double wy;
  @Double()
  external double wz;
  @Double()
  external double mx;
  @Double()
  external double my;
  @Double()
  external double mz;
  @Double()
  external double pitch;
  @Double()
  external double roll;
  @Double()
  external double yaw;
  @Double()
  external double q0;
  @Double()
  external double q1;
  @Double()
  external double q2;
  @Double()
  external double q3;
  @Double()
  external double lat;
  @Double()
  external double lon;
  @Double()
  external double alt;
  @Double()
  external double ve;
  @Double()
  external double vn;
  @Double()
  external double vu;
  @Uint32()
  external int utcMsec;
  @Uint32()
  external int utcUsec;
  @Int32()
  external int tid;
  @Int32()
  external int gpsWeek;
  @Int32()
  external int utcYear;
  @Int32()
  external int utcMonth;
  @Int32()
  external int utcDay;
  @Int32()
  external int utcHour;
  @Int32()
  external int utcMin;
  @Int32()
  external int utcSec;
  @Int32()
  external int fusionState;
  @Int32()
  external int gnssState;
  @Int32()
  external int startupStage;
  @Int32()
  external int pad;
}

final class RtkImuHistoryMetaStruct extends Struct {
  @Int32()
  external int count;
  @Int32()
  external int hasLatestTime;
  @Int64()
  external int latestTimeUs;
  @Int32()
  external int timeBasisCode;
  @Int32()
  external int hasLastArrival;
  @Int64()
  external int lastArrivalEpochUs;
}

final class RtkImuDecodeOptionsStruct extends Struct {
  @Int32()
  external int decodeOnlyNavigationFrames;
  @Int32()
  external int useTidCompensation;
  @Int32()
  external int outputTid;
  @Int32()
  external int outputEuler;
  @Int32()
  external int outputQuat;
  @Int32()
  external int outputPos;
  @Int32()
  external int outputVel;
  @Int32()
  external int outputStatus;
  @Int32()
  external int outputTemp;
  @Int32()
  external int outputMag;
}

final class RtkImuFileSeriesViewStruct extends Struct {
  @Int32()
  external int count;
  @Int32()
  external int pad;
  external Pointer<Double> time;
  external Pointer<Double> v0;
  external Pointer<Double> v1;
  external Pointer<Double> v2;
  external Pointer<Uint16> flags;
}

final class RtkImuFileResultStruct extends Struct {
  @Int32()
  external int frameCount;
  @Int32()
  external int timeBasisCode;
  @Double()
  external double start;
  @Double()
  external double end;
  @Array(5)
  external Array<RtkImuFileSeriesViewStruct> series;
}

final class RtkParsedPositionStruct extends Struct {
  @Int32()
  external int valid;
  @Int32()
  external int kind;
  @Int32()
  external int status;
  @Int32()
  external int satellites;
  @Uint32()
  external int flags;
  @Int32()
  external int fracDigits;
  @Double()
  external double locLat;
  @Double()
  external double locLon;
  @Double()
  external double wgsLat;
  @Double()
  external double wgsLon;
  @Double()
  external double alt;
  @Double()
  external double ellipHeight;
  @Double()
  external double ve;
  @Double()
  external double vn;
  @Double()
  external double vu;
  @Double()
  external double speed;
  @Double()
  external double posAcc;
  @Double()
  external double speedAcc;
  @Double()
  external double dop1;
  @Double()
  external double dop2;
  @Double()
  external double dop3;
  @Double()
  external double diffAge;
  @Double()
  external double utcSec;
  @Int64()
  external int utcMicros;
  @Array(64)
  external Array<Uint8> rawUtc;
}

final class RtkPositionFileResultStruct extends Struct {
  @Int32()
  external int totalCount;
  external Pointer<Uint8> kinds;

  @Int32()
  external int ggaCount;
  external Pointer<Double> ggaLocLat;
  external Pointer<Double> ggaLocLon;
  external Pointer<Double> ggaWgsLat;
  external Pointer<Double> ggaWgsLon;
  external Pointer<Double> ggaAlt;
  external Pointer<Double> ggaEllip;
  external Pointer<Double> ggaUtcSec;
  external Pointer<Double> ggaHdop;
  external Pointer<Double> ggaDiffAge;
  external Pointer<Int32> ggaStatusSat;
  external Pointer<Uint8> ggaFlags;
  external Pointer<Int8> ggaFracDigits;
  external Pointer<Int32> ggaRawUtcIdx;

  @Int32()
  external int pppCount;
  external Pointer<Double> pppLocLat;
  external Pointer<Double> pppLocLon;
  external Pointer<Double> pppWgsLat;
  external Pointer<Double> pppWgsLon;
  external Pointer<Double> pppAlt;
  external Pointer<Double> pppEllip;
  external Pointer<Double> pppVe;
  external Pointer<Double> pppVn;
  external Pointer<Double> pppVu;
  external Pointer<Double> pppSpeed;
  external Pointer<Double> pppPosAcc;
  external Pointer<Double> pppSpeedAcc;
  external Pointer<Double> pppDop1;
  external Pointer<Double> pppDop2;
  external Pointer<Double> pppDop3;
  external Pointer<Double> pppUtcSec;
  external Pointer<Int64> pppUtcMicros;
  external Pointer<Int32> pppStatusSat;
  external Pointer<Uint8> pppFlags;
  external Pointer<Int8> pppFracDigits;
  external Pointer<Int32> pppRawUtcIdx;

  @Int32()
  external int rawUtcCount;
  external Pointer<Char> rawUtcBuf;
  external Pointer<Int32> rawUtcOffsets;
  external Pointer<Int32> rawUtcLengths;

  @Int32()
  external int imuCount;
  external Pointer<RtkImuFrameStruct> imuFrames;
  external Pointer<Int32> imuStatus;
  external Pointer<Double> imuGcjLat;
  external Pointer<Double> imuGcjLon;
  external Pointer<Int64> imuUtcMicros;
  external Pointer<Uint8> imuHasUtc;

  external Pointer<RtkImuFileResultStruct> dataset;
}

final class RtkTruthMappingStruct extends Struct {
  @Array(12)
  external Array<Int32> columns;
  @Int32()
  external int delimiterCode;
}

final class RtkTruthStringListStruct extends Struct {
  @Int32()
  external int count;
  external Pointer<Char> buf;
  external Pointer<Int32> offsets;
  external Pointer<Int32> lengths;
}

final class RtkTruthPreviewResultStruct extends Struct {
  external RtkTruthStringListStruct headers;
  @Int32()
  external int exampleCount;
  @Array(3)
  external Array<RtkTruthStringListStruct> examples;
  external RtkTruthMappingStruct mapping;
  @Int32()
  external int hasHeaderLineIndex;
  @Int32()
  external int headerLineIndex;
}

final class RtkTruthDatasetResultStruct extends Struct {
  external RtkTruthStringListStruct headers;
  external RtkTruthMappingStruct mapping;
  @Int32()
  external int skippedRows;
  @Int32()
  external int count;
  external Pointer<Int64> utcMicros;
  external Pointer<Uint8> flags;
  external Pointer<Double> lat;
  external Pointer<Double> lon;
  external Pointer<Double> height;
  external Pointer<Double> ve;
  external Pointer<Double> vn;
  external Pointer<Double> vu;
  external Pointer<Double> roll;
  external Pointer<Double> pitch;
  external Pointer<Double> heading;
}

final class RtkEvalOptionsStruct extends Struct {
  @Int32()
  external int calibrate;
  @Int32()
  external int hasGgaDate;
  @Int64()
  external int ggaDateDayMicros;
  @Int32()
  external int hasCalStart;
  @Int32()
  external int hasCalEnd;
  @Int64()
  external int calStartMicros;
  @Int64()
  external int calEndMicros;
  @Double()
  external double maxInterpolationGapSeconds;
  @Double()
  external double timeOffsetSeconds;
  @Double()
  external double stableRtkMinDurationSeconds;
  @Double()
  external double stableRtkMaxGapSeconds;
  @Double()
  external double stationarySpeedThresholdMps;
  @Double()
  external double stablePositionThresholdMeters;
}

final class RtkEvalInputStruct extends Struct {
  @Int32()
  external int pointCount;
  external Pointer<Uint16> typeStatus;
  external Pointer<Int32> sourceIndices;
  external Pointer<Uint16> flags;
  external Pointer<Double> lat;
  external Pointer<Double> lon;
  external Pointer<Double> alt;
  external Pointer<Double> ve;
  external Pointer<Double> vn;
  external Pointer<Double> vu;
  external Pointer<Int64> absMicros;
  external Pointer<Double> tod;
  external Pointer<Double> roll;
  external Pointer<Double> pitch;
  external Pointer<Double> yaw;
  external Pointer<Int8> gnssState;
  external Pointer<Int8> fusionState;

  @Int32()
  external int truthCount;
  external Pointer<Int64> truthUtcMicros;
  external Pointer<Uint8> truthFlags;
  external Pointer<Double> truthLat;
  external Pointer<Double> truthLon;
  external Pointer<Double> truthHeight;
  external Pointer<Double> truthVe;
  external Pointer<Double> truthVn;
  external Pointer<Double> truthVu;
  external Pointer<Double> truthRoll;
  external Pointer<Double> truthPitch;
  external Pointer<Double> truthHeading;

  external RtkEvalOptionsStruct options;
}

final class RtkAxisStatsStruct extends Struct {
  @Int32()
  external int count;
  @Int32()
  external int flags;
  @Double()
  external double bias;
  @Double()
  external double rmse;
  @Double()
  external double stdDev;
}

final class RtkAccuracyStatsStruct extends Struct {
  external RtkAxisStatsStruct x;
  external RtkAxisStatsStruct y;
  external RtkAxisStatsStruct z;
  @Int32()
  external int flags;
  @Int32()
  external int pad;
  @Double()
  external double horizontalRmse;
  @Double()
  external double threeDRmse;
}

final class RtkVec3OptStruct extends Struct {
  @Uint32()
  external int present;
  @Uint32()
  external int pad;
  @Double()
  external double x;
  @Double()
  external double y;
  @Double()
  external double z;
}

final class RtkLayerCalibrationStruct extends Struct {
  external RtkVec3OptStruct posOffset;
  external RtkVec3OptStruct velOffset;
  external RtkVec3OptStruct attOffset;
  @Int32()
  external int positionCount;
  @Int32()
  external int velocityCount;
  @Int32()
  external int attitudeCount;
  @Int32()
  external int tiltCount;
  @Int32()
  external int headingCount;
  @Int32()
  external int headingBiasCount;
  @Int32()
  external int hasHeadingBias;
  @Double()
  external double headingBias;
  @Int32()
  external int hasAttRefTime;
  @Int32()
  external int stableRtkCount;
  @Int64()
  external int attRefTimeMicros;
  @Int32()
  external int hasIntervalStart;
  @Int32()
  external int hasIntervalEnd;
  @Int64()
  external int intervalStartMicros;
  @Int64()
  external int intervalEndMicros;
  @Int32()
  external int unavailableReasonCode;
  @Int32()
  external int pad;
}

final class RtkLayerResultStruct extends Struct {
  @Int32()
  external int sourceIndex;
  @Int32()
  external int pointType;
  external RtkLayerCalibrationStruct calibration;
  @Array(3)
  external Array<RtkAccuracyStatsStruct> stats;
  @Array(3)
  external Array<RtkAccuracyStatsStruct> rawStats;
  @Int32()
  external int recordCount;
  external Pointer<Int32> recordIndices;
}

final class RtkEvalResultStruct extends Struct {
  @Int32()
  external int recordCount;
  external Pointer<Int32> pointIndices;
  external Pointer<Int64> utcMicros;
  external Pointer<Int64> truthMicros;
  external Pointer<Uint8> truthFlags;
  external Pointer<Double> truthValues;
  external Pointer<Uint8> vectorFlags;
  external Pointer<Double> vectorValues;

  @Int32()
  external int layerCount;
  external Pointer<RtkLayerResultStruct> layers;

  @Int32()
  external int unmatchedTotal;
  @Int32()
  external int unmatchedCount;
  external Pointer<Int32> unmatchedPointIndices;
  external Pointer<Int32> unmatchedReasonCodes;
}

final class RtkUartMuxFrameMetaStruct extends Struct {
  @Uint8()
  external int type;
  @Uint8()
  external int seq;
  @Uint16()
  external int pad;
  @Int32()
  external int offset;
  @Int32()
  external int length;
}

final class RtkBootHeaderInfoStruct extends Struct {
  @Int32()
  external int hasBootHeader;
  @Int32()
  external int baudCode;
  @Int32()
  external int targetBaudRate;
  @Int32()
  external int payloadOffset;
  @Array(32)
  external Array<Uint8> headerString;
  @Array(32)
  external Array<Uint8> ackString;
  @Array(64)
  external Array<Uint8> versionString;
}

final class RtkSatelliteRecordStruct extends Struct {
  @Int32()
  external int satelliteId;
  @Int32()
  external int elevation;
  @Int32()
  external int azimuth;
  @Int32()
  external int snr;
  @Int32()
  external int system;
  @Int32()
  external int isUsedInFix;
}

final class RtkGsvParseResultStruct extends Struct {
  @Int32()
  external int valid;
  @Int32()
  external int totalSentences;
  @Int32()
  external int sentenceIndex;
  @Int32()
  external int totalSatellites;
  @Int32()
  external int system;
  @Int32()
  external int satCount;
  @Array(16)
  external Array<Uint8> signalId;
  @Array(16)
  external Array<RtkSatelliteRecordStruct> sats;
}

// ---------------------------------------------------------------------------
// Phase 2/3 POD Structs
// ---------------------------------------------------------------------------

final class RtkSerialRxBatchStruct extends Struct {
  external Pointer<Uint8> rawData;
  @Size()
  external int rawLen;
  external Pointer<Char> lineBuf;
  external Pointer<Int32> lineOffsets;
  external Pointer<Int32> lineLengths;
  @Int32()
  external int lineCount;
  @Int32()
  external int pad0;
  external Pointer<RtkImuFrameStruct> imuFrames;
  @Int32()
  external int imuCount;
  @Int32()
  external int hasError;
  external Pointer<Char> errorMsg;
  @Size()
  external int errorLen;
  @Int32()
  external int portClosed;
  @Int32()
  external int pad1;
}

final class RtkNtripPollResultStruct extends Struct {
  @Int32()
  external int connected;
  @Int32()
  external int connectFinished;
  @Int32()
  external int connectOk;
  @Int32()
  external int pad0;
  external Pointer<Char> connectErr;
  @Size()
  external int connectErrLen;
  external Pointer<Char> logBuf;
  external Pointer<Int32> logOffsets;
  external Pointer<Int32> logLengths;
  @Int32()
  external int logCount;
  @Int32()
  external int pad1;
  external Pointer<Uint8> rtcmData;
  @Size()
  external int rtcmLen;
}

final class RtkFwTimingsStruct extends Struct {
  @Int32()
  external int tickIntervalMs;
  @Int32()
  external int autoResetPeriodTicks;
  @Int32()
  external int autoResetBurstTicks;
  @Int32()
  external int loaderStartDelayTicks;
  @Int32()
  external int promptWindowTicks;
  @Int32()
  external int maxPromptRetries;
  @Int32()
  external int waitXmodemTimeoutTicks;
  @Int32()
  external int flashTimeoutTicks;
  @Int32()
  external int flashProgressReportTicks;
  @Int32()
  external int xmodemByteTimeoutMs;
  @Int32()
  external int xmodemMaxRetries;
  @Int32()
  external int romBaudRate;
}

final class RtkFwConfigStruct extends Struct {
  external Pointer<Uint8> loaderBytes;
  @Size()
  external int loaderLen;
  external Pointer<Uint8> firmwareBytes;
  @Size()
  external int firmwareLen;
  external Pointer<Char> headerString;
  external Pointer<Char> ackString;
  @Int32()
  external int fallbackTargetBaud;
  @Int32()
  external int initialBaudRate;
  @Int32()
  external int autoResetEnabled;
  @Int32()
  external int mode;
  external Pointer<Char> autoResetCommand;
  external Pointer<Char> blCommand;
  external Pointer<Char> authCode;
  @Int32()
  external int padExactMultiple;
  @Int32()
  external int pad;
}

final class RtkFwActionMetaStruct extends Struct {
  @Int32()
  external int kind;
  @Int32()
  external int value;
  @Int32()
  external int offset;
  @Int32()
  external int length;
}

final class RtkFwProgressMetaStruct extends Struct {
  @Int32()
  external int step;
  @Int32()
  external int percent;
  @Int32()
  external int dwellMs;
  @Int32()
  external int statusOffset;
  @Int32()
  external int statusLength;
  @Int32()
  external int pad;
}

final class RtkFwResultMetaStruct extends Struct {
  @Int32()
  external int finished;
  @Int32()
  external int succeeded;
  @Int32()
  external int cancelled;
  @Int32()
  external int finalStep;
  @Int32()
  external int finalPercent;
  @Int32()
  external int pad;
  external Pointer<Char> errorMsg;
  @Size()
  external int errorLen;
  external RtkBootHeaderInfoStruct bootInfo;
}

final class RtkFwPollResultStruct extends Struct {
  external Pointer<RtkFwActionMetaStruct> actions;
  @Int32()
  external int actionCount;
  @Int32()
  external int pad0;
  external Pointer<Uint8> txBuf;
  @Size()
  external int txLen;
  external Pointer<RtkFwProgressMetaStruct> progress;
  @Int32()
  external int progressCount;
  @Int32()
  external int pad1;
  external Pointer<Char> logBuf;
  external Pointer<Int32> logOffsets;
  external Pointer<Int32> logLengths;
  @Int32()
  external int logCount;
  @Int32()
  external int pad2;
  external Pointer<Char> monitorBuf;
  external Pointer<Int32> monitorOffsets;
  external Pointer<Int32> monitorLengths;
  @Int32()
  external int monitorCount;
  @Int32()
  external int pad3;
  external RtkFwResultMetaStruct result;
}

final class RtkMqttParsedFixStruct extends Struct {
  @Int32()
  external int valid;
  @Int32()
  external int hasSendTime;
  @Int64()
  external int sendTimeMicros;
  @Array(132)
  external Array<Uint8> deviceId;
  @Array(1028)
  external Array<Uint8> gga;
  external RtkParsedPositionStruct pos;
}

final class RtkMqttEventMetaStruct extends Struct {
  @Int32()
  external int type;
  @Int32()
  external int code;
  @Int64()
  external int wallMs;
  @Int32()
  external int dataOffset;
  @Int32()
  external int dataLength;
}

final class RtkMqttEventBatchStruct extends Struct {
  external Pointer<RtkMqttEventMetaStruct> events;
  @Int32()
  external int count;
  @Int32()
  external int pad;
  external Pointer<Char> dataBuf;
  @Size()
  external int dataLen;
}

final class RtkStm32DeviceConfigStruct extends Struct {
  @Int32()
  external int valid;
  @Int32()
  external int fourGEnabled;
  @Int32()
  external int mqttEnabled;
  @Int32()
  external int mqttPort;
  @Int32()
  external int mqttQos;
  @Int32()
  external int navRateHz;
  @Array(3)
  external Array<Double> leverarmM;
  @Array(256)
  external Array<Uint8> ntripUrl;
  @Array(128)
  external Array<Uint8> apn;
  @Array(32)
  external Array<Uint8> netMode;
  @Array(128)
  external Array<Uint8> wifiSsid;
  @Array(128)
  external Array<Uint8> wifiPassword;
  @Array(160)
  external Array<Uint8> mqttHost;
  @Array(128)
  external Array<Uint8> mqttUsername;
  @Array(128)
  external Array<Uint8> mqttPassword;
  @Array(160)
  external Array<Uint8> mqttTopic;
  @Array(128)
  external Array<Uint8> mqttClientId;
  @Array(128)
  external Array<Uint8> deviceSn;
  @Array(64)
  external Array<Uint8> navFwVersion;
}

// ---------------------------------------------------------------------------
// Phase 3 POD Structs
// ---------------------------------------------------------------------------

final class RtkStm32EncodedCmdStruct extends Struct {
  @Uint32()
  external int crc32;
  @Uint32()
  external int payloadLen;
  @Uint32()
  external int lineLen;
  @Uint32()
  external int frameLen;
  @Array(12)
  external Array<Uint8> crc32Hex;
  @Array(512)
  external Array<Uint8> payload;
  @Array(528)
  external Array<Uint8> lineWithCrc;
  @Array(544)
  external Array<Uint8> frame;
}

final class RtkStm32RespEventMetaStruct extends Struct {
  @Int32()
  external int kind;
  @Int32()
  external int hasConfig;
  @Int32()
  external int configIndex;
  @Int32()
  external int rawOffset;
  @Int32()
  external int rawLength;
  @Int32()
  external int errCodeOffset;
  @Int32()
  external int errCodeLength;
  @Int32()
  external int errHintOffset;
  @Int32()
  external int errHintLength;
  @Int32()
  external int mountOffset;
  @Int32()
  external int mountLength;
  @Int32()
  external int displayFirstLine;
  @Int32()
  external int displayLineCount;
  @Int32()
  external int pad;
}

final class RtkStm32RespBatchStruct extends Struct {
  external Pointer<RtkStm32RespEventMetaStruct> events;
  @Int32()
  external int eventCount;
  @Int32()
  external int configCount;
  external Pointer<RtkStm32DeviceConfigStruct> configs;
  external Pointer<Char> textBuf;
  @Size()
  external int textLen;
  external Pointer<Int32> lineOffsets;
  external Pointer<Int32> lineLengths;
  @Int32()
  external int lineCount;
  @Int32()
  external int pad;
}

final class RtkXmodemPollResultStruct extends Struct {
  external Pointer<RtkFwActionMetaStruct> actions;
  @Int32()
  external int actionCount;
  @Int32()
  external int pad0;
  external Pointer<Uint8> txBuf;
  @Size()
  external int txLen;
  @Int32()
  external int hasProgress;
  @Int32()
  external int progressSent;
  @Int32()
  external int progressTotal;
  @Int32()
  external int pad1;
  external Pointer<Char> logBuf;
  external Pointer<Int32> logOffsets;
  external Pointer<Int32> logLengths;
  @Int32()
  external int logCount;
  @Int32()
  external int finished;
  @Int32()
  external int statusCode;
  @Int32()
  external int hasDeadline;
  @Int64()
  external int nextDeadlineMs;
}

final class RtkMqttIngestSummaryStruct extends Struct {
  @Int32()
  external int accepted;
  @Int32()
  external int totalPoints;
  @Int32()
  external int deviceCount;
  @Int32()
  external int receivedMessages;
  @Int32()
  external int ignoredMessages;
  @Int32()
  external int evictedPoints;
  @Int32()
  external int evictedDevices;
  @Int32()
  external int deviceSlot;
  @Int32()
  external int isNewDevice;
  @Int32()
  external int movedToTail;
  @Int32()
  external int hasEvictedDevice;
  @Int32()
  external int evictedSlot;
  @Uint64()
  external int deviceRevision;
  external Pointer<Char> deviceId;
  @Size()
  external int deviceIdLen;
  external Pointer<Char> jsonlLine;
  @Size()
  external int jsonlLen;
}

final class RtkMqttStoredFixStruct extends Struct {
  @Int64()
  external int receivedAtUs;
  @Int64()
  external int sendTimeUs;
  @Int32()
  external int hasSendTime;
  @Int32()
  external int ggaLen;
  external Pointer<Char> ggaPtr;
  external RtkParsedPositionStruct pos;
}

final class RtkChartPolylineResultStruct extends Struct {
  @Int32()
  external int axisCount;
  @Int32()
  external int pad;
  @Array(4)
  external Array<Pointer<Float>> xs;
  @Array(4)
  external Array<Pointer<Float>> ys;
  @Array(4)
  external Array<Pointer<Uint8>> moveTo;
  @Array(4)
  external Array<Int32> counts;
}

final class RtkImuFileTraceResultStruct extends Struct {
  @Int32()
  external int segmentCount;
  @Int32()
  external int totalPoints;
  external Pointer<Int32> segOffsets;
  external Pointer<Int32> segLengths;
  external Pointer<Double> xs;
  external Pointer<Double> ys;
}

final class RtkLiveImuChartResultStruct extends Struct {
  @Int32()
  external int sampleCount;
  @Int32()
  external int hasSamples;
  @Double()
  external double lastX;
  @Double()
  external double lastY;
  @Double()
  external double lastZ;
  @Double()
  external double yLow;
  @Double()
  external double yHigh;
  @Array(3)
  external Array<Pointer<Float>> xs;
  @Array(3)
  external Array<Pointer<Float>> ys;
  @Array(3)
  external Array<Pointer<Uint8>> connected;
  @Array(3)
  external Array<Int32> counts;
}

final class RtkSerialTerminalSnapshotStruct extends Struct {
  @Int32()
  external int changed;
  @Int32()
  external int lineCount;
  @Int64()
  external int revision;
  @Int64()
  external int filteredRxBytes;
  external Pointer<Char> textBuf;
  @Size()
  external int textLen;
  external Pointer<Int32> lineOffsets;
  external Pointer<Int32> lineLengths;
  external Pointer<Uint8> lineKinds;
  external Pointer<Char> incompleteLine;
  @Size()
  external int incompleteLen;
}

// ---------------------------------------------------------------------------
// Function Bindings
// ---------------------------------------------------------------------------

class RtkCoreBindings {
  RtkCoreBindings._(this._lib);

  static RtkCoreBindings? _instance;
  static RtkCoreBindings get instance =>
      _instance ??= RtkCoreBindings._(RtkCoreLoader.library);

  final DynamicLibrary _lib;

  late final int Function() coreVersion = _lib
      .lookupFunction<Uint32 Function(), int Function()>(
        'rtk_core_version',
        isLeaf: true,
      );

  // Coords
  late final void Function(double, double, Pointer<Double>, Pointer<Double>)
  wgs84ToGcj02 = _lib.lookupFunction<
    Void Function(Double, Double, Pointer<Double>, Pointer<Double>),
    void Function(double, double, Pointer<Double>, Pointer<Double>)
  >('rtk_wgs84_to_gcj02', isLeaf: true);

  late final void Function(
    Pointer<Double>,
    Pointer<Double>,
    int,
    double,
    Pointer<Double>,
    Pointer<Double>,
  )
  epsg3857ProjectBatch = _lib.lookupFunction<
    Void Function(
      Pointer<Double>,
      Pointer<Double>,
      Int32,
      Double,
      Pointer<Double>,
      Pointer<Double>,
    ),
    void Function(
      Pointer<Double>,
      Pointer<Double>,
      int,
      double,
      Pointer<Double>,
      Pointer<Double>,
    )
  >('rtk_epsg3857_project_batch', isLeaf: true);

  // IMU parser
  late final Pointer<RtkImuParserHandle> Function() imuParserCreate = _lib
      .lookupFunction<
        Pointer<RtkImuParserHandle> Function(),
        Pointer<RtkImuParserHandle> Function()
      >('rtk_imu_parser_create', isLeaf: true);

  late final Pointer<NativeFunction<Void Function(Pointer<Void>)>>
  imuParserDestroyPtr = _lib.lookup<NativeFunction<Void Function(Pointer<Void>)>>(
    'rtk_imu_parser_destroy',
  );

  late final void Function(Pointer<RtkImuParserHandle>) imuParserDestroy = _lib
      .lookupFunction<
        Void Function(Pointer<RtkImuParserHandle>),
        void Function(Pointer<RtkImuParserHandle>)
      >('rtk_imu_parser_destroy', isLeaf: true);

  late final void Function(Pointer<RtkImuParserHandle>) imuParserReset = _lib
      .lookupFunction<
        Void Function(Pointer<RtkImuParserHandle>),
        void Function(Pointer<RtkImuParserHandle>)
      >('rtk_imu_parser_reset', isLeaf: true);

  late final int Function(
    Pointer<RtkImuParserHandle>,
    Pointer<Uint8>,
    int,
    Pointer<Pointer<RtkImuFrameStruct>>,
    Pointer<Int32>,
  )
  imuParserFeed = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkImuParserHandle>,
      Pointer<Uint8>,
      Size,
      Pointer<Pointer<RtkImuFrameStruct>>,
      Pointer<Int32>,
    ),
    int Function(
      Pointer<RtkImuParserHandle>,
      Pointer<Uint8>,
      int,
      Pointer<Pointer<RtkImuFrameStruct>>,
      Pointer<Int32>,
    )
  >('rtk_imu_parser_feed', isLeaf: true);

  // IMU history
  late final Pointer<RtkImuHistoryHandle> Function(int, int) imuHistoryCreate =
      _lib.lookupFunction<
        Pointer<RtkImuHistoryHandle> Function(Int32, Int32),
        Pointer<RtkImuHistoryHandle> Function(int, int)
      >('rtk_imu_history_create', isLeaf: true);

  late final Pointer<NativeFunction<Void Function(Pointer<Void>)>>
  imuHistoryDestroyPtr = _lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rtk_imu_history_destroy',
      );

  late final void Function(Pointer<RtkImuHistoryHandle>) imuHistoryClear = _lib
      .lookupFunction<
        Void Function(Pointer<RtkImuHistoryHandle>),
        void Function(Pointer<RtkImuHistoryHandle>)
      >('rtk_imu_history_clear', isLeaf: true);

  late final void Function(
    Pointer<RtkImuHistoryHandle>,
    Pointer<RtkImuFrameStruct>,
    int,
    int,
  )
  imuHistoryAddFrame = _lib.lookupFunction<
    Void Function(
      Pointer<RtkImuHistoryHandle>,
      Pointer<RtkImuFrameStruct>,
      Int64,
      Int64,
    ),
    void Function(
      Pointer<RtkImuHistoryHandle>,
      Pointer<RtkImuFrameStruct>,
      int,
      int,
    )
  >('rtk_imu_history_add_frame', isLeaf: true);

  late final void Function(
    Pointer<RtkImuHistoryHandle>,
    int,
    int,
    double,
    double,
    double,
    double,
    double,
    double,
    double,
    double,
    double,
    int,
    int,
    int,
    int,
  )
  imuHistoryAddSample = _lib.lookupFunction<
    Void Function(
      Pointer<RtkImuHistoryHandle>,
      Uint32,
      Uint32,
      Double,
      Double,
      Double,
      Double,
      Double,
      Double,
      Double,
      Double,
      Double,
      Int32,
      Uint64,
      Int64,
      Int64,
    ),
    void Function(
      Pointer<RtkImuHistoryHandle>,
      int,
      int,
      double,
      double,
      double,
      double,
      double,
      double,
      double,
      double,
      double,
      int,
      int,
      int,
      int,
    )
  >('rtk_imu_history_add_sample', isLeaf: true);

  late final int Function(
    Pointer<RtkImuHistoryHandle>,
    int,
    int,
    Pointer<Pointer<Int64>>,
    Pointer<Pointer<Double>>,
    Pointer<Pointer<Double>>,
    Pointer<Pointer<Double>>,
    Pointer<Int32>,
  )
  imuHistoryQueryWindow = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkImuHistoryHandle>,
      Int32,
      Int32,
      Pointer<Pointer<Int64>>,
      Pointer<Pointer<Double>>,
      Pointer<Pointer<Double>>,
      Pointer<Pointer<Double>>,
      Pointer<Int32>,
    ),
    int Function(
      Pointer<RtkImuHistoryHandle>,
      int,
      int,
      Pointer<Pointer<Int64>>,
      Pointer<Pointer<Double>>,
      Pointer<Pointer<Double>>,
      Pointer<Pointer<Double>>,
      Pointer<Int32>,
    )
  >('rtk_imu_history_query_window', isLeaf: true);

  late final double Function(Pointer<RtkImuHistoryHandle>, int, int)
  imuHistoryRate = _lib.lookupFunction<
    Double Function(Pointer<RtkImuHistoryHandle>, Int32, Int64),
    double Function(Pointer<RtkImuHistoryHandle>, int, int)
  >('rtk_imu_history_rate', isLeaf: true);

  late final void Function(
    Pointer<RtkImuHistoryHandle>,
    Pointer<RtkImuHistoryMetaStruct>,
  )
  imuHistoryMeta = _lib.lookupFunction<
    Void Function(
      Pointer<RtkImuHistoryHandle>,
      Pointer<RtkImuHistoryMetaStruct>,
    ),
    void Function(
      Pointer<RtkImuHistoryHandle>,
      Pointer<RtkImuHistoryMetaStruct>,
    )
  >('rtk_imu_history_meta', isLeaf: true);

  // Batch decode
  late final int Function(
    Pointer<Char>,
    Pointer<Char>,
    Pointer<RtkImuDecodeOptionsStruct>,
    Pointer<Char>,
    int,
  )
  imuDecodeFileSync = _lib.lookupFunction<
    Int32 Function(
      Pointer<Char>,
      Pointer<Char>,
      Pointer<RtkImuDecodeOptionsStruct>,
      Pointer<Char>,
      Size,
    ),
    int Function(
      Pointer<Char>,
      Pointer<Char>,
      Pointer<RtkImuDecodeOptionsStruct>,
      Pointer<Char>,
      int,
    )
  >('rtk_imu_decode_file_sync', isLeaf: true);

  late final Pointer<RtkDecodeJobHandle> Function(
    Pointer<Char>,
    Pointer<Char>,
    Pointer<RtkImuDecodeOptionsStruct>,
  )
  decodeJobStart = _lib.lookupFunction<
    Pointer<RtkDecodeJobHandle> Function(
      Pointer<Char>,
      Pointer<Char>,
      Pointer<RtkImuDecodeOptionsStruct>,
    ),
    Pointer<RtkDecodeJobHandle> Function(
      Pointer<Char>,
      Pointer<Char>,
      Pointer<RtkImuDecodeOptionsStruct>,
    )
  >('rtk_decode_job_start', isLeaf: true);

  late final int Function(
    Pointer<RtkDecodeJobHandle>,
    Pointer<Int64>,
    Pointer<Int64>,
    Pointer<Char>,
    int,
  )
  decodeJobPoll = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkDecodeJobHandle>,
      Pointer<Int64>,
      Pointer<Int64>,
      Pointer<Char>,
      Size,
    ),
    int Function(
      Pointer<RtkDecodeJobHandle>,
      Pointer<Int64>,
      Pointer<Int64>,
      Pointer<Char>,
      int,
    )
  >('rtk_decode_job_poll', isLeaf: true);

  late final void Function(Pointer<RtkDecodeJobHandle>) decodeJobCancel = _lib
      .lookupFunction<
        Void Function(Pointer<RtkDecodeJobHandle>),
        void Function(Pointer<RtkDecodeJobHandle>)
      >('rtk_decode_job_cancel', isLeaf: true);

  late final void Function(Pointer<RtkDecodeJobHandle>) decodeJobDestroy = _lib
      .lookupFunction<
        Void Function(Pointer<RtkDecodeJobHandle>),
        void Function(Pointer<RtkDecodeJobHandle>)
      >('rtk_decode_job_destroy', isLeaf: true);

  // IMU file builder & loader
  late final Pointer<RtkImuFileBuilderHandle> Function(int)
  imuFileBuilderCreate = _lib.lookupFunction<
    Pointer<RtkImuFileBuilderHandle> Function(Int32),
    Pointer<RtkImuFileBuilderHandle> Function(int)
  >('rtk_imu_file_builder_create', isLeaf: true);

  late final Pointer<NativeFunction<Void Function(Pointer<Void>)>>
  imuFileBuilderDestroyPtr = _lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rtk_imu_file_builder_destroy',
      );

  late final void Function(
    Pointer<RtkImuFileBuilderHandle>,
    Pointer<RtkImuFrameStruct>,
  )
  imuFileBuilderAddFrame = _lib.lookupFunction<
    Void Function(Pointer<RtkImuFileBuilderHandle>, Pointer<RtkImuFrameStruct>),
    void Function(Pointer<RtkImuFileBuilderHandle>, Pointer<RtkImuFrameStruct>)
  >('rtk_imu_file_builder_add_frame', isLeaf: true);

  late final Pointer<RtkImuFileResultStruct> Function(
    Pointer<RtkImuFileBuilderHandle>,
  )
  imuFileBuilderBuild = _lib.lookupFunction<
    Pointer<RtkImuFileResultStruct> Function(Pointer<RtkImuFileBuilderHandle>),
    Pointer<RtkImuFileResultStruct> Function(Pointer<RtkImuFileBuilderHandle>)
  >('rtk_imu_file_builder_build', isLeaf: true);

  late final void Function(Pointer<RtkImuFileResultStruct>) imuFileResultFree =
      _lib.lookupFunction<
        Void Function(Pointer<RtkImuFileResultStruct>),
        void Function(Pointer<RtkImuFileResultStruct>)
      >('rtk_imu_file_result_free', isLeaf: true);

  late final Pointer<RtkImuFileJobHandle> Function(Pointer<Char>, int)
  imuFileJobStart = _lib.lookupFunction<
    Pointer<RtkImuFileJobHandle> Function(Pointer<Char>, Int32),
    Pointer<RtkImuFileJobHandle> Function(Pointer<Char>, int)
  >('rtk_imu_file_job_start', isLeaf: true);

  late final int Function(
    Pointer<RtkImuFileJobHandle>,
    Pointer<Int64>,
    Pointer<Int64>,
    Pointer<Char>,
    int,
  )
  imuFileJobPoll = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkImuFileJobHandle>,
      Pointer<Int64>,
      Pointer<Int64>,
      Pointer<Char>,
      Size,
    ),
    int Function(
      Pointer<RtkImuFileJobHandle>,
      Pointer<Int64>,
      Pointer<Int64>,
      Pointer<Char>,
      int,
    )
  >('rtk_imu_file_job_poll', isLeaf: true);

  late final Pointer<RtkImuFileResultStruct> Function(
    Pointer<RtkImuFileJobHandle>,
  )
  imuFileJobTakeResult = _lib.lookupFunction<
    Pointer<RtkImuFileResultStruct> Function(Pointer<RtkImuFileJobHandle>),
    Pointer<RtkImuFileResultStruct> Function(Pointer<RtkImuFileJobHandle>)
  >('rtk_imu_file_job_take_result', isLeaf: true);

  late final void Function(Pointer<RtkImuFileJobHandle>) imuFileJobCancel = _lib
      .lookupFunction<
        Void Function(Pointer<RtkImuFileJobHandle>),
        void Function(Pointer<RtkImuFileJobHandle>)
      >('rtk_imu_file_job_cancel', isLeaf: true);

  late final void Function(Pointer<RtkImuFileJobHandle>) imuFileJobDestroy =
      _lib.lookupFunction<
        Void Function(Pointer<RtkImuFileJobHandle>),
        void Function(Pointer<RtkImuFileJobHandle>)
      >('rtk_imu_file_job_destroy', isLeaf: true);

  // GGA extractor & NMEA / position parser
  late final Pointer<RtkGgaExtractorHandle> Function() ggaExtractorCreate = _lib
      .lookupFunction<
        Pointer<RtkGgaExtractorHandle> Function(),
        Pointer<RtkGgaExtractorHandle> Function()
      >('rtk_gga_extractor_create', isLeaf: true);

  late final Pointer<NativeFunction<Void Function(Pointer<Void>)>>
  ggaExtractorDestroyPtr = _lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rtk_gga_extractor_destroy',
      );

  late final void Function(Pointer<RtkGgaExtractorHandle>) ggaExtractorReset =
      _lib.lookupFunction<
        Void Function(Pointer<RtkGgaExtractorHandle>),
        void Function(Pointer<RtkGgaExtractorHandle>)
      >('rtk_gga_extractor_reset', isLeaf: true);

  late final int Function(
    Pointer<RtkGgaExtractorHandle>,
    Pointer<Uint8>,
    int,
    Pointer<Pointer<Char>>,
    Pointer<Pointer<Int32>>,
    Pointer<Pointer<Int32>>,
    Pointer<Int32>,
  )
  ggaExtractorFeed = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkGgaExtractorHandle>,
      Pointer<Uint8>,
      Size,
      Pointer<Pointer<Char>>,
      Pointer<Pointer<Int32>>,
      Pointer<Pointer<Int32>>,
      Pointer<Int32>,
    ),
    int Function(
      Pointer<RtkGgaExtractorHandle>,
      Pointer<Uint8>,
      int,
      Pointer<Pointer<Char>>,
      Pointer<Pointer<Int32>>,
      Pointer<Pointer<Int32>>,
      Pointer<Int32>,
    )
  >('rtk_gga_extractor_feed', isLeaf: true);

  late final int Function(
    Pointer<Char>,
    int,
    int,
    Pointer<RtkParsedPositionStruct>,
  )
  parsePositionLine = _lib.lookupFunction<
    Int32 Function(Pointer<Char>, Size, Int32, Pointer<RtkParsedPositionStruct>),
    int Function(Pointer<Char>, int, int, Pointer<RtkParsedPositionStruct>)
  >('rtk_parse_position_line', isLeaf: true);

  late final Pointer<RtkNmeaParserHandle> Function() nmeaParserCreate = _lib
      .lookupFunction<
        Pointer<RtkNmeaParserHandle> Function(),
        Pointer<RtkNmeaParserHandle> Function()
      >('rtk_nmea_parser_create', isLeaf: true);

  late final Pointer<NativeFunction<Void Function(Pointer<Void>)>>
  nmeaParserDestroyPtr = _lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rtk_nmea_parser_destroy',
      );

  late final int Function(
    Pointer<RtkNmeaParserHandle>,
    Pointer<Uint8>,
    int,
    Pointer<Pointer<Char>>,
    Pointer<Pointer<Int32>>,
    Pointer<Pointer<Int32>>,
    Pointer<Int32>,
  )
  nmeaParserFeed = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkNmeaParserHandle>,
      Pointer<Uint8>,
      Size,
      Pointer<Pointer<Char>>,
      Pointer<Pointer<Int32>>,
      Pointer<Pointer<Int32>>,
      Pointer<Int32>,
    ),
    int Function(
      Pointer<RtkNmeaParserHandle>,
      Pointer<Uint8>,
      int,
      Pointer<Pointer<Char>>,
      Pointer<Pointer<Int32>>,
      Pointer<Pointer<Int32>>,
      Pointer<Int32>,
    )
  >('rtk_nmea_parser_feed', isLeaf: true);

  // Position file loader
  late final void Function(Pointer<RtkPositionFileResultStruct>)
  positionFileResultFree = _lib.lookupFunction<
    Void Function(Pointer<RtkPositionFileResultStruct>),
    void Function(Pointer<RtkPositionFileResultStruct>)
  >('rtk_position_file_result_free', isLeaf: true);

  late final Pointer<RtkPositionFileJobHandle> Function(Pointer<Char>, int)
  positionFileJobStart = _lib.lookupFunction<
    Pointer<RtkPositionFileJobHandle> Function(Pointer<Char>, Int32),
    Pointer<RtkPositionFileJobHandle> Function(Pointer<Char>, int)
  >('rtk_position_file_job_start', isLeaf: true);

  late final int Function(
    Pointer<RtkPositionFileJobHandle>,
    Pointer<Int64>,
    Pointer<Int64>,
    Pointer<Char>,
    int,
  )
  positionFileJobPoll = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkPositionFileJobHandle>,
      Pointer<Int64>,
      Pointer<Int64>,
      Pointer<Char>,
      Size,
    ),
    int Function(
      Pointer<RtkPositionFileJobHandle>,
      Pointer<Int64>,
      Pointer<Int64>,
      Pointer<Char>,
      int,
    )
  >('rtk_position_file_job_poll', isLeaf: true);

  late final Pointer<RtkPositionFileResultStruct> Function(
    Pointer<RtkPositionFileJobHandle>,
  )
  positionFileJobTakeResult = _lib.lookupFunction<
    Pointer<RtkPositionFileResultStruct> Function(
      Pointer<RtkPositionFileJobHandle>,
    ),
    Pointer<RtkPositionFileResultStruct> Function(
      Pointer<RtkPositionFileJobHandle>,
    )
  >('rtk_position_file_job_take_result', isLeaf: true);

  late final void Function(Pointer<RtkPositionFileJobHandle>)
  positionFileJobCancel = _lib.lookupFunction<
    Void Function(Pointer<RtkPositionFileJobHandle>),
    void Function(Pointer<RtkPositionFileJobHandle>)
  >('rtk_position_file_job_cancel', isLeaf: true);

  late final void Function(Pointer<RtkPositionFileJobHandle>)
  positionFileJobDestroy = _lib.lookupFunction<
    Void Function(Pointer<RtkPositionFileJobHandle>),
    void Function(Pointer<RtkPositionFileJobHandle>)
  >('rtk_position_file_job_destroy', isLeaf: true);

  // Truth parser
  late final int Function(
    int,
    double,
    int,
    Pointer<Int64>,
    Pointer<Char>,
    int,
  )
  gpsTimeToUtcMicros = _lib.lookupFunction<
    Int32 Function(Int32, Double, Int32, Pointer<Int64>, Pointer<Char>, Size),
    int Function(int, double, int, Pointer<Int64>, Pointer<Char>, int)
  >('rtk_gps_time_to_utc_micros', isLeaf: true);

  late final int Function(
    Pointer<Char>,
    Pointer<Pointer<RtkTruthPreviewResultStruct>>,
    Pointer<Char>,
    int,
  )
  truthPreviewFile = _lib.lookupFunction<
    Int32 Function(
      Pointer<Char>,
      Pointer<Pointer<RtkTruthPreviewResultStruct>>,
      Pointer<Char>,
      Size,
    ),
    int Function(
      Pointer<Char>,
      Pointer<Pointer<RtkTruthPreviewResultStruct>>,
      Pointer<Char>,
      int,
    )
  >('rtk_truth_preview_file', isLeaf: true);

  late final void Function(Pointer<RtkTruthPreviewResultStruct>)
  truthPreviewFree = _lib.lookupFunction<
    Void Function(Pointer<RtkTruthPreviewResultStruct>),
    void Function(Pointer<RtkTruthPreviewResultStruct>)
  >('rtk_truth_preview_free', isLeaf: true);

  late final int Function(
    Pointer<Char>,
    int,
    Pointer<RtkTruthMappingStruct>,
    int,
    Pointer<Pointer<RtkTruthDatasetResultStruct>>,
    Pointer<Char>,
    int,
  )
  truthParseText = _lib.lookupFunction<
    Int32 Function(
      Pointer<Char>,
      Size,
      Pointer<RtkTruthMappingStruct>,
      Int32,
      Pointer<Pointer<RtkTruthDatasetResultStruct>>,
      Pointer<Char>,
      Size,
    ),
    int Function(
      Pointer<Char>,
      int,
      Pointer<RtkTruthMappingStruct>,
      int,
      Pointer<Pointer<RtkTruthDatasetResultStruct>>,
      Pointer<Char>,
      int,
    )
  >('rtk_truth_parse_text', isLeaf: true);

  late final int Function(
    Pointer<Char>,
    Pointer<RtkTruthMappingStruct>,
    int,
    Pointer<Pointer<RtkTruthDatasetResultStruct>>,
    Pointer<Char>,
    int,
  )
  truthLoadFileSync = _lib.lookupFunction<
    Int32 Function(
      Pointer<Char>,
      Pointer<RtkTruthMappingStruct>,
      Int32,
      Pointer<Pointer<RtkTruthDatasetResultStruct>>,
      Pointer<Char>,
      Size,
    ),
    int Function(
      Pointer<Char>,
      Pointer<RtkTruthMappingStruct>,
      int,
      Pointer<Pointer<RtkTruthDatasetResultStruct>>,
      Pointer<Char>,
      int,
    )
  >('rtk_truth_load_file_sync', isLeaf: true);

  late final void Function(Pointer<RtkTruthDatasetResultStruct>)
  truthDatasetFree = _lib.lookupFunction<
    Void Function(Pointer<RtkTruthDatasetResultStruct>),
    void Function(Pointer<RtkTruthDatasetResultStruct>)
  >('rtk_truth_dataset_free', isLeaf: true);

  late final Pointer<RtkTruthJobHandle> Function(
    Pointer<Char>,
    Pointer<RtkTruthMappingStruct>,
    int,
  )
  truthJobStart = _lib.lookupFunction<
    Pointer<RtkTruthJobHandle> Function(
      Pointer<Char>,
      Pointer<RtkTruthMappingStruct>,
      Int32,
    ),
    Pointer<RtkTruthJobHandle> Function(
      Pointer<Char>,
      Pointer<RtkTruthMappingStruct>,
      int,
    )
  >('rtk_truth_job_start', isLeaf: true);

  late final int Function(
    Pointer<RtkTruthJobHandle>,
    Pointer<Int64>,
    Pointer<Int64>,
    Pointer<Char>,
    int,
  )
  truthJobPoll = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkTruthJobHandle>,
      Pointer<Int64>,
      Pointer<Int64>,
      Pointer<Char>,
      Size,
    ),
    int Function(
      Pointer<RtkTruthJobHandle>,
      Pointer<Int64>,
      Pointer<Int64>,
      Pointer<Char>,
      int,
    )
  >('rtk_truth_job_poll', isLeaf: true);

  late final Pointer<RtkTruthDatasetResultStruct> Function(
    Pointer<RtkTruthJobHandle>,
  )
  truthJobTakeResult = _lib.lookupFunction<
    Pointer<RtkTruthDatasetResultStruct> Function(Pointer<RtkTruthJobHandle>),
    Pointer<RtkTruthDatasetResultStruct> Function(Pointer<RtkTruthJobHandle>)
  >('rtk_truth_job_take_result', isLeaf: true);

  late final void Function(Pointer<RtkTruthJobHandle>) truthJobDestroy = _lib
      .lookupFunction<
        Void Function(Pointer<RtkTruthJobHandle>),
        void Function(Pointer<RtkTruthJobHandle>)
      >('rtk_truth_job_destroy', isLeaf: true);

  // Accuracy engine
  late final int Function(
    Pointer<RtkEvalInputStruct>,
    Pointer<Pointer<RtkEvalResultStruct>>,
    Pointer<Char>,
    int,
  )
  accuracyEvaluate = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkEvalInputStruct>,
      Pointer<Pointer<RtkEvalResultStruct>>,
      Pointer<Char>,
      Size,
    ),
    int Function(
      Pointer<RtkEvalInputStruct>,
      Pointer<Pointer<RtkEvalResultStruct>>,
      Pointer<Char>,
      int,
    )
  >('rtk_accuracy_evaluate', isLeaf: true);

  late final void Function(Pointer<RtkEvalResultStruct>) accuracyResultFree =
      _lib.lookupFunction<
        Void Function(Pointer<RtkEvalResultStruct>),
        void Function(Pointer<RtkEvalResultStruct>)
      >('rtk_accuracy_result_free', isLeaf: true);

  late final Pointer<RtkAccuracyJobHandle> Function(Pointer<RtkEvalInputStruct>)
  accuracyJobStart = _lib.lookupFunction<
    Pointer<RtkAccuracyJobHandle> Function(Pointer<RtkEvalInputStruct>),
    Pointer<RtkAccuracyJobHandle> Function(Pointer<RtkEvalInputStruct>)
  >('rtk_accuracy_job_start', isLeaf: true);

  late final int Function(Pointer<RtkAccuracyJobHandle>, Pointer<Char>, int)
  accuracyJobPoll = _lib.lookupFunction<
    Int32 Function(Pointer<RtkAccuracyJobHandle>, Pointer<Char>, Size),
    int Function(Pointer<RtkAccuracyJobHandle>, Pointer<Char>, int)
  >('rtk_accuracy_job_poll', isLeaf: true);

  late final Pointer<RtkEvalResultStruct> Function(
    Pointer<RtkAccuracyJobHandle>,
  )
  accuracyJobTakeResult = _lib.lookupFunction<
    Pointer<RtkEvalResultStruct> Function(Pointer<RtkAccuracyJobHandle>),
    Pointer<RtkEvalResultStruct> Function(Pointer<RtkAccuracyJobHandle>)
  >('rtk_accuracy_job_take_result', isLeaf: true);

  late final void Function(Pointer<RtkAccuracyJobHandle>) accuracyJobDestroy =
      _lib.lookupFunction<
        Void Function(Pointer<RtkAccuracyJobHandle>),
        void Function(Pointer<RtkAccuracyJobHandle>)
      >('rtk_accuracy_job_destroy', isLeaf: true);

  // Protocols
  late final int Function(Pointer<Uint8>, int) stm32f4Crc32 = _lib
      .lookupFunction<
        Uint32 Function(Pointer<Uint8>, Size),
        int Function(Pointer<Uint8>, int)
      >('rtk_stm32f4_crc32', isLeaf: true);

  late final int Function(Pointer<Uint8>, int) uartMuxCrc16 = _lib
      .lookupFunction<
        Uint16 Function(Pointer<Uint8>, Size),
        int Function(Pointer<Uint8>, int)
      >('rtk_uart_mux_crc16', isLeaf: true);

  late final int Function(
    int,
    int,
    Pointer<Uint8>,
    int,
    Pointer<Uint8>,
    int,
    Pointer<Size>,
  )
  uartMuxEncode = _lib.lookupFunction<
    Int32 Function(
      Uint8,
      Uint8,
      Pointer<Uint8>,
      Size,
      Pointer<Uint8>,
      Size,
      Pointer<Size>,
    ),
    int Function(
      int,
      int,
      Pointer<Uint8>,
      int,
      Pointer<Uint8>,
      int,
      Pointer<Size>,
    )
  >('rtk_uart_mux_encode', isLeaf: true);

  late final Pointer<RtkUartMuxParserHandle> Function() uartMuxParserCreate =
      _lib.lookupFunction<
        Pointer<RtkUartMuxParserHandle> Function(),
        Pointer<RtkUartMuxParserHandle> Function()
      >('rtk_uart_mux_parser_create', isLeaf: true);

  late final Pointer<NativeFunction<Void Function(Pointer<Void>)>>
  uartMuxParserDestroyPtr = _lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rtk_uart_mux_parser_destroy',
      );

  late final void Function(Pointer<RtkUartMuxParserHandle>) uartMuxParserReset =
      _lib.lookupFunction<
        Void Function(Pointer<RtkUartMuxParserHandle>),
        void Function(Pointer<RtkUartMuxParserHandle>)
      >('rtk_uart_mux_parser_reset', isLeaf: true);

  late final int Function(
    Pointer<RtkUartMuxParserHandle>,
    Pointer<Uint8>,
    int,
    Pointer<Pointer<RtkUartMuxFrameMetaStruct>>,
    Pointer<Int32>,
    Pointer<Pointer<Uint8>>,
  )
  uartMuxParserFeed = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkUartMuxParserHandle>,
      Pointer<Uint8>,
      Size,
      Pointer<Pointer<RtkUartMuxFrameMetaStruct>>,
      Pointer<Int32>,
      Pointer<Pointer<Uint8>>,
    ),
    int Function(
      Pointer<RtkUartMuxParserHandle>,
      Pointer<Uint8>,
      int,
      Pointer<Pointer<RtkUartMuxFrameMetaStruct>>,
      Pointer<Int32>,
      Pointer<Pointer<Uint8>>,
    )
  >('rtk_uart_mux_parser_feed', isLeaf: true);

  late final void Function(
    Pointer<RtkUartMuxParserHandle>,
    Pointer<Int64>,
    Pointer<Int64>,
    Pointer<Int64>,
  )
  uartMuxParserStats = _lib.lookupFunction<
    Void Function(
      Pointer<RtkUartMuxParserHandle>,
      Pointer<Int64>,
      Pointer<Int64>,
      Pointer<Int64>,
    ),
    void Function(
      Pointer<RtkUartMuxParserHandle>,
      Pointer<Int64>,
      Pointer<Int64>,
      Pointer<Int64>,
    )
  >('rtk_uart_mux_parser_stats', isLeaf: true);

  late final int Function(Pointer<Uint8>, int) xmodemCrc16 = _lib
      .lookupFunction<
        Uint16 Function(Pointer<Uint8>, Size),
        int Function(Pointer<Uint8>, int)
      >('rtk_xmodem_crc16', isLeaf: true);

  late final int Function(int) mapBootBaudCode = _lib.lookupFunction<
    Int32 Function(Int32),
    int Function(int)
  >('rtk_map_boot_baud_code', isLeaf: true);

  late final int Function(
    Pointer<Uint8>,
    int,
    Pointer<RtkBootHeaderInfoStruct>,
  )
  parseBootHeader = _lib.lookupFunction<
    Int32 Function(Pointer<Uint8>, Size, Pointer<RtkBootHeaderInfoStruct>),
    int Function(Pointer<Uint8>, int, Pointer<RtkBootHeaderInfoStruct>)
  >('rtk_parse_boot_header', isLeaf: true);

  // Satellite GSV
  late final int Function(Pointer<Char>, int, Pointer<RtkGsvParseResultStruct>)
  parseGsvSentence = _lib.lookupFunction<
    Int32 Function(Pointer<Char>, Size, Pointer<RtkGsvParseResultStruct>),
    int Function(Pointer<Char>, int, Pointer<RtkGsvParseResultStruct>)
  >('rtk_parse_gsv_sentence', isLeaf: true);

  late final Pointer<RtkSatelliteTrackerHandle> Function()
  satelliteTrackerCreate = _lib.lookupFunction<
    Pointer<RtkSatelliteTrackerHandle> Function(),
    Pointer<RtkSatelliteTrackerHandle> Function()
  >('rtk_satellite_tracker_create', isLeaf: true);

  late final Pointer<NativeFunction<Void Function(Pointer<Void>)>>
  satelliteTrackerDestroyPtr = _lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rtk_satellite_tracker_destroy',
      );

  late final void Function(Pointer<RtkSatelliteTrackerHandle>)
  satelliteTrackerClear = _lib.lookupFunction<
    Void Function(Pointer<RtkSatelliteTrackerHandle>),
    void Function(Pointer<RtkSatelliteTrackerHandle>)
  >('rtk_satellite_tracker_clear', isLeaf: true);

  late final int Function(
    Pointer<RtkSatelliteTrackerHandle>,
    Pointer<Char>,
    int,
    int,
  )
  satelliteTrackerProcessGsv = _lib.lookupFunction<
    Int32 Function(Pointer<RtkSatelliteTrackerHandle>, Pointer<Char>, Size, Int64),
    int Function(Pointer<RtkSatelliteTrackerHandle>, Pointer<Char>, int, int)
  >('rtk_satellite_tracker_process_gsv', isLeaf: true);

  late final int Function(Pointer<RtkSatelliteTrackerHandle>, int, int)
  satelliteTrackerPruneStale = _lib.lookupFunction<
    Int32 Function(Pointer<RtkSatelliteTrackerHandle>, Int64, Int64),
    int Function(Pointer<RtkSatelliteTrackerHandle>, int, int)
  >('rtk_satellite_tracker_prune_stale', isLeaf: true);

  late final int Function(
    Pointer<RtkSatelliteTrackerHandle>,
    Pointer<Pointer<RtkSatelliteRecordStruct>>,
    Pointer<Int32>,
    Pointer<Int32>,
  )
  satelliteTrackerSnapshot = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkSatelliteTrackerHandle>,
      Pointer<Pointer<RtkSatelliteRecordStruct>>,
      Pointer<Int32>,
      Pointer<Int32>,
    ),
    int Function(
      Pointer<RtkSatelliteTrackerHandle>,
      Pointer<Pointer<RtkSatelliteRecordStruct>>,
      Pointer<Int32>,
      Pointer<Int32>,
    )
  >('rtk_satellite_tracker_snapshot', isLeaf: true);

  // Trajectory track AABBs & culler
  late final void Function(
    Pointer<Double>,
    Pointer<Double>,
    Pointer<Uint16>,
    int,
    int,
    Pointer<Float>,
    int,
    Pointer<Double>,
    Pointer<Double>,
    Pointer<Double>,
    Pointer<Double>,
    Pointer<Float>,
    Pointer<Uint8>,
    int,
  )
  trackUpdateBlocks = _lib.lookupFunction<
    Void Function(
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Uint16>,
      Int32,
      Int32,
      Pointer<Float>,
      Int32,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Float>,
      Pointer<Uint8>,
      Int32,
    ),
    void Function(
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Uint16>,
      int,
      int,
      Pointer<Float>,
      int,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Float>,
      Pointer<Uint8>,
      int,
    )
  >('rtk_track_update_blocks', isLeaf: true);

  late final void Function(
    Pointer<Uint16>,
    int,
    Pointer<Float>,
    int,
    Pointer<Float>,
    int,
  )
  trackRebuildBlockRadii = _lib.lookupFunction<
    Void Function(
      Pointer<Uint16>,
      Int32,
      Pointer<Float>,
      Int32,
      Pointer<Float>,
      Int32,
    ),
    void Function(
      Pointer<Uint16>,
      int,
      Pointer<Float>,
      int,
      Pointer<Float>,
      int,
    )
  >('rtk_track_rebuild_block_radii', isLeaf: true);

  late final int Function(
    Pointer<Double>,
    Pointer<Double>,
    Pointer<Uint16>,
    int,
    Pointer<Double>,
    Pointer<Double>,
    Pointer<Double>,
    Pointer<Double>,
    Pointer<Float>,
    Pointer<Uint8>,
    int,
    Pointer<Float>,
    int,
    double,
    double,
    double,
    double,
    double,
    double,
    double,
    int,
    int,
    int,
    int,
    Pointer<Uint8>,
    int,
    Pointer<Int32>,
    Pointer<Float>,
    Pointer<Float>,
    Pointer<Int32>,
  )
  trackCullTopmost = _lib.lookupFunction<
    Int32 Function(
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Uint16>,
      Int32,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Float>,
      Pointer<Uint8>,
      Int32,
      Pointer<Float>,
      Int32,
      Double,
      Double,
      Double,
      Double,
      Double,
      Double,
      Double,
      Int32,
      Int32,
      Int32,
      Int32,
      Pointer<Uint8>,
      Int32,
      Pointer<Int32>,
      Pointer<Float>,
      Pointer<Float>,
      Pointer<Int32>,
    ),
    int Function(
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Uint16>,
      int,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Float>,
      Pointer<Uint8>,
      int,
      Pointer<Float>,
      int,
      double,
      double,
      double,
      double,
      double,
      double,
      double,
      int,
      int,
      int,
      int,
      Pointer<Uint8>,
      int,
      Pointer<Int32>,
      Pointer<Float>,
      Pointer<Float>,
      Pointer<Int32>,
    )
  >('rtk_track_cull_topmost', isLeaf: true);

  // -------------------------------------------------------------------------
  // Phase 2: Native Serial Engine
  // -------------------------------------------------------------------------
  late final int Function(Pointer<Char>, int, Pointer<Size>) serialListPorts =
      _lib.lookupFunction<
        Int32 Function(Pointer<Char>, Size, Pointer<Size>),
        int Function(Pointer<Char>, int, Pointer<Size>)
      >('rtk_serial_list_ports', isLeaf: true);

  late final Pointer<RtkSerialPortHandle> Function(
    Pointer<Char>,
    int,
    int,
    int,
    Pointer<Char>,
    int,
  )
  serialOpen = _lib.lookupFunction<
    Pointer<RtkSerialPortHandle> Function(
      Pointer<Char>,
      Int32,
      Int32,
      Int32,
      Pointer<Char>,
      Size,
    ),
    Pointer<RtkSerialPortHandle> Function(
      Pointer<Char>,
      int,
      int,
      int,
      Pointer<Char>,
      int,
    )
  >('rtk_serial_open', isLeaf: true);

  late final Pointer<RtkSerialPortHandle> Function(int) serialCreateVirtual =
      _lib.lookupFunction<
        Pointer<RtkSerialPortHandle> Function(Int32),
        Pointer<RtkSerialPortHandle> Function(int)
      >('rtk_serial_create_virtual', isLeaf: true);

  late final Pointer<NativeFunction<Void Function(Pointer<Void>)>>
  serialDestroyPtr = _lib.lookup<NativeFunction<Void Function(Pointer<Void>)>>(
    'rtk_serial_destroy',
  );

  late final void Function(Pointer<RtkSerialPortHandle>) serialDestroy = _lib
      .lookupFunction<
        Void Function(Pointer<RtkSerialPortHandle>),
        void Function(Pointer<RtkSerialPortHandle>)
      >('rtk_serial_destroy', isLeaf: true);

  late final void Function(Pointer<RtkSerialPortHandle>) serialClose = _lib
      .lookupFunction<
        Void Function(Pointer<RtkSerialPortHandle>),
        void Function(Pointer<RtkSerialPortHandle>)
      >('rtk_serial_close', isLeaf: true);

  late final int Function(Pointer<RtkSerialPortHandle>) serialIsOpen = _lib
      .lookupFunction<
        Int32 Function(Pointer<RtkSerialPortHandle>),
        int Function(Pointer<RtkSerialPortHandle>)
      >('rtk_serial_is_open', isLeaf: true);

  late final int Function(Pointer<RtkSerialPortHandle>) serialBaudRate = _lib
      .lookupFunction<
        Int32 Function(Pointer<RtkSerialPortHandle>),
        int Function(Pointer<RtkSerialPortHandle>)
      >('rtk_serial_baud_rate', isLeaf: true);

  late final int Function(
    Pointer<RtkSerialPortHandle>,
    int,
    Pointer<Char>,
    int,
  )
  serialSetBaudRate = _lib.lookupFunction<
    Int32 Function(Pointer<RtkSerialPortHandle>, Int32, Pointer<Char>, Size),
    int Function(Pointer<RtkSerialPortHandle>, int, Pointer<Char>, int)
  >('rtk_serial_set_baud_rate', isLeaf: true);

  late final int Function(
    Pointer<RtkSerialPortHandle>,
    Pointer<Uint8>,
    int,
    Pointer<Int32>,
    Pointer<Char>,
    int,
  )
  serialWrite = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkSerialPortHandle>,
      Pointer<Uint8>,
      Size,
      Pointer<Int32>,
      Pointer<Char>,
      Size,
    ),
    int Function(
      Pointer<RtkSerialPortHandle>,
      Pointer<Uint8>,
      int,
      Pointer<Int32>,
      Pointer<Char>,
      int,
    )
  >('rtk_serial_write', isLeaf: true);

  late final int Function(
    Pointer<RtkSerialPortHandle>,
    Pointer<Uint8>,
    int,
    int,
    Pointer<Int32>,
    Pointer<Char>,
    int,
  )
  serialWriteBlocking = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkSerialPortHandle>,
      Pointer<Uint8>,
      Size,
      Int32,
      Pointer<Int32>,
      Pointer<Char>,
      Size,
    ),
    int Function(
      Pointer<RtkSerialPortHandle>,
      Pointer<Uint8>,
      int,
      int,
      Pointer<Int32>,
      Pointer<Char>,
      int,
    )
  >('rtk_serial_write_blocking', isLeaf: true);

  late final void Function(Pointer<RtkSerialPortHandle>) serialDrainTx = _lib
      .lookupFunction<
        Void Function(Pointer<RtkSerialPortHandle>),
        void Function(Pointer<RtkSerialPortHandle>)
      >('rtk_serial_drain_tx', isLeaf: true);

  late final void Function(Pointer<RtkSerialPortHandle>) serialFlushInput = _lib
      .lookupFunction<
        Void Function(Pointer<RtkSerialPortHandle>),
        void Function(Pointer<RtkSerialPortHandle>)
      >('rtk_serial_flush_input', isLeaf: true);

  late final void Function(
    Pointer<RtkSerialPortHandle>,
    Pointer<Int64>,
    Pointer<Int64>,
  )
  serialStats = _lib.lookupFunction<
    Void Function(
      Pointer<RtkSerialPortHandle>,
      Pointer<Int64>,
      Pointer<Int64>,
    ),
    void Function(
      Pointer<RtkSerialPortHandle>,
      Pointer<Int64>,
      Pointer<Int64>,
    )
  >('rtk_serial_stats', isLeaf: true);

  late final void Function(Pointer<RtkSerialPortHandle>) serialResetStats = _lib
      .lookupFunction<
        Void Function(Pointer<RtkSerialPortHandle>),
        void Function(Pointer<RtkSerialPortHandle>)
      >('rtk_serial_reset_stats', isLeaf: true);

  late final int Function(
    Pointer<RtkSerialPortHandle>,
    Pointer<Char>,
    Pointer<Char>,
    int,
  )
  serialStartSave = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkSerialPortHandle>,
      Pointer<Char>,
      Pointer<Char>,
      Size,
    ),
    int Function(
      Pointer<RtkSerialPortHandle>,
      Pointer<Char>,
      Pointer<Char>,
      int,
    )
  >('rtk_serial_start_save', isLeaf: true);

  late final void Function(Pointer<RtkSerialPortHandle>) serialStopSave = _lib
      .lookupFunction<
        Void Function(Pointer<RtkSerialPortHandle>),
        void Function(Pointer<RtkSerialPortHandle>)
      >('rtk_serial_stop_save', isLeaf: true);

  late final int Function(Pointer<RtkSerialPortHandle>) serialIsSaving = _lib
      .lookupFunction<
        Int32 Function(Pointer<RtkSerialPortHandle>),
        int Function(Pointer<RtkSerialPortHandle>)
      >('rtk_serial_is_saving', isLeaf: true);

  late final int Function(Pointer<RtkSerialPortHandle>) serialAcquireFwLock =
      _lib.lookupFunction<
        Int32 Function(Pointer<RtkSerialPortHandle>),
        int Function(Pointer<RtkSerialPortHandle>)
      >('rtk_serial_acquire_fw_lock', isLeaf: true);

  late final void Function(Pointer<RtkSerialPortHandle>) serialReleaseFwLock =
      _lib.lookupFunction<
        Void Function(Pointer<RtkSerialPortHandle>),
        void Function(Pointer<RtkSerialPortHandle>)
      >('rtk_serial_release_fw_lock', isLeaf: true);

  late final int Function(Pointer<RtkSerialPortHandle>) serialIsFwLocked = _lib
      .lookupFunction<
        Int32 Function(Pointer<RtkSerialPortHandle>),
        int Function(Pointer<RtkSerialPortHandle>)
      >('rtk_serial_is_fw_locked', isLeaf: true);

  late final void Function(Pointer<RtkSerialPortHandle>, int)
  serialSetConsumers = _lib.lookupFunction<
    Void Function(Pointer<RtkSerialPortHandle>, Uint32),
    void Function(Pointer<RtkSerialPortHandle>, int)
  >('rtk_serial_set_consumers', isLeaf: true);

  late final void Function(Pointer<RtkSerialPortHandle>, Pointer<Uint8>, int)
  serialInjectRx = _lib.lookupFunction<
    Void Function(Pointer<RtkSerialPortHandle>, Pointer<Uint8>, Size),
    void Function(Pointer<RtkSerialPortHandle>, Pointer<Uint8>, int)
  >('rtk_serial_inject_rx', isLeaf: true);

  late final int Function(
    Pointer<RtkSerialPortHandle>,
    Pointer<RtkSerialRxBatchStruct>,
  )
  serialPollRx = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkSerialPortHandle>,
      Pointer<RtkSerialRxBatchStruct>,
    ),
    int Function(
      Pointer<RtkSerialPortHandle>,
      Pointer<RtkSerialRxBatchStruct>,
    )
  >('rtk_serial_poll_rx', isLeaf: true);

  late final void Function(Pointer<RtkSerialPortHandle>)
  serialImuHistoryClear = _lib.lookupFunction<
    Void Function(Pointer<RtkSerialPortHandle>),
    void Function(Pointer<RtkSerialPortHandle>)
  >('rtk_serial_imu_history_clear', isLeaf: true);

  late final int Function(
    Pointer<RtkSerialPortHandle>,
    int,
    int,
    Pointer<Pointer<Int64>>,
    Pointer<Pointer<Double>>,
    Pointer<Pointer<Double>>,
    Pointer<Pointer<Double>>,
    Pointer<Int32>,
  )
  serialImuHistoryQuery = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkSerialPortHandle>,
      Int32,
      Int32,
      Pointer<Pointer<Int64>>,
      Pointer<Pointer<Double>>,
      Pointer<Pointer<Double>>,
      Pointer<Pointer<Double>>,
      Pointer<Int32>,
    ),
    int Function(
      Pointer<RtkSerialPortHandle>,
      int,
      int,
      Pointer<Pointer<Int64>>,
      Pointer<Pointer<Double>>,
      Pointer<Pointer<Double>>,
      Pointer<Pointer<Double>>,
      Pointer<Int32>,
    )
  >('rtk_serial_imu_history_query', isLeaf: true);

  late final double Function(Pointer<RtkSerialPortHandle>, int, int)
  serialImuHistoryRate = _lib.lookupFunction<
    Double Function(Pointer<RtkSerialPortHandle>, Int32, Int64),
    double Function(Pointer<RtkSerialPortHandle>, int, int)
  >('rtk_serial_imu_history_rate', isLeaf: true);

  late final void Function(
    Pointer<RtkSerialPortHandle>,
    Pointer<RtkImuHistoryMetaStruct>,
  )
  serialImuHistoryMeta = _lib.lookupFunction<
    Void Function(
      Pointer<RtkSerialPortHandle>,
      Pointer<RtkImuHistoryMetaStruct>,
    ),
    void Function(
      Pointer<RtkSerialPortHandle>,
      Pointer<RtkImuHistoryMetaStruct>,
    )
  >('rtk_serial_imu_history_meta', isLeaf: true);

  // -------------------------------------------------------------------------
  // Phase 2: Native NTRIP Client
  // -------------------------------------------------------------------------
  late final int Function(Pointer<RtkImuFrameStruct>, Pointer<Char>, int)
  imuFormatGga = _lib.lookupFunction<
    Int32 Function(Pointer<RtkImuFrameStruct>, Pointer<Char>, Size),
    int Function(Pointer<RtkImuFrameStruct>, Pointer<Char>, int)
  >('rtk_imu_format_gga', isLeaf: true);

  late final Pointer<RtkNtripMpJobHandle> Function(Pointer<Char>, int, int)
  ntripMpJobStart = _lib.lookupFunction<
    Pointer<RtkNtripMpJobHandle> Function(Pointer<Char>, Int32, Int32),
    Pointer<RtkNtripMpJobHandle> Function(Pointer<Char>, int, int)
  >('rtk_ntrip_mp_job_start', isLeaf: true);

  late final int Function(
    Pointer<RtkNtripMpJobHandle>,
    Pointer<Pointer<Char>>,
    Pointer<Pointer<Int32>>,
    Pointer<Pointer<Int32>>,
    Pointer<Int32>,
    Pointer<Pointer<Char>>,
    Pointer<Pointer<Int32>>,
    Pointer<Pointer<Int32>>,
    Pointer<Int32>,
  )
  ntripMpJobPoll = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkNtripMpJobHandle>,
      Pointer<Pointer<Char>>,
      Pointer<Pointer<Int32>>,
      Pointer<Pointer<Int32>>,
      Pointer<Int32>,
      Pointer<Pointer<Char>>,
      Pointer<Pointer<Int32>>,
      Pointer<Pointer<Int32>>,
      Pointer<Int32>,
    ),
    int Function(
      Pointer<RtkNtripMpJobHandle>,
      Pointer<Pointer<Char>>,
      Pointer<Pointer<Int32>>,
      Pointer<Pointer<Int32>>,
      Pointer<Int32>,
      Pointer<Pointer<Char>>,
      Pointer<Pointer<Int32>>,
      Pointer<Pointer<Int32>>,
      Pointer<Int32>,
    )
  >('rtk_ntrip_mp_job_poll', isLeaf: true);

  late final void Function(Pointer<RtkNtripMpJobHandle>) ntripMpJobDestroy =
      _lib.lookupFunction<
        Void Function(Pointer<RtkNtripMpJobHandle>),
        void Function(Pointer<RtkNtripMpJobHandle>)
      >('rtk_ntrip_mp_job_destroy', isLeaf: true);

  late final Pointer<RtkNtripClientHandle> Function() ntripCreate = _lib
      .lookupFunction<
        Pointer<RtkNtripClientHandle> Function(),
        Pointer<RtkNtripClientHandle> Function()
      >('rtk_ntrip_create', isLeaf: true);

  late final Pointer<NativeFunction<Void Function(Pointer<Void>)>>
  ntripDestroyPtr = _lib.lookup<NativeFunction<Void Function(Pointer<Void>)>>(
    'rtk_ntrip_destroy',
  );

  late final int Function(
    Pointer<RtkNtripClientHandle>,
    Pointer<Char>,
    int,
    Pointer<Char>,
    Pointer<Char>,
    Pointer<Char>,
    int,
  )
  ntripConnect = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkNtripClientHandle>,
      Pointer<Char>,
      Int32,
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      Int32,
    ),
    int Function(
      Pointer<RtkNtripClientHandle>,
      Pointer<Char>,
      int,
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      int,
    )
  >('rtk_ntrip_connect', isLeaf: true);

  late final void Function(Pointer<RtkNtripClientHandle>) ntripDisconnect = _lib
      .lookupFunction<
        Void Function(Pointer<RtkNtripClientHandle>),
        void Function(Pointer<RtkNtripClientHandle>)
      >('rtk_ntrip_disconnect', isLeaf: true);

  late final int Function(Pointer<RtkNtripClientHandle>) ntripIsConnected = _lib
      .lookupFunction<
        Int32 Function(Pointer<RtkNtripClientHandle>),
        int Function(Pointer<RtkNtripClientHandle>)
      >('rtk_ntrip_is_connected', isLeaf: true);

  late final int Function(Pointer<RtkNtripClientHandle>, Pointer<Char>, int)
  ntripSendGga = _lib.lookupFunction<
    Int32 Function(Pointer<RtkNtripClientHandle>, Pointer<Char>, Size),
    int Function(Pointer<RtkNtripClientHandle>, Pointer<Char>, int)
  >('rtk_ntrip_send_gga', isLeaf: true);

  late final void Function(Pointer<RtkNtripClientHandle>) ntripClearRoutes =
      _lib.lookupFunction<
        Void Function(Pointer<RtkNtripClientHandle>),
        void Function(Pointer<RtkNtripClientHandle>)
      >('rtk_ntrip_clear_routes', isLeaf: true);

  late final void Function(
    Pointer<RtkNtripClientHandle>,
    Pointer<RtkSerialPortHandle>,
  )
  ntripAddOutputSerial = _lib.lookupFunction<
    Void Function(Pointer<RtkNtripClientHandle>, Pointer<RtkSerialPortHandle>),
    void Function(Pointer<RtkNtripClientHandle>, Pointer<RtkSerialPortHandle>)
  >('rtk_ntrip_add_output_serial', isLeaf: true);

  late final int Function(
    Pointer<RtkNtripClientHandle>,
    Pointer<Char>,
    Pointer<Char>,
    int,
  )
  ntripSetOutputFile = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkNtripClientHandle>,
      Pointer<Char>,
      Pointer<Char>,
      Size,
    ),
    int Function(
      Pointer<RtkNtripClientHandle>,
      Pointer<Char>,
      Pointer<Char>,
      int,
    )
  >('rtk_ntrip_set_output_file', isLeaf: true);

  late final void Function(
    Pointer<RtkNtripClientHandle>,
    Pointer<RtkSerialPortHandle>,
  )
  ntripAttachGgaSerial = _lib.lookupFunction<
    Void Function(Pointer<RtkNtripClientHandle>, Pointer<RtkSerialPortHandle>),
    void Function(Pointer<RtkNtripClientHandle>, Pointer<RtkSerialPortHandle>)
  >('rtk_ntrip_attach_gga_serial', isLeaf: true);

  late final void Function(
    Pointer<RtkNtripClientHandle>,
    Pointer<RtkSerialPortHandle>,
  )
  ntripAttachGgaImuSerial = _lib.lookupFunction<
    Void Function(Pointer<RtkNtripClientHandle>, Pointer<RtkSerialPortHandle>),
    void Function(Pointer<RtkNtripClientHandle>, Pointer<RtkSerialPortHandle>)
  >('rtk_ntrip_attach_gga_imu_serial', isLeaf: true);

  late final void Function(Pointer<RtkNtripClientHandle>, int)
  ntripSetEmitRtcmToDart = _lib.lookupFunction<
    Void Function(Pointer<RtkNtripClientHandle>, Int32),
    void Function(Pointer<RtkNtripClientHandle>, int)
  >('rtk_ntrip_set_emit_rtcm_to_dart', isLeaf: true);

  late final int Function(
    Pointer<RtkNtripClientHandle>,
    Pointer<RtkNtripPollResultStruct>,
  )
  ntripPoll = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkNtripClientHandle>,
      Pointer<RtkNtripPollResultStruct>,
    ),
    int Function(
      Pointer<RtkNtripClientHandle>,
      Pointer<RtkNtripPollResultStruct>,
    )
  >('rtk_ntrip_poll', isLeaf: true);

  // -------------------------------------------------------------------------
  // Phase 2: XMODEM-1K & Firmware Updater
  // -------------------------------------------------------------------------
  late final int Function(
    int,
    Pointer<Uint8>,
    int,
    int,
    int,
    int,
    Pointer<Uint8>,
    int,
    Pointer<Size>,
  )
  xmodemBuild1kPacket = _lib.lookupFunction<
    Int32 Function(
      Int32,
      Pointer<Uint8>,
      Size,
      Size,
      Size,
      Int32,
      Pointer<Uint8>,
      Size,
      Pointer<Size>,
    ),
    int Function(
      int,
      Pointer<Uint8>,
      int,
      int,
      int,
      int,
      Pointer<Uint8>,
      int,
      Pointer<Size>,
    )
  >('rtk_xmodem_build_1k_packet', isLeaf: true);

  late final int Function(
    Pointer<Uint8>,
    int,
    int,
    Pointer<Char>,
    int,
    Pointer<Size>,
  )
  formatSerialMonitorBytes = _lib.lookupFunction<
    Int32 Function(
      Pointer<Uint8>,
      Size,
      Int32,
      Pointer<Char>,
      Size,
      Pointer<Size>,
    ),
    int Function(Pointer<Uint8>, int, int, Pointer<Char>, int, Pointer<Size>)
  >('rtk_format_serial_monitor_bytes', isLeaf: true);

  late final Pointer<RtkFwStateMachineHandle> Function(
    Pointer<RtkFwConfigStruct>,
    Pointer<RtkFwTimingsStruct>,
  )
  fwSmCreate = _lib.lookupFunction<
    Pointer<RtkFwStateMachineHandle> Function(
      Pointer<RtkFwConfigStruct>,
      Pointer<RtkFwTimingsStruct>,
    ),
    Pointer<RtkFwStateMachineHandle> Function(
      Pointer<RtkFwConfigStruct>,
      Pointer<RtkFwTimingsStruct>,
    )
  >('rtk_fw_sm_create', isLeaf: true);

  late final void Function(
    Pointer<RtkFwStateMachineHandle>,
    Pointer<Uint8>,
    int,
    int,
  )
  fwSmFeedRx = _lib.lookupFunction<
    Void Function(
      Pointer<RtkFwStateMachineHandle>,
      Pointer<Uint8>,
      Size,
      Int64,
    ),
    void Function(Pointer<RtkFwStateMachineHandle>, Pointer<Uint8>, int, int)
  >('rtk_fw_sm_feed_rx', isLeaf: true);

  late final void Function(
    Pointer<RtkFwStateMachineHandle>,
    Pointer<Char>,
    int,
  )
  fwSmSetError = _lib.lookupFunction<
    Void Function(Pointer<RtkFwStateMachineHandle>, Pointer<Char>, Size),
    void Function(Pointer<RtkFwStateMachineHandle>, Pointer<Char>, int)
  >('rtk_fw_sm_set_error', isLeaf: true);

  late final void Function(Pointer<RtkFwStateMachineHandle>) fwSmCancel = _lib
      .lookupFunction<
        Void Function(Pointer<RtkFwStateMachineHandle>),
        void Function(Pointer<RtkFwStateMachineHandle>)
      >('rtk_fw_sm_cancel', isLeaf: true);

  late final int Function(Pointer<RtkFwStateMachineHandle>, int) fwSmStep = _lib
      .lookupFunction<
        Int32 Function(Pointer<RtkFwStateMachineHandle>, Int64),
        int Function(Pointer<RtkFwStateMachineHandle>, int)
      >('rtk_fw_sm_step', isLeaf: true);

  late final int Function(
    Pointer<RtkFwStateMachineHandle>,
    Pointer<RtkFwPollResultStruct>,
  )
  fwSmPoll = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkFwStateMachineHandle>,
      Pointer<RtkFwPollResultStruct>,
    ),
    int Function(
      Pointer<RtkFwStateMachineHandle>,
      Pointer<RtkFwPollResultStruct>,
    )
  >('rtk_fw_sm_poll', isLeaf: true);

  late final void Function(Pointer<RtkFwStateMachineHandle>) fwSmDestroy = _lib
      .lookupFunction<
        Void Function(Pointer<RtkFwStateMachineHandle>),
        void Function(Pointer<RtkFwStateMachineHandle>)
      >('rtk_fw_sm_destroy', isLeaf: true);

  late final Pointer<RtkFwJobHandle> Function(
    Pointer<RtkSerialPortHandle>,
    Pointer<RtkFwConfigStruct>,
    Pointer<RtkFwTimingsStruct>,
    Pointer<Char>,
    int,
  )
  fwJobStartSerial = _lib.lookupFunction<
    Pointer<RtkFwJobHandle> Function(
      Pointer<RtkSerialPortHandle>,
      Pointer<RtkFwConfigStruct>,
      Pointer<RtkFwTimingsStruct>,
      Pointer<Char>,
      Size,
    ),
    Pointer<RtkFwJobHandle> Function(
      Pointer<RtkSerialPortHandle>,
      Pointer<RtkFwConfigStruct>,
      Pointer<RtkFwTimingsStruct>,
      Pointer<Char>,
      int,
    )
  >('rtk_fw_job_start_serial', isLeaf: true);

  late final int Function(
    Pointer<RtkFwJobHandle>,
    Pointer<RtkFwPollResultStruct>,
  )
  fwJobPoll = _lib.lookupFunction<
    Int32 Function(Pointer<RtkFwJobHandle>, Pointer<RtkFwPollResultStruct>),
    int Function(Pointer<RtkFwJobHandle>, Pointer<RtkFwPollResultStruct>)
  >('rtk_fw_job_poll', isLeaf: true);

  late final void Function(Pointer<RtkFwJobHandle>) fwJobCancel = _lib
      .lookupFunction<
        Void Function(Pointer<RtkFwJobHandle>),
        void Function(Pointer<RtkFwJobHandle>)
      >('rtk_fw_job_cancel', isLeaf: true);

  late final void Function(Pointer<RtkFwJobHandle>) fwJobDestroy = _lib
      .lookupFunction<
        Void Function(Pointer<RtkFwJobHandle>),
        void Function(Pointer<RtkFwJobHandle>)
      >('rtk_fw_job_destroy', isLeaf: true);

  // -------------------------------------------------------------------------
  // Phase 2: MQTT Fix Parser & Native MQTT Client
  // -------------------------------------------------------------------------
  late final int Function(
    Pointer<Char>,
    int,
    Pointer<RtkMqttParsedFixStruct>,
  )
  mqttParseFix = _lib.lookupFunction<
    Int32 Function(Pointer<Char>, Size, Pointer<RtkMqttParsedFixStruct>),
    int Function(Pointer<Char>, int, Pointer<RtkMqttParsedFixStruct>)
  >('rtk_mqtt_parse_fix', isLeaf: true);

  late final Pointer<RtkMqttClientHandle> Function() mqttClientCreate = _lib
      .lookupFunction<
        Pointer<RtkMqttClientHandle> Function(),
        Pointer<RtkMqttClientHandle> Function()
      >('rtk_mqtt_client_create', isLeaf: true);

  late final Pointer<NativeFunction<Void Function(Pointer<Void>)>>
  mqttClientDestroyPtr = _lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rtk_mqtt_client_destroy',
      );

  late final void Function(Pointer<RtkMqttClientHandle>) mqttClientDestroy =
      _lib.lookupFunction<
        Void Function(Pointer<RtkMqttClientHandle>),
        void Function(Pointer<RtkMqttClientHandle>)
      >('rtk_mqtt_client_destroy', isLeaf: true);

  late final int Function(
    Pointer<RtkMqttClientHandle>,
    Pointer<Char>,
    int,
    Pointer<Char>,
    Pointer<Char>,
    Pointer<Char>,
    Pointer<Char>,
    int,
    int,
    int,
    int,
    int,
  )
  mqttClientConnect = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkMqttClientHandle>,
      Pointer<Char>,
      Int32,
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      Int32,
      Int32,
      Int32,
      Int32,
      Int32,
    ),
    int Function(
      Pointer<RtkMqttClientHandle>,
      Pointer<Char>,
      int,
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      int,
      int,
      int,
      int,
      int,
    )
  >('rtk_mqtt_client_connect', isLeaf: true);

  late final void Function(Pointer<RtkMqttClientHandle>) mqttClientDisconnect =
      _lib.lookupFunction<
        Void Function(Pointer<RtkMqttClientHandle>),
        void Function(Pointer<RtkMqttClientHandle>)
      >('rtk_mqtt_client_disconnect', isLeaf: true);

  late final int Function(
    Pointer<RtkMqttClientHandle>,
    Pointer<RtkMqttEventBatchStruct>,
  )
  mqttClientPoll = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkMqttClientHandle>,
      Pointer<RtkMqttEventBatchStruct>,
    ),
    int Function(
      Pointer<RtkMqttClientHandle>,
      Pointer<RtkMqttEventBatchStruct>,
    )
  >('rtk_mqtt_client_poll', isLeaf: true);

  // -------------------------------------------------------------------------
  // Phase 2/3: Log Archives & BLE / STM32 Helpers
  // -------------------------------------------------------------------------
  late final int Function(
    Pointer<Char>,
    Pointer<Char>,
    Pointer<Char>,
    Pointer<Char>,
    Pointer<Char>,
    int,
    Pointer<Size>,
  )
  mqttFormatRecordJsonl = _lib.lookupFunction<
    Int32 Function(
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      Size,
      Pointer<Size>,
    ),
    int Function(
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      int,
      Pointer<Size>,
    )
  >('rtk_mqtt_format_record_jsonl', isLeaf: true);

  late final int Function(
    Pointer<Char>,
    Pointer<Char>,
    Pointer<Char>,
    int,
    Pointer<Char>,
    int,
  )
  mqttArchiveAppendBatch = _lib.lookupFunction<
    Int32 Function(
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      Size,
      Pointer<Char>,
      Size,
    ),
    int Function(
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      int,
      Pointer<Char>,
      int,
    )
  >('rtk_mqtt_archive_append_batch', isLeaf: true);

  late final Pointer<RtkGgaLogWriterHandle> Function() ggaLogCreate = _lib
      .lookupFunction<
        Pointer<RtkGgaLogWriterHandle> Function(),
        Pointer<RtkGgaLogWriterHandle> Function()
      >('rtk_gga_log_create', isLeaf: true);

  late final Pointer<NativeFunction<Void Function(Pointer<Void>)>>
  ggaLogDestroyPtr = _lib.lookup<NativeFunction<Void Function(Pointer<Void>)>>(
    'rtk_gga_log_destroy',
  );

  late final int Function(Pointer<Char>) ggaLogValidateFilename = _lib
      .lookupFunction<
        Int32 Function(Pointer<Char>),
        int Function(Pointer<Char>)
      >('rtk_gga_log_validate_filename', isLeaf: true);

  late final int Function(
    Pointer<RtkGgaLogWriterHandle>,
    Pointer<Char>,
    Pointer<Char>,
    Pointer<Char>,
    int,
    Pointer<Char>,
    int,
  )
  ggaLogWrite = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkGgaLogWriterHandle>,
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      Size,
      Pointer<Char>,
      Size,
    ),
    int Function(
      Pointer<RtkGgaLogWriterHandle>,
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      int,
      Pointer<Char>,
      int,
    )
  >('rtk_gga_log_write', isLeaf: true);

  late final int Function(Pointer<RtkGgaLogWriterHandle>, Pointer<Char>, int)
  ggaLogFlush = _lib.lookupFunction<
    Int32 Function(Pointer<RtkGgaLogWriterHandle>, Pointer<Char>, Size),
    int Function(Pointer<RtkGgaLogWriterHandle>, Pointer<Char>, int)
  >('rtk_gga_log_flush', isLeaf: true);

  late final void Function(Pointer<RtkGgaLogWriterHandle>) ggaLogCloseActive =
      _lib.lookupFunction<
        Void Function(Pointer<RtkGgaLogWriterHandle>),
        void Function(Pointer<RtkGgaLogWriterHandle>)
      >('rtk_gga_log_close_active', isLeaf: true);

  late final int Function(
    Pointer<RtkGgaLogWriterHandle>,
    Pointer<Char>,
    Pointer<Char>,
    Pointer<Char>,
    int,
  )
  ggaLogDelete = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkGgaLogWriterHandle>,
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      Size,
    ),
    int Function(
      Pointer<RtkGgaLogWriterHandle>,
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      int,
    )
  >('rtk_gga_log_delete', isLeaf: true);

  late final int Function(
    Pointer<Uint8>,
    int,
    Pointer<Char>,
    int,
    Pointer<Int32>,
    Pointer<Int32>,
    int,
    Pointer<Int32>,
  )
  bleDecodeGnssNotification = _lib.lookupFunction<
    Int32 Function(
      Pointer<Uint8>,
      Size,
      Pointer<Char>,
      Size,
      Pointer<Int32>,
      Pointer<Int32>,
      Int32,
      Pointer<Int32>,
    ),
    int Function(
      Pointer<Uint8>,
      int,
      Pointer<Char>,
      int,
      Pointer<Int32>,
      Pointer<Int32>,
      int,
      Pointer<Int32>,
    )
  >('rtk_ble_decode_gnss_notification', isLeaf: true);

  late final int Function(
    Pointer<Char>,
    int,
    Pointer<RtkStm32DeviceConfigStruct>,
  )
  stm32ParseConfigJson = _lib.lookupFunction<
    Int32 Function(Pointer<Char>, Size, Pointer<RtkStm32DeviceConfigStruct>),
    int Function(Pointer<Char>, int, Pointer<RtkStm32DeviceConfigStruct>)
  >('rtk_stm32_parse_config_json', isLeaf: true);

  late final int Function(
    Pointer<Char>,
    int,
    Pointer<Char>,
    int,
    Pointer<Size>,
  )
  stm32PreprocessCommand = _lib.lookupFunction<
    Int32 Function(Pointer<Char>, Size, Pointer<Char>, Size, Pointer<Size>),
    int Function(Pointer<Char>, int, Pointer<Char>, int, Pointer<Size>)
  >('rtk_stm32_preprocess_command', isLeaf: true);

  late final int Function(
    Pointer<Uint8>,
    int,
    Pointer<Char>,
    int,
    Pointer<Size>,
  )
  formatHexBytes = _lib.lookupFunction<
    Int32 Function(Pointer<Uint8>, Size, Pointer<Char>, Size, Pointer<Size>),
    int Function(Pointer<Uint8>, int, Pointer<Char>, int, Pointer<Size>)
  >('rtk_format_hex_bytes', isLeaf: true);

  // -------------------------------------------------------------------------
  // Phase 3: STM32 Protocol
  // -------------------------------------------------------------------------

  late final int Function(
    Pointer<Char>,
    int,
    Pointer<Char>,
    int,
    Pointer<Size>,
  )
  stm32DescribeError = _lib.lookupFunction<
    Int32 Function(Pointer<Char>, Size, Pointer<Char>, Size, Pointer<Size>),
    int Function(Pointer<Char>, int, Pointer<Char>, int, Pointer<Size>)
  >('rtk_stm32_describe_error', isLeaf: true);

  late final int Function(
    Pointer<Char>,
    int,
    int,
    Pointer<RtkStm32EncodedCmdStruct>,
    Pointer<Char>,
    int,
  )
  stm32EncodeConfigCommand = _lib.lookupFunction<
    Int32 Function(
      Pointer<Char>,
      Size,
      Uint8,
      Pointer<RtkStm32EncodedCmdStruct>,
      Pointer<Char>,
      Size,
    ),
    int Function(
      Pointer<Char>,
      int,
      int,
      Pointer<RtkStm32EncodedCmdStruct>,
      Pointer<Char>,
      int,
    )
  >('rtk_stm32_encode_config_command', isLeaf: true);

  late final Pointer<RtkStm32RespParserHandle> Function()
  stm32RespParserCreate = _lib.lookupFunction<
    Pointer<RtkStm32RespParserHandle> Function(),
    Pointer<RtkStm32RespParserHandle> Function()
  >('rtk_stm32_resp_parser_create', isLeaf: true);

  late final Pointer<NativeFunction<Void Function(Pointer<Void>)>>
  stm32RespParserDestroyPtr = _lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rtk_stm32_resp_parser_destroy',
      );

  late final void Function(Pointer<RtkStm32RespParserHandle>)
  stm32RespParserReset = _lib.lookupFunction<
    Void Function(Pointer<RtkStm32RespParserHandle>),
    void Function(Pointer<RtkStm32RespParserHandle>)
  >('rtk_stm32_resp_parser_reset', isLeaf: true);

  late final int Function(
    Pointer<RtkStm32RespParserHandle>,
    Pointer<Uint8>,
    int,
    Pointer<RtkStm32RespBatchStruct>,
  )
  stm32RespParserFeed = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkStm32RespParserHandle>,
      Pointer<Uint8>,
      Size,
      Pointer<RtkStm32RespBatchStruct>,
    ),
    int Function(
      Pointer<RtkStm32RespParserHandle>,
      Pointer<Uint8>,
      int,
      Pointer<RtkStm32RespBatchStruct>,
    )
  >('rtk_stm32_resp_parser_feed', isLeaf: true);

  // -------------------------------------------------------------------------
  // Phase 3: Standalone XMODEM-1K State Machine
  // -------------------------------------------------------------------------

  late final Pointer<RtkXmodemSmHandle> Function(
    Pointer<Uint8>,
    int,
    int,
    int,
    int,
  )
  xmodemSmCreate = _lib.lookupFunction<
    Pointer<RtkXmodemSmHandle> Function(
      Pointer<Uint8>,
      Size,
      Int32,
      Int32,
      Int32,
    ),
    Pointer<RtkXmodemSmHandle> Function(Pointer<Uint8>, int, int, int, int)
  >('rtk_xmodem_sm_create', isLeaf: true);

  late final void Function(
    Pointer<RtkXmodemSmHandle>,
    Pointer<Uint8>,
    int,
    int,
  )
  xmodemSmFeedRx = _lib.lookupFunction<
    Void Function(Pointer<RtkXmodemSmHandle>, Pointer<Uint8>, Size, Int64),
    void Function(Pointer<RtkXmodemSmHandle>, Pointer<Uint8>, int, int)
  >('rtk_xmodem_sm_feed_rx', isLeaf: true);

  late final void Function(Pointer<RtkXmodemSmHandle>, int) xmodemSmCancel =
      _lib.lookupFunction<
        Void Function(Pointer<RtkXmodemSmHandle>, Int64),
        void Function(Pointer<RtkXmodemSmHandle>, int)
      >('rtk_xmodem_sm_cancel', isLeaf: true);

  late final int Function(Pointer<RtkXmodemSmHandle>, int) xmodemSmStep = _lib
      .lookupFunction<
        Int32 Function(Pointer<RtkXmodemSmHandle>, Int64),
        int Function(Pointer<RtkXmodemSmHandle>, int)
      >('rtk_xmodem_sm_step', isLeaf: true);

  late final int Function(
    Pointer<RtkXmodemSmHandle>,
    Pointer<RtkXmodemPollResultStruct>,
  )
  xmodemSmPoll = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkXmodemSmHandle>,
      Pointer<RtkXmodemPollResultStruct>,
    ),
    int Function(
      Pointer<RtkXmodemSmHandle>,
      Pointer<RtkXmodemPollResultStruct>,
    )
  >('rtk_xmodem_sm_poll', isLeaf: true);

  late final void Function(Pointer<RtkXmodemSmHandle>) xmodemSmDestroy = _lib
      .lookupFunction<
        Void Function(Pointer<RtkXmodemSmHandle>),
        void Function(Pointer<RtkXmodemSmHandle>)
      >('rtk_xmodem_sm_destroy', isLeaf: true);

  // -------------------------------------------------------------------------
  // Phase 3: MQTT Store
  // -------------------------------------------------------------------------

  late final Pointer<RtkMqttStoreHandle> Function(int, int, int)
  mqttStoreCreate = _lib.lookupFunction<
    Pointer<RtkMqttStoreHandle> Function(Int32, Int32, Int32),
    Pointer<RtkMqttStoreHandle> Function(int, int, int)
  >('rtk_mqtt_store_create', isLeaf: true);

  late final Pointer<NativeFunction<Void Function(Pointer<Void>)>>
  mqttStoreDestroyPtr = _lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rtk_mqtt_store_destroy',
      );

  late final void Function(Pointer<RtkMqttStoreHandle>) mqttStoreDestroy = _lib
      .lookupFunction<
        Void Function(Pointer<RtkMqttStoreHandle>),
        void Function(Pointer<RtkMqttStoreHandle>)
      >('rtk_mqtt_store_destroy', isLeaf: true);

  late final void Function(Pointer<RtkMqttStoreHandle>) mqttStoreClear = _lib
      .lookupFunction<
        Void Function(Pointer<RtkMqttStoreHandle>),
        void Function(Pointer<RtkMqttStoreHandle>)
      >('rtk_mqtt_store_clear', isLeaf: true);

  late final int Function(
    Pointer<RtkMqttStoreHandle>,
    Pointer<Char>,
    int,
    int,
    int,
    Pointer<RtkMqttIngestSummaryStruct>,
  )
  mqttStoreIngest = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkMqttStoreHandle>,
      Pointer<Char>,
      Size,
      Int64,
      Int32,
      Pointer<RtkMqttIngestSummaryStruct>,
    ),
    int Function(
      Pointer<RtkMqttStoreHandle>,
      Pointer<Char>,
      int,
      int,
      int,
      Pointer<RtkMqttIngestSummaryStruct>,
    )
  >('rtk_mqtt_store_ingest', isLeaf: true);

  late final int Function(
    Pointer<RtkMqttStoreHandle>,
    int,
    Pointer<Int32>,
    Pointer<Uint64>,
  )
  mqttStoreDeviceMeta = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkMqttStoreHandle>,
      Int32,
      Pointer<Int32>,
      Pointer<Uint64>,
    ),
    int Function(
      Pointer<RtkMqttStoreHandle>,
      int,
      Pointer<Int32>,
      Pointer<Uint64>,
    )
  >('rtk_mqtt_store_device_meta', isLeaf: true);

  late final int Function(
    Pointer<RtkMqttStoreHandle>,
    int,
    Pointer<RtkMqttStoredFixStruct>,
  )
  mqttStoreDeviceLatest = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkMqttStoreHandle>,
      Int32,
      Pointer<RtkMqttStoredFixStruct>,
    ),
    int Function(
      Pointer<RtkMqttStoreHandle>,
      int,
      Pointer<RtkMqttStoredFixStruct>,
    )
  >('rtk_mqtt_store_device_latest', isLeaf: true);

  late final int Function(
    Pointer<RtkMqttStoreHandle>,
    int,
    Pointer<Pointer<RtkMqttStoredFixStruct>>,
    Pointer<Int32>,
  )
  mqttStoreDevicePoints = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkMqttStoreHandle>,
      Int32,
      Pointer<Pointer<RtkMqttStoredFixStruct>>,
      Pointer<Int32>,
    ),
    int Function(
      Pointer<RtkMqttStoreHandle>,
      int,
      Pointer<Pointer<RtkMqttStoredFixStruct>>,
      Pointer<Int32>,
    )
  >('rtk_mqtt_store_device_points', isLeaf: true);

  // -------------------------------------------------------------------------
  // Phase 3: Charts & Map Geometry
  // -------------------------------------------------------------------------

  late final Pointer<RtkAccuracyChartSeriesHandle> Function(
    int,
    Pointer<Int64>,
    Pointer<Double>,
    Pointer<Double>,
    Pointer<Double>,
    Pointer<Double>,
  )
  accuracyChartSeriesCreate = _lib.lookupFunction<
    Pointer<RtkAccuracyChartSeriesHandle> Function(
      Int32,
      Pointer<Int64>,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Double>,
    ),
    Pointer<RtkAccuracyChartSeriesHandle> Function(
      int,
      Pointer<Int64>,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Double>,
    )
  >('rtk_accuracy_chart_series_create', isLeaf: true);

  late final void Function(Pointer<RtkAccuracyChartSeriesHandle>)
  accuracyChartSeriesDestroy = _lib.lookupFunction<
    Void Function(Pointer<RtkAccuracyChartSeriesHandle>),
    void Function(Pointer<RtkAccuracyChartSeriesHandle>)
  >('rtk_accuracy_chart_series_destroy', isLeaf: true);

  late final int Function(
    Pointer<RtkAccuracyChartSeriesHandle>,
    Pointer<Int32>,
    Pointer<Double>,
    Pointer<Double>,
  )
  accuracyChartSeriesBounds = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkAccuracyChartSeriesHandle>,
      Pointer<Int32>,
      Pointer<Double>,
      Pointer<Double>,
    ),
    int Function(
      Pointer<RtkAccuracyChartSeriesHandle>,
      Pointer<Int32>,
      Pointer<Double>,
      Pointer<Double>,
    )
  >('rtk_accuracy_chart_series_bounds', isLeaf: true);

  late final int Function(
    Pointer<RtkAccuracyChartSeriesHandle>,
    double,
    double,
    double,
    double,
    double,
    double,
    Pointer<RtkChartPolylineResultStruct>,
  )
  accuracyChartSeriesDecimate = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkAccuracyChartSeriesHandle>,
      Double,
      Double,
      Double,
      Double,
      Double,
      Double,
      Pointer<RtkChartPolylineResultStruct>,
    ),
    int Function(
      Pointer<RtkAccuracyChartSeriesHandle>,
      double,
      double,
      double,
      double,
      double,
      double,
      Pointer<RtkChartPolylineResultStruct>,
    )
  >('rtk_accuracy_chart_series_decimate', isLeaf: true);

  late final int Function(
    Pointer<RtkAccuracyChartSeriesHandle>,
    double,
    double,
    double,
  )
  accuracyChartSeriesNearest = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkAccuracyChartSeriesHandle>,
      Double,
      Double,
      Double,
    ),
    int Function(Pointer<RtkAccuracyChartSeriesHandle>, double, double, double)
  >('rtk_accuracy_chart_series_nearest', isLeaf: true);

  late final Pointer<RtkImuFileTraceSourceHandle> Function(
    int,
    Pointer<Double>,
    Pointer<Double>,
    Pointer<Double>,
    Pointer<Double>,
    Pointer<Uint8>,
  )
  imuFileTraceSourceCreate = _lib.lookupFunction<
    Pointer<RtkImuFileTraceSourceHandle> Function(
      Int32,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Uint8>,
    ),
    Pointer<RtkImuFileTraceSourceHandle> Function(
      int,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Uint8>,
    )
  >('rtk_imu_file_trace_source_create', isLeaf: true);

  late final Pointer<NativeFunction<Void Function(Pointer<Void>)>>
  imuFileTraceSourceDestroyPtr = _lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rtk_imu_file_trace_source_destroy',
      );

  late final int Function(
    Pointer<RtkImuFileTraceSourceHandle>,
    int,
    double,
    double,
    double,
    int,
    Pointer<RtkImuFileTraceResultStruct>,
  )
  imuFileTraceDecimate = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkImuFileTraceSourceHandle>,
      Int32,
      Double,
      Double,
      Double,
      Int32,
      Pointer<RtkImuFileTraceResultStruct>,
    ),
    int Function(
      Pointer<RtkImuFileTraceSourceHandle>,
      int,
      double,
      double,
      double,
      int,
      Pointer<RtkImuFileTraceResultStruct>,
    )
  >('rtk_imu_file_trace_decimate', isLeaf: true);

  late final int Function(
    Pointer<RtkImuHistoryHandle>,
    int,
    int,
    double,
    double,
    double,
    double,
    Pointer<RtkLiveImuChartResultStruct>,
  )
  imuHistoryDecimateChart = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkImuHistoryHandle>,
      Int32,
      Int32,
      Double,
      Double,
      Double,
      Double,
      Pointer<RtkLiveImuChartResultStruct>,
    ),
    int Function(
      Pointer<RtkImuHistoryHandle>,
      int,
      int,
      double,
      double,
      double,
      double,
      Pointer<RtkLiveImuChartResultStruct>,
    )
  >('rtk_imu_history_decimate_chart', isLeaf: true);

  late final int Function(
    Pointer<RtkSerialPortHandle>,
    int,
    int,
    double,
    double,
    double,
    double,
    Pointer<RtkLiveImuChartResultStruct>,
  )
  serialImuHistoryDecimateChart = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkSerialPortHandle>,
      Int32,
      Int32,
      Double,
      Double,
      Double,
      Double,
      Pointer<RtkLiveImuChartResultStruct>,
    ),
    int Function(
      Pointer<RtkSerialPortHandle>,
      int,
      int,
      double,
      double,
      double,
      double,
      Pointer<RtkLiveImuChartResultStruct>,
    )
  >('rtk_serial_imu_history_decimate_chart', isLeaf: true);

  late final int Function(
    Pointer<Double>,
    Pointer<Double>,
    int,
    double,
    Pointer<Int32>,
    Pointer<Int32>,
  )
  simplifyPolylineEnu = _lib.lookupFunction<
    Int32 Function(
      Pointer<Double>,
      Pointer<Double>,
      Int32,
      Double,
      Pointer<Int32>,
      Pointer<Int32>,
    ),
    int Function(
      Pointer<Double>,
      Pointer<Double>,
      int,
      double,
      Pointer<Int32>,
      Pointer<Int32>,
    )
  >('rtk_simplify_polyline_enu', isLeaf: true);

  late final int Function(
    Pointer<Double>,
    Pointer<Double>,
    Pointer<Uint8>,
    int,
    double,
    double,
    double,
    double,
    double,
    int,
    double,
    double,
    double,
  )
  findNearestMapPoint = _lib.lookupFunction<
    Int32 Function(
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Uint8>,
      Int32,
      Double,
      Double,
      Double,
      Double,
      Double,
      Int32,
      Double,
      Double,
      Double,
    ),
    int Function(
      Pointer<Double>,
      Pointer<Double>,
      Pointer<Uint8>,
      int,
      double,
      double,
      double,
      double,
      double,
      int,
      double,
      double,
      double,
    )
  >('rtk_find_nearest_map_point', isLeaf: true);

  // -------------------------------------------------------------------------
  // Phase 3: Direct Native Serial Satellite Pipeline
  // -------------------------------------------------------------------------

  late final void Function(Pointer<RtkSerialPortHandle>) serialSatelliteClear =
      _lib.lookupFunction<
        Void Function(Pointer<RtkSerialPortHandle>),
        void Function(Pointer<RtkSerialPortHandle>)
      >('rtk_serial_satellite_clear', isLeaf: true);

  late final int Function(Pointer<RtkSerialPortHandle>, int, int)
  serialSatellitePruneStale = _lib.lookupFunction<
    Int32 Function(Pointer<RtkSerialPortHandle>, Int64, Int64),
    int Function(Pointer<RtkSerialPortHandle>, int, int)
  >('rtk_serial_satellite_prune_stale', isLeaf: true);

  late final int Function(
    Pointer<RtkSerialPortHandle>,
    Pointer<Pointer<RtkSatelliteRecordStruct>>,
    Pointer<Int32>,
    Pointer<Int32>,
    Pointer<Int64>,
    Pointer<Int64>,
  )
  serialSatelliteSnapshot = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkSerialPortHandle>,
      Pointer<Pointer<RtkSatelliteRecordStruct>>,
      Pointer<Int32>,
      Pointer<Int32>,
      Pointer<Int64>,
      Pointer<Int64>,
    ),
    int Function(
      Pointer<RtkSerialPortHandle>,
      Pointer<Pointer<RtkSatelliteRecordStruct>>,
      Pointer<Int32>,
      Pointer<Int32>,
      Pointer<Int64>,
      Pointer<Int64>,
    )
  >('rtk_serial_satellite_snapshot', isLeaf: true);

  // -------------------------------------------------------------------------
  // Phase 3: Native Serial Debug Terminal
  // -------------------------------------------------------------------------

  late final Pointer<RtkSerialTerminalHandle> Function(int)
  serialTerminalCreate = _lib.lookupFunction<
    Pointer<RtkSerialTerminalHandle> Function(Int32),
    Pointer<RtkSerialTerminalHandle> Function(int)
  >('rtk_serial_terminal_create', isLeaf: true);

  late final Pointer<NativeFunction<Void Function(Pointer<Void>)>>
  serialTerminalDestroyPtr = _lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rtk_serial_terminal_destroy',
      );

  late final void Function(Pointer<RtkSerialTerminalHandle>)
  serialTerminalDestroy = _lib.lookupFunction<
    Void Function(Pointer<RtkSerialTerminalHandle>),
    void Function(Pointer<RtkSerialTerminalHandle>)
  >('rtk_serial_terminal_destroy', isLeaf: true);

  late final void Function(
    Pointer<RtkSerialTerminalHandle>,
    int,
    int,
    int,
    int,
  )
  serialTerminalSetOptions = _lib.lookupFunction<
    Void Function(
      Pointer<RtkSerialTerminalHandle>,
      Int32,
      Int32,
      Int32,
      Int32,
    ),
    void Function(Pointer<RtkSerialTerminalHandle>, int, int, int, int)
  >('rtk_serial_terminal_set_options', isLeaf: true);

  late final void Function(
    Pointer<RtkSerialTerminalHandle>,
    Pointer<RtkSerialPortHandle>,
  )
  serialTerminalAttachSerial = _lib.lookupFunction<
    Void Function(
      Pointer<RtkSerialTerminalHandle>,
      Pointer<RtkSerialPortHandle>,
    ),
    void Function(
      Pointer<RtkSerialTerminalHandle>,
      Pointer<RtkSerialPortHandle>,
    )
  >('rtk_serial_terminal_attach_serial', isLeaf: true);

  late final void Function(
    Pointer<RtkSerialTerminalHandle>,
    Pointer<Uint8>,
    int,
  )
  serialTerminalFeedRx = _lib.lookupFunction<
    Void Function(Pointer<RtkSerialTerminalHandle>, Pointer<Uint8>, Size),
    void Function(Pointer<RtkSerialTerminalHandle>, Pointer<Uint8>, int)
  >('rtk_serial_terminal_feed_rx', isLeaf: true);

  late final void Function(
    Pointer<RtkSerialTerminalHandle>,
    int,
    Pointer<Char>,
    int,
    int,
  )
  serialTerminalAppendLine = _lib.lookupFunction<
    Void Function(
      Pointer<RtkSerialTerminalHandle>,
      Int32,
      Pointer<Char>,
      Size,
      Int32,
    ),
    void Function(Pointer<RtkSerialTerminalHandle>, int, Pointer<Char>, int, int)
  >('rtk_serial_terminal_append_line', isLeaf: true);

  late final void Function(Pointer<RtkSerialTerminalHandle>)
  serialTerminalClear = _lib.lookupFunction<
    Void Function(Pointer<RtkSerialTerminalHandle>),
    void Function(Pointer<RtkSerialTerminalHandle>)
  >('rtk_serial_terminal_clear', isLeaf: true);

  late final void Function(Pointer<RtkSerialTerminalHandle>)
  serialTerminalResetConfigParsers = _lib.lookupFunction<
    Void Function(Pointer<RtkSerialTerminalHandle>),
    void Function(Pointer<RtkSerialTerminalHandle>)
  >('rtk_serial_terminal_reset_config_parsers', isLeaf: true);

  late final int Function(
    Pointer<RtkSerialTerminalHandle>,
    int,
    Pointer<RtkSerialTerminalSnapshotStruct>,
  )
  serialTerminalSnapshot = _lib.lookupFunction<
    Int32 Function(
      Pointer<RtkSerialTerminalHandle>,
      Int64,
      Pointer<RtkSerialTerminalSnapshotStruct>,
    ),
    int Function(
      Pointer<RtkSerialTerminalHandle>,
      int,
      Pointer<RtkSerialTerminalSnapshotStruct>,
    )
  >('rtk_serial_terminal_snapshot', isLeaf: true);
}
