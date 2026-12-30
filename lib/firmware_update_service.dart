import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'serial_service.dart';
import 'xmodem_transfer.dart';

/// Standard GNSS chip presets matching PISA's bootloader UI configuration.
enum FirmwareChipPreset {
  autoFromBoot('自动 (BOOT 头)', null, null, null),
  delos('Delos', 'DLS', 'Delos >', 460800),
  panda('Panda', 'P^D', 'TA6000 >', 115200),
  iolcus('Iolcus', 'I0L', 'IOLCUS >', 115200),
  custom('自定义', '', '', 115200);

  const FirmwareChipPreset(
    this.label,
    this.defaultHeader,
    this.defaultAck,
    this.defaultBaudRate,
  );

  final String label;
  final String? defaultHeader;
  final String? defaultAck;
  final int? defaultBaudRate;
}

/// Update command mode corresponding to PISA's radio buttons (plus custom CLI).
enum FirmwareUpdateMode {
  receiverFirmware('接收机固件 (xmodem pkg)', 'xmodem pkg'),
  authorizationFile('授权文件 (xmodem auth)', 'xmodem auth'),
  customCommand('自定义命令', 'xmodem pkg');

  const FirmwareUpdateMode(this.label, this.defaultCommand);

  final String label;
  final String defaultCommand;
}

/// The 7-step firmware update state machine modeled after PISA.
enum FirmwareUpdateStep {
  idle(0, '空闲'),
  waitReset(1, '等待复位与 ROM 握手'),
  transferLoader(2, '传输二阶段 Loader'),
  waitLoaderStart(3, '切高速波特率并等待提示符'),
  waitPkgPrompt(4, '等待进入 XMODEM 接收'),
  transferPackage(5, '传输固件包'),
  waitFlash(6, '等待芯片擦写 Flash'),
  finish(7, '升级完成');

  const FirmwareUpdateStep(this.value, this.label);

  final int value;
  final String label;
}

/// Configurable timings for [FirmwareUpdateEngine].
///
/// Default values strictly match PISA's `CDownloadFirmware` and `CXmodem`.
class FirmwareUpdateTimings {
  const FirmwareUpdateTimings({
    this.tickInterval = const Duration(milliseconds: 10),
    this.autoResetPeriodTicks = 100,
    this.autoResetBurstTicks = 3,
    this.loaderStartDelayTicks = 100,
    this.promptWindowTicks = 20,
    this.maxPromptRetries = 10,
    this.waitXmodemTimeoutTicks = 200,
    this.flashTimeoutTicks = 30000,
    this.flashProgressReportTicks = 100,
    this.xmodemByteTimeout = const Duration(milliseconds: 2000),
    this.xmodemMaxRetries = 10,
    this.romBaudRate = kDefaultRomBaudRate,
  });

  final Duration tickInterval;
  final int autoResetPeriodTicks;
  final int autoResetBurstTicks;
  final int loaderStartDelayTicks;
  final int promptWindowTicks;
  final int maxPromptRetries;
  final int waitXmodemTimeoutTicks;
  final int flashTimeoutTicks;
  final int flashProgressReportTicks;
  final Duration xmodemByteTimeout;
  final int xmodemMaxRetries;
  final int romBaudRate;
}

/// Parameters for a single firmware update execution.
class FirmwareUpdateConfig {
  const FirmwareUpdateConfig({
    required this.loaderBytes,
    required this.firmwareBytes,
    this.chipPreset = FirmwareChipPreset.autoFromBoot,
    this.headerString = '',
    this.ackString = '',
    this.fallbackTargetBaudRate = kDefaultRomBaudRate,
    this.autoResetEnabled = false,
    this.autoResetCommand = r'$KMDSOFTRST',
    this.blCommand = 'xmodem pkg',
    this.mode = FirmwareUpdateMode.receiverFirmware,
    this.authCode = '',
    this.padExactMultiple = false,
  });

  final Uint8List loaderBytes;
  final Uint8List firmwareBytes;
  final FirmwareChipPreset chipPreset;
  final String headerString;
  final String ackString;
  final int fallbackTargetBaudRate;
  final bool autoResetEnabled;
  final String autoResetCommand;
  final String blCommand;
  final FirmwareUpdateMode mode;
  final String authCode;
  final bool padExactMultiple;
}

/// Snapshot emitted whenever the update state machine advances.
class FirmwareUpdateProgress {
  const FirmwareUpdateProgress({
    required this.step,
    required this.percent,
    required this.dwellMs,
    this.statusMessage,
  });

  final FirmwareUpdateStep step;
  final int percent;
  final int dwellMs;
  final String? statusMessage;
}

/// Final outcome returned by [FirmwareUpdateEngine.run].
class FirmwareUpdateResult {
  const FirmwareUpdateResult({
    required this.succeeded,
    required this.cancelled,
    required this.finalStep,
    required this.finalPercent,
    this.errorMessage,
    this.parsedBootLoader,
  });

  final bool succeeded;
  final bool cancelled;
  final FirmwareUpdateStep finalStep;
  final int finalPercent;
  final String? errorMessage;
  final BootLoaderImage? parsedBootLoader;
}

/// Formats a raw serial RX/TX byte buffer for PISA-style monitor output.
String formatSerialMonitorBytes(Uint8List data, {required bool isSend}) {
  if (!isSend && data.length == 1) {
    final byte = data[0];
    final label = switch (byte) {
      0x02 => 'STX',
      0x04 => 'EOT',
      0x06 => 'ACK',
      0x15 => 'NAK',
      0x18 => 'CAN',
      0x1A => 'CTRLZ',
      _ => '0x${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}',
    };
    return '[Recv]1Byte: $label';
  }

  final prefix = isSend ? '[Send]' : '[Recv]';
  final previewLen = math.min(data.length, 8);
  final preview = StringBuffer();
  for (var i = 0; i < previewLen; i++) {
    final byte = data[i];
    if (byte >= 0x20 && byte <= 0x7E) {
      preview.writeCharCode(byte);
    } else {
      preview.write(
        '\\x${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}',
      );
    }
  }
  if (data.length > 8) {
    preview.write('...');
  }
  return '$prefix${data.length}Bytes: $preview';
}

/// Adapts an open [SerialService] to [FirmwareSerialTransport].
class SerialServiceFirmwareTransport implements FirmwareSerialTransport {
  SerialServiceFirmwareTransport(
    this._service, {
    required bool ownsService,
    this.onMonitor,
  }) : _ownsService = ownsService,
       initialBaudRate = _service.baudRate,
       _currentBaudRate = _service.baudRate {
    final locked = _service.acquireFirmwareUpdateLock(
      _handleRx,
      onError: _handleError,
    );
    if (!locked) {
      throw StateError('无法锁定串口进行固件升级（串口未打开或正在升级中）');
    }
  }

  final SerialService _service;
  final bool _ownsService;
  final void Function(String line)? onMonitor;
  final StreamController<Uint8List> _rxController =
      StreamController<Uint8List>.broadcast();

  @override
  final int initialBaudRate;

  int _currentBaudRate;
  bool _disposed = false;

  @override
  int get currentBaudRate => _currentBaudRate;

  @override
  Stream<Uint8List> get rxStream => _rxController.stream;

  void _handleRx(Uint8List data) {
    if (_disposed || _rxController.isClosed) return;
    onMonitor?.call(formatSerialMonitorBytes(data, isSend: false));
    _rxController.add(data);
  }

  void _handleError(Object error) {
    if (_disposed || _rxController.isClosed) return;
    _rxController.addError(error);
  }

  @override
  Future<void> write(Uint8List data) async {
    if (_disposed) return;
    _service.writeBlocking(data);
    onMonitor?.call(formatSerialMonitorBytes(data, isSend: true));
  }

  @override
  Future<void> drainTx() async {
    if (_disposed) return;
    _service.drainTx();
  }

  @override
  Future<void> flushInput() async {
    if (_disposed) return;
    _service.flushInput();
  }

  @override
  Future<void> setBaudRate(int baudRate) async {
    if (_disposed) return;
    if (_currentBaudRate == baudRate) return;
    _service.setBaudRate(baudRate);
    _currentBaudRate = baudRate;
    onMonitor?.call('[Baud]$baudRate');
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _service.releaseFirmwareUpdateLock();
    if (_ownsService) {
      try {
        _service.close(force: true);
      } catch (_) {}
      _service.dispose();
    }
    await _rxController.close();
  }
}

/// Core 7-step firmware update state machine replicating PISA's update protocol.
class FirmwareUpdateEngine {
  FirmwareUpdateEngine(
    this._transport, {
    this.timings = const FirmwareUpdateTimings(),
    this.onProgress,
    this.onLog,
  });

  static const String _xmodemReadyPrompt = 'Waiting for XMODEM transfer ...';
  static const String _flashSuccessText = 'Download and flash success';
  static const String _flashFailedText = 'Download and flash failed';
  static const String _flashXmodemErrorText = 'Error XMODEM';

  final FirmwareSerialTransport _transport;
  final FirmwareUpdateTimings timings;
  final void Function(FirmwareUpdateProgress progress)? onProgress;
  final void Function(String message)? onLog;

  bool _cancelled = false;
  XmodemTransfer? _activeXmodem;

  /// Requests cancellation as soon as possible, including interrupting XMODEM waits.
  void cancel() {
    _cancelled = true;
    _activeXmodem?.cancel();
  }

  Future<bool> _delayTick() async {
    if (_cancelled) return false;
    await Future<void>.delayed(timings.tickInterval);
    return !_cancelled;
  }

  String _formatSeconds(int dwellMs) => (dwellMs / 1000.0).toStringAsFixed(2);

  /// Runs the complete two-stage firmware update sequence.
  Future<FirmwareUpdateResult> run(FirmwareUpdateConfig config) async {
    _cancelled = false;
    _activeXmodem = null;

    // Pre-flight validation.
    if (config.mode == FirmwareUpdateMode.authorizationFile &&
        config.authCode != 'auth') {
      return const FirmwareUpdateResult(
        succeeded: false,
        cancelled: false,
        finalStep: FirmwareUpdateStep.idle,
        finalPercent: 0,
        errorMessage: '授权码校验失败，请输入正确的授权码',
      );
    }

    if (config.loaderBytes.isEmpty) {
      return const FirmwareUpdateResult(
        succeeded: false,
        cancelled: false,
        finalStep: FirmwareUpdateStep.idle,
        finalPercent: 0,
        errorMessage: 'Loader 文件为空，无法开始升级',
      );
    }
    if (config.loaderBytes.length > kMaxFirmwareFileBytes) {
      return const FirmwareUpdateResult(
        succeeded: false,
        cancelled: false,
        finalStep: FirmwareUpdateStep.idle,
        finalPercent: 0,
        errorMessage: 'Loader 文件超过 16 MiB 上限',
      );
    }
    if (config.firmwareBytes.isEmpty) {
      return const FirmwareUpdateResult(
        succeeded: false,
        cancelled: false,
        finalStep: FirmwareUpdateStep.idle,
        finalPercent: 0,
        errorMessage: '固件包文件为空，无法开始升级',
      );
    }
    if (config.firmwareBytes.length > kMaxFirmwareFileBytes) {
      return const FirmwareUpdateResult(
        succeeded: false,
        cancelled: false,
        finalStep: FirmwareUpdateStep.idle,
        finalPercent: 0,
        errorMessage: '固件包文件超过 16 MiB 上限',
      );
    }

    final bootImage = parseBootLoaderImage(config.loaderBytes);
    final effectiveHeader = bootImage.hasBootHeader
        ? (bootImage.headerString ?? '')
        : config.headerString;
    final effectiveAck = bootImage.hasBootHeader
        ? (bootImage.ackString ?? '')
        : config.ackString;
    final effectiveTargetBaud = bootImage.hasBootHeader
        ? (bootImage.targetBaudRate ?? timings.romBaudRate)
        : config.fallbackTargetBaudRate;
    final blCommand = config.blCommand.trim();
    final autoResetCmd = config.autoResetCommand.trim();

    if (effectiveHeader.isEmpty) {
      return FirmwareUpdateResult(
        succeeded: false,
        cancelled: false,
        finalStep: FirmwareUpdateStep.idle,
        finalPercent: 0,
        errorMessage: '缺少 ROM 握手头 (Header)',
        parsedBootLoader: bootImage,
      );
    }
    if (effectiveAck.isEmpty) {
      return FirmwareUpdateResult(
        succeeded: false,
        cancelled: false,
        finalStep: FirmwareUpdateStep.idle,
        finalPercent: 0,
        errorMessage: '缺少二阶段提示符 (Ack)',
        parsedBootLoader: bootImage,
      );
    }
    if (blCommand.isEmpty) {
      return FirmwareUpdateResult(
        succeeded: false,
        cancelled: false,
        finalStep: FirmwareUpdateStep.idle,
        finalPercent: 0,
        errorMessage: '缺少二阶段烧录命令 (BL Cmd)',
        parsedBootLoader: bootImage,
      );
    }

    final rxText = StringBuffer();
    var captureText = true;
    Object? rxError;
    final rxSubscription = _transport.rxStream.listen(
      (chunk) {
        if (!captureText || chunk.isEmpty) return;
        rxText.write(latin1.decode(chunk));
      },
      onError: (Object error) {
        rxError ??= error;
        _activeXmodem?.cancel();
      },
    );

    var currentStep = FirmwareUpdateStep.idle;
    var currentPercent = 0;
    final stepWatch = Stopwatch()..start();

    int takeDwellMs() {
      final ms = stepWatch.elapsedMilliseconds;
      stepWatch.reset();
      stepWatch.start();
      return ms;
    }

    void emitProgress(
      FirmwareUpdateStep step,
      int percent,
      int dwellMs, {
      String? statusMessage,
    }) {
      currentStep = step;
      currentPercent = percent.clamp(0, 100);
      onProgress?.call(
        FirmwareUpdateProgress(
          step: step,
          percent: currentPercent,
          dwellMs: dwellMs,
          statusMessage: statusMessage,
        ),
      );
    }

    FirmwareUpdateResult cancelledResult() {
      onLog?.call('升级已取消');
      return FirmwareUpdateResult(
        succeeded: false,
        cancelled: true,
        finalStep: currentStep,
        finalPercent: currentPercent,
        errorMessage: '用户取消升级',
        parsedBootLoader: bootImage,
      );
    }

    FirmwareUpdateResult failResult(String message) {
      onLog?.call(message);
      return FirmwareUpdateResult(
        succeeded: false,
        cancelled: false,
        finalStep: currentStep,
        finalPercent: currentPercent,
        errorMessage: message,
        parsedBootLoader: bootImage,
      );
    }

    try {
      final headerBytes = Uint8List.fromList(latin1.encode(effectiveHeader));
      final resetBytes = autoResetCmd.isEmpty
          ? null
          : Uint8List.fromList(latin1.encode('$autoResetCmd\r\n'));

      if (bootImage.hasBootHeader) {
        onLog?.call(
          '解析到 BOOT 头: header="$effectiveHeader", baud=$effectiveTargetBaud, ack="$effectiveAck"'
          '${bootImage.versionString.isNotEmpty ? ', version="${bootImage.versionString}"' : ''}, payload=${bootImage.payload.length} B',
        );
      }

      // Step 1: Wait for reset and ROM handshake ("CCC").
      await _transport.setBaudRate(timings.romBaudRate);
      await _transport.flushInput();
      rxText.clear();
      captureText = true;
      stepWatch.reset();
      stepWatch.start();
      emitProgress(
        FirmwareUpdateStep.waitReset,
        0,
        0,
        statusMessage: '1. 等待复位与 ROM 握手 ("$effectiveHeader" → "CCC")',
      );
      onLog?.call('1. 等待复位与 ROM 握手');

      var tick = 0;
      while (!_cancelled) {
        if (rxError != null) {
          return failResult('串口通信异常: $rxError');
        }
        tick++;
        final useAutoReset =
            config.autoResetEnabled &&
            resetBytes != null &&
            (tick % timings.autoResetPeriodTicks) < timings.autoResetBurstTicks;
        if (useAutoReset) {
          await _transport.setBaudRate(_transport.initialBaudRate);
          await _transport.write(resetBytes);
          if ((tick % timings.autoResetPeriodTicks) ==
              timings.autoResetBurstTicks - 1) {
            await _transport.drainTx();
            await _transport.setBaudRate(timings.romBaudRate);
          }
        } else {
          await _transport.write(headerBytes);
        }

        if (rxText.toString().contains('CCC')) {
          break;
        }

        if (rxText.length > 1024) {
          final tail = rxText.toString();
          rxText
            ..clear()
            ..write(tail.substring(tail.length - 4));
        }

        if (!await _delayTick()) {
          if (rxError != null) {
            return failResult('串口通信异常: $rxError');
          }
          return cancelledResult();
        }
      }

      if (rxError != null) {
        return failResult('串口通信异常: $rxError');
      }
      if (_cancelled) {
        return cancelledResult();
      }

      await _transport.setBaudRate(timings.romBaudRate);
      final step1Dwell = takeDwellMs();

      // Step 2: Transfer stage-2 loader over XMODEM-1K (5% -> 15%).
      captureText = false;
      rxText.clear();
      emitProgress(
        FirmwareUpdateStep.transferLoader,
        5,
        step1Dwell,
        statusMessage:
            '2. 检测到 CCC，开始传输 Loader (${bootImage.payload.length} B)，耗时 ${_formatSeconds(step1Dwell)}s',
      );
      onLog?.call(
        '2. 检测到 CCC，传输 Loader，耗时 ${_formatSeconds(step1Dwell)}s',
      );

      final loaderXmodem = XmodemTransfer(_transport);
      _activeXmodem = loaderXmodem;
      final loaderStatus = await loaderXmodem.transmit(
        bootImage.payload,
        byteTimeout: timings.xmodemByteTimeout,
        maxRetries: timings.xmodemMaxRetries,
        padExactMultiple: config.padExactMultiple,
        onLog: onLog,
        onProgress: (sent, total) {
          final ratio = total > 0 ? sent / total : 1.0;
          final percent = (5 + 10 * ratio).floor().clamp(5, 15);
          emitProgress(FirmwareUpdateStep.transferLoader, percent, 0);
        },
      );
      _activeXmodem = null;

      if (rxError != null) {
        return failResult('串口通信异常: $rxError');
      }
      if (_cancelled || loaderStatus == XmodemStatus.cancelledByUser) {
        return cancelledResult();
      }
      if (!loaderStatus.isSuccess) {
        return failResult(
          '步骤 2 失败：Loader 传输异常 (${loaderStatus.description})',
        );
      }

      final step2Dwell = takeDwellMs();

      // Step 3: Wait for loader startup, switch baud rate, and wait for CLI prompt.
      captureText = true;
      rxText.clear();
      emitProgress(
        FirmwareUpdateStep.waitLoaderStart,
        15,
        step2Dwell,
        statusMessage:
            '3. Loader 传输完成，等待启动并匹配 "$effectiveAck"，耗时 ${_formatSeconds(step2Dwell)}s',
      );
      onLog?.call(
        '3. Loader 传输完成，等待启动，耗时 ${_formatSeconds(step2Dwell)}s',
      );

      if (effectiveTargetBaud != timings.romBaudRate) {
        for (var i = 0; i < timings.loaderStartDelayTicks; i++) {
          if (rxError != null) {
            return failResult('串口通信异常: $rxError');
          }
          if (!await _delayTick()) {
            return cancelledResult();
          }
        }
        rxText.clear();
        await _transport.setBaudRate(effectiveTargetBaud);
        await _transport.flushInput();
      }

      final noBytes = Uint8List.fromList(latin1.encode('no\r\n'));
      var promptMatched = false;
      for (var retry = 0; retry < timings.maxPromptRetries; retry++) {
        for (var w = 0; w < timings.promptWindowTicks; w++) {
          if (rxError != null) {
            return failResult('串口通信异常: $rxError');
          }
          if (_cancelled) {
            return cancelledResult();
          }
          if (rxText.toString().contains(effectiveAck)) {
            promptMatched = true;
            break;
          }
          if (!await _delayTick()) {
            return cancelledResult();
          }
        }
        if (promptMatched) break;

        rxText.clear();
        onLog?.call(
          '未检测到 "$effectiveAck"，发送 "no\\r\\n" 唤醒提示符 (${retry + 1}/${timings.maxPromptRetries})',
        );
        await _transport.write(noBytes);
        await _transport.drainTx();
      }

      if (!promptMatched) {
        return failResult('步骤 3 失败：未检测到二阶段提示符 "$effectiveAck"');
      }

      final step3Dwell = takeDwellMs();

      // Step 4: Send bl command and wait for "Waiting for XMODEM transfer ...".
      rxText.clear();
      emitProgress(
        FirmwareUpdateStep.waitPkgPrompt,
        20,
        step3Dwell,
        statusMessage:
            '4. Loader 已启动，发送 "$blCommand"，耗时 ${_formatSeconds(step3Dwell)}s',
      );
      onLog?.call(
        '4. Loader 已启动，发送 "$blCommand"，耗时 ${_formatSeconds(step3Dwell)}s',
      );

      await _transport.write(Uint8List.fromList(latin1.encode('$blCommand\r\n')));
      await _transport.drainTx();

      var xmodemReady = false;
      for (var t = 0; t < timings.waitXmodemTimeoutTicks; t++) {
        if (rxError != null) {
          return failResult('串口通信异常: $rxError');
        }
        if (_cancelled) {
          return cancelledResult();
        }
        if (rxText.toString().contains(_xmodemReadyPrompt)) {
          xmodemReady = true;
          break;
        }
        if (!await _delayTick()) {
          return cancelledResult();
        }
      }

      if (!xmodemReady) {
        return failResult('步骤 4 失败：等待 "$_xmodemReadyPrompt" 超时');
      }

      final step4Dwell = takeDwellMs();

      // Step 5: Transfer full firmware package verbatim over XMODEM-1K (20% -> 90%).
      captureText = false;
      rxText.clear();
      emitProgress(
        FirmwareUpdateStep.transferPackage,
        20,
        step4Dwell,
        statusMessage:
            '5. 开始传输固件包 (${config.firmwareBytes.length} B)，耗时 ${_formatSeconds(step4Dwell)}s',
      );
      onLog?.call(
        '5. 开始传输固件包，耗时 ${_formatSeconds(step4Dwell)}s',
      );

      final pkgXmodem = XmodemTransfer(_transport);
      _activeXmodem = pkgXmodem;
      final pkgStatus = await pkgXmodem.transmit(
        config.firmwareBytes,
        byteTimeout: timings.xmodemByteTimeout,
        maxRetries: timings.xmodemMaxRetries,
        padExactMultiple: config.padExactMultiple,
        onLog: onLog,
        onProgress: (sent, total) {
          final ratio = total > 0 ? sent / total : 1.0;
          final percent = (20 + 70 * ratio).floor().clamp(20, 90);
          emitProgress(FirmwareUpdateStep.transferPackage, percent, 0);
        },
      );
      _activeXmodem = null;

      if (rxError != null) {
        return failResult('串口通信异常: $rxError');
      }
      if (_cancelled || pkgStatus == XmodemStatus.cancelledByUser) {
        return cancelledResult();
      }
      if (!pkgStatus.isSuccess) {
        return failResult('步骤 5 失败：固件包传输异常 (${pkgStatus.description})');
      }

      final step5Dwell = takeDwellMs();

      // Step 6: Wait for device flash programming confirmation (90% -> 99%).
      captureText = true;
      rxText.clear();
      emitProgress(
        FirmwareUpdateStep.waitFlash,
        90,
        step5Dwell,
        statusMessage:
            '6. 固件传输完成，等待芯片擦写 Flash，耗时 ${_formatSeconds(step5Dwell)}s',
      );
      onLog?.call(
        '6. 传输完成，等待芯片擦写 Flash，耗时 ${_formatSeconds(step5Dwell)}s',
      );

      var flashSucceeded = false;
      final pkgSize = config.firmwareBytes.length;
      for (var t = 1; t <= timings.flashTimeoutTicks; t++) {
        if (rxError != null) {
          return failResult('串口通信异常: $rxError');
        }
        if (_cancelled) {
          return cancelledResult();
        }
        final text = rxText.toString();
        if (text.contains(_flashSuccessText)) {
          flashSucceeded = true;
          break;
        }
        if (text.contains(_flashFailedText) ||
            text.contains(_flashXmodemErrorText)) {
          return failResult('步骤 6 失败：设备报告烧录错误 (${text.trim()})');
        }

        if (timings.flashProgressReportTicks > 0 &&
            t % timings.flashProgressReportTicks == 0) {
          final elapsedSec = t * timings.tickInterval.inMilliseconds / 1000.0;
          final fraction = math.min(1.0, (elapsedSec * 128 * 1024) / pkgSize);
          final percent = (90 + 9 * fraction).floor().clamp(90, 99);
          emitProgress(FirmwareUpdateStep.waitFlash, percent, 0);
        }

        if (!await _delayTick()) {
          return cancelledResult();
        }
      }

      if (!flashSucceeded) {
        return failResult('步骤 6 失败：等待芯片擦写完成超时');
      }

      final step6Dwell = takeDwellMs();
      emitProgress(
        FirmwareUpdateStep.finish,
        100,
        step6Dwell,
        statusMessage: '7. 升级完成，耗时 ${_formatSeconds(step6Dwell)}s',
      );
      onLog?.call('7. 升级完成，耗时 ${_formatSeconds(step6Dwell)}s');

      return FirmwareUpdateResult(
        succeeded: true,
        cancelled: false,
        finalStep: FirmwareUpdateStep.finish,
        finalPercent: 100,
        parsedBootLoader: bootImage,
      );
    } catch (e) {
      return failResult('升级过程异常: $e');
    } finally {
      _activeXmodem = null;
      unawaited(rxSubscription.cancel());
      try {
        await _transport.drainTx();
      } catch (_) {}
      try {
        await _transport.setBaudRate(_transport.initialBaudRate);
      } catch (_) {}
    }
  }
}

/// Factory returning a transport wrapper and an async disposer for cleanup.
typedef FirmwareTransportFactory =
    Future<({FirmwareSerialTransport transport, Future<void> Function() close})>
    Function({
      required String portName,
      required int baudRate,
      required void Function(String line) onMonitor,
    });

/// ViewModel/controller backing `FirmwareUpdatePage`.
class FirmwareUpdateController extends ChangeNotifier {
  FirmwareUpdateController({FirmwareTransportFactory? transportFactory})
    : _transportFactory = transportFactory ?? _defaultTransportFactory;

  static const int maxStepLogs = 300;
  static const int maxMonitorLogs = 500;

  final FirmwareTransportFactory _transportFactory;

  bool _disposed = false;
  bool _isUpdating = false;
  FirmwareUpdateEngine? _engine;

  // Target serial configuration.
  String? _selectedPort;
  int _initialBaudRate = kDefaultRomBaudRate;

  // Selected files and parsed loader metadata.
  String? _loaderPath;
  Uint8List? _loaderBytes;
  BootLoaderImage? _parsedBootLoader;
  String? _loaderError;

  String? _firmwarePath;
  Uint8List? _firmwareBytes;
  String? _firmwareError;

  // Protocol and reset options.
  FirmwareUpdateMode _mode = FirmwareUpdateMode.receiverFirmware;
  String _blCommand = FirmwareUpdateMode.receiverFirmware.defaultCommand;
  String _authCode = '';
  FirmwareChipPreset _chipPreset = FirmwareChipPreset.autoFromBoot;
  String _headerString = '';
  String _ackString = '';
  int _fallbackTargetBaudRate = kDefaultRomBaudRate;
  bool _autoResetEnabled = false;
  String _autoResetCommand = r'$KMDSOFTRST';

  // Progress & logs.
  FirmwareUpdateStep _currentStep = FirmwareUpdateStep.idle;
  int _progressPercent = 0;
  String? _lastError;
  FirmwareUpdateResult? _lastResult;
  final Map<FirmwareUpdateStep, int> _stepDwellMs = {};
  final List<String> _stepLogs = [];
  final List<String> _monitorLogs = [];

  bool get isUpdating => _isUpdating;
  String? get selectedPort => _selectedPort;
  int get initialBaudRate => _initialBaudRate;

  String? get loaderPath => _loaderPath;
  Uint8List? get loaderBytes => _loaderBytes;
  BootLoaderImage? get parsedBootLoader => _parsedBootLoader;
  String? get loaderError => _loaderError;

  String? get firmwarePath => _firmwarePath;
  Uint8List? get firmwareBytes => _firmwareBytes;
  String? get firmwareError => _firmwareError;

  FirmwareUpdateMode get mode => _mode;
  String get blCommand => _blCommand;
  String get authCode => _authCode;
  FirmwareChipPreset get chipPreset => _chipPreset;
  String get headerString => _headerString;
  String get ackString => _ackString;
  int get fallbackTargetBaudRate => _fallbackTargetBaudRate;
  bool get autoResetEnabled => _autoResetEnabled;
  String get autoResetCommand => _autoResetCommand;

  FirmwareUpdateStep get currentStep => _currentStep;
  int get progressPercent => _progressPercent;
  String? get lastError => _lastError;
  FirmwareUpdateResult? get lastResult => _lastResult;
  Map<FirmwareUpdateStep, int> get stepDwellMs => Map.unmodifiable(_stepDwellMs);
  List<String> get stepLogs => List.unmodifiable(_stepLogs);
  List<String> get monitorLogs => List.unmodifiable(_monitorLogs);

  bool get bootHeaderOverridesChipFields =>
      _parsedBootLoader?.hasBootHeader ?? false;

  String get effectiveHeader => bootHeaderOverridesChipFields
      ? (_parsedBootLoader!.headerString ?? '')
      : _headerString;

  String get effectiveAck => bootHeaderOverridesChipFields
      ? (_parsedBootLoader!.ackString ?? '')
      : _ackString;

  int get effectiveTargetBaudRate => bootHeaderOverridesChipFields
      ? (_parsedBootLoader!.targetBaudRate ?? kDefaultRomBaudRate)
      : _fallbackTargetBaudRate;

  bool get canStart =>
      !_isUpdating &&
      _selectedPort != null &&
      _selectedPort!.isNotEmpty &&
      _loaderBytes != null &&
      _loaderError == null &&
      _firmwareBytes != null &&
      _firmwareError == null;

  static Future<
    ({FirmwareSerialTransport transport, Future<void> Function() close})
  >
  _defaultTransportFactory({
    required String portName,
    required int baudRate,
    required void Function(String line) onMonitor,
  }) async {
    final existing = SerialService.getActiveService(portName);
    if (existing != null && existing.isOpen) {
      final transport = SerialServiceFirmwareTransport(
        existing,
        ownsService: false,
        onMonitor: onMonitor,
      );
      return (transport: transport, close: transport.dispose);
    }

    final temporary = SerialService.create();
    temporary.open(portName, baudRate, false, false);
    final transport = SerialServiceFirmwareTransport(
      temporary,
      ownsService: true,
      onMonitor: onMonitor,
    );
    return (transport: transport, close: transport.dispose);
  }

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  void selectPort(String? portName) {
    if (_isUpdating || _selectedPort == portName) return;
    _selectedPort = portName;
    final active = portName == null
        ? null
        : SerialService.getActiveService(portName);
    if (active != null && active.isOpen) {
      _initialBaudRate = active.baudRate;
    }
    _safeNotify();
  }

  void setInitialBaudRate(int baudRate) {
    if (_isUpdating || _initialBaudRate == baudRate) return;
    _initialBaudRate = baudRate;
    _safeNotify();
  }

  /// Syncs the displayed initial baud rate to an already-open serial service.
  void syncConnectedBaudRate(int baudRate) {
    if (_isUpdating || _initialBaudRate == baudRate) return;
    _initialBaudRate = baudRate;
    _safeNotify();
  }

  void setMode(FirmwareUpdateMode mode) {
    if (_isUpdating || _mode == mode) return;
    _mode = mode;
    if (mode != FirmwareUpdateMode.customCommand) {
      _blCommand = mode.defaultCommand;
    }
    _safeNotify();
  }

  void setBlCommand(String command) {
    if (_isUpdating || _blCommand == command) return;
    _blCommand = command;
    _safeNotify();
  }

  void setAuthCode(String code) {
    if (_isUpdating || _authCode == code) return;
    _authCode = code;
    _safeNotify();
  }

  void setChipPreset(FirmwareChipPreset preset) {
    if (_isUpdating || _chipPreset == preset) return;
    _chipPreset = preset;
    if (preset.defaultHeader != null) {
      _headerString = preset.defaultHeader!;
    }
    if (preset.defaultAck != null) {
      _ackString = preset.defaultAck!;
    }
    if (preset.defaultBaudRate != null) {
      _fallbackTargetBaudRate = preset.defaultBaudRate!;
    }
    _safeNotify();
  }

  void setHeaderString(String value) {
    if (_isUpdating || _headerString == value) return;
    _headerString = value;
    _safeNotify();
  }

  void setAckString(String value) {
    if (_isUpdating || _ackString == value) return;
    _ackString = value;
    _safeNotify();
  }

  void setFallbackTargetBaudRate(int baudRate) {
    if (_isUpdating || _fallbackTargetBaudRate == baudRate) return;
    _fallbackTargetBaudRate = baudRate;
    _safeNotify();
  }

  void setAutoResetEnabled(bool enabled) {
    if (_isUpdating || _autoResetEnabled == enabled) return;
    _autoResetEnabled = enabled;
    _safeNotify();
  }

  void setAutoResetCommand(String command) {
    if (_isUpdating || _autoResetCommand == command) return;
    _autoResetCommand = command;
    _safeNotify();
  }

  Future<void> loadLoaderFile(String path) async {
    try {
      final file = File(path);
      final size = await file.length();
      if (size == 0) {
        _loaderPath = path;
        _loaderBytes = null;
        _parsedBootLoader = null;
        _loaderError = 'Loader 文件为空';
        _safeNotify();
        return;
      }
      if (size > kMaxFirmwareFileBytes) {
        _loaderPath = path;
        _loaderBytes = null;
        _parsedBootLoader = null;
        _loaderError = 'Loader 文件超过 16 MiB 上限 (${(size / (1024 * 1024)).toStringAsFixed(2)} MiB)';
        _safeNotify();
        return;
      }

      final bytes = await file.readAsBytes();
      final parsed = parseBootLoaderImage(bytes);
      _loaderPath = path;
      _loaderBytes = bytes;
      _parsedBootLoader = parsed;
      _loaderError = null;
      _safeNotify();
    } catch (e) {
      _loaderPath = path;
      _loaderBytes = null;
      _parsedBootLoader = null;
      _loaderError = '读取 Loader 文件失败: $e';
      _safeNotify();
    }
  }

  Future<void> loadFirmwareFile(String path) async {
    try {
      final file = File(path);
      final size = await file.length();
      if (size == 0) {
        _firmwarePath = path;
        _firmwareBytes = null;
        _firmwareError = '固件包文件为空';
        _safeNotify();
        return;
      }
      if (size > kMaxFirmwareFileBytes) {
        _firmwarePath = path;
        _firmwareBytes = null;
        _firmwareError = '固件包文件超过 16 MiB 上限 (${(size / (1024 * 1024)).toStringAsFixed(2)} MiB)';
        _safeNotify();
        return;
      }

      final bytes = await file.readAsBytes();
      _firmwarePath = path;
      _firmwareBytes = bytes;
      _firmwareError = null;
      _safeNotify();
    } catch (e) {
      _firmwarePath = path;
      _firmwareBytes = null;
      _firmwareError = '读取固件包文件失败: $e';
      _safeNotify();
    }
  }

  void _appendStepLog(String message) {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final ss = now.second.toString().padLeft(2, '0');
    _stepLogs.add('[$hh:$mm:$ss] $message');
    if (_stepLogs.length > maxStepLogs) {
      _stepLogs.removeRange(0, _stepLogs.length - maxStepLogs);
    }
    _safeNotify();
  }

  void _appendMonitorLog(String line) {
    _monitorLogs.add(line);
    if (_monitorLogs.length > maxMonitorLogs) {
      _monitorLogs.removeRange(0, _monitorLogs.length - maxMonitorLogs);
    }
    _safeNotify();
  }

  void clearStepLogs() {
    _stepLogs.clear();
    _safeNotify();
  }

  void clearMonitorLogs() {
    _monitorLogs.clear();
    _safeNotify();
  }

  /// Starts the firmware update workflow on the configured port and files.
  Future<FirmwareUpdateResult?> startUpdate({
    FirmwareUpdateTimings timings = const FirmwareUpdateTimings(),
  }) async {
    if (_isUpdating) return null;

    final portName = _selectedPort;
    if (portName == null || portName.isEmpty) {
      _lastError = '请先选择目标串口';
      _appendStepLog(_lastError!);
      return null;
    }
    if (_loaderBytes == null) {
      _lastError = _loaderError ?? '请先选择 Bootloader / Utility 文件';
      _appendStepLog(_lastError!);
      return null;
    }
    if (_firmwareBytes == null) {
      _lastError = _firmwareError ?? '请先选择固件 .pkg 文件';
      _appendStepLog(_lastError!);
      return null;
    }
    if (_mode == FirmwareUpdateMode.authorizationFile && _authCode != 'auth') {
      _lastError = '授权码校验失败，请输入正确的授权码';
      _appendStepLog(_lastError!);
      return null;
    }

    final active = SerialService.getActiveService(portName);
    final isReusingConnected = active != null && active.isOpen;
    final effectiveBaudRate = isReusingConnected
        ? active.baudRate
        : _initialBaudRate;
    _initialBaudRate = effectiveBaudRate;

    _isUpdating = true;
    _lastError = null;
    _lastResult = null;
    _progressPercent = 0;
    _currentStep = FirmwareUpdateStep.idle;
    _stepDwellMs.clear();
    _stepLogs.clear();
    _monitorLogs.clear();
    _safeNotify();

    if (isReusingConnected) {
      _appendStepLog(
        '直接复用串口调试助手已打开的串口 $portName ($effectiveBaudRate bps)，升级期间临时独占该串口，完成后自动恢复',
      );
    } else {
      _appendStepLog('打开目标串口 $portName ($effectiveBaudRate bps)');
    }

    ({FirmwareSerialTransport transport, Future<void> Function() close})?
    handle;
    try {
      handle = await _transportFactory(
        portName: portName,
        baudRate: effectiveBaudRate,
        onMonitor: _appendMonitorLog,
      );

      final engine = FirmwareUpdateEngine(
        handle.transport,
        timings: timings,
        onLog: _appendStepLog,
        onProgress: (progress) {
          if (progress.step != _currentStep) {
            final previousStep = switch (progress.step) {
              FirmwareUpdateStep.transferLoader => FirmwareUpdateStep.waitReset,
              FirmwareUpdateStep.waitLoaderStart =>
                FirmwareUpdateStep.transferLoader,
              FirmwareUpdateStep.waitPkgPrompt =>
                FirmwareUpdateStep.waitLoaderStart,
              FirmwareUpdateStep.transferPackage =>
                FirmwareUpdateStep.waitPkgPrompt,
              FirmwareUpdateStep.waitFlash =>
                FirmwareUpdateStep.transferPackage,
              FirmwareUpdateStep.finish => FirmwareUpdateStep.waitFlash,
              _ => null,
            };
            if (previousStep != null) {
              _stepDwellMs[previousStep] = progress.dwellMs;
            }
          }
          _currentStep = progress.step;
          _progressPercent = progress.percent;
          _safeNotify();
        },
      );
      _engine = engine;

      final result = await engine.run(
        FirmwareUpdateConfig(
          loaderBytes: _loaderBytes!,
          firmwareBytes: _firmwareBytes!,
          chipPreset: _chipPreset,
          headerString: _headerString,
          ackString: _ackString,
          fallbackTargetBaudRate: _fallbackTargetBaudRate,
          autoResetEnabled: _autoResetEnabled,
          autoResetCommand: _autoResetCommand,
          blCommand: _blCommand,
          mode: _mode,
          authCode: _authCode,
        ),
      );

      _lastResult = result;
      _currentStep = result.finalStep;
      _progressPercent = result.finalPercent;
      if (!result.succeeded && !result.cancelled) {
        _lastError = result.errorMessage;
      }
      return result;
    } catch (e) {
      _lastError = '启动固件升级失败: $e';
      _appendStepLog(_lastError!);
      return FirmwareUpdateResult(
        succeeded: false,
        cancelled: false,
        finalStep: _currentStep,
        finalPercent: _progressPercent,
        errorMessage: _lastError,
        parsedBootLoader: _parsedBootLoader,
      );
    } finally {
      _engine = null;
      if (handle != null) {
        await handle.close();
      }
      _isUpdating = false;
      _safeNotify();
    }
  }

  /// Requests cancellation of the active update.
  void cancelUpdate() {
    if (!_isUpdating) return;
    _appendStepLog('正在请求停止升级…');
    _engine?.cancel();
  }

  @override
  void dispose() {
    _disposed = true;
    _engine?.cancel();
    super.dispose();
  }
}
