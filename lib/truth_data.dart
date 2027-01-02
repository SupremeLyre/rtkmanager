import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';

enum TruthField {
  gpsWeek,
  gpsSeconds,
  utcTime,
  latitude,
  longitude,
  height,
  velocityEast,
  velocityNorth,
  velocityUp,
  roll,
  pitch,
  heading,
}

DateTime gpsTimeToUtc(
  int week,
  double seconds, {
  int gpsUtcOffsetSeconds = 18,
}) {
  return withRtkArena((arena) {
    final outMicros = arena.allocBytes<Int64>(8);
    final errBuf = arena.allocBytes<Char>(256);
    final rc = RtkCoreBindings.instance.gpsTimeToUtcMicros(
      week,
      seconds,
      gpsUtcOffsetSeconds,
      outMicros,
      errBuf,
      256,
    );
    if (rc != RtkStatus.ok) {
      throw FormatException(RtkNativeMemory.fromNativeCStr(errBuf));
    }
    return DateTime.fromMicrosecondsSinceEpoch(outMicros.value, isUtc: true);
  });
}

class TruthColumnMapping {
  TruthColumnMapping({required Map<TruthField, int> columns, this.delimiter})
    : columns = Map.unmodifiable(columns);

  final Map<TruthField, int> columns;
  final String? delimiter;

  int? operator [](TruthField field) => columns[field];

  static final _nonAlnumRegExp = RegExp(r'[^a-z0-9]');

  static TruthColumnMapping autoDetect(
    List<String> header, {
    String? delimiter,
  }) {
    final columns = <TruthField, int>{};
    for (var i = 0; i < header.length; i++) {
      final name = header[i].toLowerCase().replaceAll(_nonAlnumRegExp, '');
      final field = _aliases[name];
      if (field != null) columns.putIfAbsent(field, () => i);
    }
    return TruthColumnMapping(columns: columns, delimiter: delimiter);
  }

  void writeToNative(RtkTruthMappingStruct dst) {
    for (var i = 0; i < TruthField.values.length; i++) {
      final v = columns[TruthField.values[i]];
      dst.columns[i] = v ?? -1;
    }
    dst.delimiterCode = switch (delimiter) {
      ',' => 1,
      '\t' => 2,
      'whitespace' => 3,
      _ => 0,
    };
  }

  static TruthColumnMapping fromNative(RtkTruthMappingStruct src) {
    final cols = <TruthField, int>{};
    for (var i = 0; i < TruthField.values.length; i++) {
      final v = src.columns[i];
      if (v >= 0) cols[TruthField.values[i]] = v;
    }
    final delim = switch (src.delimiterCode) {
      1 => ',',
      2 => '\t',
      3 => 'whitespace',
      _ => null,
    };
    return TruthColumnMapping(columns: cols, delimiter: delim);
  }

  static const _aliases = {
    'week': TruthField.gpsWeek,
    'gpsweek': TruthField.gpsWeek,
    'gpsw': TruthField.gpsWeek,
    'gpstime': TruthField.gpsSeconds,
    'gpsseconds': TruthField.gpsSeconds,
    'gpst': TruthField.gpsSeconds,
    'tow': TruthField.gpsSeconds,
    'secondsofweek': TruthField.gpsSeconds,
    'sow': TruthField.gpsSeconds,
    'utc': TruthField.utcTime,
    'utctime': TruthField.utcTime,
    'utcdatetime': TruthField.utcTime,
    'timestamp': TruthField.utcTime,
    'datetime': TruthField.utcTime,
    'latitude': TruthField.latitude,
    'lat': TruthField.latitude,
    'latitudedeg': TruthField.latitude,
    'longitude': TruthField.longitude,
    'lon': TruthField.longitude,
    'long': TruthField.longitude,
    'lng': TruthField.longitude,
    'longitudedeg': TruthField.longitude,
    'hell': TruthField.height,
    'height': TruthField.height,
    'ellipsoidheight': TruthField.height,
    'altitude': TruthField.height,
    'alt': TruthField.height,
    'veast': TruthField.velocityEast,
    've': TruthField.velocityEast,
    'velocityeast': TruthField.velocityEast,
    'eastvelocity': TruthField.velocityEast,
    'vnorth': TruthField.velocityNorth,
    'vn': TruthField.velocityNorth,
    'velocitynorth': TruthField.velocityNorth,
    'northvelocity': TruthField.velocityNorth,
    'vup': TruthField.velocityUp,
    'vu': TruthField.velocityUp,
    'velocityup': TruthField.velocityUp,
    'upvelocity': TruthField.velocityUp,
    'roll': TruthField.roll,
    'rolldeg': TruthField.roll,
    'pitch': TruthField.pitch,
    'pitchdeg': TruthField.pitch,
    'heading': TruthField.heading,
    'headingdeg': TruthField.heading,
    'yaw': TruthField.heading,
    'azimuth': TruthField.heading,
  };
}

class TruthSample {
  static const int _bitHeight = 1 << 0;
  static const int _bitVe = 1 << 1;
  static const int _bitVn = 1 << 2;
  static const int _bitVu = 1 << 3;
  static const int _bitRoll = 1 << 4;
  static const int _bitPitch = 1 << 5;
  static const int _bitHeading = 1 << 6;

  TruthSample({
    required DateTime utcTime,
    required this.latitude,
    required this.longitude,
    double? height,
    double? velocityEast,
    double? velocityNorth,
    double? velocityUp,
    double? roll,
    double? pitch,
    double? heading,
  }) : _utcMicros = utcTime.toUtc().microsecondsSinceEpoch,
       _present =
           (height != null ? _bitHeight : 0) |
           (velocityEast != null ? _bitVe : 0) |
           (velocityNorth != null ? _bitVn : 0) |
           (velocityUp != null ? _bitVu : 0) |
           (roll != null ? _bitRoll : 0) |
           (pitch != null ? _bitPitch : 0) |
           (heading != null ? _bitHeading : 0),
       _height = height ?? 0.0,
       _velocityEast = velocityEast ?? 0.0,
       _velocityNorth = velocityNorth ?? 0.0,
       _velocityUp = velocityUp ?? 0.0,
       _roll = roll ?? 0.0,
       _pitch = pitch ?? 0.0,
       _heading = heading ?? 0.0;

  const TruthSample.fromMicros({
    required int utcMicros,
    required this.latitude,
    required this.longitude,
    double? height,
    double? velocityEast,
    double? velocityNorth,
    double? velocityUp,
    double? roll,
    double? pitch,
    double? heading,
  }) : _utcMicros = utcMicros,
       _present =
           (height != null ? _bitHeight : 0) |
           (velocityEast != null ? _bitVe : 0) |
           (velocityNorth != null ? _bitVn : 0) |
           (velocityUp != null ? _bitVu : 0) |
           (roll != null ? _bitRoll : 0) |
           (pitch != null ? _bitPitch : 0) |
           (heading != null ? _bitHeading : 0),
       _height = height ?? 0.0,
       _velocityEast = velocityEast ?? 0.0,
       _velocityNorth = velocityNorth ?? 0.0,
       _velocityUp = velocityUp ?? 0.0,
       _roll = roll ?? 0.0,
       _pitch = pitch ?? 0.0,
       _heading = heading ?? 0.0;

  const TruthSample._fromPacked({
    required int utcMicros,
    required int present,
    required this.latitude,
    required this.longitude,
    required double height,
    required double velocityEast,
    required double velocityNorth,
    required double velocityUp,
    required double roll,
    required double pitch,
    required double heading,
  }) : _utcMicros = utcMicros,
       _present = present,
       _height = height,
       _velocityEast = velocityEast,
       _velocityNorth = velocityNorth,
       _velocityUp = velocityUp,
       _roll = roll,
       _pitch = pitch,
       _heading = heading;

  final int _utcMicros;
  final int _present;
  final double latitude;
  final double longitude;
  final double _height;
  final double _velocityEast;
  final double _velocityNorth;
  final double _velocityUp;
  final double _roll;
  final double _pitch;
  final double _heading;

  int get utcMicrosecondsSinceEpoch => _utcMicros;
  int get presentFlags => _present;
  DateTime get utcTime =>
      DateTime.fromMicrosecondsSinceEpoch(_utcMicros, isUtc: true);
  double? get height => (_present & _bitHeight) != 0 ? _height : null;
  double? get velocityEast => (_present & _bitVe) != 0 ? _velocityEast : null;
  double? get velocityNorth => (_present & _bitVn) != 0 ? _velocityNorth : null;
  double? get velocityUp => (_present & _bitVu) != 0 ? _velocityUp : null;
  double? get roll => (_present & _bitRoll) != 0 ? _roll : null;
  double? get pitch => (_present & _bitPitch) != 0 ? _pitch : null;
  double? get heading => (_present & _bitHeading) != 0 ? _heading : null;
}

class TruthDataset {
  TruthDataset({
    required this.sourcePath,
    required List<TruthSample> samples,
    TruthColumnMapping? mapping,
    List<String> headers = const [],
    this.skippedRows = 0,
  }) : samples = List.unmodifiable(samples),
       mapping = mapping ?? TruthColumnMapping(columns: {}),
       headers = List.unmodifiable(headers);

  final String sourcePath;
  final List<TruthSample> samples;
  final TruthColumnMapping mapping;
  final List<String> headers;
  final int skippedRows;
}

class TruthFilePreview {
  TruthFilePreview({
    required List<String> headers,
    required List<List<String>> exampleRows,
    required this.mapping,
    required this.headerLineIndex,
  }) : headers = List.unmodifiable(headers),
       exampleRows = List.unmodifiable(
         exampleRows.map((row) => List<String>.unmodifiable(row)),
       );

  final List<String> headers;
  final List<List<String>> exampleRows;
  final TruthColumnMapping mapping;
  final int? headerLineIndex;
  TruthColumnMapping get detectedMapping => mapping;
}

List<String> _readStringList(RtkTruthStringListStruct list) {
  final n = list.count;
  if (n <= 0) return const [];
  final buf = list.buf.cast<Uint8>();
  final offsets = list.offsets;
  final lengths = list.lengths;
  return List<String>.generate(n, (i) {
    final len = lengths[i];
    if (len <= 0) return '';
    return RtkNativeMemory.fromNativeUtf8(buf + offsets[i], len);
  }, growable: false);
}

TruthDataset _materializeTruthDataset(
  String sourcePath,
  Pointer<RtkTruthDatasetResultStruct> ptr,
) {
  final r = ptr.ref;
  final n = r.count;
  final utcMicros = n > 0 ? r.utcMicros.asTypedList(n) : null;
  final flags = n > 0 ? r.flags.asTypedList(n) : null;
  final lats = n > 0 ? r.lat.asTypedList(n) : null;
  final lons = n > 0 ? r.lon.asTypedList(n) : null;
  final heights = n > 0 ? r.height.asTypedList(n) : null;
  final ves = n > 0 ? r.ve.asTypedList(n) : null;
  final vns = n > 0 ? r.vn.asTypedList(n) : null;
  final vus = n > 0 ? r.vu.asTypedList(n) : null;
  final rolls = n > 0 ? r.roll.asTypedList(n) : null;
  final pitches = n > 0 ? r.pitch.asTypedList(n) : null;
  final headings = n > 0 ? r.heading.asTypedList(n) : null;

  final samples = List<TruthSample>.generate(n, (i) {
    return TruthSample._fromPacked(
      utcMicros: utcMicros![i],
      present: flags![i],
      latitude: lats![i],
      longitude: lons![i],
      height: heights![i],
      velocityEast: ves![i],
      velocityNorth: vns![i],
      velocityUp: vus![i],
      roll: rolls![i],
      pitch: pitches![i],
      heading: headings![i],
    );
  }, growable: false);

  return TruthDataset(
    sourcePath: sourcePath,
    samples: samples,
    mapping: TruthColumnMapping.fromNative(r.mapping),
    headers: _readStringList(r.headers),
    skippedRows: r.skippedRows,
  );
}

Future<TruthFilePreview> previewTruthFile(String path) async {
  return withRtkArena((arena) {
    final pathPtr = arena.toUtf8(path);
    final outPtr = arena.allocBytes<Pointer<RtkTruthPreviewResultStruct>>(8);
    final errBuf = arena.allocBytes<Char>(512);
    final rc = RtkCoreBindings.instance.truthPreviewFile(
      pathPtr,
      outPtr,
      errBuf,
      512,
    );
    if (rc != RtkStatus.ok) {
      throw FormatException(RtkNativeMemory.fromNativeCStr(errBuf));
    }
    final resPtr = outPtr.value;
    try {
      final r = resPtr.ref;
      final examples = <List<String>>[
        for (var i = 0; i < r.exampleCount; i++) _readStringList(r.examples[i]),
      ];
      return TruthFilePreview(
        headers: _readStringList(r.headers),
        exampleRows: examples,
        mapping: TruthColumnMapping.fromNative(r.mapping),
        headerLineIndex: r.hasHeaderLineIndex != 0 ? r.headerLineIndex : null,
      );
    } finally {
      RtkCoreBindings.instance.truthPreviewFree(resPtr);
    }
  });
}

Future<TruthDataset> readTruthFile(
  String path, {
  TruthColumnMapping? mapping,
  int gpsUtcOffsetSeconds = 18,
}) async {
  final bindings = RtkCoreBindings.instance;
  final pathPtr = RtkNativeMemory.toNativeUtf8(path).cast<Char>();
  Pointer<RtkTruthMappingStruct> mPtr = nullptr;
  if (mapping != null) {
    mPtr = RtkNativeMemory.alloc<RtkTruthMappingStruct>(
      sizeOf<RtkTruthMappingStruct>(),
    );
    mapping.writeToNative(mPtr.ref);
  }
  final Pointer<RtkTruthJobHandle> job;
  try {
    job = bindings.truthJobStart(pathPtr, mPtr, gpsUtcOffsetSeconds);
  } finally {
    RtkNativeMemory.free(pathPtr);
    RtkNativeMemory.free(mPtr);
  }
  if (job == nullptr) {
    throw const FormatException('无法启动真值读取任务。');
  }
  final processedPtr = RtkNativeMemory.alloc<Int64>(8);
  final totalPtr = RtkNativeMemory.alloc<Int64>(8);
  final errBuf = RtkNativeMemory.alloc<Char>(512);
  try {
    while (true) {
      final st = bindings.truthJobPoll(job, processedPtr, totalPtr, errBuf, 512);
      if (st == RtkJobState.done) {
        final dsPtr = bindings.truthJobTakeResult(job);
        if (dsPtr == nullptr) {
          throw const FormatException('真值读取返回空结果。');
        }
        try {
          return _materializeTruthDataset(path, dsPtr);
        } finally {
          bindings.truthDatasetFree(dsPtr);
        }
      }
      if (st == RtkJobState.error) {
        throw FormatException(RtkNativeMemory.fromNativeCStr(errBuf));
      }
      if (st == RtkJobState.cancelled) {
        throw const FormatException('真值读取已取消。');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  } finally {
    bindings.truthJobDestroy(job);
    RtkNativeMemory.free(processedPtr);
    RtkNativeMemory.free(totalPtr);
    RtkNativeMemory.free(errBuf);
  }
}

TruthDataset parseTruthText(
  String text, {
  String sourcePath = '',
  TruthColumnMapping? mapping,
  int gpsUtcOffsetSeconds = 18,
}) {
  return withRtkArena((arena) {
    final bytes = utf8.encode(text);
    final textPtr = bytes.isEmpty
        ? nullptr.cast<Char>()
        : arena.copyBytes(bytes).cast<Char>();
    Pointer<RtkTruthMappingStruct> mPtr = nullptr;
    if (mapping != null) {
      mPtr = arena.allocBytes<RtkTruthMappingStruct>(
        sizeOf<RtkTruthMappingStruct>(),
      );
      mapping.writeToNative(mPtr.ref);
    }
    final outPtr = arena.allocBytes<Pointer<RtkTruthDatasetResultStruct>>(8);
    final errBuf = arena.allocBytes<Char>(512);
    final rc = RtkCoreBindings.instance.truthParseText(
      textPtr,
      bytes.length,
      mPtr,
      gpsUtcOffsetSeconds,
      outPtr,
      errBuf,
      512,
    );
    if (rc != RtkStatus.ok) {
      throw FormatException(RtkNativeMemory.fromNativeCStr(errBuf));
    }
    final dsPtr = outPtr.value;
    try {
      return _materializeTruthDataset(sourcePath, dsPtr);
    } finally {
      RtkCoreBindings.instance.truthDatasetFree(dsPtr);
    }
  });
}
