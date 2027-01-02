import 'dart:async';
import 'dart:ffi' hide Size;
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import 'imu_data_parser.dart';
import 'imu_file_charts.dart';
import 'imu_file_data.dart';
import 'imu_history.dart';
import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';
import 'serial_service.dart';
import 'app_ui.dart';

/// Displays live sensors and independently imported binary recordings.
class ImuVisualizationPage extends StatefulWidget {
  const ImuVisualizationPage({
    super.key,
    required this.dataStream,
    required this.sourceLabel,
    required this.emptyMessage,
    required this.onOpenDrawer,
    this.onOpenSource,
    this.active = true,
    this.sourceControl,
    this.files,
    this.nativeSerial,
  });
  final Stream<ImuData> dataStream;
  final String sourceLabel;
  final String emptyMessage;
  final VoidCallback onOpenDrawer;
  final VoidCallback? onOpenSource;
  final bool active;
  final Widget? sourceControl;
  final ImuFileController? files;
  final SerialService? nativeSerial;

  @override
  State<ImuVisualizationPage> createState() => _ImuVisualizationPageState();
}

class _ImuVisualizationPageState extends State<ImuVisualizationPage> {
  final _localFiles = ImuFileController();
  ImuFileController get _files => widget.files ?? _localFiles;
  bool _importing = false;
  final _history = ImuHistory();
  final _clock = Stopwatch()..start();
  StreamSubscription<ImuData>? _subscription;
  Timer? _timer;
  bool _paused = false;
  int _seconds = 10;
  String? _error;
  Map<ImuVector, double> _rates = {};
  int _count = 0;
  int _version = 0;
  String _status = '等待数据';
  String _basis = '接收时间';

  @override
  void initState() {
    super.initState();
    _listen();
    _timer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (widget.active && !_paused && _files.selected == null) {
        _refresh(onlyIfChanged: true);
      }
    });
  }

  void _listen() {
    final ns = widget.nativeSerial;
    if (ns != null) {
      ns.setNativeImuHistoryEnabled(true);
      _subscription = null;
      return;
    }
    _subscription = widget.dataStream.listen(
      (data) {
        _error = null;
        _history.add(
          data,
          arrivalUs: _clock.elapsedMicroseconds,
          now: DateTime.now(),
        );
      },
      onError: (Object error) {
        _error = '数据流异常：$error';
      },
    );
  }

  @override
  void didUpdateWidget(ImuVisualizationPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.dataStream != widget.dataStream ||
        oldWidget.nativeSerial != widget.nativeSerial) {
      oldWidget.nativeSerial?.setNativeImuHistoryEnabled(false);
      unawaited(_subscription?.cancel());
      _history.clear();
      widget.nativeSerial?.clearNativeImuHistory();
      _error = null;
      _paused = false;
      _listen();
      _refresh();
    }
    if (widget.active && !oldWidget.active && !_paused) _refresh();
  }

  void _refresh({bool onlyIfChanged = false}) {
    final now = DateTime.now();
    final ns = widget.nativeSerial;
    if (ns != null) {
      final meta = ns.nativeImuMeta();
      final status =
          _error ??
          (meta.lastArrival == null
              ? '等待数据'
              : now.difference(meta.lastArrival!).inSeconds >= 2
              ? '数据已停止 · 保留最后画面'
              : '实时接收');
      if (onlyIfChanged && _count == meta.count && _status == status) return;
      setState(() {
        _rates = {
          for (final kind in ImuVector.values)
            kind: ns.nativeImuRate(kind, now),
        };
        _count = meta.count;
        _version++;
        _basis = meta.timeBasis;
        _status = status;
      });
      return;
    }
    final status =
        _error ??
        (_history.lastArrival == null
            ? '等待数据'
            : now.difference(_history.lastArrival!).inSeconds >= 2
            ? '数据已停止 · 保留最后画面'
            : '实时接收');
    if (onlyIfChanged && _count == _history.count && _status == status) return;
    setState(() {
      _rates = {
        for (final kind in ImuVector.values) kind: _history.rate(kind, now),
      };
      _count = _history.count;
      _version++;
      _basis = _history.timeBasis;
      _status = status;
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    widget.nativeSerial?.setNativeImuHistoryEnabled(false);
    unawaited(_subscription?.cancel());
    _localFiles.dispose();
    super.dispose();
  }

  Future<void> _importData() async {
    if (_importing) return;
    try {
      final picked = await FilePicker.platform.pickFiles(allowMultiple: true);
      if (!mounted || picked == null) return;
      final paths = picked.files.map((f) => f.path).whereType<String>().toSet();
      if (paths.isEmpty) return;
      setState(() => _importing = true);
      final failures = <String>[];
      for (final path in paths) {
        try {
          final dataset = await _files.importFile(path);
          if (!mounted) return;
          if (dataset.isEmpty) {
            failures.add('$path：未找到可绘制的 IMU 观测或导航结果');
          }
        } catch (error) {
          if (!mounted) return;
          failures.add('$path：$error');
        }
      }
      if (mounted && failures.isNotEmpty) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(failures.join('\n'))));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('导入失败：$error')));
      }
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  void _returnToLive() {
    _files.select(null);
    if (!_paused) _refresh();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _files,
    builder: (context, _) => _buildPage(context),
  );

  Widget _buildPage(BuildContext context) {
    final file = _files.selected;
    return Scaffold(
      appBar: AppPageBar(title: '数据可视化', onOpenDrawer: widget.onOpenDrawer),
      body: LayoutBuilder(
        builder: (context, constraints) {
          final wide =
              constraints.maxWidth >= 1050 &&
              MediaQuery.textScalerOf(context).scale(14) <= 21;
          return ListView(
            padding: const EdgeInsets.all(12),
            children: [
              MobilePanel(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        const MobileIconTile(Icons.show_chart, active: true),
                        Text(
                          file == null ? widget.sourceLabel : '离线文件',
                          style: Theme.of(context).textTheme.titleMedium
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        MobileStatusChip(
                          file != null
                              ? '离线查看'
                              : _paused
                              ? '显示已暂停'
                              : _status,
                          icon: file != null
                              ? Icons.insert_drive_file_outlined
                              : _paused
                              ? Icons.pause_circle_outline
                              : Icons.sensors,
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    if (_files.datasets.isNotEmpty) ...[
                      DropdownButtonFormField<String>(
                        key: ValueKey(
                          'visualization-source-${file?.sourcePath}',
                        ),
                        initialValue: file?.sourcePath ?? '',
                        isExpanded: true,
                        decoration: const InputDecoration(labelText: '可视化数据源'),
                        items: [
                          const DropdownMenuItem(
                            value: '',
                            child: Text('实时数据'),
                          ),
                          for (final dataset in _files.datasets)
                            DropdownMenuItem(
                              value: dataset.sourcePath,
                              child: Tooltip(
                                message: dataset.sourcePath,
                                child: Text(
                                  dataset.name,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                        ],
                        onChanged: (value) {
                          if (value == '') {
                            _returnToLive();
                          } else if (value != null) {
                            _files.select(value);
                          }
                        },
                      ),
                      const SizedBox(height: 8),
                    ],
                    if (file == null && widget.sourceControl != null) ...[
                      widget.sourceControl!,
                      const SizedBox(height: 8),
                    ],
                    Text(
                      file == null
                          ? '$_basis · 最近 $_seconds 秒 · 已接收 $_count 帧'
                          : '${file.timeBasis} · 已解析 ${file.frameCount} 帧',
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        OutlinedButton.icon(
                          key: const ValueKey('visualization-import'),
                          onPressed: _importing ? null : _importData,
                          icon: Icon(
                            _importing
                                ? Icons.hourglass_top
                                : Icons.file_open_outlined,
                          ),
                          label: Text(_importing ? '正在导入…' : '导入数据'),
                        ),
                        if (file != null)
                          OutlinedButton.icon(
                            onPressed: _returnToLive,
                            icon: const Icon(Icons.sensors),
                            label: const Text('返回实时'),
                          ),
                        if (file == null) ...[
                          OutlinedButton.icon(
                            key: const ValueKey('imu-pause'),
                            onPressed: () {
                              setState(() => _paused = !_paused);
                              if (!_paused) _refresh();
                            },
                            icon: Icon(
                              _paused ? Icons.play_arrow : Icons.pause,
                            ),
                            label: Text(_paused ? '继续显示' : '暂停显示'),
                          ),
                          OutlinedButton.icon(
                            key: const ValueKey('imu-clear'),
                            onPressed: () {
                              _history.clear();
                              widget.nativeSerial?.clearNativeImuHistory();
                              _refresh();
                            },
                            icon: const Icon(Icons.delete_sweep_outlined),
                            label: const Text('清除曲线'),
                          ),
                          for (final seconds in [5, 10, 30])
                            ChoiceChip(
                              label: Text('$seconds 秒'),
                              selected: _seconds == seconds,
                              onSelected: (_) {
                                setState(() => _seconds = seconds);
                                if (!_paused) _refresh();
                              },
                            ),
                          if (widget.onOpenSource != null)
                            TextButton.icon(
                              onPressed: widget.onOpenSource,
                              icon: const Icon(Icons.settings_input_component),
                              label: const Text('打开数据源'),
                            ),
                        ],
                      ],
                    ),
                    if (file != null) ...[
                      const SizedBox(height: 8),
                      SelectableText(file.sourcePath),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 12),
              if (file != null)
                ImuFileCharts(key: ValueKey(file), dataset: file)
              else ...[
                if (_count == 0) ...[
                  MobileEmptyState(
                    icon: Icons.monitor_heart_outlined,
                    title: '等待 IMU 数据',
                    message: widget.emptyMessage,
                  ),
                  const SizedBox(height: 12),
                ],
                if (wide)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final kind in ImuVector.values) ...[
                        if (kind != ImuVector.values.first)
                          const SizedBox(width: 12),
                        Expanded(child: _chart(kind)),
                      ],
                    ],
                  )
                else
                  for (final kind in ImuVector.values)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: _chart(kind),
                    ),
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _chart(ImuVector kind) => _VectorChart(
    kind: kind,
    history: _history,
    nativeSerial: widget.nativeSerial,
    version: _version,
    rate: _rates[kind] ?? 0,
    seconds: _seconds,
  );
}

final Pointer<RtkLiveImuChartResultStruct> _liveImuChartOut =
    RtkNativeMemory.alloc<RtkLiveImuChartResultStruct>(
      sizeOf<RtkLiveImuChartResultStruct>(),
    );

class _VectorChart extends StatelessWidget {
  const _VectorChart({
    required this.kind,
    required this.history,
    required this.nativeSerial,
    required this.version,
    required this.rate,
    required this.seconds,
  });
  final ImuVector kind;
  final ImuHistory history;
  final SerialService? nativeSerial;
  final int version;
  final double rate;
  final int seconds;

  @override
  Widget build(BuildContext context) {
    final (title, unit, icon) = switch (kind) {
      ImuVector.acceleration => ('加速度', 'g', Icons.speed_outlined),
      ImuVector.gyroscope => ('角速度', '°/s', Icons.screen_rotation_outlined),
      ImuVector.magnetic => ('磁场', 'µT', Icons.explore_outlined),
    };
    final colors = Theme.of(context).brightness == Brightness.dark
        ? [
            Colors.lightBlue.shade200,
            Colors.orange.shade200,
            Colors.tealAccent.shade100,
          ]
        : [
            Colors.blue.shade800,
            Colors.deepOrange.shade800,
            Colors.teal.shade800,
          ];
    final rc = nativeSerial != null
        ? nativeSerial!.decimateNativeImuChart(
            kind,
            seconds,
            0,
            0,
            0,
            0,
            _liveImuChartOut,
          )
        : history.decimateChart(
            kind,
            seconds,
            0,
            0,
            0,
            0,
            _liveImuChartOut,
          );
    final res = _liveImuChartOut.ref;
    final hasSamples = rc == RtkStatus.ok && res.hasSamples != 0;
    final lastValues = hasSamples
        ? [res.lastX, res.lastY, res.lastZ]
        : const <double>[];
    return MobilePanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Icon(icon, color: Theme.of(context).colorScheme.primary),
              Text(
                '$title · $unit',
                style: const TextStyle(
                  fontWeight: FontWeight.w700,
                  fontSize: 16,
                ),
              ),
              Text(
                '${rate.toStringAsFixed(1)} Hz',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 16,
            runSpacing: 8,
            children: [
              for (var axis = 0; axis < 3; axis++)
                Text(
                  '${['X', 'Y', 'Z'][axis]}  ${!hasSamples ? '—' : lastValues[axis].toStringAsFixed(3)}',
                  style: TextStyle(
                    color: colors[axis],
                    fontFamily: 'SourceCodePro',
                    fontWeight: FontWeight.w600,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          SizedBox(
            height: 200,
            child: RepaintBoundary(
              child: Semantics(
                label: '$title三轴曲线，单位$unit，最近$seconds秒',
                child: CustomPaint(
                  painter: _TracePainter(
                    kind,
                    history,
                    nativeSerial,
                    version,
                    seconds,
                    colors,
                    Theme.of(context).colorScheme,
                    MediaQuery.textScalerOf(context).scale(11).clamp(11, 16),
                  ),
                  child: const SizedBox.expand(),
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            !hasSamples ? '未收到$title样本' : 'X 实线 · Y 长划线 · Z 点线  /  纵轴自动缩放',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}

class _DashCursor {
  double distance = 0;
}

void _addDashedSegment(
  Path path,
  double x0,
  double y0,
  double x1,
  double y1,
  double dashLen,
  double gapLen,
  _DashCursor cursor,
) {
  final dx = x1 - x0;
  final dy = y1 - y0;
  final segLen = math.sqrt(dx * dx + dy * dy);
  if (segLen <= 0 || !segLen.isFinite) return;
  final period = dashLen + gapLen;
  final invLen = 1.0 / segLen;
  final ux = dx * invLen;
  final uy = dy * invLen;
  var pos = 0.0;
  while (pos < segLen) {
    final phase = (cursor.distance + pos) % period;
    if (phase < dashLen) {
      final drawLen = math.min(dashLen - phase, segLen - pos);
      final sx = x0 + ux * pos;
      final sy = y0 + uy * pos;
      final ex = x0 + ux * (pos + drawLen);
      final ey = y0 + uy * (pos + drawLen);
      path
        ..moveTo(sx, sy)
        ..lineTo(ex, ey);
      pos += drawLen;
    } else {
      pos += math.min(period - phase, segLen - pos);
    }
  }
  cursor.distance = (cursor.distance + segLen) % period;
}

class _TracePainter extends CustomPainter {
  _TracePainter(
    this.kind,
    this.history,
    this.nativeSerial,
    this.version,
    this.seconds,
    this.colors,
    this.scheme,
    this.fontSize,
  );

  final ImuVector kind;
  final ImuHistory history;
  final SerialService? nativeSerial;
  final int version;
  final int seconds;
  final List<Color> colors;
  final ColorScheme scheme;
  final double fontSize;

  String _label(double v) => v.abs() >= 10000
      ? v.toStringAsExponential(1)
      : v.toStringAsFixed(v.abs() >= 100 ? 0 : 2);
  void _text(Canvas canvas, String text, Offset offset) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: scheme.onSurfaceVariant,
          fontSize: fontSize,
          fontFamily: 'SourceCodePro',
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    painter.paint(canvas, offset);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromLTRB(62, 10, size.width - 12, size.height - 28);
    if (rect.width <= 0 || rect.height <= 0) return;
    final rc = nativeSerial != null
        ? nativeSerial!.decimateNativeImuChart(
            kind,
            seconds,
            rect.left,
            rect.top,
            rect.width,
            rect.height,
            _liveImuChartOut,
          )
        : history.decimateChart(
            kind,
            seconds,
            rect.left,
            rect.top,
            rect.width,
            rect.height,
            _liveImuChartOut,
          );
    if (rc != RtkStatus.ok) return;
    final res = _liveImuChartOut.ref;
    final low = res.yLow;
    final high = res.yHigh;
    final grid = Paint()
      ..color = scheme.outlineVariant
      ..strokeWidth = .6;
    for (var i = 0; i <= 4; i++) {
      final y = rect.top + rect.height * i / 4;
      canvas.drawLine(Offset(rect.left, y), Offset(rect.right, y), grid);
      _text(canvas, _label(high - (high - low) * i / 4), Offset(0, y - 7));
    }
    for (var i = 0; i <= 2; i++) {
      final x = rect.left + rect.width * i / 2;
      canvas.drawLine(Offset(x, rect.top), Offset(x, rect.bottom), grid);
      _text(
        canvas,
        i == 2 ? '0 s' : '-${seconds * (2 - i) / 2} s',
        Offset(i == 2 ? x - 20 : x, rect.bottom + 8),
      );
    }
    if (res.hasSamples == 0) return;
    canvas.save();
    canvas.clipRect(rect);
    for (var axis = 0; axis < 3; axis++) {
      final n = res.counts[axis];
      if (n <= 0) continue;
      final xs = res.xs[axis].asTypedList(n);
      final ys = res.ys[axis].asTypedList(n);
      final conn = res.connected[axis].asTypedList(n);
      final path = Path();
      final pen = Paint()
        ..color = colors[axis]
        ..strokeWidth = 1.6
        ..style = PaintingStyle.stroke;
      final dashed = axis != 0;
      final dashLen = axis == 1 ? 8.0 : 2.0;
      final cursor = _DashCursor();
      var prevX = 0.0;
      var prevY = 0.0;
      for (var i = 0; i < n; i++) {
        final px = xs[i];
        final py = ys[i];
        if (conn[i] == 0) {
          cursor.distance = 0;
          if (!dashed) path.moveTo(px, py);
        } else if (dashed) {
          _addDashedSegment(path, prevX, prevY, px, py, dashLen, 4.0, cursor);
        } else {
          path.lineTo(px, py);
        }
        prevX = px;
        prevY = py;
      }
      canvas.drawPath(path, pen);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_TracePainter oldDelegate) =>
      version != oldDelegate.version ||
      seconds != oldDelegate.seconds ||
      kind != oldDelegate.kind ||
      !identical(history, oldDelegate.history) ||
      !identical(nativeSerial, oldDelegate.nativeSerial) ||
      scheme != oldDelegate.scheme ||
      fontSize != oldDelegate.fontSize ||
      colors[0] != oldDelegate.colors[0] ||
      colors[1] != oldDelegate.colors[1] ||
      colors[2] != oldDelegate.colors[2];
}
