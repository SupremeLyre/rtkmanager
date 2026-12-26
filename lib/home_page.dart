import 'dart:io';
import 'package:material_ui/material_ui.dart';
import 'serial_debug_page.dart';
import 'rtk_config_page.dart';
import 'positioning_page.dart';
import 'satellite_page.dart';
import 'imu_batch_decode_page.dart';
import 'serial_imu_page.dart';
import 'app_ui.dart';
import 'accuracy_controller.dart';
import 'accuracy_page.dart';
import 'firmware_update_page.dart';
import 'firmware_update_service.dart';
import 'imu_file_data.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int _selectedIndex = 0;
  final GlobalKey<AppDrawerShellState> _drawerKey =
      GlobalKey<AppDrawerShellState>();
  final _accuracy = AccuracyController();
  final _visualization = ImuFileController();
  late final bool _allowFirmwareUpdate = !Platform.isAndroid;
  late final FirmwareUpdateController? _firmwareUpdate = _allowFirmwareUpdate
      ? FirmwareUpdateController()
      : null;

  @override
  void dispose() {
    _accuracy.dispose();
    _visualization.dispose();
    _firmwareUpdate?.dispose();
    super.dispose();
  }

  void _onItemTapped(int index) {
    setState(() {
      _selectedIndex = index;
    });
    _drawerKey.currentState?.closeDrawer();
  }

  void _openDrawer() {
    _drawerKey.currentState?.openDrawer();
  }

  @override
  Widget build(BuildContext context) {
    return AppDrawerShell(
      key: _drawerKey,
      drawer: AppNavigationDrawer(
        selectedIndex: _selectedIndex,
        onSelected: _onItemTapped,
        keyPrefix: 'desktop-nav',
        destinations: [
          AppDestination(Icons.usb, '串口调试助手', '连接设备与收发数据'),
          AppDestination(
            Icons.settings_input_antenna,
            'RTK 配置',
            'NTRIP 差分与数据转发',
          ),
          AppDestination(Icons.map_outlined, '定位结果', '实时位置与轨迹回放'),
          AppDestination(Icons.satellite_alt_outlined, '卫星信息', '信号强度与天空分布'),
          AppDestination(Icons.transform, 'IMU 批量解码', '原始数据转 CSV'),
          AppDestination(Icons.show_chart, '数据可视化', '实时与离线观测 · 姿态与速度'),
          AppDestination(Icons.analytics_outlined, '精度评定', '真值对比、标定与误差时序'),
          if (_allowFirmwareUpdate)
            AppDestination(
              Icons.system_update_alt,
              'GNSS 固件更新',
              '串口双阶段 XMODEM 烧录',
            ),
        ],
      ),
      body: IndexedStack(
        index: _selectedIndex,
        children: [
          SerialDebugPage(onOpenDrawer: _openDrawer),
          RtkConfigPage(onOpenDrawer: _openDrawer),
          MobilePositioningPage(
            onOpenDrawer: _openDrawer,
            accuracy: _accuracy,
            onShowAccuracy: () => _onItemTapped(6),
            visualization: _visualization,
            onShowVisualization: () => _onItemTapped(5),
          ),
          SatellitePage(onOpenDrawer: _openDrawer),
          ImuBatchDecodePage(onOpenDrawer: _openDrawer),
          SerialImuPage(
            files: _visualization,
            onOpenDrawer: _openDrawer,
            active: _selectedIndex == 5,
            onOpenSerial: () => setState(() => _selectedIndex = 0),
          ),
          AccuracyPage(
            controller: _accuracy,
            onOpenDrawer: _openDrawer,
            onShowPositioning: () => _onItemTapped(2),
          ),
          if (_allowFirmwareUpdate)
            FirmwareUpdatePage(
              controller: _firmwareUpdate!,
              onOpenDrawer: _openDrawer,
            ),
        ],
      ),
    );
  }
}
