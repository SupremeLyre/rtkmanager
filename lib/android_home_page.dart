import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'device_connection_page.dart';
import 'gga_log_page.dart';
import 'gga_log_service.dart';
import 'gnss_ble_service.dart';
import 'positioning_page.dart';
import 'phone_capture_page.dart';
import 'phone_capture_service.dart';
import 'imu_visualization_page.dart';
import 'imu_batch_decode_page.dart';
import 'app_ui.dart';
import 'accuracy_controller.dart';
import 'accuracy_page.dart';
import 'imu_file_data.dart';

class AndroidHomePage extends StatefulWidget {
  const AndroidHomePage({super.key, this.bluetooth, this.logs});
  final GnssBleService? bluetooth;
  final GgaLogService? logs;

  @override
  State<AndroidHomePage> createState() => _AndroidHomePageState();
}

class _AndroidHomePageState extends State<AndroidHomePage>
    with WidgetsBindingObserver {
  late final GnssBleService _bluetooth = widget.bluetooth ?? GnssBleService();
  late final GgaLogService _logs;
  final PhoneCaptureService _capture = PhoneCaptureService();
  final _drawerKey = GlobalKey<AppDrawerShellState>();
  final _accuracy = AccuracyController();
  final _visualization = ImuFileController();
  int _selectedIndex = 0;
  bool _importingFile = false;
  bool _captureVisited = false;
  bool _decodeVisited = false;

  @override
  void initState() {
    super.initState();
    _logs = widget.logs ?? GgaLogService(messages: _bluetooth.ggaStream);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _bluetooth.handleAppResumed();
    } else {
      unawaited(_logs.flush());
    }
  }

  void _openDrawer() => _drawerKey.currentState?.openDrawer();

  void _selectPage(int index) {
    if (index == 3 || index == 5) _capture.listen();
    if (index != 0) unawaited(_bluetooth.stopScan());
    setState(() {
      _selectedIndex = index;
      if (index == 3) _captureVisited = true;
      if (index == 4) _decodeVisited = true;
    });
    _drawerKey.currentState?.closeDrawer();
  }

  @override
  Widget build(BuildContext context) => Theme(
    data: mobileTheme(Theme.of(context)),
    child: AppDrawerShell(
      key: _drawerKey,
      drawer: AppNavigationDrawer(
        selectedIndex: _selectedIndex,
        onSelected: _selectPage,
        keyPrefix: 'android-nav',
        destinations: [
          AppDestination(Icons.bluetooth, '设备连接', '发现与连接 GNSS'),
          AppDestination(Icons.map_outlined, '定位结果', '实时位置与轨迹回放'),
          AppDestination(Icons.folder_open_outlined, '日志存储', 'GGA 文件与分享'),
          AppDestination(Icons.sensors, '手机数据采集', 'GNSS · IMU · 磁场'),
          AppDestination(Icons.transform, 'IMU 批量解码', '原始数据转 CSV'),
          AppDestination(Icons.show_chart, '数据可视化', '实时与离线观测 · 姿态与速度'),
          AppDestination(Icons.analytics_outlined, '精度评定', '真值对比、标定与误差时序'),
        ],
      ),
      body: IndexedStack(
        index: _selectedIndex,
        children: [
          DeviceConnectionPage(
            service: _bluetooth,
            onOpenDrawer: _openDrawer,
            onShowPositioning: () => _selectPage(1),
            importingFile: _importingFile,
            logs: _logs,
          ),
          MobilePositioningPage(
            mobileLayout: true,
            active: _selectedIndex == 1,
            bluetooth: _bluetooth,
            onOpenDrawer: _openDrawer,
            accuracy: _accuracy,
            onShowAccuracy: () => _selectPage(6),
            visualization: _visualization,
            onShowVisualization: () => _selectPage(5),
            onImportingChanged: (value) {
              if (mounted && value != _importingFile) {
                setState(() => _importingFile = value);
              }
            },
          ),
          GgaLogPage(
            service: _logs,
            onOpenDrawer: _openDrawer,
            active: _selectedIndex == 2,
          ),
          if (_captureVisited)
            PhoneCapturePage(
              onOpenDrawer: _openDrawer,
              service: _capture,
              onShowImu: () => _selectPage(5),
            )
          else
            const SizedBox.shrink(),
          if (_decodeVisited)
            ImuBatchDecodePage(onOpenDrawer: _openDrawer)
          else
            const SizedBox.shrink(),
          ImuVisualizationPage(
            files: _visualization,
            dataStream: _capture.imuDataStream,
            sourceLabel: '手机传感器',
            emptyMessage: '开始手机采集或导入离线文件查看曲线',
            onOpenDrawer: _openDrawer,
            onOpenSource: () => _selectPage(3),
            active: _selectedIndex == 5,
          ),
          AccuracyPage(
            controller: _accuracy,
            mobileLayout: true,
            active: _selectedIndex == 6,
            onOpenDrawer: _openDrawer,
            onShowPositioning: () => _selectPage(1),
          ),
        ],
      ),
    ),
  );

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (widget.logs == null) _logs.dispose();
    if (widget.bluetooth == null) _bluetooth.dispose();
    _capture.dispose();
    _accuracy.dispose();
    _visualization.dispose();
    super.dispose();
  }
}
