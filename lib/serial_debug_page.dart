import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_libserialport/flutter_libserialport.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'serial_service.dart';
import 'ntrip_service.dart';
import 'imu_data_parser.dart';
import 'stm32_config_protocol.dart';
import 'app_ui.dart';

enum _SerialLogKind { normal, tx, configOk, configData, configError }

class _SerialLogEntry {
  const _SerialLogEntry(this.text, [this.kind = _SerialLogKind.normal]);

  final String text;
  final _SerialLogKind kind;
}

class SerialDebugPage extends StatefulWidget {
  final VoidCallback? onOpenDrawer;
  final bool active;
  final ValueChanged<String>? onOpenFirmwareUpdate;

  const SerialDebugPage({
    super.key,
    this.onOpenDrawer,
    this.active = true,
    this.onOpenFirmwareUpdate,
  });

  @override
  State<SerialDebugPage> createState() => _SerialDebugPageState();
}

class _SerialDebugPageState extends State<SerialDebugPage>
    with TickerProviderStateMixin {
  late TabController _tabController;
  final List<SerialTabItem> _tabs = [];
  final NtripService _ntripService = NtripService();
  bool _isGlobalSaving = false;

  Timer? _dataRateTimer;
  int _lastRxBytes = 0;
  int _lastTxBytes = 0;
  int _rxDataRate = 0;
  int _txDataRate = 0;

  @override
  void initState() {
    super.initState();
    _ntripService.addListener(_onNtripStateChanged);

    // Add default tab (Main)
    _tabs.add(
      SerialTabItem(
        title: "主串口",
        service: SerialService(), // Singleton
        key: GlobalKey<SerialDebugContentState>(),
        isClosable: false,
      ),
    );

    _tabController = TabController(length: _tabs.length, vsync: this);

    _tabController.addListener(_onTabChanged);

    _dataRateTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _calculateDataRate(),
    );
  }

  void _onTabChanged() {
    if (!_tabController.indexIsChanging) {
      // Reset counters when switching tabs
      final service = _tabs[_tabController.index].service;
      _lastRxBytes = service.rxBytes;
      _lastTxBytes = service.txBytes;
      setState(() {
        _rxDataRate = 0;
        _txDataRate = 0;
      });
    }
  }

  @override
  void didUpdateWidget(SerialDebugPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) {
      _calculateDataRate();
    }
  }

  void _calculateDataRate() {
    if (!mounted || !widget.active || _tabs.isEmpty) return;

    final int currentIndex = _tabController.index;
    if (currentIndex >= 0 && currentIndex < _tabs.length) {
      final service = _tabs[currentIndex].service;

      final int currentRx = service.rxBytes;
      final int currentTx = service.txBytes;
      final nextRxRate = currentRx - _lastRxBytes;
      final nextTxRate = currentTx - _lastTxBytes;
      _lastRxBytes = currentRx;
      _lastTxBytes = currentTx;

      if (nextRxRate != _rxDataRate || nextTxRate != _txDataRate) {
        setState(() {
          _rxDataRate = nextRxRate;
          _txDataRate = nextTxRate;
        });
      }
    }
  }

  Future<void> _toggleGlobalSaving() async {
    final bool newState = !_isGlobalSaving;
    final List<String> errors = [];
    int affectedCount = 0;

    for (var tab in _tabs) {
      try {
        if (newState) {
          if (!tab.service.isOpen || tab.service.isSavingToFile) continue;

          final portName = tab.service.currentPortName;
          if (portName == null) continue;

          final filePath = await _buildSerialSaveFilePath(portName);
          await tab.service.startSavingToFile(filePath);
          affectedCount++;
        } else if (tab.service.isSavingToFile) {
          await tab.service.stopSavingToFile();
          affectedCount++;
        }
      } catch (e) {
        errors.add('${tab.title}: $e');
      }
    }

    if (!mounted) return;

    setState(() {
      _isGlobalSaving = newState;
    });

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            errors.isEmpty
                ? (newState
                      ? "已开启所有串口保存 ($affectedCount 个串口)"
                      : "已停止所有串口保存 ($affectedCount 个串口)")
                : (newState
                      ? "部分串口保存失败: ${errors.first}"
                      : "部分串口停止保存失败: ${errors.first}"),
          ),
          backgroundColor: errors.isEmpty
              ? (newState ? Colors.green : Colors.orange)
              : Colors.red,
        ),
      );
    }
  }

  void _onNtripStateChanged() {
    if (mounted) setState(() {});
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }

  void _addTab() {
    setState(() {
      _tabs.add(
        SerialTabItem(
          title: "串口 ${_tabs.length + 1}",
          service: SerialService.create(),
          key: GlobalKey<SerialDebugContentState>(),
          isClosable: true,
        ),
      );
      _updateTabController(initialIndex: _tabs.length - 1);
    });
  }

  void _removeTab(int index) {
    if (!_tabs[index].isClosable) return;
    if (_tabs[index].service.isLockedForFirmwareUpdate) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('该串口正在进行固件升级，请先停止升级后再关闭标签页')),
      );
      return;
    }

    setState(() {
      _tabs[index].service.close(); // Ensure port is closed
      _tabs.removeAt(index);
      int newIndex = _tabController.index;
      if (newIndex >= _tabs.length) {
        newIndex = _tabs.length - 1;
      }
      _updateTabController(initialIndex: newIndex);
    });
  }

  void _updateTabController({int initialIndex = 0}) {
    _tabController.removeListener(_onTabChanged);
    _tabController.dispose();
    _tabController = TabController(
      length: _tabs.length,
      vsync: this,
      initialIndex: initialIndex,
    );
    _tabController.addListener(_onTabChanged);
  }

  @override
  void dispose() {
    _dataRateTimer?.cancel();
    _ntripService.removeListener(_onNtripStateChanged);
    _tabController.removeListener(_onTabChanged);
    _tabController.dispose();
    // Close all non-singleton services
    for (var tab in _tabs) {
      if (tab.isClosable) {
        tab.service.close(force: true);
      }
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tabBar = TabBar(
      controller: _tabController,
      isScrollable: true,
      tabAlignment: TabAlignment.start,
      tabs: _tabs
          .asMap()
          .entries
          .map(
            (entry) => Tab(
              height: 48,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.usb, size: 18),
                  const SizedBox(width: 8),
                  Text(entry.value.title),
                  if (entry.value.isClosable)
                    IconButton(
                      onPressed: () => _removeTab(entry.key),
                      icon: const Icon(Icons.close, size: 18),
                      tooltip: '关闭${entry.value.title}',
                    ),
                ],
              ),
            ),
          )
          .toList(),
    );
    return Scaffold(
      appBar: AppPageBar(
        title: '串口调试助手',
        onOpenDrawer: widget.onOpenDrawer,
        actions: [
          IconButton(
            onPressed: _addTab,
            icon: const Icon(Icons.add),
            tooltip: '新建串口连接',
          ),
          IconButton(
            onPressed: _toggleGlobalSaving,
            icon: Icon(_isGlobalSaving ? Icons.save_as : Icons.save_alt),
            tooltip: _isGlobalSaving ? '停止所有保存' : '保存所有数据',
          ),
          const SizedBox(width: 8),
        ],
        bottom: PreferredSize(
          preferredSize: tabBar.preferredSize,
          child: DrawerSwipeBlocker(
            enabled: _tabs.length > 1,
            child: tabBar,
          ),
        ),
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                MobileStatusChip(
                  '接收 ${_formatBytes(_rxDataRate)}/s',
                  icon: Icons.south_west,
                ),
                MobileStatusChip(
                  '发送 ${_formatBytes(_txDataRate)}/s',
                  icon: Icons.north_east,
                ),
                MobileStatusChip(
                  _ntripService.isConnected ? 'NTRIP 已连接' : 'NTRIP 未连接',
                  icon: Icons.settings_input_antenna,
                  emphasized: _ntripService.isConnected,
                ),
              ],
            ),
          ),
          Expanded(
            child: DrawerSwipeBlocker(
              enabled: _tabs.length > 1 && _tabController.index > 0,
              child: TabBarView(
                controller: _tabController,
                children: _tabs
                    .map(
                      (tab) => SerialDebugContent(
                        key: tab.key,
                        serialService: tab.service,
                        globalSaving: _isGlobalSaving,
                        active: widget.active,
                        onOpenFirmwareUpdate: widget.onOpenFirmwareUpdate,
                      ),
                    )
                    .toList(),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class SerialTabItem {
  String title;
  final SerialService service;
  final GlobalKey<SerialDebugContentState> key;
  final bool isClosable;

  SerialTabItem({
    required this.title,
    required this.service,
    required this.key,
    this.isClosable = true,
  });
}

class SerialDebugContent extends StatefulWidget {
  final SerialService serialService;
  final bool globalSaving;
  final bool active;
  final ValueChanged<String>? onOpenFirmwareUpdate;

  const SerialDebugContent({
    super.key,
    required this.serialService,
    required this.globalSaving,
    this.active = true,
    this.onOpenFirmwareUpdate,
  });

  @override
  State<SerialDebugContent> createState() => SerialDebugContentState();
}

class SerialDebugContentState extends State<SerialDebugContent>
    with AutomaticKeepAliveClientMixin {
  List<String> _availablePorts = [];
  String? _selectedPort;
  int _baudRate = 115200;
  bool _rtsEnabled = false;
  bool _dtrEnabled = false;
  bool _addCRLF = false;
  bool _hexDisplayMode = false;
  bool _parseIMU = false;
  bool _stm32ConfigMode = false;
  bool _filterConfigOnly = false;
  int _configTxSeq = 0;
  int _nonCmdMuxBytes = 0;
  String? _selectedTemplate;

  final ImuDataParser _imuParser = ImuDataParser();
  final UartMuxParser _configMuxParser = UartMuxParser();
  final Stm32ConfigResponseParser _configRespParser =
      Stm32ConfigResponseParser();

  StreamSubscription? _lineSubscription;
  StreamSubscription? _rawSubscription;

  final ListQueue<_SerialLogEntry> _receivedQueue =
      ListQueue<_SerialLogEntry>();
  List<_SerialLogEntry> _receivedView = const [];
  bool _receivedDirty = false;
  Timer? _uiFlushTimer;
  String _incompleteLine = "";

  int get _filteredRxBytes =>
      _configMuxParser.droppedNoiseBytes + _nonCmdMuxBytes;

  final TextEditingController _sendController = TextEditingController();
  final ScrollController _scrollController = ScrollController();

  final List<int> _baudRates = [
    9600,
    19200,
    38400,
    57600,
    115200,
    230400,
    460800,
    921600,
  ];

  @override
  bool get wantKeepAlive => true;

  bool get _isSavingToFile => widget.serialService.isSavingToFile;

  @override
  void initState() {
    super.initState();
    _refreshPorts();
    _subscribeToStream();
  }

  void _appendLine(String line, [_SerialLogKind kind = _SerialLogKind.normal]) {
    _receivedQueue.addLast(_SerialLogEntry(line, kind));
    if (_receivedQueue.length > 1000) {
      _receivedQueue.removeFirst();
    }
    _receivedDirty = true;
  }

  void _resetConfigParsers() {
    _configMuxParser.reset();
    _configRespParser.reset();
    _nonCmdMuxBytes = 0;
  }

  String _formatBytesCompact(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  void _handleConfigEvent(Stm32ConfigEvent event) {
    final kind = switch (event.kind) {
      Stm32ConfigEventKind.ok ||
      Stm32ConfigEventKind.sourcetableEndOk => _SerialLogKind.configOk,
      Stm32ConfigEventKind.error ||
      Stm32ConfigEventKind.sourcetableEndError => _SerialLogKind.configError,
      Stm32ConfigEventKind.configSnapshot ||
      Stm32ConfigEventKind.platform ||
      Stm32ConfigEventKind.sourcetableBegin ||
      Stm32ConfigEventKind.sourcetableMount ||
      Stm32ConfigEventKind.info => _SerialLogKind.configData,
    };
    if (_incompleteLine.isNotEmpty) {
      _appendLine(_incompleteLine);
      _incompleteLine = '';
    }
    for (final line in event.displayLines) {
      _appendLine(line, kind);
    }
    _scheduleUiFlush();
  }

  void _flushUi() {
    _uiFlushTimer?.cancel();
    _uiFlushTimer = null;
    if (!mounted || !widget.active || !_receivedDirty) return;
    _receivedDirty = false;
    setState(() {
      _receivedView = _receivedQueue.toList(growable: false);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.active && _scrollController.hasClients) {
        _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
      }
    });
  }

  void _scheduleUiFlush() {
    if (!widget.active) return;
    _uiFlushTimer ??= Timer(const Duration(milliseconds: 50), _flushUi);
  }

  void _processIncomingData(String incomingText) {
    if (!mounted || incomingText.isEmpty) return;
    final combined = _incompleteLine.isEmpty
        ? incomingText
        : _incompleteLine + incomingText;

    final maxLineLength = (_hexDisplayMode && !_parseIMU) ? 90 : 10240;
    var start = 0;
    final len = combined.length;
    while (start < len) {
      final nlIndex = combined.indexOf('\n', start);
      if (nlIndex != -1 && nlIndex - start <= maxLineLength) {
        final end = nlIndex > start && combined.codeUnitAt(nlIndex - 1) == 13
            ? nlIndex - 1
            : nlIndex;
        _appendLine(combined.substring(start, end));
        start = nlIndex + 1;
      } else if (len - start > maxLineLength) {
        _appendLine(combined.substring(start, start + maxLineLength));
        start += maxLineLength;
      } else {
        break;
      }
    }
    _incompleteLine = start == 0
        ? combined
        : (start >= len ? '' : combined.substring(start));
    _receivedDirty = true;
    _scheduleUiFlush();
  }

  @override
  void didUpdateWidget(SerialDebugContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.serialService != oldWidget.serialService) {
      _lineSubscription?.cancel();
      _rawSubscription?.cancel();
      _subscribeToStream();
    }
    if (widget.active && !oldWidget.active && _receivedDirty) {
      _flushUi();
    }
  }

  void _subscribeToStream() {
    // 2. 监听原始数据并按模式统一解码显示
    _rawSubscription = widget.serialService.dataStream.listen(
      (data) {
        if (!mounted) return;
        if (_stm32ConfigMode || _filterConfigOnly) {
          _configMuxParser.feed(data, (frame) {
            if (!mounted) return;
            if (frame.type == kUartMuxTypeCmdResp) {
              _configRespParser.feedBytes(frame.payload, _handleConfigEvent);
            } else {
              _nonCmdMuxBytes +=
                  kUartMuxHeaderSize + frame.payload.length + kUartMuxCrcSize;
            }
          });
          if (_filterConfigOnly) {
            _receivedDirty = true;
            _scheduleUiFlush();
            return;
          }
        }
        if (_hexDisplayMode && _parseIMU) {
          _imuParser.parseData(data, (imuData) {
            if (mounted) {
              _processIncomingData('$imuData\n');
            }
          });
        } else {
          String text;
          if (_hexDisplayMode) {
            // 二进制按 HEX 格式显示，使用 StringBuffer 提高大量数据时的拼接性能
            StringBuffer buffer = StringBuffer();
            for (int i = 0; i < data.length; i++) {
              buffer.write(
                data[i].toRadixString(16).padLeft(2, '0').toUpperCase(),
              );
              buffer.write(' ');
            }
            text = buffer.toString();
          } else {
            // 统一按照字符处理，保持原汁原味的字符表现，非法 UTF-8 序列保留为乱码占位符
            text = utf8.decode(data, allowMalformed: true);
          }
          _processIncomingData(text);
        }
      },
      onError: (error) {
        if (mounted) {
          _showError("数据接收异常: $error");
          setState(() {});
        }
      },
    );
  }

  Future<void> _toggleSaveToFile() async {
    if (_isSavingToFile) {
      await _stopSavingToFile();
    } else {
      if (_selectedPort == null) {
        _showError("请先选择串口");
        return;
      }

      if (!widget.serialService.isOpen) {
        _showError("请先打开串口");
        return;
      }

      await _startSavingToFile(_selectedPort!);
    }
  }

  Future<void> _startSavingToFile(
    String portName, {
    bool showMessage = true,
  }) async {
    try {
      final filePath = await _buildSerialSaveFilePath(portName);
      await widget.serialService.startSavingToFile(filePath);

      if (!mounted) return;
      setState(() {});

      if (showMessage) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text("开始保存到文件: $filePath")));
      }
    } catch (e) {
      if (mounted) {
        _showError("无法创建文件: $e");
      }
    }
  }

  Future<void> _stopSavingToFile({bool showMessage = true}) async {
    try {
      await widget.serialService.stopSavingToFile();

      if (!mounted) return;
      setState(() {});

      if (showMessage) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text("已停止保存文件")));
      }
    } catch (e) {
      if (mounted) {
        _showError("关闭保存文件失败: $e");
      }
    }
  }

  Future<void> _refreshPorts() async {
    // 使用 compute 将耗时的串口扫描操作放到后台 isolate 执行，避免阻塞 UI 线程
    List<String> ports = [];
    try {
      ports = await compute(_getKnownPorts, null);
    } catch (e) {
      if (!mounted) return;
      _processIncomingData("[错误] 无法获取串口列表: $e\n");
    }

    if (!mounted) return;

    setState(() {
      _availablePorts = ports;
      if (_availablePorts.isNotEmpty && _selectedPort == null) {
        _selectedPort = _availablePorts.first;
      } else if (!_availablePorts.contains(_selectedPort)) {
        _selectedPort = _availablePorts.isNotEmpty
            ? _availablePorts.first
            : null;
      }
    });
  }

  Future<void> _togglePort() async {
    if (_selectedPort == null) return;

    if (widget.serialService.isOpen) {
      await _closePort();
    } else {
      await _openPort();
    }
  }

  Future<void> _openPort() async {
    try {
      _resetConfigParsers();
      widget.serialService.open(
        _selectedPort!,
        _baudRate,
        _rtsEnabled,
        _dtrEnabled,
      );

      if (widget.globalSaving) {
        await _startSavingToFile(_selectedPort!, showMessage: false);
      }

      if (!mounted) return;
      setState(() {}); // Update UI
    } catch (e) {
      _showError("打开串口异常: $e");
    }
  }

  Future<void> _closePort() async {
    if (widget.serialService.isLockedForFirmwareUpdate) {
      _showError('串口正在进行固件升级，升级期间禁止关闭串口');
      return;
    }
    if (_isSavingToFile) {
      await _stopSavingToFile(showMessage: false);
    }
    _resetConfigParsers();
    widget.serialService.close();
    if (mounted) {
      setState(() {}); // Update UI
    }
  }

  void _sendStm32Command(String rawCommand) {
    if (!widget.serialService.isOpen) {
      _showError('串口未打开');
      return;
    }
    if (widget.serialService.isLockedForFirmwareUpdate) {
      _showError('串口正在进行固件升级，升级期间禁止发送配置命令');
      return;
    }
    final Stm32EncodedCommand encoded;
    try {
      encoded = encodeStm32ConfigCommand(rawCommand, seq: _configTxSeq);
    } on FormatException catch (e) {
      setState(() {
        _appendLine('[配置报错] ${e.message}', _SerialLogKind.configError);
        _receivedDirty = false;
        _receivedView = _receivedQueue.toList(growable: false);
      });
      _showError('命令格式错误: ${e.message}');
      return;
    }

    try {
      widget.serialService.write(encoded.frame);
      _configTxSeq = (_configTxSeq + 1) & 0xFF;
      setState(() {
        if (_incompleteLine.isNotEmpty) {
          _appendLine(_incompleteLine);
          _incompleteLine = '';
        }
        _appendLine(
          '[配置发送] ${encoded.payload} (CRC32: ${encoded.crc32Hex})',
          _SerialLogKind.tx,
        );
        _receivedDirty = false;
        _receivedView = _receivedQueue.toList(growable: false);
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scrollController.hasClients) {
          _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
        }
      });
    } catch (e) {
      _showError('发送失败: $e');
    }
  }

  void _sendData() {
    if (_stm32ConfigMode) {
      _sendStm32Command(_sendController.text);
      return;
    }
    if (!widget.serialService.isOpen) {
      _showError("串口未打开");
      return;
    }
    if (widget.serialService.isLockedForFirmwareUpdate) {
      _showError('串口正在进行固件升级，升级期间禁止手动发送数据');
      return;
    }
    String textToSend = _sendController.text;
    if (textToSend.isEmpty) return;

    if (_addCRLF) {
      textToSend += "\r\n";
    }

    try {
      // Convert string to bytes (utf8)
      Uint8List bytes = Uint8List.fromList(utf8.encode(textToSend));
      widget.serialService.write(bytes);

      setState(() {
        if (_incompleteLine.isNotEmpty) {
          _appendLine(_incompleteLine);
          _incompleteLine = "";
        }
        _appendLine("[发送] $textToSend", _SerialLogKind.tx);
        _receivedDirty = false;
        _receivedView = _receivedQueue.toList(growable: false);
        // 已移除 _sendController.clear() 实现多次重发相同命令的需求
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scrollController.hasClients) {
          _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
        }
      });
    } catch (e) {
      _showError("发送失败: $e");
    }
  }

  void _showError(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  void _clearReceivedData() {
    _uiFlushTimer?.cancel();
    _uiFlushTimer = null;
    setState(() {
      _receivedQueue.clear();
      _receivedView = const [];
      _receivedDirty = false;
      _incompleteLine = "";
      _nonCmdMuxBytes = 0;
      _configMuxParser.reset();
      _configRespParser.reset();
    });
  }

  @override
  void dispose() {
    _uiFlushTimer?.cancel();
    _lineSubscription?.cancel();
    _rawSubscription?.cancel();
    _sendController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  TextStyle _entryTextStyle(_SerialLogKind kind) {
    final color = switch (kind) {
      _SerialLogKind.normal => Colors.greenAccent,
      _SerialLogKind.tx => Colors.lightBlueAccent,
      _SerialLogKind.configOk => Colors.lightGreenAccent,
      _SerialLogKind.configData => Colors.amberAccent,
      _SerialLogKind.configError => Colors.redAccent,
    };
    final bold =
        kind == _SerialLogKind.configOk || kind == _SerialLogKind.configError;
    return TextStyle(
      color: color,
      fontWeight: bold ? FontWeight.w600 : FontWeight.normal,
      fontFamily: 'SourceCodePro',
      fontFamilyFallback: const ['SourceHanSansHWSC'],
    );
  }

  Widget _buildLogArea() {
    final hasVisibleLogs =
        _receivedView.isNotEmpty ||
        (!_filterConfigOnly && _incompleteLine.isNotEmpty);
    return DrawerSwipeBlocker(
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          border: Border.all(
            color: Theme.of(context).colorScheme.outlineVariant,
          ),
          borderRadius: BorderRadius.circular(12),
          color: Colors.black87,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_filterConfigOnly)
              Container(
                key: const ValueKey('serial-filter-banner'),
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: Colors.white10,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.filter_alt,
                      size: 16,
                      color: Colors.amberAccent,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '仅显示配置结果与报错 · 已过滤 IMU/导航 (${_formatBytesCompact(_filteredRxBytes)})',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.amberAccent,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            Expanded(
              child: Stack(
                children: [
                  if (!hasVisibleLogs)
                    Center(
                      child: Wrap(
                        alignment: WrapAlignment.center,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 12,
                        children: [
                          Icon(
                            _filterConfigOnly
                                ? Icons.filter_alt_outlined
                                : Icons.terminal,
                            color: Colors.white70,
                            size: 32,
                          ),
                          Text(
                            _filterConfigOnly
                                ? '已过滤 IMU/导航数据，等待配置回显'
                                : '等待串口数据',
                            style: const TextStyle(color: Colors.white70),
                          ),
                        ],
                      ),
                    ),
                  SelectionArea(
                    child: ListView.builder(
                      controller: _scrollController,
                      itemCount:
                          _receivedView.length + (_filterConfigOnly ? 0 : 1),
                      itemBuilder: (context, index) {
                        if (index < _receivedView.length) {
                          final entry = _receivedView[index];
                          return Text(
                            entry.text,
                            style: _entryTextStyle(entry.kind),
                          );
                        }
                        return Text(
                          _incompleteLine,
                          style: _entryTextStyle(_SerialLogKind.normal),
                        );
                      },
                    ),
                  ),
                  Positioned(
                    right: 4,
                    top: 4,
                    child: IconButton(
                      icon: const Icon(
                        Icons.cleaning_services,
                        color: Colors.white70,
                      ),
                      onPressed: _clearReceivedData,
                      tooltip: '清空接收区',
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildControlsArea() => SingleChildScrollView(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppSectionCard(
          title: '串口连接',
          icon: Icons.usb,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      initialValue: _selectedPort,
                      isExpanded: true,
                      decoration: const InputDecoration(labelText: '串口'),
                      items: _availablePorts
                          .map(
                            (port) => DropdownMenuItem(
                              value: port,
                              child: Text(
                                port,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          )
                          .toList(),
                      onChanged: widget.serialService.isOpen
                          ? null
                          : (v) => setState(() => _selectedPort = v),
                    ),
                  ),
                  IconButton(
                    onPressed: _refreshPorts,
                    icon: const Icon(Icons.refresh),
                    tooltip: '刷新串口列表',
                  ),
                ],
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                initialValue: _baudRate,
                isExpanded: true,
                decoration: const InputDecoration(labelText: '波特率'),
                items: _baudRates
                    .map(
                      (rate) =>
                          DropdownMenuItem(value: rate, child: Text('$rate')),
                    )
                    .toList(),
                onChanged: widget.serialService.isOpen
                    ? null
                    : (v) {
                        if (v != null) setState(() => _baudRate = v);
                      },
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  FilterChip(
                    label: const Text('RTS'),
                    selected: _rtsEnabled,
                    onSelected: widget.serialService.isOpen
                        ? null
                        : (v) => setState(() => _rtsEnabled = v),
                  ),
                  FilterChip(
                    label: const Text('DTR'),
                    selected: _dtrEnabled,
                    onSelected: widget.serialService.isOpen
                        ? null
                        : (v) => setState(() => _dtrEnabled = v),
                  ),
                  FilterChip(
                    label: const Text('HEX'),
                    selected: _hexDisplayMode,
                    onSelected: (v) => setState(() {
                      _hexDisplayMode = v;
                      if (!v) _parseIMU = false;
                    }),
                  ),
                  if (_hexDisplayMode)
                    FilterChip(
                      label: const Text('解析IMU'),
                      selected: _parseIMU,
                      onSelected: (v) => setState(() => _parseIMU = v),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              ValueListenableBuilder<bool>(
                valueListenable: widget.serialService.lockedForFirmwareUpdate,
                builder: (context, locked, _) => FilledButton.icon(
                  onPressed: _selectedPort == null || locked
                      ? null
                      : _togglePort,
                  icon: Icon(
                    locked
                        ? Icons.lock
                        : (widget.serialService.isOpen
                              ? Icons.link_off
                              : Icons.link),
                  ),
                  label: Text(
                    locked
                        ? '固件升级锁定中'
                        : (widget.serialService.isOpen ? '关闭串口' : '打开串口'),
                  ),
                ),
              ),
              if (widget.onOpenFirmwareUpdate != null)
                ValueListenableBuilder<List<SerialService>>(
                  valueListenable: SerialService.connectedServices,
                  builder: (context, _, _) {
                    final portName = widget.serialService.currentPortName;
                    if (!widget.serialService.isOpen || portName == null) {
                      return const SizedBox.shrink();
                    }
                    return ValueListenableBuilder<bool>(
                      valueListenable:
                          widget.serialService.lockedForFirmwareUpdate,
                      builder: (context, locked, _) => Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: OutlinedButton.icon(
                          key: const ValueKey('serial-open-firmware-update'),
                          onPressed: () =>
                              widget.onOpenFirmwareUpdate!(portName),
                          icon: Icon(
                            locked
                                ? Icons.hourglass_top
                                : Icons.system_update_alt,
                            size: 18,
                          ),
                          label: Text(locked ? '查看固件更新进度' : '向此串口更新固件'),
                        ),
                      ),
                    );
                  },
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        AppSectionCard(
          title: '发送与保存',
          icon: Icons.send_outlined,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  FilterChip(
                    key: const ValueKey('serial-stm32-config-mode'),
                    label: const Text('组合导航配置模式'),
                    selected: _stm32ConfigMode,
                    onSelected: (v) => setState(() {
                      _stm32ConfigMode = v;
                      if (v) {
                        _filterConfigOnly = true;
                        _incompleteLine = '';
                        _resetConfigParsers();
                      } else {
                        _filterConfigOnly = false;
                      }
                    }),
                  ),
                  FilterChip(
                    key: const ValueKey('serial-filter-config-only'),
                    label: const Text('过滤IMU/导航'),
                    selected: _filterConfigOnly,
                    onSelected: (v) => setState(() {
                      _filterConfigOnly = v;
                      if (v) {
                        _incompleteLine = '';
                        _resetConfigParsers();
                      }
                    }),
                  ),
                ],
              ),
              if (_stm32ConfigMode) ...[
                const SizedBox(height: 6),
                Text(
                  'USART6 460800 8N1 · 自动计算 CRC32 并封装 uart_mux 帧（set wifi_ssid/wifi_pass 自动转 Base64）',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 8),
                ValueListenableBuilder<bool>(
                  valueListenable: widget.serialService.lockedForFirmwareUpdate,
                  builder: (context, locked, _) => Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      OutlinedButton(
                        key: const ValueKey('stm32-cmd-get-config'),
                        onPressed: locked
                            ? null
                            : () => _sendStm32Command('get config'),
                        child: const Text('读取配置'),
                      ),
                      OutlinedButton(
                        key: const ValueKey('stm32-cmd-saveconfig'),
                        onPressed: locked
                            ? null
                            : () => _sendStm32Command('saveconfig'),
                        child: const Text('保存Flash'),
                      ),
                      OutlinedButton(
                        key: const ValueKey('stm32-cmd-get-platform'),
                        onPressed: locked
                            ? null
                            : () => _sendStm32Command('get platform'),
                        child: const Text('查平台'),
                      ),
                      OutlinedButton(
                        key: const ValueKey('stm32-cmd-get-sourcetable'),
                        onPressed: locked
                            ? null
                            : () => _sendStm32Command('get sourcetable'),
                        child: const Text('查4G源表'),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                DropdownButtonFormField<String>(
                  key: const ValueKey('stm32-cmd-template'),
                  initialValue: _selectedTemplate,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: '常用命令模板'),
                  items: [
                    for (final item in kStm32ConfigTemplates)
                      DropdownMenuItem<String>(
                        value: item.command,
                        child: Text(
                          item.label,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (value) {
                    if (value == null) return;
                    setState(() {
                      _selectedTemplate = value;
                      _sendController.text = value;
                    });
                  },
                ),
              ],
              const SizedBox(height: 8),
              TextField(
                controller: _sendController,
                decoration: InputDecoration(
                  labelText: _stm32ConfigMode ? 'STM32 配置命令' : '发送内容',
                  hintText: _stm32ConfigMode
                      ? '例如 get config 或 set navrate 20'
                      : '输入要发送的内容…',
                ),
                onSubmitted: (_) => _sendData(),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (!_stm32ConfigMode)
                    FilterChip(
                      label: const Text(r'自动添加 \r\n'),
                      selected: _addCRLF,
                      onSelected: (v) => setState(() => _addCRLF = v),
                    ),
                  ValueListenableBuilder<bool>(
                    valueListenable:
                        widget.serialService.lockedForFirmwareUpdate,
                    builder: (context, locked, _) => FilledButton.icon(
                      onPressed: locked ? null : _sendData,
                      icon: Icon(locked ? Icons.lock : Icons.send_outlined),
                      label: Text(
                        locked
                            ? '固件升级锁定中'
                            : (_stm32ConfigMode ? '发送配置' : '发送'),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: widget.globalSaving ? null : _toggleSaveToFile,
                icon: Icon(_isSavingToFile ? Icons.stop : Icons.save_alt),
                label: Text(
                  widget.globalSaving
                      ? '一键保存中'
                      : (_isSavingToFile ? '停止保存' : '保存到文件'),
                ),
              ),
            ],
          ),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Padding(
      padding: const EdgeInsets.all(12),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide =
              constraints.maxWidth >= 880 &&
              MediaQuery.textScalerOf(context).scale(14) <= 21;
          if (wide) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: _buildLogArea()),
                const SizedBox(width: 12),
                SizedBox(width: 340, child: _buildControlsArea()),
              ],
            );
          }
          return Column(
            children: [
              Expanded(child: _buildLogArea()),
              const SizedBox(height: 8),
              Expanded(child: _buildControlsArea()),
            ],
          );
        },
      ),
    );
  }
}

List<String> _getKnownPorts(dynamic message) {
  return SerialPort.availablePorts;
}

Future<String> _buildSerialSaveFilePath(String portName) async {
  final directory = await getApplicationDocumentsDirectory();
  final now = DateTime.now();
  final formatter = DateFormat('yyyy-MM-dd-HH-mm-ss');
  final timestamp = formatter.format(now);
  final safePortName = _safeSerialFileName(portName);
  return '${directory.path}${Platform.pathSeparator}$safePortName-$timestamp.dat';
}

String _safeSerialFileName(String portName) {
  String name = portName;
  if (Platform.isLinux && name.startsWith('/dev/')) {
    name = name.substring(5);
  }
  return name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
}
