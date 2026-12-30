import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_libserialport/flutter_libserialport.dart';
import 'package:material_ui/material_ui.dart';

import 'app_ui.dart';
import 'firmware_update_service.dart';
import 'serial_service.dart';

enum _LogTab { steps, monitor }

/// Desktop UI for PISA-compatible two-stage XMODEM-1K firmware updates.
class FirmwareUpdatePage extends StatefulWidget {
  const FirmwareUpdatePage({
    super.key,
    required this.controller,
    this.onOpenDrawer,
    this.listSerialPorts,
  });

  final FirmwareUpdateController controller;
  final VoidCallback? onOpenDrawer;
  final List<String> Function()? listSerialPorts;

  @override
  State<FirmwareUpdatePage> createState() => _FirmwareUpdatePageState();
}

class _FirmwareUpdatePageState extends State<FirmwareUpdatePage> {
  static const List<int> _baudRates = [
    9600,
    19200,
    38400,
    57600,
    115200,
    230400,
    460800,
    921600,
  ];

  static const List<int> _stage2BaudRates = [
    115200,
    230400,
    460800,
    921600,
    3000000,
    6000000,
    12000000,
  ];

  static const List<FirmwareUpdateStep> _visibleSteps = [
    FirmwareUpdateStep.waitReset,
    FirmwareUpdateStep.transferLoader,
    FirmwareUpdateStep.waitLoaderStart,
    FirmwareUpdateStep.waitPkgPrompt,
    FirmwareUpdateStep.transferPackage,
    FirmwareUpdateStep.waitFlash,
    FirmwareUpdateStep.finish,
  ];

  List<String> _availablePorts = [];
  _LogTab _logTab = _LogTab.steps;
  bool _userPinnedPort = false;

  late final TextEditingController _headerController;
  late final TextEditingController _ackController;
  late final TextEditingController _blCmdController;
  late final TextEditingController _authCodeController;
  late final TextEditingController _autoResetCmdController;
  final ScrollController _logScrollController = ScrollController();
  int _lastLogCount = 0;

  @override
  void initState() {
    super.initState();
    final c = widget.controller;
    _headerController = TextEditingController(text: c.headerString);
    _ackController = TextEditingController(text: c.ackString);
    _blCmdController = TextEditingController(text: c.blCommand);
    _authCodeController = TextEditingController(text: c.authCode);
    _autoResetCmdController = TextEditingController(text: c.autoResetCommand);
    _syncWithConnectedPorts(allowSwitchToConnected: true);
    c.addListener(_handleControllerChanged);
    SerialService.connectedServices.addListener(_handleConnectedServicesChanged);
    _refreshPorts();
  }

  @override
  void didUpdateWidget(FirmwareUpdatePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_handleControllerChanged);
      widget.controller.addListener(_handleControllerChanged);
      _syncTextControllers();
    }
  }

  void _syncTextControllers() {
    final c = widget.controller;
    final headerText = c.bootHeaderOverridesChipFields
        ? c.effectiveHeader
        : c.headerString;
    final ackText = c.bootHeaderOverridesChipFields
        ? c.effectiveAck
        : c.ackString;
    if (_headerController.text != headerText) {
      _headerController.text = headerText;
    }
    if (_ackController.text != ackText) {
      _ackController.text = ackText;
    }
    if (_blCmdController.text != c.blCommand) {
      _blCmdController.text = c.blCommand;
    }
    if (_authCodeController.text != c.authCode) {
      _authCodeController.text = c.authCode;
    }
    if (_autoResetCmdController.text != c.autoResetCommand) {
      _autoResetCmdController.text = c.autoResetCommand;
    }
  }

  void _handleControllerChanged() {
    if (!mounted) return;
    _syncTextControllers();
    final count = _logTab == _LogTab.steps
        ? widget.controller.stepLogs.length
        : widget.controller.monitorLogs.length;
    if (count > _lastLogCount) {
      _lastLogCount = count;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_logScrollController.hasClients) {
          _logScrollController.jumpTo(
            _logScrollController.position.maxScrollExtent,
          );
        }
      });
    } else if (count < _lastLogCount) {
      _lastLogCount = count;
    }
  }

  @override
  void dispose() {
    SerialService.connectedServices.removeListener(
      _handleConnectedServicesChanged,
    );
    widget.controller.removeListener(_handleControllerChanged);
    _headerController.dispose();
    _ackController.dispose();
    _blCmdController.dispose();
    _authCodeController.dispose();
    _autoResetCmdController.dispose();
    _logScrollController.dispose();
    super.dispose();
  }

  List<SerialService> _openConnectedServices() => SerialService
      .connectedServices
      .value
      .where((s) => s.isOpen && s.currentPortName != null)
      .toList();

  void _syncWithConnectedPorts({required bool allowSwitchToConnected}) {
    final c = widget.controller;
    if (c.isUpdating) return;
    final openServices = _openConnectedServices();
    final selected = c.selectedPort;
    if (selected != null) {
      final active = SerialService.getActiveService(selected);
      if (active != null && active.isOpen) {
        c.syncConnectedBaudRate(active.baudRate);
        return;
      }
    }
    if ((selected == null || allowSwitchToConnected) &&
        openServices.isNotEmpty) {
      c.selectPort(openServices.first.currentPortName!);
    }
  }

  void _handleConnectedServicesChanged() {
    if (!mounted || widget.controller.isUpdating) return;
    _syncWithConnectedPorts(allowSwitchToConnected: !_userPinnedPort);
  }

  Future<void> _refreshPorts() async {
    List<String> ports = [];
    try {
      ports = widget.listSerialPorts != null
          ? widget.listSerialPorts!()
          : await compute(_listSystemPorts, null);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('刷新串口列表失败: $e')));
      return;
    }
    if (!mounted) return;
    final connectedNames = _openConnectedServices()
        .map((s) => s.currentPortName!)
        .toList();
    final priority = <String>[
      ...connectedNames,
      for (final port in ports)
        if (!connectedNames.contains(port)) port,
    ];
    setState(() {
      _availablePorts = ports;
    });
    final selected = widget.controller.selectedPort;
    if (selected == null && priority.isNotEmpty) {
      widget.controller.selectPort(priority.first);
    } else if (selected != null && !priority.contains(selected)) {
      _userPinnedPort = false;
      widget.controller.selectPort(priority.isNotEmpty ? priority.first : null);
    }
  }

  Future<void> _pickLoaderFile() async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: '选择 Bootloader / Utility 文件',
    );
    if (result == null || result.files.isEmpty) return;
    final path = result.files.first.path;
    if (path == null || !mounted) return;
    await widget.controller.loadLoaderFile(path);
  }

  Future<void> _pickFirmwareFile() async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: '选择固件包 (.pkg) 文件',
    );
    if (result == null || result.files.isEmpty) return;
    final path = result.files.first.path;
    if (path == null || !mounted) return;
    await widget.controller.loadFirmwareFile(path);
  }

  Future<void> _startUpdate() async {
    final result = await widget.controller.startUpdate();
    if (!mounted || result == null) return;
    final message = result.succeeded
        ? '固件升级完成'
        : result.cancelled
        ? '固件升级已取消'
        : (result.errorMessage ?? '固件升级失败');
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KiB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MiB';
  }

  Widget _sectionHeading(BuildContext context, IconData icon, String title,
      {Widget? trailing}) {
    final colors = Theme.of(context).colorScheme;
    return Row(
      children: [
        ExcludeSemantics(
          child: Icon(icon, size: 16, color: colors.primary),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            title,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
          ),
        ),
        ?trailing,
      ],
    );
  }

  Widget _buildConfigPane(FirmwareUpdateController c) {
    final colors = Theme.of(context).colorScheme;
    final parsed = c.parsedBootLoader;
    final lockedByBoot = c.bootHeaderOverridesChipFields;
    final stage2Baud = c.effectiveTargetBaudRate;
    final baudItems = <int>{..._stage2BaudRates, stage2Baud}.toList()..sort();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ValueListenableBuilder<List<SerialService>>(
          valueListenable: SerialService.connectedServices,
          builder: (context, connected, _) {
            final openServices = connected
                .where((s) => s.isOpen && s.currentPortName != null)
                .toList();
            final connectedNames = openServices
                .map((s) => s.currentPortName!)
                .toList();
            final allPorts = <String>[
              ...connectedNames,
              for (final port in _availablePorts)
                if (!connectedNames.contains(port)) port,
            ];
            final selected = allPorts.contains(c.selectedPort)
                ? c.selectedPort
                : null;
            final activeService = selected == null
                ? null
                : SerialService.getActiveService(selected);
            final isConnected = activeService != null && activeService.isOpen;
            final effectiveBaud = isConnected
                ? activeService.baudRate
                : c.initialBaudRate;
            final initialBaudItems = <int>{..._baudRates, effectiveBaud}
                .toList()
              ..sort();

            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _sectionHeading(
                  context,
                  Icons.usb,
                  '串口与模式',
                  trailing: Flexible(
                    child: Text(
                      isConnected
                          ? '直接复用串口调试助手 ($effectiveBaud bps)'
                          : '升级时临时打开串口',
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: isConnected
                            ? FontWeight.w600
                            : FontWeight.normal,
                        color: isConnected
                            ? colors.primary
                            : colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
                if (openServices.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final svc in openServices)
                        ChoiceChip(
                          key: ValueKey(
                            'fw-connected-port-${svc.currentPortName!}',
                          ),
                          avatar: const Icon(Icons.link, size: 16),
                          label: Text(
                            '${svc.currentPortName!} (${svc.baudRate} bps)',
                          ),
                          selected: selected == svc.currentPortName,
                          onSelected: c.isUpdating
                              ? null
                              : (_) {
                                  _userPinnedPort = true;
                                  c.selectPort(svc.currentPortName!);
                                },
                        ),
                    ],
                  ),
                ],
                const SizedBox(height: 8),
                AppFieldPair(
                  first: Row(
                    children: [
                      Expanded(
                        child: DropdownButtonFormField<String>(
                          key: const ValueKey('fw-port-dropdown'),
                          initialValue: selected,
                          isExpanded: true,
                          decoration: const InputDecoration(labelText: '目标串口'),
                          items: [
                            for (final port in allPorts)
                              DropdownMenuItem(
                                value: port,
                                child: Text(
                                  connectedNames.contains(port)
                                      ? '$port (串口调试助手已打开)'
                                      : port,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                          ],
                          onChanged: c.isUpdating
                              ? null
                              : (value) {
                                  _userPinnedPort = true;
                                  c.selectPort(value);
                                },
                        ),
                      ),
                      IconButton(
                        tooltip: '刷新串口列表',
                        onPressed: c.isUpdating ? null : _refreshPorts,
                        icon: const Icon(Icons.refresh, size: 20),
                      ),
                    ],
                  ),
                  second: DropdownButtonFormField<int>(
                    key: ValueKey('fw-initial-baud-$effectiveBaud-$isConnected'),
                    initialValue: effectiveBaud,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: isConnected ? '当前波特率' : '初始波特率',
                    ),
                    items: [
                      for (final rate in initialBaudItems)
                        DropdownMenuItem(value: rate, child: Text('$rate')),
                    ],
                    onChanged: c.isUpdating || isConnected
                        ? null
                        : (v) {
                            if (v != null) c.setInitialBaudRate(v);
                          },
                  ),
                ),
              ],
            );
          },
        ),
        const SizedBox(height: 8),
        DropdownButtonFormField<FirmwareUpdateMode>(
          key: const ValueKey('fw-mode-dropdown'),
          initialValue: c.mode,
          isExpanded: true,
          decoration: const InputDecoration(labelText: '烧录模式'),
          items: [
            for (final mode in FirmwareUpdateMode.values)
              DropdownMenuItem(value: mode, child: Text(mode.label)),
          ],
          onChanged: c.isUpdating
              ? null
              : (v) {
                  if (v != null) c.setMode(v);
                },
        ),
        if (c.mode == FirmwareUpdateMode.authorizationFile) ...[
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('fw-auth-code'),
            controller: _authCodeController,
            enabled: !c.isUpdating,
            decoration: const InputDecoration(
              labelText: '授权确认码 (Auth Code)',
              hintText: '输入授权确认码',
            ),
            onChanged: c.setAuthCode,
          ),
        ],
        const Divider(height: 16),
        _sectionHeading(context, Icons.folder_open_outlined, '引导与固件文件'),
        const SizedBox(height: 8),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 6,
          children: [
            const Text(
              'Bootloader / Utility',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            OutlinedButton.icon(
              key: const ValueKey('fw-pick-loader'),
              onPressed: c.isUpdating ? null : _pickLoaderFile,
              icon: const Icon(Icons.upload_file_outlined, size: 18),
              label: const Text('选择文件'),
            ),
          ],
        ),
        const SizedBox(height: 4),
        if (c.loaderPath != null)
          SelectableText(
            '${c.loaderPath}'
            '${c.loaderBytes != null ? ' (${_formatSize(c.loaderBytes!.length)})' : ''}',
            style: const TextStyle(fontSize: 12, height: 1.4),
          )
        else
          Text(
            '未选择 Loader 文件',
            style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
          ),
        if (c.loaderError != null) ...[
          const SizedBox(height: 6),
          MobileNotice(c.loaderError!, error: true),
        ] else if (parsed != null && parsed.hasBootHeader) ...[
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              MobileStatusChip(
                'Header: ${parsed.headerString ?? ''}',
                icon: Icons.sync,
                emphasized: true,
              ),
              MobileStatusChip(
                '波特率: ${parsed.targetBaudRate}',
                icon: Icons.speed,
                emphasized: true,
              ),
              MobileStatusChip(
                'Ack: ${parsed.ackString ?? ''}',
                icon: Icons.terminal,
                emphasized: true,
              ),
              if (parsed.versionString.isNotEmpty)
                MobileStatusChip(
                  '版本: ${parsed.versionString}',
                  icon: Icons.info_outline,
                ),
              MobileStatusChip(
                '裸负载: ${_formatSize(parsed.payload.length)}',
                icon: Icons.data_object,
              ),
            ],
          ),
        ] else if (parsed != null) ...[
          const SizedBox(height: 6),
          const MobileNotice('无 BOOT 头，使用下方芯片参数'),
        ],
        const SizedBox(height: 10),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 6,
          children: [
            const Text(
              '固件包 (.pkg)',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            OutlinedButton.icon(
              key: const ValueKey('fw-pick-pkg'),
              onPressed: c.isUpdating ? null : _pickFirmwareFile,
              icon: const Icon(Icons.upload_file_outlined, size: 18),
              label: const Text('选择固件'),
            ),
          ],
        ),
        const SizedBox(height: 4),
        if (c.firmwarePath != null)
          SelectableText(
            '${c.firmwarePath}'
            '${c.firmwareBytes != null ? ' (${_formatSize(c.firmwareBytes!.length)})' : ''}',
            style: const TextStyle(fontSize: 12, height: 1.4),
          )
        else
          Text(
            '未选择固件包（上限 16 MiB）',
            style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
          ),
        if (c.firmwareError != null) ...[
          const SizedBox(height: 6),
          MobileNotice(c.firmwareError!, error: true),
        ],
        const Divider(height: 16),
        Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            key: const ValueKey('fw-advanced-section'),
            tilePadding: EdgeInsets.zero,
            childrenPadding: const EdgeInsets.only(top: 8),
            dense: true,
            initiallyExpanded: c.mode == FirmwareUpdateMode.customCommand,
            leading: Icon(Icons.tune, size: 18, color: colors.primary),
            title: const Text(
              '协议与复位参数',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
            ),
            subtitle: Text(
              '${c.effectiveHeader} · ${c.effectiveTargetBaudRate} · '
              '${c.autoResetEnabled ? '自动复位' : '手动复位'}',
              style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
            ),
            children: [
              TextField(
                key: const ValueKey('fw-bl-cmd'),
                controller: _blCmdController,
                enabled:
                    !c.isUpdating && c.mode == FirmwareUpdateMode.customCommand,
                decoration: const InputDecoration(
                  labelText: '二阶段烧录命令 (BL Cmd)',
                ),
                onChanged: c.setBlCommand,
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<FirmwareChipPreset>(
                key: const ValueKey('fw-chip-preset'),
                initialValue: c.chipPreset,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: lockedByBoot ? '芯片预设 (已被 BOOT 头接管)' : '芯片预设',
                ),
                items: [
                  for (final preset in FirmwareChipPreset.values)
                    DropdownMenuItem(value: preset, child: Text(preset.label)),
                ],
                onChanged: c.isUpdating || lockedByBoot
                    ? null
                    : (v) {
                        if (v != null) c.setChipPreset(v);
                      },
              ),
              const SizedBox(height: 8),
              AppFieldPair(
                first: TextField(
                  key: const ValueKey('fw-header-input'),
                  controller: _headerController,
                  enabled: !c.isUpdating && !lockedByBoot,
                  decoration: const InputDecoration(
                    labelText: 'ROM 握手头 (Header)',
                  ),
                  onChanged: c.setHeaderString,
                ),
                second: TextField(
                  key: const ValueKey('fw-ack-input'),
                  controller: _ackController,
                  enabled: !c.isUpdating && !lockedByBoot,
                  decoration: const InputDecoration(
                    labelText: '二阶段提示符 (Ack)',
                  ),
                  onChanged: c.setAckString,
                ),
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                key: ValueKey('fw-stage2-baud-$stage2Baud-$lockedByBoot'),
                initialValue: stage2Baud,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: lockedByBoot ? '二阶段波特率 (来自 BOOT 头)' : '二阶段波特率',
                ),
                items: [
                  for (final rate in baudItems)
                    DropdownMenuItem(value: rate, child: Text('$rate')),
                ],
                onChanged: c.isUpdating || lockedByBoot
                    ? null
                    : (v) {
                        if (v != null) c.setFallbackTargetBaudRate(v);
                      },
              ),
              const SizedBox(height: 4),
              SwitchListTile(
                key: const ValueKey('fw-auto-reset-switch'),
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: const Text('自动发送复位命令', style: TextStyle(fontSize: 13)),
                subtitle: const Text(
                  '每 1s 发送复位并切回 115200 握手',
                  style: TextStyle(fontSize: 12),
                ),
                value: c.autoResetEnabled,
                onChanged: c.isUpdating ? null : c.setAutoResetEnabled,
              ),
              const SizedBox(height: 6),
              TextField(
                key: const ValueKey('fw-auto-reset-cmd'),
                controller: _autoResetCmdController,
                enabled: !c.isUpdating && c.autoResetEnabled,
                decoration: const InputDecoration(labelText: '复位指令'),
                onChanged: c.setAutoResetCommand,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildExecutionPane(FirmwareUpdateController c) {
    final colors = Theme.of(context).colorScheme;
    final stepValue = c.currentStep.value;
    final lines = _logTab == _LogTab.steps ? c.stepLogs : c.monitorLogs;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: FilledButton.icon(
                key: const ValueKey('fw-start-button'),
                onPressed: c.canStart ? _startUpdate : null,
                icon: Icon(
                  c.isUpdating ? Icons.hourglass_top : Icons.play_arrow,
                  size: 18,
                ),
                label: Text(c.isUpdating ? '正在升级…' : '开始升级'),
              ),
            ),
            const SizedBox(width: 8),
            OutlinedButton.icon(
              key: const ValueKey('fw-stop-button'),
              onPressed: c.isUpdating ? c.cancelUpdate : null,
              icon: const Icon(Icons.stop, size: 18),
              label: const Text('停止升级'),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: Text(
                '阶段 $stepValue/7 · ${c.currentStep.label}',
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${c.progressPercent}%',
              key: const ValueKey('fw-percent-text'),
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
            ),
          ],
        ),
        const SizedBox(height: 6),
        LinearProgressIndicator(value: stepValue / 7.0, minHeight: 4),
        const SizedBox(height: 4),
        LinearProgressIndicator(value: c.progressPercent / 100.0, minHeight: 4),
        if (c.lastError != null && !c.isUpdating) ...[
          const SizedBox(height: 8),
          MobileNotice(c.lastError!, error: true),
        ] else if (c.lastResult?.succeeded == true && !c.isUpdating) ...[
          const SizedBox(height: 8),
          const MobileNotice(
            '固件升级成功，串口已恢复至初始波特率。',
            icon: Icons.check_circle_outline,
          ),
        ],
        const SizedBox(height: 10),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final step in _visibleSteps) _buildStepPill(step, c, colors),
          ],
        ),
        const Divider(height: 16),
        Row(
          children: [
            Expanded(
              child: SegmentedButton<_LogTab>(
                showSelectedIcon: false,
                style: ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                segments: const [
                  ButtonSegment(
                    value: _LogTab.steps,
                    label: Text('步骤日志'),
                    icon: Icon(Icons.list_alt, size: 16),
                  ),
                  ButtonSegment(
                    value: _LogTab.monitor,
                    label: Text('串口监控'),
                    icon: Icon(Icons.monitor_heart_outlined, size: 16),
                  ),
                ],
                selected: {_logTab},
                onSelectionChanged: (selection) {
                  setState(() {
                    _logTab = selection.first;
                    _lastLogCount = _logTab == _LogTab.steps
                        ? c.stepLogs.length
                        : c.monitorLogs.length;
                  });
                },
              ),
            ),
            const SizedBox(width: 6),
            IconButton(
              tooltip: '清空日志',
              onPressed: _logTab == _LogTab.steps
                  ? c.clearStepLogs
                  : c.clearMonitorLogs,
              icon: const Icon(Icons.cleaning_services_outlined, size: 20),
            ),
          ],
        ),
        const SizedBox(height: 8),
        DrawerSwipeBlocker(
          child: Container(
            height: 220,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: Colors.black87,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: colors.outlineVariant),
            ),
            child: lines.isEmpty
                ? Center(
                    child: Text(
                      _logTab == _LogTab.steps ? '等待开始升级' : '等待串口收发数据',
                      style: const TextStyle(color: Colors.white70),
                    ),
                  )
                : SelectionArea(
                    child: ListView.builder(
                      controller: _logScrollController,
                      itemCount: lines.length,
                      itemBuilder: (context, index) => Text(
                        lines[index],
                        style: const TextStyle(
                          color: Colors.greenAccent,
                          fontSize: 12,
                          height: 1.35,
                          fontFamily: 'SourceCodePro',
                          fontFamilyFallback: ['SourceHanSansHWSC'],
                        ),
                      ),
                    ),
                  ),
          ),
        ),
      ],
    );
  }

  Widget _buildStepPill(
    FirmwareUpdateStep step,
    FirmwareUpdateController c,
    ColorScheme colors,
  ) {
    final done =
        c.currentStep.value > step.value ||
        (step == FirmwareUpdateStep.finish && c.lastResult?.succeeded == true);
    final isCurrent = c.currentStep == step;
    final failed =
        isCurrent && !c.isUpdating && c.lastResult != null && !c.lastResult!.succeeded;

    final (bg, fg, iconColor) = done
        ? (
            colors.secondaryContainer,
            colors.onSecondaryContainer,
            colors.brightness == Brightness.dark
                ? const Color(0xFF81C784)
                : const Color(0xFF2E7D32),
          )
        : failed
        ? (colors.errorContainer, colors.onErrorContainer, colors.onErrorContainer)
        : isCurrent
        ? (
            colors.primaryContainer,
            colors.onPrimaryContainer,
            colors.onPrimaryContainer,
          )
        : (
            colors.surfaceContainerHighest,
            colors.onSurfaceVariant,
            colors.onSurfaceVariant,
          );

    final dwell = c.stepDwellMs[step];
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ExcludeSemantics(
            child: Icon(_stepIcon(step, c), size: 14, color: iconColor),
          ),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              '${step.value}. ${step.label}',
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: isCurrent ? FontWeight.w700 : FontWeight.w500,
                color: fg,
              ),
            ),
          ),
          if (dwell != null) ...[
            const SizedBox(width: 4),
            Text(
              '${(dwell / 1000.0).toStringAsFixed(2)}s',
              style: TextStyle(
                fontSize: 11,
                fontFamily: 'SourceCodePro',
                color: fg,
              ),
            ),
          ],
        ],
      ),
    );
  }

  IconData _stepIcon(FirmwareUpdateStep step, FirmwareUpdateController c) {
    if (c.currentStep.value > step.value ||
        (step == FirmwareUpdateStep.finish &&
            c.lastResult?.succeeded == true)) {
      return Icons.check_circle;
    }
    if (c.currentStep == step) {
      if (c.isUpdating) return Icons.timelapse;
      if (c.lastResult != null && !c.lastResult!.succeeded) {
        return Icons.error_outline;
      }
      return Icons.radio_button_checked;
    }
    return Icons.radio_button_unchecked;
  }

  Widget _buildGnssFirmwareCard(
    BuildContext context,
    FirmwareUpdateController c,
  ) {
    final colors = Theme.of(context).colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 8,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    MobileIconTile(
                      Icons.system_update_alt,
                      size: 32,
                      active: c.isUpdating,
                    ),
                    const SizedBox(width: 10),
                    Flexible(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'GNSS 固件更新',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          Text(
                            'XMODEM-1K 双阶段串口烧录',
                            style: TextStyle(
                              fontSize: 12,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                MobileStatusChip(
                  c.isUpdating ? '升级中 · ${c.progressPercent}%' : '就绪',
                  icon: c.isUpdating ? Icons.hourglass_top : Icons.memory,
                  emphasized: c.isUpdating,
                ),
              ],
            ),
            const Divider(height: 16),
            AppColumns(
              primaryFlex: 5,
              secondaryFlex: 5,
              gap: 16,
              primary: _buildConfigPane(c),
              secondary: _buildExecutionPane(c),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final c = widget.controller;
        return Scaffold(
          appBar: AppPageBar(
            title: '固件更新',
            onOpenDrawer: widget.onOpenDrawer,
          ),
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(12),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1120),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [_buildGnssFirmwareCard(context, c)],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

List<String> _listSystemPorts(dynamic _) => SerialPort.availablePorts;
