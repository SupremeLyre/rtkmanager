import 'dart:convert';
import 'dart:ffi';
import 'dart:math' as math;
import 'dart:typed_data';

import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';

const int kUartMuxSync0 = 0xAA;
const int kUartMuxSync1 = 0x55;
const int kUartMuxVersion = 0x01;
const int kUartMuxHeaderSize = 7;
const int kUartMuxCrcSize = 2;
const int kUartMuxMaxPayload = 512;
const int kUartMuxMaxFrameSize =
    kUartMuxHeaderSize + kUartMuxMaxPayload + kUartMuxCrcSize;

const int kUartMuxTypeCmdResp = 0x01;
const int kUartMuxTypeLogLine = 0x02;
const int kUartMuxTypeBleNmea = 0x03;
const int kUartMuxTypeNtripGga = 0x04;
const int kUartMuxTypeMqttPub = 0x05;
const int kUartMuxTypeCfgSync = 0x06;
const int kUartMuxTypeCmdReq = 0x10;
const int kUartMuxTypeRtcmData = 0x11;
const int kUartMuxTypeSyncReq = 0x12;

/// Maximum inner line length (`<payload>*<CRC32>`) accepted by STM32
/// `CONFIG_CMD_LINE_MAX = 448` (reserving 1 byte for trailing NUL).
const int kStm32ConfigLineMax = 447;

final Pointer<RtkStm32DeviceConfigStruct> _stm32CfgScratch =
    RtkNativeMemory.alloc<RtkStm32DeviceConfigStruct>(
      sizeOf<RtkStm32DeviceConfigStruct>(),
    );
final Pointer<RtkStm32EncodedCmdStruct> _stm32EncScratch =
    RtkNativeMemory.alloc<RtkStm32EncodedCmdStruct>(
      sizeOf<RtkStm32EncodedCmdStruct>(),
    );
final Pointer<Char> _stm32ErrScratch = RtkNativeMemory.alloc<Char>(256);
final Pointer<Size> _stm32LenScratch = RtkNativeMemory.alloc<Size>(sizeOf<Size>());
Pointer<Uint8> _stm32JsonScratch = RtkNativeMemory.alloc<Uint8>(2048);
int _stm32JsonCap = 2048;

void _ensureStm32JsonScratch(int len) {
  if (len <= _stm32JsonCap) return;
  RtkNativeMemory.free(_stm32JsonScratch);
  _stm32JsonCap = math.max(2048, len * 2);
  _stm32JsonScratch = RtkNativeMemory.alloc<Uint8>(_stm32JsonCap);
}

int _writeUtf8ToStm32Scratch(String text) {
  final n = text.length;
  var ascii = true;
  for (var i = 0; i < n; i++) {
    if (text.codeUnitAt(i) > 0x7F) {
      ascii = false;
      break;
    }
  }
  if (ascii) {
    _ensureStm32JsonScratch(n);
    final view = _stm32JsonScratch.asTypedList(n);
    for (var i = 0; i < n; i++) {
      view[i] = text.codeUnitAt(i);
    }
    return n;
  }
  final bytes = utf8.encode(text);
  _ensureStm32JsonScratch(bytes.length);
  _stm32JsonScratch.asTypedList(bytes.length).setRange(0, bytes.length, bytes);
  return bytes.length;
}

/// Formats [data] as uppercase space-separated hex (`"0A BC FF "`) via C++20 LUT.
String formatHexBytesNative(Uint8List data) {
  if (data.isEmpty) return '';
  return withRtkArena((arena) {
    final inPtr = arena.copyUint8List(data);
    final needed = data.length * 3;
    final outPtr = arena.allocBytes<Char>(needed);
    final outLen = arena.allocBytes<Size>(sizeOf<Size>());
    final rc = RtkCoreBindings.instance.formatHexBytes(
      inPtr,
      data.length,
      outPtr,
      needed,
      outLen,
    );
    if (rc != RtkStatus.ok) return '';
    return String.fromCharCodes(outPtr.cast<Uint8>().asTypedList(outLen.value));
  });
}

/// Preset STM32 configuration command templates for the Serial Debug Assistant.
const List<({String label, String command})> kStm32ConfigTemplates = [
  (label: '链路模式：4G', command: 'set netmode 4g'),
  (label: '链路模式：Wi-Fi', command: 'set netmode wifi'),
  (label: '链路模式：关闭', command: 'set netmode off'),
  (label: '兼容开关：开启 4G', command: 'set 4g on'),
  (label: '兼容开关：关闭 4G', command: 'set 4g off'),
  (label: '设置 APN', command: 'set apn cmnet'),
  (label: '设置 Wi-Fi 名称（自动 Base64）', command: 'set wifi_ssid MyWiFi'),
  (label: '设置 Wi-Fi 密码（自动 Base64）', command: 'set wifi_pass 12345678'),
  (label: '清空 Wi-Fi 密码（开放热点）', command: 'set wifi_pass'),
  (
    label: '设置 NTRIP URL',
    command: 'set ntrip user:pass@sdk.pnt.10086.cn:8001/RTCM33_C',
  ),
  (label: '查询指定 4G 源表', command: 'get sourcetable sdk.pnt.10086.cn:8001'),
  (label: '设置杆臂 (前 右 下, m)', command: 'set leverarm -0.20 0 -0.80'),
  (label: '设置解算频率 10 Hz', command: 'set navrate 10'),
  (label: '设置解算频率 20 Hz', command: 'set navrate 20'),
  (label: '设置解算频率 50 Hz', command: 'set navrate 50'),
  (label: '切换平台：车载 (vehicle)', command: 'set platform vehicle'),
  (label: '切换平台：无人机 (uav)', command: 'set platform uav'),
  (label: 'MQTT 启用', command: 'set mqtt on'),
  (label: 'MQTT 关闭', command: 'set mqtt off'),
  (label: 'MQTT 服务器地址', command: 'set mqtt host 121.37.254.162'),
  (label: 'MQTT 端口', command: 'set mqtt port 1883'),
  (label: 'MQTT 用户名', command: 'set mqtt user app'),
  (label: 'MQTT 密码', command: 'set mqtt pass app1234'),
  (label: 'MQTT 主题', command: 'set mqtt topic app'),
  (label: 'MQTT 客户端 ID（留空用 UID）', command: 'set mqtt clientid'),
  (label: 'MQTT QoS (0/1/2)', command: 'set mqtt qos 0'),
];

/// Returns the Chinese explanation for an STM32 config error code via C++20 `rtk_core`.
String? describeStm32ConfigError(String code) {
  if (code.isEmpty) return null;
  final byteLen = _writeUtf8ToStm32Scratch(code);
  final rc = RtkCoreBindings.instance.stm32DescribeError(
    _stm32JsonScratch.cast<Char>(),
    byteLen,
    _stm32ErrScratch,
    256,
    _stm32LenScratch,
  );
  if (rc != RtkStatus.ok || _stm32LenScratch.value == 0) return null;
  return RtkNativeMemory.fromNativeCStr(
    _stm32ErrScratch,
    _stm32LenScratch.value,
  );
}

/// STM32F4 hardware CRC32 (poly 0x04C11DB7, init 0xFFFFFFFF, no reflect,
/// no final XOR, big-endian 32-bit word packing with right zero padding).
/// Computed by C++20 `rtk_core`.
int stm32f4Crc32(Uint8List data) {
  if (data.isEmpty) return 0xFFFFFFFF;
  return withRtkArena((arena) {
    final ptr = arena.copyUint8List(data);
    return RtkCoreBindings.instance.stm32f4Crc32(ptr, data.length);
  });
}

/// CRC16-CCITT (poly 0x1021, init 0xFFFF) used by `uart_mux`.
/// Computed by C++20 `rtk_core`.
int uartMuxCrc16(Uint8List data, [int start = 0, int? end]) {
  final limit = end ?? data.length;
  final len = limit - start;
  if (len <= 0) return 0xFFFF;
  return withRtkArena((arena) {
    final slice = (start == 0 && limit == data.length)
        ? data
        : Uint8List.sublistView(data, start, limit);
    final ptr = arena.copyUint8List(slice);
    return RtkCoreBindings.instance.uartMuxCrc16(ptr, len);
  });
}

String _stripTrailingLineEnds(String value) {
  var end = value.length;
  while (end > 0) {
    final code = value.codeUnitAt(end - 1);
    if (code == 10 || code == 13) {
      end--;
    } else {
      break;
    }
  }
  return value.substring(0, end);
}

/// Normalizes a user-typed STM32 command via C++20 `rtk_core`. Converts
/// `set wifi_ssid [text]` and `set wifi_pass [text]` into `*_b64` commands.
String preprocessStm32Command(String rawInput) {
  if (rawInput.isEmpty) return '';
  return withRtkArena((arena) {
    final bytes = utf8.encode(rawInput);
    final inPtr = arena.copyUint8List(Uint8List.fromList(bytes)).cast<Char>();
    final cap = math.max(512, bytes.length * 2 + 64);
    final outPtr = arena.allocBytes<Char>(cap);
    final outLen = arena.allocBytes<Size>(sizeOf<Size>());
    final rc = RtkCoreBindings.instance.stm32PreprocessCommand(
      inPtr,
      bytes.length,
      outPtr,
      cap,
      outLen,
    );
    if (rc != RtkStatus.ok) return _stripTrailingLineEnds(rawInput).trim();
    return RtkNativeMemory.fromNativeCStr(outPtr, outLen.value);
  });
}

/// Encodes one `uart_mux` binary frame (`0xAA 0x55` + header + payload + CRC16).
Uint8List encodeUartMuxFrame({
  required int type,
  required int seq,
  required Uint8List payload,
}) {
  if (payload.length > kUartMuxMaxPayload) {
    throw ArgumentError.value(
      payload.length,
      'payload.length',
      'exceeds kUartMuxMaxPayload ($kUartMuxMaxPayload)',
    );
  }
  final totalLen = kUartMuxHeaderSize + payload.length + kUartMuxCrcSize;
  return withRtkArena((arena) {
    final pPtr = payload.isEmpty ? nullptr : arena.copyUint8List(payload);
    final outPtr = arena.allocBytes<Uint8>(totalLen);
    final outLenPtr = arena.allocBytes<Size>(sizeOf<Size>());
    final rc = RtkCoreBindings.instance.uartMuxEncode(
      type & 0xFF,
      seq & 0xFF,
      pPtr,
      payload.length,
      outPtr,
      totalLen,
      outLenPtr,
    );
    if (rc != RtkStatus.ok) {
      throw StateError('rtk_uart_mux_encode failed: $rc');
    }
    return Uint8List.fromList(outPtr.asTypedList(outLenPtr.value));
  });
}

/// Result of encoding one STM32 configuration command for TX.
class Stm32EncodedCommand {
  const Stm32EncodedCommand({
    required this.payload,
    required this.crc32,
    required this.crc32Hex,
    required this.lineWithCrc,
    required this.frame,
  });

  final String payload;
  final int crc32;
  final String crc32Hex;
  final String lineWithCrc;
  final Uint8List frame;
}

/// Encodes an STM32 config command into `<payload>*<CRC32>\r\n` wrapped inside
/// a `uart_mux` `CMD_REQ` (`0x10`) frame via C++20 `rtk_core`.
Stm32EncodedCommand encodeStm32ConfigCommand(String rawInput, {int seq = 0}) {
  final byteLen = _writeUtf8ToStm32Scratch(rawInput);
  final rc = RtkCoreBindings.instance.stm32EncodeConfigCommand(
    _stm32JsonScratch.cast<Char>(),
    byteLen,
    seq & 0xFF,
    _stm32EncScratch,
    _stm32ErrScratch,
    256,
  );
  if (rc != RtkStatus.ok) {
    final msg = RtkNativeMemory.fromNativeCStr(_stm32ErrScratch);
    throw FormatException(msg.isEmpty ? '命令编码失败' : msg);
  }
  final e = _stm32EncScratch.ref;
  final frame = Uint8List(e.frameLen);
  for (var i = 0; i < e.frameLen; i++) {
    frame[i] = e.frame[i];
  }
  return Stm32EncodedCommand(
    payload: RtkNativeMemory.fromNativeUtf8Fixed(e.payload, e.payloadLen),
    crc32: e.crc32,
    crc32Hex: RtkNativeMemory.fromNativeUtf8Fixed(e.crc32Hex, 12),
    lineWithCrc: RtkNativeMemory.fromNativeUtf8Fixed(e.lineWithCrc, e.lineLen),
    frame: frame,
  );
}

/// Decoded `uart_mux` frame.
class UartMuxFrame {
  const UartMuxFrame({
    required this.type,
    required this.seq,
    required this.payload,
  });

  final int type;
  final int seq;
  final Uint8List payload;
}

/// Streaming `uart_mux` decoder backed by C++20 `rtk_core`.
class UartMuxParser implements Finalizable {
  static final NativeFinalizer _parserFinalizer = NativeFinalizer(
    RtkCoreBindings.instance.uartMuxParserDestroyPtr,
  );
  static final NativeFinalizer _memFinalizer = NativeFinalizer(
    RtkNativeMemory.freePtr,
  );

  UartMuxParser() : _handle = RtkCoreBindings.instance.uartMuxParserCreate() {
    if (_handle == nullptr) {
      throw StateError('Failed to allocate native RtkUartMuxParser');
    }
    _parserFinalizer.attach(this, _handle.cast<Void>(), detach: this);
    _outFramesPtr = RtkNativeMemory.alloc<Pointer<RtkUartMuxFrameMetaStruct>>(8);
    _outCountPtr = RtkNativeMemory.alloc<Int32>(4);
    _outPayloadPtr = RtkNativeMemory.alloc<Pointer<Uint8>>(8);
    _statsPtr = RtkNativeMemory.alloc<Int64>(24);
    for (final p in <Pointer<Void>>[
      _outFramesPtr.cast(),
      _outCountPtr.cast(),
      _outPayloadPtr.cast(),
      _statsPtr.cast(),
    ]) {
      _memFinalizer.attach(this, p);
    }
  }

  final Pointer<RtkUartMuxParserHandle> _handle;
  late final Pointer<Pointer<RtkUartMuxFrameMetaStruct>> _outFramesPtr;
  late final Pointer<Int32> _outCountPtr;
  late final Pointer<Pointer<Uint8>> _outPayloadPtr;
  late final Pointer<Int64> _statsPtr;
  Pointer<Uint8> _scratchPtr = nullptr;
  int _scratchCap = 0;
  Object _scratchToken = Object();

  void _refreshStats() {
    RtkCoreBindings.instance.uartMuxParserStats(
      _handle,
      _statsPtr,
      _statsPtr + 1,
      _statsPtr + 2,
    );
  }

  int get crcErrors {
    _refreshStats();
    return _statsPtr[0];
  }

  int get syncDrops {
    _refreshStats();
    return _statsPtr[1];
  }

  int get droppedNoiseBytes {
    _refreshStats();
    return _statsPtr[2];
  }

  void reset() {
    RtkCoreBindings.instance.uartMuxParserReset(_handle);
  }

  void _ensureScratch(int len) {
    if (len <= _scratchCap) return;
    final newCap = math.max(kUartMuxMaxFrameSize, math.max(_scratchCap * 2, len));
    if (_scratchPtr != nullptr) {
      _memFinalizer.detach(_scratchToken);
      RtkNativeMemory.free(_scratchPtr);
    }
    _scratchPtr = RtkNativeMemory.alloc<Uint8>(newCap);
    _scratchCap = newCap;
    _scratchToken = Object();
    _memFinalizer.attach(this, _scratchPtr.cast<Void>(), detach: _scratchToken);
  }

  void feed(Uint8List data, void Function(UartMuxFrame frame) onFrame) {
    if (data.isEmpty) return;
    _ensureScratch(data.length);
    _scratchPtr.asTypedList(data.length).setRange(0, data.length, data);
    final rc = RtkCoreBindings.instance.uartMuxParserFeed(
      _handle,
      _scratchPtr,
      data.length,
      _outFramesPtr,
      _outCountPtr,
      _outPayloadPtr,
    );
    if (rc != RtkStatus.ok) {
      throw StateError('rtk_uart_mux_parser_feed failed: $rc');
    }
    final count = _outCountPtr.value;
    if (count <= 0) return;
    final metas = _outFramesPtr.value;
    final payloadBuf = _outPayloadPtr.value;
    for (var i = 0; i < count; i++) {
      final m = metas[i];
      final payload = m.length == 0
          ? Uint8List(0)
          : Uint8List.fromList(
              (payloadBuf + m.offset).asTypedList(m.length),
            );
      onFrame(UartMuxFrame(type: m.type, seq: m.seq, payload: payload));
    }
  }
}

/// Parsed snapshot returned by STM32 `get config`.
class Stm32DeviceConfig {
  const Stm32DeviceConfig({
    required this.ntripUrl,
    required this.apn,
    required this.fourGEnabled,
    required this.netMode,
    required this.mqttEnabled,
    required this.wifiSsid,
    required this.wifiPassword,
    required this.mqttHost,
    required this.mqttPort,
    required this.mqttUsername,
    required this.mqttPassword,
    required this.mqttTopic,
    required this.mqttClientId,
    required this.mqttQos,
    required this.leverarmM,
    required this.navRateHz,
    required this.deviceSn,
    required this.navFwVersion,
  });

  final String ntripUrl;
  final String apn;
  final bool fourGEnabled;
  final String netMode;
  final bool mqttEnabled;
  final String wifiSsid;
  final String wifiPassword;
  final String mqttHost;
  final int mqttPort;
  final String mqttUsername;
  final String mqttPassword;
  final String mqttTopic;
  final String mqttClientId;
  final int mqttQos;
  final List<double> leverarmM;
  final int navRateHz;
  final String deviceSn;
  final String navFwVersion;

  static Stm32DeviceConfig? tryParseJson(String jsonText) {
    if (jsonText.isEmpty) return null;
    final n = jsonText.length;
    var ascii = true;
    for (var i = 0; i < n; i++) {
      if (jsonText.codeUnitAt(i) > 0x7F) {
        ascii = false;
        break;
      }
    }
    final int byteLen;
    if (ascii) {
      if (n > _stm32JsonCap) {
        RtkNativeMemory.free(_stm32JsonScratch);
        _stm32JsonCap = math.max(2048, n * 2);
        _stm32JsonScratch = RtkNativeMemory.alloc<Uint8>(_stm32JsonCap);
      }
      final view = _stm32JsonScratch.asTypedList(n);
      for (var i = 0; i < n; i++) {
        view[i] = jsonText.codeUnitAt(i);
      }
      byteLen = n;
    } else {
      final bytes = utf8.encode(jsonText);
      byteLen = bytes.length;
      if (byteLen > _stm32JsonCap) {
        RtkNativeMemory.free(_stm32JsonScratch);
        _stm32JsonCap = math.max(2048, byteLen * 2);
        _stm32JsonScratch = RtkNativeMemory.alloc<Uint8>(_stm32JsonCap);
      }
      _stm32JsonScratch.asTypedList(byteLen).setRange(0, byteLen, bytes);
    }
    final rc = RtkCoreBindings.instance.stm32ParseConfigJson(
      _stm32JsonScratch.cast<Char>(),
      byteLen,
      _stm32CfgScratch,
    );
    if (rc != RtkStatus.ok) return null;
    final c = _stm32CfgScratch.ref;
    if (c.valid == 0) return null;
    return Stm32DeviceConfig(
      ntripUrl: RtkNativeMemory.fromNativeUtf8Fixed(c.ntripUrl, 256),
      apn: RtkNativeMemory.fromNativeUtf8Fixed(c.apn, 128),
      fourGEnabled: c.fourGEnabled != 0,
      netMode: RtkNativeMemory.fromNativeUtf8Fixed(c.netMode, 32),
      mqttEnabled: c.mqttEnabled != 0,
      wifiSsid: RtkNativeMemory.fromNativeUtf8Fixed(c.wifiSsid, 128),
      wifiPassword: RtkNativeMemory.fromNativeUtf8Fixed(c.wifiPassword, 128),
      mqttHost: RtkNativeMemory.fromNativeUtf8Fixed(c.mqttHost, 160),
      mqttPort: c.mqttPort,
      mqttUsername: RtkNativeMemory.fromNativeUtf8Fixed(c.mqttUsername, 128),
      mqttPassword: RtkNativeMemory.fromNativeUtf8Fixed(c.mqttPassword, 128),
      mqttTopic: RtkNativeMemory.fromNativeUtf8Fixed(c.mqttTopic, 160),
      mqttClientId: RtkNativeMemory.fromNativeUtf8Fixed(c.mqttClientId, 128),
      mqttQos: c.mqttQos,
      leverarmM: [c.leverarmM[0], c.leverarmM[1], c.leverarmM[2]],
      navRateHz: c.navRateHz,
      deviceSn: RtkNativeMemory.fromNativeUtf8Fixed(c.deviceSn, 128),
      navFwVersion: RtkNativeMemory.fromNativeUtf8Fixed(c.navFwVersion, 64),
    );
  }

  String _formatCoord(double v) => v.toStringAsFixed(4).replaceFirst(RegExp(r'\.?0+$'), '');

  List<String> formatSummaryLines() {
    final modeLabel = switch (netMode) {
      '4g' => '4G 蜂窝',
      'wifi' => 'Wi-Fi',
      'off' => '关闭',
      _ => netMode,
    };
    final clientIdText = mqttClientId.isEmpty ? '自动 (设备 UID)' : mqttClientId;
    final wifiPassText = wifiPassword.isEmpty ? '无（开放）' : '已配置';
    final mqttPassText = mqttPassword.isEmpty ? '未配置' : '已配置';
    return [
      '[当前配置] SN: ${deviceSn.isEmpty ? '-' : deviceSn} · 固件: ${navFwVersion.isEmpty ? '-' : navFwVersion}',
      '  链路: $modeLabel (4G=${fourGEnabled ? 'on' : 'off'}) · APN: $apn · Wi-Fi: ${wifiSsid.isEmpty ? '未配置' : wifiSsid} (密码: $wifiPassText)',
      '  NTRIP: $ntripUrl',
      '  导航: 频率 $navRateHz Hz · 杆臂 [${_formatCoord(leverarmM[0])}, ${_formatCoord(leverarmM[1])}, ${_formatCoord(leverarmM[2])}] m (前/右/下)',
      '  MQTT: ${mqttEnabled ? '启用' : '关闭'} · $mqttHost:$mqttPort · Topic: $mqttTopic · QoS: $mqttQos · ClientID: $clientIdText · User: ${mqttUsername.isEmpty ? '匿名' : mqttUsername} (密码: $mqttPassText)',
    ];
  }
}

enum Stm32ConfigEventKind {
  ok,
  error,
  configSnapshot,
  platform,
  sourcetableBegin,
  sourcetableMount,
  sourcetableEndOk,
  sourcetableEndError,
  info,
}

class Stm32ConfigEvent {
  const Stm32ConfigEvent({
    required this.kind,
    required this.rawLine,
    required this.displayLines,
    this.errorCode,
    this.errorHint,
    this.config,
    this.mountpoint,
  });

  final Stm32ConfigEventKind kind;
  final String rawLine;
  final List<String> displayLines;
  final String? errorCode;
  final String? errorHint;
  final Stm32DeviceConfig? config;
  final String? mountpoint;
}

/// Buffers raw `CMD_RESP` bytes across chunk boundaries (keeping multi-byte
/// UTF-8 intact) and classifies STM32 configuration responses in C++20 `rtk_core`.
class Stm32ConfigResponseParser implements Finalizable {
  static final NativeFinalizer _parserFinalizer = NativeFinalizer(
    RtkCoreBindings.instance.stm32RespParserDestroyPtr,
  );
  static final NativeFinalizer _memFinalizer = NativeFinalizer(
    RtkNativeMemory.freePtr,
  );

  Stm32ConfigResponseParser()
    : _handle = RtkCoreBindings.instance.stm32RespParserCreate() {
    if (_handle == nullptr) {
      throw StateError('Failed to allocate native RtkStm32RespParser');
    }
    _parserFinalizer.attach(this, _handle.cast<Void>(), detach: this);
    _batchPtr = RtkNativeMemory.alloc<RtkStm32RespBatchStruct>(
      sizeOf<RtkStm32RespBatchStruct>(),
    );
    _memFinalizer.attach(this, _batchPtr.cast<Void>());
  }

  final Pointer<RtkStm32RespParserHandle> _handle;
  late final Pointer<RtkStm32RespBatchStruct> _batchPtr;
  Pointer<Uint8> _scratchPtr = nullptr;
  int _scratchCap = 0;
  Object _scratchToken = Object();

  void _ensureScratch(int len) {
    if (len <= _scratchCap) return;
    final nextCap = math.max(1024, math.max(_scratchCap * 2, len));
    if (_scratchPtr != nullptr) {
      _memFinalizer.detach(_scratchToken);
      RtkNativeMemory.free(_scratchPtr);
    }
    _scratchPtr = RtkNativeMemory.alloc<Uint8>(nextCap);
    _scratchCap = nextCap;
    _scratchToken = Object();
    _memFinalizer.attach(this, _scratchPtr.cast<Void>(), detach: _scratchToken);
  }

  void reset() {
    RtkCoreBindings.instance.stm32RespParserReset(_handle);
  }

  static Stm32DeviceConfig _configFromNative(RtkStm32DeviceConfigStruct c) =>
      Stm32DeviceConfig(
        ntripUrl: RtkNativeMemory.fromNativeUtf8Fixed(c.ntripUrl, 256),
        apn: RtkNativeMemory.fromNativeUtf8Fixed(c.apn, 128),
        fourGEnabled: c.fourGEnabled != 0,
        netMode: RtkNativeMemory.fromNativeUtf8Fixed(c.netMode, 32),
        mqttEnabled: c.mqttEnabled != 0,
        wifiSsid: RtkNativeMemory.fromNativeUtf8Fixed(c.wifiSsid, 128),
        wifiPassword: RtkNativeMemory.fromNativeUtf8Fixed(c.wifiPassword, 128),
        mqttHost: RtkNativeMemory.fromNativeUtf8Fixed(c.mqttHost, 160),
        mqttPort: c.mqttPort,
        mqttUsername: RtkNativeMemory.fromNativeUtf8Fixed(c.mqttUsername, 128),
        mqttPassword: RtkNativeMemory.fromNativeUtf8Fixed(c.mqttPassword, 128),
        mqttTopic: RtkNativeMemory.fromNativeUtf8Fixed(c.mqttTopic, 160),
        mqttClientId: RtkNativeMemory.fromNativeUtf8Fixed(c.mqttClientId, 128),
        mqttQos: c.mqttQos,
        leverarmM: [c.leverarmM[0], c.leverarmM[1], c.leverarmM[2]],
        navRateHz: c.navRateHz,
        deviceSn: RtkNativeMemory.fromNativeUtf8Fixed(c.deviceSn, 128),
        navFwVersion: RtkNativeMemory.fromNativeUtf8Fixed(c.navFwVersion, 64),
      );

  void feedBytes(
    Uint8List data,
    void Function(Stm32ConfigEvent event) onEvent,
  ) {
    if (data.isEmpty) return;
    _ensureScratch(data.length);
    _scratchPtr.asTypedList(data.length).setRange(0, data.length, data);
    final rc = RtkCoreBindings.instance.stm32RespParserFeed(
      _handle,
      _scratchPtr,
      data.length,
      _batchPtr,
    );
    if (rc != RtkStatus.ok) return;
    final b = _batchPtr.ref;
    final eventCount = b.eventCount;
    if (eventCount <= 0 || b.events == nullptr) return;
    final textBuf = b.textBuf;
    final lineOffs = b.lineOffsets;
    final lineLens = b.lineLengths;
    for (var i = 0; i < eventCount; i++) {
      final ev = b.events[i];
      final kind = switch (ev.kind) {
        RtkStm32EvtKind.ok => Stm32ConfigEventKind.ok,
        RtkStm32EvtKind.error => Stm32ConfigEventKind.error,
        RtkStm32EvtKind.configSnapshot => Stm32ConfigEventKind.configSnapshot,
        RtkStm32EvtKind.platform => Stm32ConfigEventKind.platform,
        RtkStm32EvtKind.sourcetableBegin =>
          Stm32ConfigEventKind.sourcetableBegin,
        RtkStm32EvtKind.sourcetableMount =>
          Stm32ConfigEventKind.sourcetableMount,
        RtkStm32EvtKind.sourcetableEndOk =>
          Stm32ConfigEventKind.sourcetableEndOk,
        RtkStm32EvtKind.sourcetableEndError =>
          Stm32ConfigEventKind.sourcetableEndError,
        _ => Stm32ConfigEventKind.info,
      };
      final rawLine = ev.rawLength > 0
          ? RtkNativeMemory.fromNativeCStr(textBuf + ev.rawOffset, ev.rawLength)
          : '';
      final errCode = ev.errCodeLength > 0
          ? RtkNativeMemory.fromNativeCStr(
              textBuf + ev.errCodeOffset,
              ev.errCodeLength,
            )
          : null;
      final errHint = ev.errHintLength > 0
          ? RtkNativeMemory.fromNativeCStr(
              textBuf + ev.errHintOffset,
              ev.errHintLength,
            )
          : null;
      final mount = ev.mountLength > 0
          ? RtkNativeMemory.fromNativeCStr(
              textBuf + ev.mountOffset,
              ev.mountLength,
            )
          : null;
      final cfg = (ev.hasConfig != 0 &&
              ev.configIndex >= 0 &&
              ev.configIndex < b.configCount &&
              b.configs != nullptr)
          ? _configFromNative(b.configs[ev.configIndex])
          : null;
      final displayLines = List<String>.generate(
        ev.displayLineCount,
        (li) {
          final idx = ev.displayFirstLine + li;
          return RtkNativeMemory.fromNativeCStr(
            textBuf + lineOffs[idx],
            lineLens[idx],
          );
        },
        growable: false,
      );
      onEvent(
        Stm32ConfigEvent(
          kind: kind,
          rawLine: rawLine,
          displayLines: displayLines,
          errorCode: errCode,
          errorHint: errHint,
          config: cfg,
          mountpoint: mount,
        ),
      );
    }
  }
}
