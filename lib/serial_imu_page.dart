import 'package:material_ui/material_ui.dart';
import 'imu_visualization_page.dart';
import 'serial_service.dart';
import 'imu_file_data.dart';

class SerialImuPage extends StatefulWidget {
  const SerialImuPage({
    super.key,
    required this.onOpenDrawer,
    required this.onOpenSerial,
    required this.active,
    this.files,
  });
  final VoidCallback onOpenDrawer;
  final VoidCallback onOpenSerial;
  final bool active;
  final ImuFileController? files;
  @override
  State<SerialImuPage> createState() => _SerialImuPageState();
}

class _SerialImuPageState extends State<SerialImuPage> {
  SerialService? _selected;
  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<List<SerialService>>(
        valueListenable: SerialService.connectedServices,
        builder: (context, ports, _) {
          final source = ports.contains(_selected)
              ? _selected!
              : ports.isNotEmpty
              ? ports.first
              : SerialService();
          final isRealNative = source.runtimeType == SerialService;
          return ImuVisualizationPage(
            files: widget.files,
            dataStream: isRealNative
                ? const Stream.empty()
                : source.imuDataStream,
            nativeSerial: isRealNative ? source : null,
            sourceLabel: '串口 · ${source.currentPortName ?? '等待连接'}',
            emptyMessage: '连接串口设备或导入离线文件查看曲线',
            onOpenDrawer: widget.onOpenDrawer,
            onOpenSource: widget.onOpenSerial,
            active: widget.active,
            sourceControl: ports.isEmpty
                ? null
                : DropdownButtonFormField<SerialService>(
                    key: ValueKey(source),
                    initialValue: source,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: '数据串口'),
                    items: [
                      for (final port in ports)
                        DropdownMenuItem(
                          value: port,
                          child: Text(port.currentPortName ?? '主串口'),
                        ),
                    ],
                    onChanged: (value) => setState(() => _selected = value),
                  ),
          );
        },
      );
}
