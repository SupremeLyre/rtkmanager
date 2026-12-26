import 'dart:async';
import 'package:material_ui/material_ui.dart';

import 'gnss_ble_service.dart';
import 'gga_log_service.dart';
import 'app_ui.dart';

class DeviceConnectionPage extends StatefulWidget {
  const DeviceConnectionPage({
    super.key,
    required this.service,
    required this.onOpenDrawer,
    required this.onShowPositioning,
    this.importingFile = false,
    this.logs,
  });

  final GnssBleService service;
  final VoidCallback onOpenDrawer;
  final VoidCallback onShowPositioning;
  final bool importingFile;
  final GgaLogService? logs;

  @override
  State<DeviceConnectionPage> createState() => _DeviceConnectionPageState();
}

class _DeviceConnectionPageState extends State<DeviceConnectionPage> {
  final _search = TextEditingController();
  bool _showUnnamed = false;

  @override
  void initState() {
    super.initState();
    unawaited(widget.service.refreshBackgroundStatus());
  }

  Widget _backgroundNotice({
    required Key key,
    required IconData icon,
    required String message,
    required String actionLabel,
    required VoidCallback onPressed,
  }) => MobilePanel(
    padding: const EdgeInsets.all(10),
    child: Column(
      key: key,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ExcludeSemantics(
              child: Icon(
                icon,
                size: 18,
                color: Theme.of(context).colorScheme.primary,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(message, style: const TextStyle(fontSize: 13)),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          alignment: WrapAlignment.end,
          children: [
            OutlinedButton(onPressed: onPressed, child: Text(actionLabel)),
          ],
        ),
      ],
    ),
  );

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppPageBar(title: '设备连接', onOpenDrawer: widget.onOpenDrawer),
    body: AnimatedBuilder(
      animation: widget.service,
      builder: (context, _) {
        final service = widget.service;
        final logs = widget.logs;
        final importingFile = widget.importingFile;
        final busy = service.scanning || service.requestingScan;
        final connected = service.connection == GnssBleConnection.connected;
        final reconnecting =
            service.connection == GnssBleConnection.reconnecting;
        final devices = service.filteredDevices(
          query: _search.text,
          includeUnnamed: _showUnnamed,
        );
        return ListView(
          padding: const EdgeInsets.all(12),
          children: [
            if (logs != null)
              AnimatedBuilder(
                animation: logs,
                builder: (context, _) => logs.error == null
                    ? const SizedBox.shrink()
                    : Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: MobileNotice(logs.error!, error: true),
                      ),
              ),
            if (service.error != null) ...[
              MobileNotice(service.error!, error: true),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: service.openSettings,
                  child: const Text('应用权限设置'),
                ),
              ),
            ],
            if (service.backgroundStatus.supported &&
                !service.backgroundStatus.ignoringBatteryOptimizations) ...[
              _backgroundNotice(
                key: const ValueKey('ble-battery-hint'),
                icon: Icons.battery_saver_outlined,
                message: '关闭电池优化以防锁屏断连',
                actionLabel: '去设置',
                onPressed: () =>
                    unawaited(service.requestIgnoreBatteryOptimizations()),
              ),
              const SizedBox(height: 8),
            ],
            if (service.backgroundStatus.supported &&
                !service.backgroundStatus.notificationsGranted) ...[
              _backgroundNotice(
                key: const ValueKey('ble-notification-hint'),
                icon: Icons.notifications_off_outlined,
                message: '开启通知以显示锁屏保活状态',
                actionLabel: '开启通知',
                onPressed: () =>
                    unawaited(service.openNotificationSettings()),
              ),
              const SizedBox(height: 8),
            ],
            MobileHero(
              title: connected
                  ? '设备已就绪'
                  : reconnecting
                  ? '正在重新连接'
                  : service.isActive
                  ? '正在建立连接'
                  : '连接你的 GNSS 设备',
              description: connected
                  ? service.ggaCount == 0
                        ? '等待 GGA 消息'
                        : '已接收 ${service.ggaCount} 条 GGA'
                  : reconnecting
                  ? '连接中断，自动重连中'
                  : '扫描并连接 GNSS 蓝牙设备',
              icon: connected
                  ? Icons.bluetooth_connected
                  : reconnecting
                  ? Icons.sync
                  : Icons.bluetooth_searching,
              status: MobileStatusChip(
                connected
                    ? '已连接'
                    : reconnecting
                    ? '重连中'
                    : service.isActive
                    ? '校验中'
                    : busy
                    ? '扫描中'
                    : '未连接设备',
                icon: connected
                    ? Icons.check_circle_outline
                    : reconnecting
                    ? Icons.sync
                    : Icons.bluetooth,
                emphasized: connected || reconnecting || busy,
              ),
              action: service.isActive
                  ? connected
                        ? FilledButton.icon(
                            onPressed: widget.onShowPositioning,
                            icon: const Icon(Icons.map_outlined),
                            label: const Text('查看定位结果'),
                          )
                        : reconnecting
                        ? const MobileNotice('正在自动重连设备…', icon: Icons.sync)
                        : const MobileNotice(
                            '正在连接并校验设备…',
                            icon: Icons.bluetooth_searching,
                          )
                  : FilledButton.icon(
                      onPressed: importingFile
                          ? null
                          : busy
                          ? service.stopScan
                          : service.startScan,
                      icon: Icon(busy ? Icons.stop : Icons.search),
                      label: Text(busy ? '停止扫描' : '扫描设备'),
                    ),
            ),
            if (service.isActive) ...[
              const MobileSectionTitle(
                '当前设备',
                icon: Icons.developer_board_outlined,
              ),
              MobilePanel(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: MobileIconTile(
                        connected
                            ? Icons.bluetooth_connected
                            : Icons.bluetooth_searching,
                      ),
                      title: Text(service.device?.name ?? 'GNSS 设备'),
                      subtitle: Text(service.device?.id ?? ''),
                    ),
                    OutlinedButton(
                      onPressed: service.disconnect,
                      child: Text(connected || reconnecting ? '断开连接' : '取消连接'),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              MobileMetrics(
                children: [
                  MobileMetric(
                    label: '已接收 GGA',
                    value: '${service.ggaCount}',
                    icon: Icons.downloading_outlined,
                  ),
                  MobileMetric(
                    label: '数据状态',
                    value: connected
                        ? service.ggaCount == 0
                              ? '等待消息'
                              : '已接收'
                        : reconnecting
                        ? '重连中'
                        : '校验中',
                    icon: Icons.satellite_alt,
                  ),
                ],
              ),
              if (service.latestGga != null) ...[
                const MobileSectionTitle('最近一条 GGA', icon: Icons.code),
                MobilePanel(
                  child: SelectableText(
                    service.latestGga!,
                    style: const TextStyle(
                      fontSize: 12,
                      height: 1.7,
                      fontFamily: 'SourceCodePro',
                    ),
                  ),
                ),
              ],
            ] else ...[
              if (importingFile) ...[
                const SizedBox(height: 8),
                const MobileNotice('正在导入文件，请完成后再连接设备。'),
              ],
              MobileSectionTitle(
                '附近的设备',
                icon: Icons.radar,
                trailing: Flexible(
                  child: MobileStatusChip(
                    '${devices.length} / ${service.devices.length} 台',
                    icon: Icons.bluetooth,
                  ),
                ),
              ),
              MobilePanel(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TextField(
                      controller: _search,
                      onChanged: (_) => setState(() {}),
                      autocorrect: false,
                      enableSuggestions: false,
                      decoration: InputDecoration(
                        labelText: '设备名称或蓝牙地址',
                        prefixIcon: const Icon(Icons.search),
                        suffixIcon: _search.text.isEmpty
                            ? null
                            : IconButton(
                                tooltip: '清除搜索',
                                icon: const Icon(Icons.clear),
                                onPressed: () => setState(_search.clear),
                              ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    FilterChip(
                      label: const Text('显示未命名设备'),
                      selected: _showUnnamed,
                      avatar: const Icon(Icons.bluetooth_searching, size: 18),
                      onSelected: (value) =>
                          setState(() => _showUnnamed = value),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              if (busy)
                const Padding(
                  padding: EdgeInsets.only(bottom: 8),
                  child: LinearProgressIndicator(),
                ),
              if (devices.isEmpty)
                MobileEmptyState(
                  icon: Icons.radar,
                  title: service.devices.isEmpty
                      ? busy
                            ? '正在查找设备…'
                            : '等待发现设备'
                      : '没有匹配的设备',
                  message: service.devices.isEmpty
                      ? '请确认设备已开机并靠近手机'
                      : _search.text.trim().isNotEmpty
                      ? '试试关键词或清除搜索'
                      : '另有 ${service.devices.length} 台未命名设备',
                ),
              for (final device in devices)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Card(
                    key: ValueKey('ble-device-${device.id}'),
                    child: ListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 4,
                      ),
                      leading: const MobileIconTile(Icons.bluetooth),
                      title: Text(device.name),
                      subtitle: Text('${device.id} · ${device.rssi} dBm'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: importingFile
                          ? null
                          : () => service.connect(device),
                    ),
                  ),
                ),
            ],
            const SizedBox(height: 12),
          ],
        );
      },
    ),
  );
}
