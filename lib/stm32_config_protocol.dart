import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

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

final RegExp _hex8Pattern = RegExp(r'^[0-9a-fA-F]{8}$');
final RegExp _wifiSsidPrefix = RegExp(r'^set wifi_ssid(?:([ \t])(.*))?$');
final RegExp _wifiPassPrefix = RegExp(r'^set wifi_pass(?:([ \t])(.*))?$');
final RegExp _leadingWs = RegExp(r'^[ \t]+');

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

const Map<String, String> _errorHints = {
  'CRC': 'CRC32 校验缺失、格式错误或不匹配',
  'OVERFLOW': '单行命令超过 447 字节上限',
  'CMD': '未识别的配置命令',
  'BUSY': '当前有源表或配置查询正在进行，请稍后重试',
  'UART': '设备回复期间 UART DMA 发送超时',
  'SAVE': '配置校验未通过或 Flash 擦写失败',
  'PLATFORM': '平台参数无效（支持 vehicle/uav/car/drone/0/1）',
  'LEVERARM': '杆臂须为 3 个有限数值（前 右 下，单位 m）',
  'NAVRATE': '解算频率仅支持 10、20 或 50 Hz',
  'NETMODE': '链路模式仅支持 off/4g/wifi（或 0/1/2）',
  '4G': '4G 开关参数无效，或非 4G 模式下请求源表',
  'APN': 'APN 须为 1–63 字节可见 ASCII，不含引号、反斜杠或逗号',
  'WIFI_SSID': 'Wi-Fi 名称须为 0–32 字节 UTF-8，不含控制字符',
  'WIFI_PASS': 'Wi-Fi 密码须为 0–64 字节 UTF-8，不含控制字符',
  'NTRIP': 'NTRIP URL 格式错误或字段超长（user:pass@host:port/mount）',
  'HOST': '源表地址格式无效（应为 host:port）',
  'MQTT': 'MQTT 开关仅支持 on/off（或 1/0）',
  'MQTT_HOST': 'MQTT 服务器须为 1–127 字节可见 ASCII，不含 :/@"\\,',
  'MQTT_PORT': 'MQTT 端口须为 1–65535 的整数',
  'MQTT_USER': 'MQTT 用户名须为 0–63 字节可见 ASCII，不含 "\\,',
  'MQTT_PASS': 'MQTT 密码须为 0–63 字节可见 ASCII，不含 "\\,',
  'MQTT_TOPIC': 'MQTT 主题须为 1–127 字节可见 ASCII，不含 #+"\\,',
  'MQTT_CLIENTID': 'MQTT 客户端 ID 须为 0–63 字节可见 ASCII，不含 "\\,',
  'MQTT_QOS': 'MQTT QoS 仅支持 0、1 或 2',
};

/// Returns the Chinese explanation for an STM32 config error code, if known.
String? describeStm32ConfigError(String code) {
  return _errorHints[code.trim().toUpperCase()];
}

/// STM32F4 hardware CRC32 (poly 0x04C11DB7, init 0xFFFFFFFF, no reflect,
/// no final XOR, big-endian 32-bit word packing with right zero padding).
int stm32f4Crc32(Uint8List data) {
  var crc = 0xFFFFFFFF;
  for (var i = 0; i < data.length; i += 4) {
    var word = 0;
    for (var j = 0; j < 4; j++) {
      word = (word << 8) & 0xFFFFFFFF;
      if (i + j < data.length) {
        word |= data[i + j];
      }
    }
    crc = (crc ^ word) & 0xFFFFFFFF;
    for (var bit = 0; bit < 32; bit++) {
      if ((crc & 0x80000000) != 0) {
        crc = ((crc << 1) ^ 0x04C11DB7) & 0xFFFFFFFF;
      } else {
        crc = (crc << 1) & 0xFFFFFFFF;
      }
    }
  }
  return crc & 0xFFFFFFFF;
}

/// CRC16-CCITT (poly 0x1021, init 0xFFFF) used by `uart_mux`.
int uartMuxCrc16(Uint8List data, [int start = 0, int? end]) {
  final limit = end ?? data.length;
  var crc = 0xFFFF;
  for (var i = start; i < limit; i++) {
    crc = (crc ^ (data[i] << 8)) & 0xFFFF;
    for (var bit = 0; bit < 8; bit++) {
      if ((crc & 0x8000) != 0) {
        crc = ((crc << 1) ^ 0x1021) & 0xFFFF;
      } else {
        crc = (crc << 1) & 0xFFFF;
      }
    }
  }
  return crc & 0xFFFF;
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

/// Normalizes a user-typed STM32 command. Converts `set wifi_ssid [text]` and
/// `set wifi_pass [text]` into the firmware's `*_b64` commands automatically.
String preprocessStm32Command(String rawInput) {
  final text = _stripTrailingLineEnds(rawInput).trim();
  if (text.isEmpty) return '';

  final ssidMatch = _wifiSsidPrefix.firstMatch(text);
  if (ssidMatch != null) {
    final arg = ssidMatch.group(2)?.replaceFirst(_leadingWs, '') ?? '';
    if (arg.isEmpty) return 'set wifi_ssid_b64';
    return 'set wifi_ssid_b64 ${base64Encode(utf8.encode(arg))}';
  }

  final passMatch = _wifiPassPrefix.firstMatch(text);
  if (passMatch != null) {
    final arg = passMatch.group(2)?.replaceFirst(_leadingWs, '') ?? '';
    if (arg.isEmpty) return 'set wifi_pass_b64';
    return 'set wifi_pass_b64 ${base64Encode(utf8.encode(arg))}';
  }

  return text;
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
  final out = Uint8List(totalLen);
  out[0] = kUartMuxSync0;
  out[1] = kUartMuxSync1;
  out[2] = kUartMuxVersion;
  out[3] = type & 0xFF;
  out[4] = seq & 0xFF;
  out[5] = payload.length & 0xFF;
  out[6] = (payload.length >> 8) & 0xFF;
  if (payload.isNotEmpty) {
    out.setRange(kUartMuxHeaderSize, kUartMuxHeaderSize + payload.length, payload);
  }
  final crc = uartMuxCrc16(out, 2, kUartMuxHeaderSize + payload.length);
  out[kUartMuxHeaderSize + payload.length] = crc & 0xFF;
  out[kUartMuxHeaderSize + payload.length + 1] = (crc >> 8) & 0xFF;
  return out;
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
/// a `uart_mux` `CMD_REQ` (`0x10`) frame.
Stm32EncodedCommand encodeStm32ConfigCommand(String rawInput, {int seq = 0}) {
  final stripped = _stripTrailingLineEnds(rawInput);
  if (stripped.contains('\r') || stripped.contains('\n')) {
    throw const FormatException('命令不能包含换行符');
  }
  final normalized = preprocessStm32Command(stripped);
  if (normalized.isEmpty) {
    throw const FormatException('命令内容不能为空');
  }

  String payload = normalized;
  int? crc32;
  String? crc32Hex;

  // Reuse an already-attached valid STM32F4 CRC32 suffix instead of double-wrapping.
  final star = normalized.lastIndexOf('*');
  if (star > 0 && star + 9 == normalized.length) {
    final hexPart = normalized.substring(star + 1);
    if (_hex8Pattern.hasMatch(hexPart)) {
      final prefix = normalized.substring(0, star).trimRight();
      if (prefix.isNotEmpty) {
        final expected = stm32f4Crc32(Uint8List.fromList(utf8.encode(prefix)));
        final supplied = int.parse(hexPart, radix: 16);
        if (supplied == expected) {
          payload = prefix;
          crc32 = expected;
          crc32Hex = hexPart.toUpperCase();
        }
      }
    }
  }

  if (crc32 == null || crc32Hex == null) {
    crc32 = stm32f4Crc32(Uint8List.fromList(utf8.encode(payload)));
    crc32Hex = crc32.toRadixString(16).padLeft(8, '0').toUpperCase();
  }

  final lineWithCrc = '$payload*$crc32Hex';
  if (utf8.encode(lineWithCrc).length > kStm32ConfigLineMax) {
    throw const FormatException('命令超长（超过 447 字节上限）');
  }

  final lineBytes = Uint8List.fromList(utf8.encode('$lineWithCrc\r\n'));
  final frame = encodeUartMuxFrame(
    type: kUartMuxTypeCmdReq,
    seq: seq & 0xFF,
    payload: lineBytes,
  );
  return Stm32EncodedCommand(
    payload: payload,
    crc32: crc32,
    crc32Hex: crc32Hex,
    lineWithCrc: lineWithCrc,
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

/// Streaming `uart_mux` decoder that cleanly skips interleaved non-mux bytes
/// (such as `0x59 0x53` binary IMU/navigation frames or CSV/NMEA text).
class UartMuxParser {
  Uint8List _buffer = Uint8List(0);
  int _head = 0;
  int _tail = 0;
  int _crcErrors = 0;
  int _syncDrops = 0;
  int _droppedNoiseBytes = 0;

  int get crcErrors => _crcErrors;
  int get syncDrops => _syncDrops;
  int get droppedNoiseBytes => _droppedNoiseBytes;

  void reset() {
    _head = 0;
    _tail = 0;
    _crcErrors = 0;
    _syncDrops = 0;
    _droppedNoiseBytes = 0;
    if (_buffer.length > 4096) {
      _buffer = Uint8List(0);
    }
  }

  void _append(Uint8List data) {
    final addLen = data.length;
    if (addLen == 0) return;
    final remaining = _tail - _head;
    if (_head > 0 && _buffer.length - _tail < addLen) {
      if (remaining > 0) {
        _buffer.setRange(0, remaining, _buffer, _head);
      }
      _head = 0;
      _tail = remaining;
    }
    if (_buffer.length - _tail < addLen) {
      final needed = remaining + addLen;
      final cap = math.max(kUartMuxMaxFrameSize, math.max(_buffer.length * 2, needed));
      final next = Uint8List(cap);
      if (remaining > 0) {
        next.setRange(0, remaining, _buffer, _head);
      }
      _buffer = next;
      _head = 0;
      _tail = remaining;
    }
    _buffer.setRange(_tail, _tail + addLen, data);
    _tail += addLen;
  }

  void _drop(int count) {
    _head += count;
    _syncDrops += count;
    _droppedNoiseBytes += count;
  }

  void feed(Uint8List data, void Function(UartMuxFrame frame) onFrame) {
    if (data.isEmpty) return;
    _append(data);

    while (_head < _tail) {
      final avail = _tail - _head;
      if (_buffer[_head] != kUartMuxSync0) {
        var nextSync = -1;
        for (var i = _head + 1; i < _tail; i++) {
          if (_buffer[i] == kUartMuxSync0) {
            nextSync = i;
            break;
          }
        }
        if (nextSync < 0) {
          _drop(avail);
          break;
        }
        _drop(nextSync - _head);
        continue;
      }

      if (avail < 2) break;
      if (_buffer[_head + 1] != kUartMuxSync1) {
        _drop(1);
        continue;
      }

      if (avail < kUartMuxHeaderSize) break;
      final ver = _buffer[_head + 2];
      final type = _buffer[_head + 3];
      final seq = _buffer[_head + 4];
      final payloadLen = _buffer[_head + 5] | (_buffer[_head + 6] << 8);
      if (ver != kUartMuxVersion || payloadLen > kUartMuxMaxPayload) {
        _crcErrors++;
        _drop(1);
        continue;
      }

      final frameLen = kUartMuxHeaderSize + payloadLen + kUartMuxCrcSize;
      if (avail < frameLen) break;

      final expectedCrc =
          _buffer[_head + kUartMuxHeaderSize + payloadLen] |
          (_buffer[_head + kUartMuxHeaderSize + payloadLen + 1] << 8);
      final actualCrc = uartMuxCrc16(
        _buffer,
        _head + 2,
        _head + kUartMuxHeaderSize + payloadLen,
      );
      if (actualCrc != expectedCrc) {
        _crcErrors++;
        _drop(1);
        continue;
      }

      final payload = Uint8List.fromList(
        Uint8List.sublistView(
          _buffer,
          _head + kUartMuxHeaderSize,
          _head + kUartMuxHeaderSize + payloadLen,
        ),
      );
      _head += frameLen;
      onFrame(UartMuxFrame(type: type, seq: seq, payload: payload));
    }

    if (_head >= _tail) {
      _head = 0;
      _tail = 0;
    } else if (_head > 2048) {
      final left = _tail - _head;
      _buffer.setRange(0, left, _buffer, _head);
      _head = 0;
      _tail = left;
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
    try {
      final decoded = jsonDecode(jsonText);
      if (decoded is! Map<String, dynamic>) return null;
      final lever = decoded['leverarm_m'];
      if (lever is! List || lever.length != 3) return null;
      final leverValues = <double>[];
      for (final item in lever) {
        if (item is! num || !item.isFinite) return null;
        leverValues.add(item.toDouble());
      }
      final fourG = decoded['four_g_enabled'] == true;
      final netMode = decoded['net_mode'] is String
          ? decoded['net_mode'] as String
          : (fourG ? '4g' : 'off');
      return Stm32DeviceConfig(
        ntripUrl: decoded['ntrip_url']?.toString() ?? '',
        apn: decoded['apn']?.toString() ?? '',
        fourGEnabled: fourG,
        netMode: netMode,
        mqttEnabled: decoded['mqtt_enabled'] == true,
        wifiSsid: decoded['wifi_ssid']?.toString() ?? '',
        wifiPassword: decoded['wifi_password']?.toString() ?? '',
        mqttHost: decoded['mqtt_host']?.toString() ?? '',
        mqttPort: (decoded['mqtt_port'] as num?)?.toInt() ?? 0,
        mqttUsername: decoded['mqtt_username']?.toString() ?? '',
        mqttPassword: decoded['mqtt_password']?.toString() ?? '',
        mqttTopic: decoded['mqtt_topic']?.toString() ?? '',
        mqttClientId: decoded['mqtt_client_id']?.toString() ?? '',
        mqttQos: (decoded['mqtt_qos'] as num?)?.toInt() ?? 0,
        leverarmM: leverValues,
        navRateHz: (decoded['nav_rate_hz'] as num?)?.toInt() ?? 0,
        deviceSn: decoded['device_sn']?.toString() ?? '',
        navFwVersion: decoded['nav_fw_version']?.toString() ?? '',
      );
    } catch (_) {
      return null;
    }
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
/// UTF-8 intact) and classifies STM32 configuration responses.
class Stm32ConfigResponseParser {
  static const int _maxLineBytes = 16384;

  final List<int> _lineBytes = [];
  bool _inSourcetable = false;
  int _mountCount = 0;

  void reset() {
    _lineBytes.clear();
    _inSourcetable = false;
    _mountCount = 0;
  }

  void feedBytes(
    Uint8List data,
    void Function(Stm32ConfigEvent event) onEvent,
  ) {
    for (var i = 0; i < data.length; i++) {
      final b = data[i];
      if (b == 10) {
        if (_lineBytes.isNotEmpty && _lineBytes.last == 13) {
          _lineBytes.removeLast();
        }
        if (_lineBytes.isNotEmpty) {
          final line = utf8.decode(_lineBytes, allowMalformed: true);
          _lineBytes.clear();
          final event = _classifyLine(line);
          if (event != null) onEvent(event);
        }
      } else if (_lineBytes.length < _maxLineBytes) {
        _lineBytes.add(b);
      } else {
        _lineBytes.clear();
        onEvent(
          const Stm32ConfigEvent(
            kind: Stm32ConfigEventKind.error,
            rawLine: 'ERR OVERFLOW',
            errorCode: 'OVERFLOW',
            errorHint: '单行响应超过 16 KB，已重置行缓冲',
            displayLines: ['[配置报错] ERR OVERFLOW — 单行响应超过 16 KB，已重置行缓冲'],
          ),
        );
      }
    }
  }

  Stm32ConfigEvent? _classifyLine(String rawLine) {
    final line = rawLine.trim();
    if (line.isEmpty) return null;

    if (line == 'sourcetable begin') {
      _inSourcetable = true;
      _mountCount = 0;
      return Stm32ConfigEvent(
        kind: Stm32ConfigEventKind.sourcetableBegin,
        rawLine: line,
        displayLines: const ['[源表] 开始接收 4G 源表…'],
      );
    }

    if (line.startsWith('sourcetable end OK')) {
      final parts = line.split(RegExp(r'\s+'));
      final bytesText = parts.length >= 4 ? parts[3] : '';
      final count = _mountCount;
      _inSourcetable = false;
      return Stm32ConfigEvent(
        kind: Stm32ConfigEventKind.sourcetableEndOk,
        rawLine: line,
        displayLines: [
          '[源表完成] 共解析 $count 个挂载点${bytesText.isNotEmpty ? '（原始 $bytesText B）' : ''}',
        ],
      );
    }

    if (line.startsWith('sourcetable end ERR')) {
      final parts = line.split(RegExp(r'\s+'));
      final code = parts.length >= 4 ? parts[3] : 'FETCH';
      final bytesText = parts.length >= 5 ? parts[4] : '';
      final hint = describeStm32ConfigError(code);
      _inSourcetable = false;
      return Stm32ConfigEvent(
        kind: Stm32ConfigEventKind.sourcetableEndError,
        rawLine: line,
        errorCode: code,
        errorHint: hint,
        displayLines: [
          '[源表失败] $line${hint != null ? ' — $hint' : ''}${bytesText.isNotEmpty ? '（已收 $bytesText B）' : ''}',
        ],
      );
    }

    if (_inSourcetable) {
      if (line.startsWith('STR;')) {
        final fields = line.split(';');
        final mount = fields.length > 1 ? fields[1] : '';
        if (mount.isNotEmpty) {
          _mountCount++;
          final format = fields.length > 3 ? fields[3] : '';
          final navSys = fields.length > 6 ? fields[6] : '';
          final detail = [
            if (format.isNotEmpty) format,
            if (navSys.isNotEmpty) navSys,
          ].join(' / ');
          return Stm32ConfigEvent(
            kind: Stm32ConfigEventKind.sourcetableMount,
            rawLine: line,
            mountpoint: mount,
            displayLines: [
              '  • $mount${detail.isNotEmpty ? ' ($detail)' : ''}',
            ],
          );
        }
      }
      // Omit verbose HTTP/NTRIP header lines during sourcetable streaming.
      return null;
    }

    if (line.startsWith('config ')) {
      final jsonText = line.substring(7);
      final cfg = Stm32DeviceConfig.tryParseJson(jsonText);
      if (cfg == null) {
        return Stm32ConfigEvent(
          kind: Stm32ConfigEventKind.error,
          rawLine: line,
          errorCode: 'JSON',
          errorHint: 'config JSON 解析失败',
          displayLines: ['[配置报错] config JSON 解析失败: $line'],
        );
      }
      return Stm32ConfigEvent(
        kind: Stm32ConfigEventKind.configSnapshot,
        rawLine: line,
        config: cfg,
        displayLines: cfg.formatSummaryLines(),
      );
    }

    if (line.startsWith('platform ')) {
      final value = line.substring(9).trim();
      final label = value == 'uav' ? '无人机 (uav)' : '车载 (vehicle)';
      return Stm32ConfigEvent(
        kind: Stm32ConfigEventKind.platform,
        rawLine: line,
        displayLines: ['[当前平台] $label'],
      );
    }

    final errIdx = line.indexOf(' ERR');
    if (line.startsWith('ERR') || errIdx >= 0) {
      String code = '';
      if (line.startsWith('ERR')) {
        final rest = line.substring(3).trim();
        code = rest.isEmpty ? 'ERR' : rest.split(RegExp(r'\s+')).first;
      } else {
        final rest = line.substring(errIdx + 4).trim();
        code = rest.isEmpty ? 'ERR' : rest.split(RegExp(r'\s+')).first;
      }
      final hint = describeStm32ConfigError(code);
      return Stm32ConfigEvent(
        kind: Stm32ConfigEventKind.error,
        rawLine: line,
        errorCode: code,
        errorHint: hint,
        displayLines: ['[配置报错] $line${hint != null ? ' — $hint' : ''}'],
      );
    }

    if (line.endsWith(' OK')) {
      return Stm32ConfigEvent(
        kind: Stm32ConfigEventKind.ok,
        rawLine: line,
        displayLines: ['[执行成功] $line'],
      );
    }

    return Stm32ConfigEvent(
      kind: Stm32ConfigEventKind.info,
      rawLine: line,
      displayLines: ['[配置回显] $line'],
    );
  }
}
