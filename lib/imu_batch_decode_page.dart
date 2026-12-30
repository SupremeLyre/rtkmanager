import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:material_ui/material_ui.dart';
import 'package:file_picker/file_picker.dart';
import 'imu_data_parser.dart';
import 'phone_capture_service.dart';
import 'app_ui.dart';

class FileItem {
  final String path;
  String status;
  double progress;
  bool isSelected;
  String? outputPath;
  FileItem({
    required this.path,
    this.status = '等待解码',
    this.progress = 0.0,
    this.isSelected = false,
  });
}

class ImuBatchDecodePage extends StatefulWidget {
  final VoidCallback onOpenDrawer;

  const ImuBatchDecodePage({super.key, required this.onOpenDrawer});

  @override
  State<ImuBatchDecodePage> createState() => _ImuBatchDecodePageState();
}

class _ImuBatchDecodePageState extends State<ImuBatchDecodePage>
    with WidgetsBindingObserver {
  final List<FileItem> _files = [];
  String? _outputDir;
  bool _isDecoding = false;

  // 设置项
  bool _useTidCompensation = !Platform.isAndroid;
  bool _outputEuler = false;
  bool _outputQuat = false;
  bool _outputPos = false;
  bool _outputVel = false;
  bool _outputStatus = false;
  bool _outputTemp = false;
  bool _outputTid = false;
  bool _decodeOnlyNavigationFrames = !Platform.isAndroid;
  bool _outputMag = false;
  bool _storageGranted = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (Platform.isAndroid) {
      // A failed initialization is reported when decoding is requested.
      _prepareOutputDirectory().catchError((Object _) {});
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && Platform.isAndroid) {
      _prepareOutputDirectory().catchError((Object _) {});
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _prepareOutputDirectory() async {
    final granted = await PhoneCaptureService.hasStoragePermission();
    if (!granted) {
      if (mounted) setState(() => _storageGranted = false);
      return;
    }
    final path = await PhoneCaptureService.channel.invokeMethod<String>(
      'decodeDirectory',
    );
    if (mounted) {
      setState(() {
        _storageGranted = true;
        _outputDir = path;
      });
    }
  }

  Future<void> _pickCapture() async {
    try {
      final sessions = await PhoneCaptureService.sessions();
      if (!mounted) return;
      final paths = await showDialog<List<String>>(
        context: context,
        builder: (context) => SimpleDialog(
          title: const Text('选择手机采集'),
          children: [
            if (sessions.isEmpty)
              const Padding(padding: EdgeInsets.all(16), child: Text('尚无采集文件')),
            for (final session in sessions)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(
                  context,
                  (session['files'] as List)
                      .cast<String>()
                      .where((p) => p.endsWith('.bin'))
                      .toList(),
                ),
                child: Text(session['name'] as String),
              ),
          ],
        ),
      );
      if (!mounted || paths == null) return;
      setState(() {
        _decodeOnlyNavigationFrames = false;
        _useTidCompensation = false;
        for (final path in paths) {
          if (!_files.any((f) => f.path == path)) {
            _files.add(FileItem(path: path));
          }
          if (path.endsWith('mag.bin')) _outputMag = true;
        }
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('读取采集文件失败：$e')));
      }
    }
  }

  Future<void> _pickFiles() async {
    FilePickerResult? result = await FilePicker.platform.pickFiles(
      allowMultiple: true,
    );
    if (result != null && mounted) {
      setState(() {
        for (var file in result.paths) {
          if (file != null) {
            // Check if already exist to prevent duplicates if preferred
            if (!_files.any((f) => f.path == file)) {
              _files.add(FileItem(path: file));
            }
          }
        }
      });
    }
  }

  Future<void> _pickOutputDir() async {
    String? selectedDirectory = await FilePicker.platform.getDirectoryPath();
    if (selectedDirectory != null && mounted) {
      setState(() {
        _outputDir = selectedDirectory;
      });
    }
  }

  Future<void> _startDecode() async {
    if (_isDecoding || _files.isEmpty) return;
    if (Platform.isAndroid && _outputDir == null) {
      try {
        await _prepareOutputDirectory();
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('输出目录不可用：$e')));
        }
        return;
      }
      if (_outputDir == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('请先授予“所有文件访问权限”后再开始解码')),
          );
        }
        return;
      }
    }
    if (!mounted) return;
    setState(() {
      _isDecoding = true;
    });

    for (var item in _files) {
      if (item.status == '完成') continue;

      setState(() {
        item.status = '解码中...';
        item.progress = 0.0;
      });

      try {
        final lastSep = item.path.lastIndexOf(Platform.pathSeparator);
        final fileName = lastSep != -1
            ? item.path.substring(lastSep + 1)
            : item.path;

        final outDir = _outputDir ?? File(item.path).parent.path;
        final outputName =
            Platform.isAndroid &&
                File(item.path).parent.path.contains('Capture_')
            ? '${File(item.path).parent.path.split(Platform.pathSeparator).last}_$fileName.csv'
            : '$fileName.csv';
        final outPath = '$outDir${Platform.pathSeparator}$outputName';

        final receivePort = ReceivePort();
        Isolate? isolate;
        Object? workerError;
        final doneCompleter = Completer<void>();
        final subscription = receivePort.listen((message) {
          if (message is double) {
            if (mounted) {
              setState(() {
                item.progress = message;
              });
            }
          } else if (message == null) {
            if (!doneCompleter.isCompleted) doneCompleter.complete();
          } else if (message is List && message.length == 2) {
            workerError = message[0];
            if (!doneCompleter.isCompleted) doneCompleter.complete();
          }
        });

        try {
          final request = _DecodeRequest(
            inputPath: item.path,
            outputPath: outPath,
            sendPort: receivePort.sendPort,
            useTidCompensation: _useTidCompensation,
            outputEuler: _outputEuler,
            outputQuat: _outputQuat,
            outputPos: _outputPos,
            outputVel: _outputVel,
            outputStatus: _outputStatus,
            outputTemp: _outputTemp,
            outputTid: _outputTid,
            decodeOnlyNavigationFrames: _decodeOnlyNavigationFrames,
            outputMag: _outputMag,
          );
          isolate = await Isolate.spawn(_decodeImuFileInIsolate, request);
          await doneCompleter.future;
        } finally {
          await subscription.cancel();
          receivePort.close();
          isolate?.kill(priority: Isolate.immediate);
        }

        if (workerError != null) throw workerError!;
        if (!mounted) return;
        setState(() {
          item.status = '完成';
          item.progress = 1.0;
          item.outputPath = outPath;
        });
      } catch (e) {
        if (!mounted) return;
        setState(() {
          item.status = '错误';
        });
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('解码失败：$e')));
      }
    }

    if (!mounted) return;
    setState(() {
      _isDecoding = false;
    });
  }

  void _clearList() {
    setState(() {
      _files.clear();
      _outputDir = null;
    });
  }

  void _deleteSelected() {
    setState(() {
      _files.removeWhere((item) => item.isSelected);
    });
  }

  Widget _importSection() => AppSectionCard(
    title: '01  导入数据',
    icon: Icons.file_upload_outlined,
    child: Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        OutlinedButton.icon(
          onPressed: _isDecoding ? null : _pickFiles,
          icon: const Icon(Icons.file_upload_outlined),
          label: const Text('导入文件'),
        ),
        if (Platform.isAndroid)
          OutlinedButton.icon(
            onPressed: _isDecoding ? null : _pickCapture,
            icon: const Icon(Icons.phone_android_outlined),
            label: const Text('导入手机采集'),
          ),
      ],
    ),
  );

  Widget _settingsSection() => AppSectionCard(
    title: '02  解码设置',
    icon: Icons.tune,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('只解码组合导航结果', style: TextStyle(fontSize: 14)),
          subtitle: const Text(
            '关闭导出原始 IMU',
            style: TextStyle(fontSize: 12),
          ),
          value: _decodeOnlyNavigationFrames,
          onChanged: _isDecoding
              ? null
              : (v) => setState(() => _decodeOnlyNavigationFrames = v),
        ),
        const Divider(height: 16),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('使用TID补偿时间戳', style: TextStyle(fontSize: 14)),
          subtitle: const Text(
            '手机采集无需开启',
            style: TextStyle(fontSize: 12),
          ),
          value: _useTidCompensation,
          onChanged: _isDecoding
              ? null
              : (v) => setState(() => _useTidCompensation = v),
        ),
        const SizedBox(height: 12),
        const Text('附加输出字段', style: TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            _fieldChip(
              '输出磁场 (µT)',
              Icons.explore_outlined,
              _outputMag,
              (v) => _outputMag = v,
            ),
            _fieldChip(
              '输出欧拉角',
              Icons.screen_rotation_outlined,
              _outputEuler,
              (v) => _outputEuler = v,
            ),
            _fieldChip(
              '输出四元数',
              Icons.view_in_ar_outlined,
              _outputQuat,
              (v) => _outputQuat = v,
            ),
            _fieldChip(
              '输出位置(经纬高)',
              Icons.place_outlined,
              _outputPos,
              (v) => _outputPos = v,
            ),
            _fieldChip(
              '输出速度(东/北/天)',
              Icons.speed_outlined,
              _outputVel,
              (v) => _outputVel = v,
            ),
            _fieldChip(
              '输出状态',
              Icons.verified_outlined,
              _outputStatus,
              (v) => _outputStatus = v,
            ),
            _fieldChip(
              '输出温度',
              Icons.thermostat_outlined,
              _outputTemp,
              (v) => _outputTemp = v,
            ),
            _fieldChip('输出TID', Icons.tag, _outputTid, (v) => _outputTid = v),
          ],
        ),
        const SizedBox(height: 12),
        const MobileNotice('单位：g / °/s，缺失轴留空'),
      ],
    ),
  );

  Widget _exportSection() => AppSectionCard(
    title: '03  导出 CSV',
    icon: Icons.table_chart_outlined,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('输出目录', style: TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 8),
        SelectableText(
          _outputDir ?? (Platform.isAndroid ? '解码时自动准备本地目录' : '默认(同源文件目录)'),
          style: const TextStyle(fontSize: 12, height: 1.6),
        ),
        if (Platform.isAndroid && !_storageGranted) ...[
          const SizedBox(height: 12),
          const MobileNotice(
            '请授予所有文件访问权限以保存 CSV',
            error: true,
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: PhoneCaptureService.requestStoragePermission,
            icon: const Icon(Icons.folder_open_outlined),
            label: const Text('授予所有文件访问权限'),
          ),
        ],
        if (!Platform.isAndroid) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _isDecoding ? null : _pickOutputDir,
            icon: const Icon(Icons.folder_open_outlined),
            label: const Text('选择输出目录'),
          ),
        ],
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: _isDecoding || _files.isEmpty ? null : _startDecode,
          icon: Icon(_isDecoding ? Icons.hourglass_top : Icons.play_arrow),
          label: Text(_isDecoding ? '正在解码…' : '开始解码'),
        ),
      ],
    ),
  );

  Widget _sharedContent() => Padding(
    padding: const EdgeInsets.all(12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        MobileHero(
          title: 'IMU 批量解码',
          description: 'BIN 批量转为 CSV',
          icon: Icons.transform,
          status: MobileStatusChip(
            _isDecoding ? '正在解码' : 'BIN → CSV',
            icon: _isDecoding ? Icons.hourglass_top : Icons.swap_horiz,
            emphasized: _isDecoding,
          ),
        ),
        const SizedBox(height: 12),
        _importSection(),
        const SizedBox(height: 12),
        AppColumns(
          primaryFlex: 2,
          primary: _settingsSection(),
          secondary: _exportSection(),
        ),
        MobileSectionTitle(
          '文件队列 · ${_files.length}',
          icon: Icons.playlist_add_check,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                tooltip: '清空列表',
                onPressed: _isDecoding ? null : _clearList,
                icon: const Icon(Icons.clear_all),
              ),
              IconButton(
                tooltip: '删除选中',
                onPressed: _isDecoding || !_files.any((f) => f.isSelected)
                    ? null
                    : _deleteSelected,
                icon: const Icon(Icons.delete_outline),
              ),
            ],
          ),
        ),
        if (_files.isNotEmpty)
          Align(
            alignment: Alignment.centerLeft,
            child: MobileStatusChip(
              '${_files.where((f) => f.status == '完成').length} / ${_files.length} 已完成',
              icon: Icons.task_alt,
            ),
          ),
        if (_files.isEmpty)
          const MobileEmptyState(
            icon: Icons.upload_file_outlined,
            title: '等待导入文件',
            message: '点击上方导入 BIN 文件',
          ),
      ],
    ),
  );

  Widget _fieldChip(
    String label,
    IconData icon,
    bool selected,
    ValueChanged<bool> change,
  ) => FilterChip(
    avatar: ExcludeSemantics(child: Icon(icon, size: 18)),
    label: Text(label),
    selected: selected,
    materialTapTargetSize: MaterialTapTargetSize.padded,
    onSelected: _isDecoding ? null : (v) => setState(() => change(v)),
  );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppPageBar(title: 'IMU 批量解码', onOpenDrawer: widget.onOpenDrawer),
      body: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(child: _sharedContent()),
          SliverList.builder(
            itemCount: _files.length,
            itemBuilder: (context, index) {
              final item = _files[index];
              return Card(
                margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Checkbox(
                            value: item.isSelected,
                            onChanged: _isDecoding
                                ? null
                                : (v) => setState(
                                    () => item.isSelected = v ?? false,
                                  ),
                          ),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    const ExcludeSemantics(
                                      child: Icon(
                                        Icons.description_outlined,
                                        size: 20,
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        item.path.split(RegExp(r'[/\\]')).last,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                SelectableText(
                                  item.path,
                                  style: const TextStyle(
                                    fontSize: 12,
                                    height: 1.6,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      if (item.status == '解码中...')
                        LinearProgressIndicator(value: item.progress),
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: MobileStatusChip(
                          item.status == '解码中...'
                              ? '解码中 · ${(item.progress * 100).toStringAsFixed(1)}%'
                              : item.status,
                          icon: item.status == '完成'
                              ? Icons.check_circle_outline
                              : item.status == '错误'
                              ? Icons.error_outline
                              : Icons.hourglass_top,
                          emphasized: item.status == '完成',
                        ),
                      ),
                      if (item.outputPath != null)
                        SelectableText(item.outputPath!),
                      if (Platform.isAndroid && item.outputPath != null)
                        TextButton.icon(
                          onPressed: () async {
                            try {
                              await PhoneCaptureService.channel
                                  .invokeMethod<void>('share', {
                                    'paths': [item.outputPath],
                                  });
                            } catch (e) {
                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text('分享失败：$e')),
                                );
                              }
                            }
                          },
                          icon: const Icon(Icons.share),
                          label: const Text('分享 CSV'),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

class _DecodeRequest {
  const _DecodeRequest({
    required this.inputPath,
    required this.outputPath,
    required this.sendPort,
    required this.useTidCompensation,
    required this.outputEuler,
    required this.outputQuat,
    required this.outputPos,
    required this.outputVel,
    required this.outputStatus,
    required this.outputTemp,
    required this.outputTid,
    required this.decodeOnlyNavigationFrames,
    required this.outputMag,
  });

  final String inputPath;
  final String outputPath;
  final SendPort sendPort;
  final bool useTidCompensation;
  final bool outputEuler;
  final bool outputQuat;
  final bool outputPos;
  final bool outputVel;
  final bool outputStatus;
  final bool outputTemp;
  final bool outputTid;
  final bool decodeOnlyNavigationFrames;
  final bool outputMag;
}

bool _hasNavigationPayloadWorker(ImuData data) {
  return data.lat != null ||
      data.lon != null ||
      data.alt != null ||
      data.ve != null ||
      data.vn != null ||
      data.vu != null ||
      data.fusionState != null ||
      data.gnssState != null ||
      data.pitch != null ||
      data.roll != null ||
      data.yaw != null ||
      data.q0 != null ||
      data.q1 != null ||
      data.q2 != null ||
      data.q3 != null;
}

Future<void> _decodeImuFileInIsolate(_DecodeRequest req) async {
  IOSink? openedSink;
  try {
    final parser = ImuDataParser();
    final file = File(req.inputPath);
    final totalBytes = await file.length();
    var processedBytes = 0;
    var lastFlushBytes = 0;

    final outFile = File(req.outputPath);
    final sink = outFile.openWrite();
    openedSink = sink;
    final outputBuffer = StringBuffer();
    final gpsEpoch = DateTime.utc(1980, 1, 6);

    outputBuffer.write(
      req.decodeOnlyNavigationFrames
          ? 'GPSWeek,GPSSow'
          : 'GPSWeek,GPSSow,gx,gy,gz,ax,ay,az',
    );
    if (req.outputTid) outputBuffer.write(',tid');
    if (req.outputEuler) outputBuffer.write(',pitch,roll,yaw');
    if (req.outputQuat) outputBuffer.write(',q0,q1,q2,q3');
    if (req.outputPos) outputBuffer.write(',lat,lon,alt');
    if (req.outputVel) outputBuffer.write(',ve,vn,vu');
    if (req.outputStatus) outputBuffer.write(',fusionState,gnssState');
    if (req.outputTemp) outputBuffer.write(',tempImu');
    if (req.outputMag) outputBuffer.write(',mx_uT,my_uT,mz_uT');
    outputBuffer.writeln();

    void writeF6(double? val) {
      outputBuffer.write(',');
      if (val != null) {
        outputBuffer.write(val.toStringAsFixed(6).padLeft(10));
      }
    }

    var isCompensating = false;
    var recoveryFrames = 0;
    var lastTid = -1;
    DateTime? lastOrigDt;
    DateTime? lastCompDt;

    await for (final chunk in file.openRead()) {
      parser.parseData(chunk, (imuData) {
        final hasRawImuFrame = imuData.hasRawImu;
        final hasNavPayload = _hasNavigationPayloadWorker(imuData);
        if (req.decodeOnlyNavigationFrames) {
          if (!hasNavPayload && !(req.outputMag && imuData.hasMag)) return;
        } else {
          if (!hasRawImuFrame && !(req.outputMag && imuData.hasMag)) return;
        }

        final year = imuData.utcYear ?? 0;
        final month = imuData.utcMonth ?? 0;
        final day = imuData.utcDay ?? 0;
        final hour = imuData.utcHour ?? 0;
        final min = imuData.utcMin ?? 0;
        final sec = imuData.utcSec ?? 0;
        final msec = imuData.utcDateTimeMsec;
        final usec = imuData.utcDateTimeUsec;

        final hasGpsTime =
            imuData.gpsWeek != null && imuData.gpsTowNanos != null;
        if (!hasGpsTime &&
            (year < 1980 || month < 1 || month > 12 || day < 1 || day > 31)) {
          return;
        }

        final origDt = DateTime.utc(
          year,
          month,
          day,
          hour,
          min,
          sec,
          msec,
          usec,
        );
        var compDt = origDt;

        if (hasRawImuFrame &&
            !hasGpsTime &&
            req.useTidCompensation &&
            lastTid != -1 &&
            lastOrigDt != null &&
            lastCompDt != null) {
          final currentTid = imuData.tid ?? 0;
          var diffTid = (currentTid - lastTid) % 60000;
          if (diffTid < 0) diffTid += 60000;

          final elapsedSec = diffTid / 100.0;
          final origDiffSec =
              origDt.difference(lastOrigDt!).inMicroseconds / 1000000.0;
          final fs = imuData.fusionState ?? 0;

          if (!isCompensating) {
            if (fs == 5 && (origDiffSec - elapsedSec).abs() > 0.5) {
              isCompensating = true;
              recoveryFrames = 0;
            }
          } else {
            if (fs == 4 && (origDiffSec - elapsedSec).abs() < 0.5) {
              recoveryFrames++;
              if (recoveryFrames >= 1100) {
                isCompensating = false;
                recoveryFrames = 0;
              }
            } else {
              recoveryFrames = 0;
            }
          }

          if (isCompensating) {
            final elapsedMicros = (elapsedSec * 1000000).round();
            compDt = lastCompDt!.add(Duration(microseconds: elapsedMicros));
          }
        }

        if (hasRawImuFrame) {
          lastTid = imuData.tid ?? 0;
          lastOrigDt = origDt;
          lastCompDt = compDt;
        }

        if (hasGpsTime) {
          final tow = imuData.gpsTowNanos!;
          outputBuffer
            ..write(imuData.gpsWeek)
            ..write(',')
            ..write(tow ~/ 1000000000)
            ..write('.')
            ..write((tow % 1000000000).toString().padLeft(9, '0'));
        } else {
          final gpsDt = compDt.add(const Duration(seconds: 18));
          final diff = gpsDt.difference(gpsEpoch);
          final gpsWeek = diff.inDays ~/ 7;
          final gpsSow =
              (diff.inMicroseconds - gpsWeek * 7 * 24 * 3600 * 1000000) /
              1000000.0;
          outputBuffer
            ..write(gpsWeek)
            ..write(',')
            ..write(gpsSow.toStringAsFixed(6));
        }

        if (!req.decodeOnlyNavigationFrames) {
          writeF6(imuData.wx);
          writeF6(imuData.wy);
          writeF6(imuData.wz);
          writeF6(imuData.ax);
          writeF6(imuData.ay);
          writeF6(imuData.az);
        }
        if (req.outputTid) {
          outputBuffer
            ..write(',')
            ..write((imuData.tid ?? 0).toString().padLeft(5, '0'));
        }
        if (req.outputEuler) {
          outputBuffer
            ..write(',')
            ..write((imuData.pitch ?? 0.0).toStringAsFixed(5).padLeft(11))
            ..write(',')
            ..write((imuData.roll ?? 0.0).toStringAsFixed(5).padLeft(11))
            ..write(',')
            ..write((imuData.yaw ?? 0.0).toStringAsFixed(5).padLeft(11));
        }
        if (req.outputQuat) {
          outputBuffer
            ..write(',')
            ..write((imuData.q0 ?? 0.0).toStringAsFixed(6).padLeft(9))
            ..write(',')
            ..write((imuData.q1 ?? 0.0).toStringAsFixed(6).padLeft(9))
            ..write(',')
            ..write((imuData.q2 ?? 0.0).toStringAsFixed(6).padLeft(9))
            ..write(',')
            ..write((imuData.q3 ?? 0.0).toStringAsFixed(6).padLeft(9));
        }
        if (req.outputPos) {
          outputBuffer
            ..write(',')
            ..write((imuData.lat ?? 0.0).toStringAsFixed(10).padLeft(16))
            ..write(',')
            ..write((imuData.lon ?? 0.0).toStringAsFixed(10).padLeft(15))
            ..write(',')
            ..write((imuData.alt ?? 0.0).toStringAsFixed(3).padLeft(9));
        }
        if (req.outputVel) {
          outputBuffer
            ..write(',')
            ..write((imuData.ve ?? 0.0).toStringAsFixed(3).padLeft(7))
            ..write(',')
            ..write((imuData.vn ?? 0.0).toStringAsFixed(3).padLeft(7))
            ..write(',')
            ..write((imuData.vu ?? 0.0).toStringAsFixed(3).padLeft(7));
        }
        if (req.outputStatus) {
          outputBuffer
            ..write(',')
            ..write(imuData.fusionState ?? 0)
            ..write(',')
            ..write(imuData.gnssState ?? 0);
        }
        if (req.outputTemp) {
          outputBuffer
            ..write(',')
            ..write((imuData.tempImu ?? 0.0).toStringAsFixed(2).padLeft(7));
        }
        if (req.outputMag) {
          writeF6(imuData.mx);
          writeF6(imuData.my);
          writeF6(imuData.mz);
        }
        outputBuffer.writeln();
      }, broadcast: false);

      processedBytes += chunk.length;
      if (processedBytes - lastFlushBytes >= 1024 * 512 ||
          processedBytes == totalBytes) {
        if (outputBuffer.length > 0) {
          sink.write(outputBuffer.toString());
          outputBuffer.clear();
        }
        await sink.flush();
        lastFlushBytes = processedBytes;
        final progress = totalBytes > 0 ? processedBytes / totalBytes : 0.0;
        req.sendPort.send(progress >= 1.0 ? 0.99 : progress);
      }
    }

    if (outputBuffer.length > 0) {
      sink.write(outputBuffer.toString());
    }
    await sink.flush();
    await sink.close();
    openedSink = null;
    req.sendPort.send(null);
  } catch (error, stackTrace) {
    await openedSink?.close();
    req.sendPort.send([error.toString(), stackTrace.toString()]);
  }
}
