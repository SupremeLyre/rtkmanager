import 'dart:async';
import 'dart:ffi';
import 'dart:typed_data';

import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';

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

/// Computes standard CRC-16/XMODEM over [data] in `[start, start + length)`.
/// Computed by C++20 `rtk_core`.
int crc16Xmodem(Uint8List data, [int start = 0, int? length]) {
  final len = length ?? (data.length - start);
  if (len <= 0) return 0;
  return withRtkArena((arena) {
    final slice = (start == 0 && len == data.length)
        ? data
        : Uint8List.sublistView(data, start, start + len);
    final ptr = arena.copyUint8List(slice);
    return RtkCoreBindings.instance.xmodemCrc16(ptr, len);
  });
}

/// Maps the signed 8-bit baud code at offset `0x13` of a `BOOT` header to bps.
int mapBootHeaderBaudCode(int code) =>
    RtkCoreBindings.instance.mapBootBaudCode(code);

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

/// Parses an optional 36-byte `BOOT` header from [rawBytes] via C++20 `rtk_core`.
BootLoaderImage parseBootLoaderImage(Uint8List rawBytes) {
  return withRtkArena((arena) {
    final inspectLen = rawBytes.length < 0x40 ? rawBytes.length : 0x40;
    final ptr = inspectLen == 0
        ? nullptr.cast<Uint8>()
        : arena.copyUint8List(Uint8List.sublistView(rawBytes, 0, inspectLen));
    final infoPtr = arena.allocBytes<RtkBootHeaderInfoStruct>(
      sizeOf<RtkBootHeaderInfoStruct>(),
    );
    RtkCoreBindings.instance.parseBootHeader(ptr, inspectLen, infoPtr);
    final info = infoPtr.ref;
    if (info.hasBootHeader == 0) {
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
    return BootLoaderImage(
      hasBootHeader: true,
      headerString: RtkNativeMemory.fromNativeUtf8Fixed(info.headerString, 32),
      baudCode: info.baudCode,
      targetBaudRate: info.targetBaudRate,
      ackString: RtkNativeMemory.fromNativeUtf8Fixed(info.ackString, 32),
      versionString: RtkNativeMemory.fromNativeUtf8Fixed(info.versionString, 64),
      payload: Uint8List.sublistView(rawBytes, info.payloadOffset),
    );
  });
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
  return withRtkArena((arena) {
    final pPtr = payload.isEmpty ? nullptr : arena.copyUint8List(payload);
    final outPtr = arena.allocBytes<Uint8>(frameLength);
    final outLenPtr = arena.allocBytes<Size>(sizeOf<Size>());
    final rc = RtkCoreBindings.instance.xmodemBuild1kPacket(
      packetNumber,
      pPtr,
      payload.length,
      offset,
      length,
      useCrc ? 1 : 0,
      outPtr,
      frameLength,
      outLenPtr,
    );
    if (rc != RtkStatus.ok) {
      throw StateError('rtk_xmodem_build_1k_packet failed: $rc');
    }
    return Uint8List.fromList(outPtr.asTypedList(outLenPtr.value));
  });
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

/// XMODEM-1K (`STX`) sender backed by C++20 `RtkXmodemSm`.
class XmodemTransfer {
  XmodemTransfer(this._transport);

  final FirmwareSerialTransport _transport;
  bool _cancelRequested = false;
  void Function()? _wakeCancel;

  /// Requests immediate cancellation of an active [transmit] call.
  void cancel() {
    _cancelRequested = true;
    _wakeCancel?.call();
  }

  static XmodemStatus _statusFromCode(int code) => switch (code) {
    0 => XmodemStatus.success,
    2 => XmodemStatus.cancelledByRemote,
    3 => XmodemStatus.syncTimeout,
    4 => XmodemStatus.eotFailed,
    5 => XmodemStatus.packetRetryExceeded,
    6 => XmodemStatus.handshakeFailed,
    _ => XmodemStatus.cancelledByUser,
  };

  /// Sends [payload] over [_transport] using XMODEM-1K frames driven by C++20 `RtkXmodemSm`.
  Future<XmodemStatus> transmit(
    Uint8List payload, {
    void Function(int sent, int total)? onProgress,
    void Function(String message)? onLog,
    Duration byteTimeout = const Duration(milliseconds: 2000),
    int maxRetries = 10,
    bool padExactMultiple = false,
  }) async {
    _cancelRequested = false;
    final bindings = RtkCoreBindings.instance;
    final clock = Stopwatch()..start();
    final pollPtr = RtkNativeMemory.alloc<RtkXmodemPollResultStruct>(
      sizeOf<RtkXmodemPollResultStruct>(),
    );
    final payloadPtr = payload.isEmpty
        ? nullptr.cast<Uint8>()
        : RtkNativeMemory.alloc<Uint8>(payload.length);
    if (payload.isNotEmpty) {
      payloadPtr.asTypedList(payload.length).setRange(0, payload.length, payload);
    }
    final sm = bindings.xmodemSmCreate(
      payloadPtr,
      payload.length,
      byteTimeout.inMilliseconds,
      maxRetries,
      padExactMultiple ? 1 : 0,
    );
    RtkNativeMemory.free(payloadPtr);
    if (sm == nullptr) {
      RtkNativeMemory.free(pollPtr);
      throw StateError('Failed to create native RtkXmodemSm');
    }

    final done = Completer<XmodemStatus>();
    Timer? deadlineTimer;
    StreamSubscription<Uint8List>? rxSub;
    var pumping = false;
    var pumpAgain = false;
    var pendingCancel = false;
    final rxPending = <Uint8List>[];

    void finish(XmodemStatus status) {
      deadlineTimer?.cancel();
      deadlineTimer = null;
      if (!done.isCompleted) done.complete(status);
    }

    Future<void> pump() async {
      if (done.isCompleted) return;
      if (pumping) {
        pumpAgain = true;
        return;
      }
      pumping = true;
      try {
        do {
          pumpAgain = false;
          if (done.isCompleted) return;
          deadlineTimer?.cancel();
          deadlineTimer = null;
          final nowMs = clock.elapsedMilliseconds;

          if (pendingCancel || _cancelRequested) {
            pendingCancel = false;
            bindings.xmodemSmCancel(sm, nowMs);
          } else if (rxPending.isNotEmpty) {
            final chunks = List<Uint8List>.from(rxPending);
            rxPending.clear();
            for (final chunk in chunks) {
              if (chunk.isEmpty) continue;
              final p = RtkNativeMemory.alloc<Uint8>(chunk.length);
              try {
                p.asTypedList(chunk.length).setRange(0, chunk.length, chunk);
                bindings.xmodemSmFeedRx(sm, p, chunk.length, nowMs);
              } finally {
                RtkNativeMemory.free(p);
              }
            }
          } else {
            bindings.xmodemSmStep(sm, nowMs);
          }

          if (bindings.xmodemSmPoll(sm, pollPtr) != RtkStatus.ok) {
            finish(XmodemStatus.cancelledByUser);
            return;
          }
          final p = pollPtr.ref;

          if (p.logCount > 0 && p.logBuf != nullptr) {
            for (var i = 0; i < p.logCount; i++) {
              onLog?.call(
                RtkNativeMemory.fromNativeCStr(
                  p.logBuf + p.logOffsets[i],
                  p.logLengths[i],
                ),
              );
            }
          }

          if (p.hasProgress != 0) {
            onProgress?.call(p.progressSent, p.progressTotal);
          }

          if (p.actionCount > 0 && p.actions != nullptr) {
            for (var i = 0; i < p.actionCount; i++) {
              final act = p.actions[i];
              switch (act.kind) {
                case RtkFwActionType.flushInput:
                  await _transport.flushInput();
                case RtkFwActionType.drainTx:
                  await _transport.drainTx();
                case RtkFwActionType.write:
                  if (act.length > 0 && p.txBuf != nullptr) {
                    final frame = Uint8List.fromList(
                      (p.txBuf + act.offset).asTypedList(act.length),
                    );
                    await _transport.write(frame);
                  }
              }
            }
          }

          if (p.finished != 0) {
            finish(_statusFromCode(p.statusCode));
            return;
          }

          if (p.hasDeadline != 0 && !pumpAgain && rxPending.isEmpty && !_cancelRequested) {
            final waitMs = p.nextDeadlineMs - clock.elapsedMilliseconds;
            deadlineTimer = Timer(
              Duration(milliseconds: waitMs > 0 ? waitMs : 0),
              () => unawaited(pump()),
            );
          }
        } while (pumpAgain || rxPending.isNotEmpty || pendingCancel || _cancelRequested);
      } finally {
        pumping = false;
      }
    }

    _wakeCancel = () {
      pendingCancel = true;
      deadlineTimer?.cancel();
      deadlineTimer = null;
      unawaited(pump());
    };

    rxSub = _transport.rxStream.listen(
      (chunk) {
        if (chunk.isEmpty || done.isCompleted) return;
        rxPending.add(chunk);
        unawaited(pump());
      },
      onError: (_) => cancel(),
    );

    try {
      await pump();
      return await done.future;
    } finally {
      _wakeCancel = null;
      deadlineTimer?.cancel();
      deadlineTimer = null;
      unawaited(rxSub.cancel());
      bindings.xmodemSmDestroy(sm);
      RtkNativeMemory.free(pollPtr);
    }
  }
}
