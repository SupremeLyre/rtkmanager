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
    c.addListener(_handleControllerChanged);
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
    widget.controller.removeListener(_handleControllerChanged);
    _headerController.dispose();
    _ackController.dispose();
    _blCmdController.dispose();
    _authCodeController.dispose();
    _autoResetCmdController.dispose();
    _logScrollController.dispose();
    super.dispose();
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
    setState(() {
      _availablePorts = ports;
    });
    if (widget.controller.selectedPort == null && ports.isNotEmpty) {
      widget.controller.selectPort(ports.first);
    } else if (widget.controller.selectedPort != null &&
        !ports.contains(widget.controller.selectedPort) &&
        SerialService.getActiveService(widget.controller.selectedPort!) ==
            null) {
      widget.controller.selectPort(ports.isNotEmpty ? ports.first : null);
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

  Widget _buildSerialCard(FirmwareUpdateController c) {
    return ValueListenableBuilder<List<SerialService>>(
      valueListenable: SerialService.connectedServices,
      builder: (context, connected, _) {
        final connectedNames = connected
            .map((s) => s.currentPortName)
            .whereType<String>()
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

        return AppSectionCard(
          title: '01  串口目标',
          icon: Icons.usb,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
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
                                  ? '$port (已连接 · 复用)'
                                  : port,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: c.isUpdating ? null : c.selectPort,
                    ),
                  ),
                  IconButton(
                    tooltip: '刷新串口列表',
                    onPressed: c.isUpdating ? null : _refreshPorts,
                    icon: const Icon(Icons.refresh),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<int>(
                key: ValueKey('fw-initial-baud-$effectiveBaud-$isConnected'),
                initialValue: _baudRates.contains(effectiveBaud)
                    ? effectiveBaud
                    : 115200,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: isConnected ? '当前串口波特率 (已连接)' : '初始波特率',
                ),
                items: [
                  for (final rate in _baudRates)
                    DropdownMenuItem(value: rate, child: Text('$rate')),
                ],
                onChanged: c.isUpdating || isConnected
                    ? null
                    : (v) {
                        if (v != null) c.setInitialBaudRate(v);
                      },
              ),
              const SizedBox(height: 12),
              MobileNotice(
                isConnected
                    ? '升级期间将独占锁定该串口并暂停常规协议解码，完成后自动恢复原波特率。'
                    : '未在串口调试助手打开时，升级将临时打开所选串口并在完成后自动关闭。',
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildFilesCard(FirmwareUpdateController c) {
    final parsed = c.parsedBootLoader;
    return AppSectionCard(
      title: '02  引导与固件文件',
      icon: Icons.folder_open_outlined,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  '二阶段 Bootloader / Utility',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
              OutlinedButton.icon(
                key: const ValueKey('fw-pick-loader'),
                onPressed: c.isUpdating ? null : _pickLoaderFile,
                icon: const Icon(Icons.upload_file_outlined),
                label: const Text('选择文件'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (c.loaderPath != null)
            SelectableText(
              '${c.loaderPath}'
              '${c.loaderBytes != null ? ' (${_formatSize(c.loaderBytes!.length)})' : ''}',
              style: const TextStyle(fontSize: 12, height: 1.5),
            )
          else
            Text(
              '未选择 Loader 文件（如 delos_utility.pkg）',
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          if (c.loaderError != null) ...[
            const SizedBox(height: 8),
            MobileNotice(c.loaderError!, error: true),
          ] else if (parsed != null && parsed.hasBootHeader) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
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
            const SizedBox(height: 8),
            const MobileNotice('未检测到 BOOT 封装头，将按原文件发送并使用下方芯片参数。'),
          ],
          const Divider(height: 24),
          Row(
            children: [
              const Expanded(
                child: Text(
                  '固件包 (.pkg)',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
              OutlinedButton.icon(
                key: const ValueKey('fw-pick-pkg'),
                onPressed: c.isUpdating ? null : _pickFirmwareFile,
                icon: const Icon(Icons.upload_file_outlined),
                label: const Text('选择固件'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (c.firmwarePath != null)
            SelectableText(
              '${c.firmwarePath}'
              '${c.firmwareBytes != null ? ' (${_formatSize(c.firmwareBytes!.length)})' : ''}',
              style: const TextStyle(fontSize: 12, height: 1.5),
            )
          else
            Text(
              '未选择固件包文件（单文件上限 16 MiB，将原样透传）',
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          if (c.firmwareError != null) ...[
            const SizedBox(height: 8),
            MobileNotice(c.firmwareError!, error: true),
          ],
        ],
      ),
    );
  }

  Widget _buildProtocolCard(FirmwareUpdateController c) {
    final lockedByBoot = c.bootHeaderOverridesChipFields;
    final stage2Baud = c.effectiveTargetBaudRate;
    final baudItems = <int>{
      ..._stage2BaudRates,
      stage2Baud,
    }.toList()..sort();

    return AppSectionCard(
      title: '03  协议与复位参数',
      icon: Icons.tune,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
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
          const SizedBox(height: 12),
          if (c.mode == FirmwareUpdateMode.authorizationFile) ...[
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
            const SizedBox(height: 12),
          ],
          TextField(
            key: const ValueKey('fw-bl-cmd'),
            controller: _blCmdController,
            enabled:
                !c.isUpdating && c.mode == FirmwareUpdateMode.customCommand,
            decoration: const InputDecoration(labelText: '二阶段烧录命令 (BL Cmd)'),
            onChanged: c.setBlCommand,
          ),
          const SizedBox(height: 12),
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
          const SizedBox(height: 12),
          AppFieldPair(
            first: TextField(
              key: const ValueKey('fw-header-input'),
              controller: _headerController,
              enabled: !c.isUpdating && !lockedByBoot,
              decoration: const InputDecoration(labelText: 'ROM 握手头 (Header)'),
              onChanged: c.setHeaderString,
            ),
            second: TextField(
              key: const ValueKey('fw-ack-input'),
              controller: _ackController,
              enabled: !c.isUpdating && !lockedByBoot,
              decoration: const InputDecoration(labelText: '二阶段提示符 (Ack)'),
              onChanged: c.setAckString,
            ),
          ),
          const SizedBox(height: 12),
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
          const Divider(height: 24),
          SwitchListTile(
            key: const ValueKey('fw-auto-reset-switch'),
            contentPadding: EdgeInsets.zero,
            title: const Text('自动发送复位命令', style: TextStyle(fontSize: 14)),
            subtitle: const Text(
              '每 1s 以初始波特率发送复位指令后切回 115200 握手',
              style: TextStyle(fontSize: 12),
            ),
            value: c.autoResetEnabled,
            onChanged: c.isUpdating ? null : c.setAutoResetEnabled,
          ),
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('fw-auto-reset-cmd'),
            controller: _autoResetCmdController,
            enabled: !c.isUpdating && c.autoResetEnabled,
            decoration: const InputDecoration(labelText: '复位指令'),
            onChanged: c.setAutoResetCommand,
          ),
        ],
      ),
    );
  }

  Widget _buildExecutionCard(FirmwareUpdateController c) {
    final colors = Theme.of(context).colorScheme;
    final stepValue = c.currentStep.value;

    return AppSectionCard(
      title: '04  执行与进度',
      icon: Icons.system_update_alt,
      child: Column(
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
                  ),
                  label: Text(c.isUpdating ? '正在升级…' : '开始升级'),
                ),
              ),
              const SizedBox(width: 12),
              OutlinedButton.icon(
                key: const ValueKey('fw-stop-button'),
                onPressed: c.isUpdating ? c.cancelUpdate : null,
                icon: const Icon(Icons.stop),
                label: const Text('停止升级'),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                '阶段进度: $stepValue / 7',
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
              Text(
                '${c.progressPercent}%',
                key: const ValueKey('fw-percent-text'),
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
              ),
            ],
          ),
          const SizedBox(height: 6),
          LinearProgressIndicator(value: stepValue / 7.0),
          const SizedBox(height: 10),
          LinearProgressIndicator(value: c.progressPercent / 100.0),
          if (c.lastError != null && !c.isUpdating) ...[
            const SizedBox(height: 12),
            MobileNotice(c.lastError!, error: true),
          ] else if (c.lastResult?.succeeded == true && !c.isUpdating) ...[
            const SizedBox(height: 12),
            const MobileNotice(
              '固件升级成功，串口已恢复至初始波特率。',
              icon: Icons.check_circle_outline,
            ),
          ],
          const SizedBox(height: 16),
          for (final step in _visibleSteps)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  Icon(
                    _stepIcon(step, c),
                    size: 18,
                    color: _stepColor(step, c, colors),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      '${step.value}. ${step.label}',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: c.currentStep == step
                            ? FontWeight.w700
                            : FontWeight.normal,
                        color: c.currentStep.value >= step.value
                            ? colors.onSurface
                            : colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                  if (c.stepDwellMs.containsKey(step))
                    Text(
                      '${(c.stepDwellMs[step]! / 1000.0).toStringAsFixed(2)}s',
                      style: TextStyle(
                        fontSize: 12,
                        fontFamily: 'SourceCodePro',
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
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

  Color _stepColor(
    FirmwareUpdateStep step,
    FirmwareUpdateController c,
    ColorScheme colors,
  ) {
    if (c.currentStep.value > step.value ||
        (step == FirmwareUpdateStep.finish &&
            c.lastResult?.succeeded == true)) {
      return Colors.green;
    }
    if (c.currentStep == step) {
      if (!c.isUpdating && c.lastResult != null && !c.lastResult!.succeeded) {
        return colors.error;
      }
      return colors.primary;
    }
    return colors.outline;
  }

  Widget _buildLogCard(FirmwareUpdateController c) {
    final lines = _logTab == _LogTab.steps ? c.stepLogs : c.monitorLogs;
    return AppSectionCard(
      title: '05  状态日志与串口监控',
      icon: Icons.terminal,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: SegmentedButton<_LogTab>(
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
              const SizedBox(width: 8),
              IconButton(
                tooltip: '清空日志',
                onPressed: _logTab == _LogTab.steps
                    ? c.clearStepLogs
                    : c.clearMonitorLogs,
                icon: const Icon(Icons.cleaning_services_outlined),
              ),
            ],
          ),
          const SizedBox(height: 12),
          DrawerSwipeBlocker(
            child: Container(
              height: 280,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.black87,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: Theme.of(context).colorScheme.outlineVariant,
                ),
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
                            height: 1.4,
                            fontFamily: 'SourceCodePro',
                            fontFamilyFallback: ['SourceHanSansHWSC'],
                          ),
                        ),
                      ),
                    ),
            ),
          ),
        ],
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
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                MobileHero(
                  title: '两阶段串口固件烧录',
                  description:
                      '先在 115200 bps 通过 XMODEM-1K 加载二阶段 Utility，再切换高速波特率烧录固件 .pkg。',
                  icon: Icons.system_update_alt,
                  status: MobileStatusChip(
                    c.isUpdating ? '升级中 · ${c.progressPercent}%' : '就绪',
                    icon: c.isUpdating ? Icons.hourglass_top : Icons.memory,
                    emphasized: c.isUpdating,
                  ),
                ),
                const SizedBox(height: 16),
                AppColumns(
                  primaryFlex: 5,
                  secondaryFlex: 5,
                  primary: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _buildSerialCard(c),
                      const SizedBox(height: 16),
                      _buildFilesCard(c),
                      const SizedBox(height: 16),
                      _buildProtocolCard(c),
                    ],
                  ),
                  secondary: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _buildExecutionCard(c),
                      const SizedBox(height: 16),
                      _buildLogCard(c),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

List<String> _listSystemPorts(dynamic _) => SerialPort.availablePorts;
