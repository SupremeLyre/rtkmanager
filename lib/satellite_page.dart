import 'dart:async';
import 'dart:ffi' hide Size;
import 'dart:math';
import 'package:material_ui/material_ui.dart';
import 'serial_service.dart';
import 'satellite_info.dart';
import 'app_ui.dart';

class SatellitePage extends StatefulWidget {
  final VoidCallback onOpenDrawer;
  final bool active;

  const SatellitePage({super.key, required this.onOpenDrawer, this.active = true});

  @override
  State<SatellitePage> createState() => _SatellitePageState();
}

class _SatellitePageState extends State<SatellitePage> {
  final SerialService _serial = SerialService();
  final SatelliteService _satelliteService = SatelliteService();
  Timer? _pollTimer;
  Timer? _cleanupTimer;
  int _lastRevision = -1;
  int _totalVisible = 0;
  DateTime? _lastUpdate;
  bool _usingServiceOverride = false;
  final Map<SatelliteSystem, List<SatelliteInfo>> _satellites = {
    SatelliteSystem.gps: const [],
    SatelliteSystem.glonass: const [],
    SatelliteSystem.galileo: const [],
    SatelliteSystem.beidou: const [],
    SatelliteSystem.qzss: const [],
    SatelliteSystem.navic: const [],
  };

  @override
  void initState() {
    super.initState();
    _satelliteService.clear();
    _satelliteService.addListener(_onServiceUpdated);
    _serial.clearNativeSatellites();
    if (widget.active) _startListening();
  }

  void _onServiceUpdated() {
    if (!mounted) return;
    if (_satelliteService.totalVisibleSatellites > 0) {
      setState(() {
        _usingServiceOverride = true;
        for (final sys in SatelliteSystem.values) {
          if (sys == SatelliteSystem.unknown) continue;
          _satellites[sys] = _satelliteService.satellites[sys] ?? const [];
        }
        _totalVisible = _satelliteService.totalVisibleSatellites;
        _lastUpdate = _satelliteService.lastUpdate;
      });
    } else if (_usingServiceOverride) {
      setState(() {
        _usingServiceOverride = false;
        _satellites.updateAll((_, _) => const []);
        _totalVisible = 0;
        _lastUpdate = null;
      });
    }
  }

  void _startListening() {
    _serial.setNativeSatelliteEnabled(true);
    _syncFromNative();
    _pollTimer ??= Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (mounted && widget.active) _syncFromNative();
    });
    _cleanupTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && widget.active && _serial.pruneNativeSatellites()) {
        _syncFromNative();
      }
    });
  }

  void _stopListening() {
    _serial.setNativeSatelliteEnabled(false);
    _pollTimer?.cancel();
    _pollTimer = null;
    _cleanupTimer?.cancel();
    _cleanupTimer = null;
  }

  void _syncFromNative() {
    final snap = _serial.pollNativeSatelliteSnapshot(_lastRevision);
    if (snap == null || !mounted) return;
    _lastRevision = snap.revision;
    var offset = 0;
    final nextMap = <SatelliteSystem, List<SatelliteInfo>>{};
    for (var s = 0; s < 6; s++) {
      final sys = SatelliteSystem.values[s];
      final cnt = snap.countsPerSystem[s];
      if (cnt <= 0) {
        nextMap[sys] = const [];
      } else {
        nextMap[sys] = List<SatelliteInfo>.generate(cnt, (i) {
          final rec = snap.records[offset + i];
          return SatelliteInfo(
            satelliteId: rec.satelliteId,
            elevation: rec.elevation,
            azimuth: rec.azimuth,
            snr: rec.snr,
            system: sys,
            isUsedInFix: rec.isUsedInFix != 0,
          );
        }, growable: false);
        offset += cnt;
      }
    }
    setState(() {
      _usingServiceOverride = false;
      _satellites
        ..clear()
        ..addAll(nextMap);
      _totalVisible = snap.total;
      _lastUpdate = snap.lastUpdate;
    });
  }

  @override
  void didUpdateWidget(SatellitePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) {
      _serial.pruneNativeSatellites();
      _startListening();
    } else if (!widget.active && oldWidget.active) {
      _stopListening();
    }
  }

  @override
  void dispose() {
    _satelliteService.removeListener(_onServiceUpdated);
    _stopListening();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppPageBar(title: '卫星信息', onOpenDrawer: widget.onOpenDrawer),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildStatisticsCard(),
            const SizedBox(height: 12),
            AppColumns(
              primaryFlex: 3,
              secondaryFlex: 2,
              primary: _buildSnrBarChart(),
              secondary: _buildPolarPlot(),
            ),
          ],
        ),
      ),
    );
  }

  /// 构建统计信息卡片
  Widget _buildStatisticsCard() {
    final satellites = _satellites;
    final gpsCount = satellites[SatelliteSystem.gps]!.length;
    final glonassCount = satellites[SatelliteSystem.glonass]!.length;
    final galileoCount = satellites[SatelliteSystem.galileo]!.length;
    final beidouCount = satellites[SatelliteSystem.beidou]!.length;
    final qzssCount = satellites[SatelliteSystem.qzss]?.length ?? 0;
    final navicCount = satellites[SatelliteSystem.navic]?.length ?? 0;
    final totalCount = _totalVisible;

    return AppSectionCard(
      title: '可见卫星统计',
      icon: Icons.satellite_alt_outlined,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _buildStatItem(
                '总计',
                totalCount,
                Theme.of(context).colorScheme.primary,
              ),
              _buildStatItem('GPS', gpsCount, Colors.blue),
              _buildStatItem('GLONASS', glonassCount, Colors.red),
              _buildStatItem('Galileo', galileoCount, Colors.green),
              _buildStatItem('BeiDou', beidouCount, Colors.orange),
              _buildStatItem('QZSS', qzssCount, Colors.purple),
              _buildStatItem('NavIC', navicCount, Colors.teal),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            _lastUpdate == null
                ? '连接主串口后显示卫星信号与分布。'
                : '最后更新: ${_lastUpdate!.toString().split('.')[0]}',
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatItem(String label, int count, Color color) => Container(
    constraints: const BoxConstraints(minWidth: 96),
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    decoration: BoxDecoration(
      color: color.withValues(alpha: .08),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Column(
      children: [
        Text(
          '$count',
          style: TextStyle(
            fontSize: 24,
            fontWeight: FontWeight.w700,
            color: Theme.of(context).colorScheme.onSurface,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          label,
          style: TextStyle(
            fontSize: 12,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    ),
  );

  Widget _buildPolarPlot() => AppSectionCard(
    title: '卫星分布 (高度角/方位角)',
    icon: Icons.explore_outlined,
    child: Column(
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            final side = min(350.0, constraints.maxWidth);
            return Center(
              child: SizedBox(
                width: side,
                height: side,
                child: CustomPaint(
                  painter: PolarPlotPainter(
                    allSatellites: _mergeSatellites(_satellites),
                    colors: Theme.of(context).colorScheme,
                    textStyle: Theme.of(context).textTheme.bodySmall!,
                  ),
                ),
              ),
            );
          },
        ),
        const SizedBox(height: 16),
        _buildPolarLegend(),
      ],
    ),
  );

  Widget _buildPolarLegend() {
    return Center(
      child: Wrap(
        alignment: WrapAlignment.center,
        spacing: 16.0,
        runSpacing: 8.0,
        children: PolarPlotPainter.systemColors.entries.map((entry) {
          if (entry.key == SatelliteSystem.unknown) {
            return const SizedBox.shrink();
          }

          String label = '';
          switch (entry.key) {
            case SatelliteSystem.gps:
              label = 'GPS';
              break;
            case SatelliteSystem.glonass:
              label = 'GLONASS';
              break;
            case SatelliteSystem.galileo:
              label = 'Galileo';
              break;
            case SatelliteSystem.beidou:
              label = 'BeiDou';
              break;
            case SatelliteSystem.qzss:
              label = 'QZSS';
              break;
            case SatelliteSystem.navic:
              label = 'NavIC';
              break;
            default:
              label = '';
          }

          return Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(width: 12, height: 12, color: entry.value),
              const SizedBox(width: 4),
              Text(label, style: const TextStyle(fontSize: 12)),
            ],
          );
        }).toList(),
      ),
    );
  }

  /// 构建条形统计图 (信噪比)
  Widget _buildSnrBarChart() => AppSectionCard(
    title: '信噪比分布 (按卫星系统)',
    icon: Icons.bar_chart,
    child: _totalVisible == 0
        ? const MobileEmptyState(
            icon: Icons.satellite_alt_outlined,
            title: '等待卫星信号',
            message: '接收 GSV 数据后显示',
          )
        : _buildSystemSnrCharts(_satellites),
  );

  Widget _buildSystemSnrCharts(
    Map<SatelliteSystem, List<SatelliteInfo>> satellites,
  ) {
    final systems = [
      (SatelliteSystem.gps, 'GPS', Colors.blue, 1, 32),
      (SatelliteSystem.glonass, 'GLONASS', Colors.red, 65, 96),
      (SatelliteSystem.galileo, 'Galileo', Colors.green, 1, 36),
      (SatelliteSystem.beidou, 'BeiDou', Colors.orange, 1, 63),
      (SatelliteSystem.qzss, 'QZSS', Colors.purple, 1, 10),
      (SatelliteSystem.navic, 'NavIC', Colors.teal, 1, 14),
    ];

    return Column(
      children: systems.map((systemInfo) {
        final system = systemInfo.$1;
        final name = systemInfo.$2;
        final color = systemInfo.$3;
        final defaultMin = systemInfo.$4;
        final defaultMax = systemInfo.$5;

        final satList = satellites[system] ?? [];

        // 即使没有卫星数据也显示图表框架，或者根据需求隐藏
        // 若要完全固定显示，就不应隐藏。
        // 但为了避免页面过长，如果该系统从未出现过数据，可能可以隐藏?
        // 用户要求"每次画图应该在前一帧的基础上进行更新"，暗示位置要固定。
        // 这里我们还是只显示有数据的系统，但是坐标轴固定。
        if (satList.isEmpty) {
          // 也可以选择显示空图表
          return SizedBox.shrink();
        }

        // 动态调整范围（针对GLONASS可能的不同ID情况）
        int minId = defaultMin;
        int maxId = defaultMax;

        if (satList.isNotEmpty) {
          int currentMin = satList.map((e) => e.satelliteId).reduce(min);
          int currentMax = satList.map((e) => e.satelliteId).reduce(max);

          // 如果发现ID完全偏离预设范围（例如GLONASS都在1-32），则调整
          if (currentMax < defaultMin || currentMin > defaultMax) {
            minId = 1;
            maxId = currentMax > 32 ? currentMax : 32;
          }
        }

        return Column(
          children: [
            Text(
              '$name (${satList.length})',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: color,
              ),
            ),
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 0, 18),
              child: SizedBox(
                height: 100,
                child: CustomPaint(
                  painter: SnrBarChartPainter(
                    colors: Theme.of(context).colorScheme,
                    textStyle: Theme.of(context).textTheme.bodySmall!,
                    satellites: satList,
                    color: color,
                    minId: minId,
                    maxId: maxId,
                  ),
                  size: Size.infinite,
                ),
              ),
            ),
            const SizedBox(height: 12),
          ],
        );
      }).toList(),
    );
  }

  List<SatelliteInfo> _mergeSatellites(
    Map<SatelliteSystem, List<SatelliteInfo>> satellites,
  ) {
    final merged = <SatelliteInfo>[];
    satellites.forEach((_, sats) {
      merged.addAll(sats);
    });
    return merged;
  }
}

/// 极坐标图绘制器
class PolarPlotPainter extends CustomPainter {
  final List<SatelliteInfo> allSatellites;

  static const Map<SatelliteSystem, Color> systemColors = {
    SatelliteSystem.gps: Colors.blue,
    SatelliteSystem.glonass: Colors.red,
    SatelliteSystem.galileo: Colors.green,
    SatelliteSystem.beidou: Colors.orange,
    SatelliteSystem.qzss: Colors.purple,
    SatelliteSystem.navic: Colors.teal,
    SatelliteSystem.unknown: Colors.grey,
  };

  final ColorScheme colors;
  final TextStyle textStyle;
  PolarPlotPainter({
    required this.allSatellites,
    required this.colors,
    required this.textStyle,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = min(size.width, size.height) / 2 - 32;

    // 绘制背景和网格
    _drawBackground(canvas, center, radius, size);

    // 绘制卫星点
    _drawSatellites(canvas, center, radius);
  }

  void _drawBackground(Canvas canvas, Offset center, double radius, Size size) {
    // 绘制背景圆
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..color = colors.surfaceContainerLow
        ..style = PaintingStyle.fill,
    );

    // 绘制网格线 (高度角)
    final gridPaint = Paint()
      ..style = PaintingStyle.stroke
      ..color = colors.outlineVariant
      ..strokeWidth = 0.5;

    for (int el = 10; el <= 90; el += 20) {
      double gridRadius = radius * (1 - el / 90);
      canvas.drawCircle(center, gridRadius, gridPaint);
    }

    // 绘制方位角线
    final anglePaint = Paint()
      ..color = colors.outline
      ..strokeWidth = 0.5;

    for (int az = 0; az < 360; az += 30) {
      final radians = az * pi / 180;
      final p1 = Offset(
        center.dx + radius * sin(radians),
        center.dy - radius * cos(radians),
      );
      final p2 = Offset(
        center.dx + radius * 1.1 * sin(radians),
        center.dy - radius * 1.1 * cos(radians),
      );
      canvas.drawLine(p1, p2, anglePaint);
    }

    // 绘制方位角标签
    final textPainter = TextPainter(textDirection: TextDirection.ltr);
    final labels = ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW'];
    for (int i = 0; i < 8; i++) {
      final angle = i * 45;
      final radians = angle * pi / 180;
      final x = center.dx + (radius + 25) * sin(radians);
      final y = center.dy - (radius + 25) * cos(radians);

      textPainter.text = TextSpan(
        text: labels[i],
        style: textStyle.copyWith(color: colors.onSurfaceVariant, fontSize: 11),
      );
      textPainter.layout();
      textPainter.paint(
        canvas,
        Offset(x - textPainter.width / 2, y - textPainter.height / 2),
      );
    }

    // 绘制高度角标签
    final elLabels = ['90°', '70°', '50°', '30°', '10°', '0°'];
    for (int i = 0; i < elLabels.length; i++) {
      final el = 90 - i * 18;
      final r = radius * (1 - el / 90);

      textPainter.text = TextSpan(
        text: elLabels[i],
        style: textStyle.copyWith(color: colors.onSurfaceVariant, fontSize: 9),
      );
      textPainter.layout();
      textPainter.paint(
        canvas,
        Offset(center.dx - textPainter.width / 2, center.dy - r),
      );
    }
  }

  void _drawSatellites(Canvas canvas, Offset center, double radius) {
    final paint = Paint()..strokeWidth = 2;
    final textPainter = TextPainter(textDirection: TextDirection.ltr);

    for (final sat in allSatellites) {
      // 计算极坐标位置
      final r = radius * (1 - sat.elevation / 90.0).clamp(0, 1);
      final radians = sat.azimuth * pi / 180;

      final x = center.dx + r * sin(radians);
      final y = center.dy - r * cos(radians);
      final offset = Offset(x, y);

      // 设置颜色
      paint.color = systemColors[sat.system] ?? Colors.grey;

      // 绘制卫星点
      canvas.drawCircle(offset, 4, paint);

      // 绘制卫星号标签
      textPainter.text = TextSpan(
        text: sat.satelliteId.toString().padLeft(2, '0'),
        style: textStyle.copyWith(color: colors.onSurfaceVariant, fontSize: 9),
      );
      textPainter.layout();
      textPainter.paint(
        canvas,
        Offset(offset.dx - textPainter.width / 2, offset.dy + 6),
      );
    }
  }

  @override
  bool shouldRepaint(PolarPlotPainter oldDelegate) {
    return oldDelegate.allSatellites != allSatellites ||
        oldDelegate.textStyle != textStyle ||
        oldDelegate.colors != colors;
  }
}

/// 信噪比条形图绘制器
class SnrBarChartPainter extends CustomPainter {
  final List<SatelliteInfo> satellites;
  final Color color;
  final int minId;
  final int maxId;

  final ColorScheme colors;
  final TextStyle textStyle;
  SnrBarChartPainter({
    required this.colors,
    required this.textStyle,
    required this.satellites,
    required this.color,
    required this.minId,
    required this.maxId,
  });

  @override
  void paint(Canvas canvas, Size size) {
    // 即使 satellites 为空，我们也画网格和坐标轴
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;

    final gridPaint = Paint()
      ..style = PaintingStyle.stroke
      ..color = colors.outlineVariant
      ..strokeWidth = 0.5;

    final textPainter = TextPainter(textDirection: TextDirection.ltr);

    // 绘制Y轴网格线 (SNR 0-50)
    for (int snr = 0; snr <= 50; snr += 10) {
      final y = size.height - (snr / 50) * size.height;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), gridPaint);

      // 标签
      textPainter.text = TextSpan(
        text: snr.toString(),
        style: textStyle.copyWith(color: colors.onSurfaceVariant, fontSize: 8),
      );
      textPainter.layout();
      textPainter.paint(canvas, Offset(-20, y - textPainter.height / 2));
    }

    final int count = maxId - minId + 1;
    if (count <= 0) return;

    final barSlotWidth = size.width / count;
    // 留一点间隙
    final barWidth = max(1.0, barSlotWidth * 0.8);
    final maxSnr = 50.0;

    // 创建快速查找表
    final satMap = {for (var s in satellites) s.satelliteId: s};

    // 遍历所有可能的 ID 位置
    for (int i = 0; i < count; i++) {
      final currentId = minId + i;
      final xCenter = barSlotWidth * (i + 0.5);

      // 如果该 ID 只有特定倍数才显示标签，防止太拥挤
      // 每5个显示一次，或者总数少时都显示
      bool showLabel =
          count <= 20 ||
          (currentId % 5 == 0) ||
          currentId == 1 ||
          currentId == maxId;

      if (showLabel) {
        textPainter.text = TextSpan(
          text: currentId.toString(),
          style: textStyle.copyWith(
            color: colors.onSurfaceVariant,
            fontSize: 8,
          ),
        );
        textPainter.layout();
        textPainter.paint(
          canvas,
          Offset(xCenter - textPainter.width / 2, size.height + 2),
        );
      }

      // 如果有卫星数据，画柱子
      if (satMap.containsKey(currentId)) {
        final sat = satMap[currentId]!;
        final barHeight = (sat.snr / maxSnr).clamp(0, 1) * size.height;

        // 绘制条形
        canvas.drawRect(
          Rect.fromLTRB(
            xCenter - barWidth / 2,
            size.height - barHeight,
            xCenter + barWidth / 2,
            size.height,
          ),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(SnrBarChartPainter oldDelegate) {
    return oldDelegate.colors != colors ||
        oldDelegate.textStyle != textStyle ||
        oldDelegate.satellites != satellites ||
        oldDelegate.color != color ||
        oldDelegate.minId != minId ||
        oldDelegate.maxId != maxId;
  }
}
