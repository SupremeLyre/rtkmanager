import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

/// XMODEM-1K frame start byte (1024-byte payload).
const int kXmodemStx = 0x02;

/// End of transmission.
const int kXmodemEot = 0x04;

/// Positive acknowledgement.
const int kXmodemAck = 0x06;

/// Negative acknowledgement (also selects 8-bit checksum mode at handshake).
const int kXmodemNak = 0x15;

/// Cancel transmission.
const int kXmodemCan = 0x18;

/// XMODEM EOF padding byte.
const int kXmodemCtrlZ = 0x1A;

/// Handshake byte `'C'` requesting CRC-16/XMODEM mode.
const int kXmodemCrcRequest = 0x43;

/// Fixed payload size used by PISA's XMODEM-1K implementation.
const int kXmodemBlockSize = 1024;

/// Size in bytes of the optional `BOOT` encapsulation header on loader images.
const int kBootHeaderLength = 36;

/// Maximum allowed file size (16 MiB) for loader and firmware package files.
const int kMaxFirmwareFileBytes = 16 * 1024 * 1024;

/// Default ROM bootloader baud rate used during stage 1 handshake and transfer.
const int kDefaultRomBaudRate = 115200;

/// Standard CRC-16/XMODEM lookup table (poly 0x1021, init 0x0000, non-reflected).
final Uint16List _crc16Table = _buildCrc16Table();

Uint16List _buildCrc16Table() {
  final table = Uint16List(256);
  for (var i = 0; i < 256; i++) {
    var crc = i << 8;
    for (var bit = 0; bit < 8; bit++) {
      if ((crc & 0x8000) != 0) {
        crc = ((crc << 1) ^ 0x1021) & 0xFFFF;
      } else {
        crc = (crc << 1) & 0xFFFF;
      }
    }
    table[i] = crc;
  }
  return table;
}

/// Computes standard CRC-16/XMODEM over [data] in `[start, start + length)`.
///
/// Matches PISA's `0x140008bf0` / lookup table `0x140464620` (poly `0x1021`,
/// initial value `0x0000`, no reflection, no final XOR).
int crc16Xmodem(Uint8List data, [int start = 0, int? length]) {
  final len = length ?? (data.length - start);
  var crc = 0;
  final end = start + len;
  for (var i = start; i < end; i++) {
    final index = ((crc >> 8) & 0xFF) ^ data[i];
    crc = ((crc << 8) & 0xFFFF) ^ _crc16Table[index];
  }
  return crc;
}

/// Maps the signed 8-bit baud code at offset `0x13` of a `BOOT` header to bps.
int mapBootHeaderBaudCode(int code) => switch (code) {
  1 => 230400,
  2 => 460800,
  6 => 3000000,
  12 => 6000000,
  24 => 12000000,
  _ => kDefaultRomBaudRate,
};

/// Parsed representation of a stage-2 bootloader/utility image.
class BootLoaderImage {
  const BootLoaderImage({
    required this.hasBootHeader,
    required this.headerString,
    required this.baudCode,
    required this.targetBaudRate,
    required this.ackString,
    required this.versionString,
    required this.payload,
  });

  /// Whether the file begins with the 4-byte ASCII magic `"BOOT"`.
  final bool hasBootHeader;

  /// Null-terminated ROM handshake header string from offset `0x04..0x12`.
  final String? headerString;

  /// Raw signed 8-bit baud code from offset `0x13`.
  final int? baudCode;

  /// Stage-2 baud rate derived from [baudCode].
  final int? targetBaudRate;

  /// Null-terminated stage-2 CLI prompt string from offset `0x14..0x23`.
  final String? ackString;

  /// Printable ASCII version string read starting at offset `0x24` (up to `0x40`).
  final String versionString;

  /// Payload bytes transmitted to the ROM bootloader over XMODEM-1K.
  final Uint8List payload;
}

String _readNullTerminatedAscii(Uint8List bytes, int start, int end) {
  final limit = end < bytes.length ? end : bytes.length;
  final codes = <int>[];
  for (var i = start; i < limit; i++) {
    final byte = bytes[i];
    if (byte == 0) break;
    codes.add(byte);
  }
  return String.fromCharCodes(codes);
}

String _readVersionAscii(Uint8List bytes, int start, int end) {
  final limit = end < bytes.length ? end : bytes.length;
  final codes = <int>[];
  for (var i = start; i < limit; i++) {
    final byte = bytes[i];
    if (byte == 0) break;
    if (byte < 0x20 || byte > 0x7E) {
      return '';
    }
    codes.add(byte);
  }
  return String.fromCharCodes(codes);
}

/// Parses an optional 36-byte `BOOT` header from [rawBytes].
///
/// Layout observed in PISA (`CDownloadFirmware::init`):
/// - `0x00..0x03`: `"BOOT"` magic
/// - `0x04..0x12`: null-terminated ROM sync header string
/// - `0x13`: signed int8 stage-2 baud code
/// - `0x14..0x23`: null-terminated stage-2 CLI prompt string
/// - `0x24..EOF`: bare loader payload
BootLoaderImage parseBootLoaderImage(Uint8List rawBytes) {
  final hasHeader =
      rawBytes.length >= kBootHeaderLength &&
      rawBytes[0] == 0x42 && // 'B'
      rawBytes[1] == 0x4F && // 'O'
      rawBytes[2] == 0x4F && // 'O'
      rawBytes[3] == 0x54; // 'T'

  if (!hasHeader) {
    return BootLoaderImage(
      hasBootHeader: false,
      headerString: null,
      baudCode: null,
      targetBaudRate: null,
      ackString: null,
      versionString: '',
      payload: rawBytes,
    );
  }

  final headerString = _readNullTerminatedAscii(rawBytes, 0x04, 0x13);
  final baudCode = ByteData.sublistView(rawBytes).getInt8(0x13);
  final targetBaudRate = mapBootHeaderBaudCode(baudCode);
  final ackString = _readNullTerminatedAscii(rawBytes, 0x14, kBootHeaderLength);
  final versionString = _readVersionAscii(rawBytes, kBootHeaderLength, 0x40);
  final payload = Uint8List.sublistView(rawBytes, kBootHeaderLength);

  return BootLoaderImage(
    hasBootHeader: true,
    headerString: headerString,
    baudCode: baudCode,
    targetBaudRate: targetBaudRate,
    ackString: ackString,
    versionString: versionString,
    payload: payload,
  );
}

/// Builds a single XMODEM-1K frame (`STX`).
///
/// Uses PISA's exact padding convention: the 1024-byte data area is zero-filled,
/// remaining bytes are copied in, and if [length] < 1024 a single `CTRL-Z`
/// (`0x1A`) byte is placed immediately after the last valid byte.
Uint8List buildXmodem1kPacket({
  required int packetNumber,
  required Uint8List payload,
  required int offset,
  required int length,
  required bool useCrc,
}) {
  if (length < 0 || length > kXmodemBlockSize) {
    throw RangeError.range(length, 0, kXmodemBlockSize, 'length');
  }
  if (offset < 0 || offset + length > payload.length) {
    throw RangeError(
      'Packet slice [$offset, ${offset + length}) exceeds payload length ${payload.length}',
    );
  }

  final frameLength = useCrc ? kXmodemBlockSize + 5 : kXmodemBlockSize + 4;
  final frame = Uint8List(frameLength);
  final pktNum = packetNumber & 0xFF;

  frame[0] = kXmodemStx;
  frame[1] = pktNum;
  frame[2] = (~pktNum) & 0xFF;

  if (length > 0) {
    frame.setRange(3, 3 + length, payload, offset);
  }
  if (length < kXmodemBlockSize) {
    frame[3 + length] = kXmodemCtrlZ;
  }

  if (useCrc) {
    final crc = crc16Xmodem(frame, 3, kXmodemBlockSize);
    frame[3 + kXmodemBlockSize] = (crc >> 8) & 0xFF;
    frame[4 + kXmodemBlockSize] = crc & 0xFF;
  } else {
    var sum = 0;
    for (var i = 3; i < 3 + kXmodemBlockSize; i++) {
      sum = (sum + frame[i]) & 0xFF;
    }
    frame[3 + kXmodemBlockSize] = sum;
  }

  return frame;
}

/// Abstract serial transport used by [XmodemTransfer] and firmware update engine.
abstract interface class FirmwareSerialTransport {
  Stream<Uint8List> get rxStream;
  int get initialBaudRate;
  int get currentBaudRate;
  Future<void> write(Uint8List data);
  Future<void> drainTx();
  Future<void> flushInput();
  Future<void> setBaudRate(int baudRate);
}

/// Result codes matching PISA's `CXmodem` return values (plus user cancellation).
enum XmodemStatus {
  success(0, 'XMODEM 传输成功'),
  cancelledByRemote(2, '远端发送 CAN 取消传输'),
  syncTimeout(3, '等待 XMODEM 握手字节超时'),
  eotFailed(4, '发送 EOT 未收到 ACK 确认'),
  packetRetryExceeded(5, '数据包重传次数超限'),
  handshakeFailed(6, 'XMODEM 握手失败'),
  cancelledByUser(7, '用户取消传输');

  const XmodemStatus(this.code, this.description);

  final int code;
  final String description;

  bool get isSuccess => this == XmodemStatus.success;
}

/// XMODEM-1K (`STX`) sender supporting CRC-16/XMODEM and 8-bit checksum modes.
class XmodemTransfer {
  XmodemTransfer(this._transport);

  static final Uint8List _byteAck = Uint8List.fromList([kXmodemAck]);
  static final Uint8List _byteEot = Uint8List.fromList([kXmodemEot]);
  static final Uint8List _byteCan = Uint8List.fromList([kXmodemCan]);

  final FirmwareSerialTransport _transport;
  final Queue<int> _rxQueue = Queue<int>();
  StreamSubscription<Uint8List>? _rxSubscription;
  Completer<int?>? _waiter;
  bool _cancelled = false;

  /// Requests immediate cancellation of an active [transmit] call.
  void cancel() {
    _cancelled = true;
    final waiter = _waiter;
    if (waiter != null && !waiter.isCompleted) {
      _waiter = null;
      waiter.complete(null);
    }
  }

  void _onRxData(Uint8List chunk) {
    if (chunk.isEmpty) return;
    final waiter = _waiter;
    if (waiter != null && !waiter.isCompleted) {
      _waiter = null;
      for (var i = 1; i < chunk.length; i++) {
        _rxQueue.addLast(chunk[i]);
      }
      waiter.complete(chunk[0]);
      return;
    }
    for (final byte in chunk) {
      _rxQueue.addLast(byte);
    }
  }

  Future<int?> _readByte(Duration timeout) {
    if (_cancelled) return Future<int?>.value(null);
    if (_rxQueue.isNotEmpty) {
      return Future<int?>.value(_rxQueue.removeFirst());
    }

    final completer = Completer<int?>();
    _waiter = completer;
    Timer? timer;
    timer = Timer(timeout, () {
      if (identical(_waiter, completer)) {
        _waiter = null;
      }
      if (!completer.isCompleted) {
        completer.complete(null);
      }
    });
    return completer.future.whenComplete(() {
      timer?.cancel();
      if (identical(_waiter, completer)) {
        _waiter = null;
      }
    });
  }

  Future<void> _sendAbortCanSequence() async {
    for (var i = 0; i < 3; i++) {
      await _transport.write(_byteCan);
      await _transport.drainTx();
    }
  }

  Future<void> _sendAck() async {
    await _transport.write(_byteAck);
    await _transport.drainTx();
  }

  /// Sends [payload] over [_transport] using XMODEM-1K frames.
  Future<XmodemStatus> transmit(
    Uint8List payload, {
    void Function(int sent, int total)? onProgress,
    void Function(String message)? onLog,
    Duration byteTimeout = const Duration(milliseconds: 2000),
    int maxRetries = 10,
    bool padExactMultiple = false,
  }) async {
    _cancelled = false;
    _rxQueue.clear();
    _waiter = null;
    _rxSubscription = _transport.rxStream.listen(
      _onRxData,
      onError: (_) => cancel(),
    );

    try {
      await _transport.flushInput();
      _rxQueue.clear();

      // 1. Handshake negotiation: wait for 'C' (CRC-16), NAK (checksum), or CAN.
      bool? useCrc;
      for (var attempt = 0; attempt < maxRetries; attempt++) {
        if (_cancelled) {
          await _sendAbortCanSequence();
          return XmodemStatus.cancelledByUser;
        }
        if (attempt > 0) {
          onLog?.call('XMODEM 握手重试 ($attempt/$maxRetries)');
        }

        final byte = await _readByte(byteTimeout);
        if (_cancelled) {
          await _sendAbortCanSequence();
          return XmodemStatus.cancelledByUser;
        }
        if (byte == null) {
          await _sendAbortCanSequence();
          return XmodemStatus.syncTimeout;
        }
        if (byte == kXmodemCrcRequest) {
          useCrc = true;
          onLog?.call('XMODEM 协商模式: CRC-16 (1K)');
          break;
        }
        if (byte == kXmodemNak) {
          useCrc = false;
          onLog?.call('XMODEM 协商模式: 8位校验和 (1K)');
          break;
        }
        if (byte == kXmodemCan) {
          await _sendAck();
          return XmodemStatus.cancelledByRemote;
        }
      }

      if (useCrc == null) {
        return XmodemStatus.handshakeFailed;
      }

      // 2. Transmit 1024-byte STX blocks.
      var packetNumber = 1;
      var offset = 0;
      final sendEmptyTrailer = payload.isEmpty || padExactMultiple;

      while (offset < payload.length ||
          (sendEmptyTrailer && offset == payload.length)) {
        final remaining = payload.length - offset;
        final chunkLen = remaining > kXmodemBlockSize
            ? kXmodemBlockSize
            : (remaining < 0 ? 0 : remaining);
        final frame = buildXmodem1kPacket(
          packetNumber: packetNumber,
          payload: payload,
          offset: offset,
          length: chunkLen,
          useCrc: useCrc,
        );

        var acked = false;
        for (var attempt = 0; attempt < maxRetries; attempt++) {
          if (_cancelled) {
            await _sendAbortCanSequence();
            return XmodemStatus.cancelledByUser;
          }
          _rxQueue.clear();
          await _transport.write(frame);

          final response = await _readByte(byteTimeout);
          if (_cancelled) {
            await _sendAbortCanSequence();
            return XmodemStatus.cancelledByUser;
          }
          if (response == kXmodemAck) {
            acked = true;
            break;
          }
          if (response == kXmodemCan) {
            await _sendAck();
            return XmodemStatus.cancelledByRemote;
          }
          onLog?.call(
            'XMODEM 第 $packetNumber 帧未确认 (${response == null ? '超时' : '0x${response.toRadixString(16).toUpperCase().padLeft(2, '0')}'})，重试 ${attempt + 1}/$maxRetries',
          );
        }

        if (!acked) {
          await _sendAbortCanSequence();
          return XmodemStatus.packetRetryExceeded;
        }

        offset += chunkLen;
        packetNumber = (packetNumber + 1) & 0xFF;
        final reportedSent = offset > payload.length ? payload.length : offset;
        onProgress?.call(reportedSent, payload.length);

        if (chunkLen == 0) {
          break;
        }
        if (!sendEmptyTrailer && offset >= payload.length) {
          break;
        }
        if (sendEmptyTrailer &&
            chunkLen < kXmodemBlockSize &&
            offset >= payload.length) {
          break;
        }
      }

      // 3. End of transmission (EOT).
      for (var attempt = 0; attempt < maxRetries; attempt++) {
        if (_cancelled) {
          await _sendAbortCanSequence();
          return XmodemStatus.cancelledByUser;
        }
        if (attempt > 0) {
          onLog?.call('XMODEM EOT 重试 ($attempt/$maxRetries)');
        }
        await _transport.write(_byteEot);
        await _transport.drainTx();

        final response = await _readByte(byteTimeout);
        if (_cancelled) {
          await _sendAbortCanSequence();
          return XmodemStatus.cancelledByUser;
        }
        if (response == kXmodemAck) {
          return XmodemStatus.success;
        }
        if (response == null) {
          return XmodemStatus.eotFailed;
        }
      }

      return XmodemStatus.eotFailed;
    } finally {
      _waiter = null;
      final sub = _rxSubscription;
      _rxSubscription = null;
      if (sub != null) {
        unawaited(sub.cancel());
      }
    }
  }
}
