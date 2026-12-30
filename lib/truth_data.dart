import 'dart:convert';
import 'dart:io';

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
  if (week < 0 ||
      week > 10000 ||
      !seconds.isFinite ||
      seconds < 0 ||
      seconds >= 604800) {
    throw const FormatException('GPS 周或周内秒超出有效范围。');
  }
  if (gpsUtcOffsetSeconds < 0 || gpsUtcOffsetSeconds > 60) {
    throw const FormatException('GPS−UTC 秒差应在 0 到 60 秒之间。');
  }
  return DateTime.utc(1980, 1, 6).add(
    Duration(
      microseconds: ((week * 604800 + seconds - gpsUtcOffsetSeconds) * 1000000)
          .round(),
    ),
  );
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
       _present = (height != null ? _bitHeight : 0) |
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
       _present = (height != null ? _bitHeight : 0) |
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

Future<TruthFilePreview> previewTruthFile(String path) async {
  var headers = <String>[];
  var examples = <List<String>>[];
  var mapping = TruthColumnMapping(columns: {});
  int? headerLineIndex;
  var lineIndex = 0;
  String? delimiter;
  await for (final line in _fileLines(path)) {
    final content = _content(line);
    if (content.isEmpty) {
      lineIndex++;
      continue;
    }
    final currentDelimiter = delimiter ?? _detectDelimiter(content);
    final tokens = _split(content, currentDelimiter);
    final detected = TruthColumnMapping.autoDetect(
      tokens,
      delimiter: currentDelimiter,
    );
    if (_hasCoordinates(detected)) {
      headers = tokens;
      mapping = detected;
      delimiter = currentDelimiter;
      headerLineIndex = lineIndex;
      examples = [];
    } else if (!_isComment(line) && !_isUnits(tokens)) {
      if (headers.isEmpty && _looksLikeData(tokens)) {
        headers = List.generate(tokens.length, (i) => '列 ${i + 1}');
        delimiter = currentDelimiter;
        mapping = TruthColumnMapping(columns: {}, delimiter: delimiter);
      }
      if (headers.isNotEmpty && _looksLikeData(tokens)) examples.add(tokens);
    }
    if (examples.length == 3 || lineIndex >= 99) break;
    lineIndex++;
  }
  if (headers.isEmpty) throw const FormatException('未找到真值表头或数据列。');
  return TruthFilePreview(
    headers: headers,
    exampleRows: examples,
    mapping: mapping,
    headerLineIndex: headerLineIndex,
  );
}

Future<TruthDataset> readTruthFile(
  String path, {
  TruthColumnMapping? mapping,
  int gpsUtcOffsetSeconds = 18,
}) async {
  final parser = _TruthParser(path, mapping, gpsUtcOffsetSeconds);
  await for (final line in _fileLines(path)) {
    parser.addLine(line);
  }
  return parser.finish();
}

TruthDataset parseTruthText(
  String text, {
  String sourcePath = '',
  TruthColumnMapping? mapping,
  int gpsUtcOffsetSeconds = 18,
}) {
  final parser = _TruthParser(sourcePath, mapping, gpsUtcOffsetSeconds);
  for (final line in const LineSplitter().convert(text)) {
    parser.addLine(line);
  }
  return parser.finish();
}

Stream<String> _fileLines(String path) => File(path)
    .openRead()
    .transform(const Utf8Decoder(allowMalformed: true))
    .transform(const LineSplitter());

class _TruthParser {
  _TruthParser(this.sourcePath, this.mapping, this.gpsUtcOffsetSeconds) {
    if (gpsUtcOffsetSeconds < 0 || gpsUtcOffsetSeconds > 60) {
      throw const FormatException('GPS−UTC 秒差应在 0 到 60 秒之间。');
    }
    if (mapping != null) _validateMapping(mapping!);
  }

  final String sourcePath;
  TruthColumnMapping? mapping;
  final int gpsUtcOffsetSeconds;
  List<String> headers = [];
  String? detectedDelimiter;
  final List<TruthSample> _orderedSamples = [];
  Map<int, TruthSample>? _sampleMap;
  int? _lastMicros;
  var skippedRows = 0;

  void addLine(String line) {
    final content = _content(line);
    if (content.isEmpty) return;
    final delimiter =
        mapping?.delimiter ?? detectedDelimiter ?? _detectDelimiter(content);
    final tokens = _split(content, delimiter);
    final detected = TruthColumnMapping.autoDetect(
      tokens,
      delimiter: delimiter,
    );
    if (_hasCoordinates(detected)) {
      headers = tokens;
      detectedDelimiter = delimiter;
      mapping ??= detected;
      _validateMapping(mapping!);
      return;
    }
    if (_isComment(line) || _isUnits(tokens)) return;
    if (mapping == null) {
      if (_looksLikeData(tokens)) {
        throw const FormatException('无法自动识别真值列，请手动指定经纬度和时间列。');
      }
      return;
    }
    detectedDelimiter ??= delimiter;
    final latitude = _number(tokens, TruthField.latitude);
    final longitude = _number(tokens, TruthField.longitude);
    final utcTime = _time(tokens);
    if (latitude == null ||
        longitude == null ||
        latitude.abs() > 90 ||
        longitude.abs() > 180 ||
        utcTime == null) {
      skippedRows++;
      return;
    }
    final micros = utcTime.toUtc().microsecondsSinceEpoch;
    final sample = TruthSample.fromMicros(
      utcMicros: micros,
      latitude: latitude,
      longitude: longitude,
      height: _number(tokens, TruthField.height),
      velocityEast: _number(tokens, TruthField.velocityEast),
      velocityNorth: _number(tokens, TruthField.velocityNorth),
      velocityUp: _number(tokens, TruthField.velocityUp),
      roll: _number(tokens, TruthField.roll),
      pitch: _number(tokens, TruthField.pitch),
      heading: _number(tokens, TruthField.heading),
    );
    // Fast path for monotonic epochs; promote to a map only on out-of-order rows.
    final map = _sampleMap;
    if (map != null) {
      map[micros] = sample;
    } else if (_lastMicros == null || micros > _lastMicros!) {
      _orderedSamples.add(sample);
      _lastMicros = micros;
    } else if (micros == _lastMicros!) {
      _orderedSamples[_orderedSamples.length - 1] = sample;
    } else {
      final promoted = <int, TruthSample>{
        for (final existing in _orderedSamples)
          existing.utcMicrosecondsSinceEpoch: existing,
      };
      _orderedSamples.clear();
      promoted[micros] = sample;
      _sampleMap = promoted;
    }
  }

  double? _number(List<String> row, TruthField field) {
    final index = mapping![field];
    if (index == null || index >= row.length) return null;
    return _finiteNumber(row[index]);
  }

  DateTime? _time(List<String> row) {
    final utcIndex = mapping![TruthField.utcTime];
    if (utcIndex != null && utcIndex < row.length) {
      final token = row[utcIndex].trim();
      final seconds = _finiteNumber(token);
      if (seconds != null &&
          seconds.abs() >= 100000000 &&
          seconds.abs() < 8640000000000) {
        return DateTime.fromMicrosecondsSinceEpoch(
          (seconds * 1000000).round(),
          isUtc: true,
        );
      }
      if (token.contains(_utcTimeHintRegExp)) {
        final parsed = _strictUtcTime(token);
        if (parsed != null) return parsed;
      }
    }
    final week = _number(row, TruthField.gpsWeek);
    final seconds = _number(row, TruthField.gpsSeconds);
    if (week == null ||
        seconds == null ||
        week != week.roundToDouble() ||
        week < 0 ||
        week > 10000 ||
        seconds < 0 ||
        seconds >= 604800) {
      return null;
    }
    return gpsTimeToUtc(
      week.toInt(),
      seconds,
      gpsUtcOffsetSeconds: gpsUtcOffsetSeconds,
    );
  }

  TruthDataset finish() {
    if (mapping == null) throw const FormatException('未找到可识别的真值列。');
    final map = _sampleMap;
    final List<TruthSample> sorted;
    if (map != null) {
      if (map.isEmpty) throw const FormatException('真值文件中没有有效的时间和经纬度数据。');
      sorted = map.values.toList()
        ..sort(
          (a, b) => a.utcMicrosecondsSinceEpoch.compareTo(
            b.utcMicrosecondsSinceEpoch,
          ),
        );
    } else {
      if (_orderedSamples.isEmpty) {
        throw const FormatException('真值文件中没有有效的时间和经纬度数据。');
      }
      sorted = _orderedSamples;
    }
    return TruthDataset(
      sourcePath: sourcePath,
      samples: sorted,
      mapping: mapping!,
      headers: headers,
      skippedRows: skippedRows,
    );
  }
}

final RegExp _utcTimeHintRegExp = RegExp(r'[-T:]');
final RegExp _strictUtcRegExp = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})(?:[Tt ](\d{2}):(\d{2})(?::(\d{2})(?:[.,]\d+)?)?(?:[Zz]|[+-](\d{2}):?(\d{2}))?)?$',
);
final RegExp _leadingJunkRegExp = RegExp(r'^[\uFEFF#%]+\s*');
final RegExp _commentRegExp = RegExp(r'[#%]');
final RegExp _whitespaceRegExp = RegExp(r'\s+');
final RegExp _quoteRegExp = RegExp(r'^"|"$');
final RegExp _fortranExpRegExp = RegExp(r'[dD]');

DateTime? _strictUtcTime(String value) {
  final match = _strictUtcRegExp.firstMatch(value);
  if (match == null) return null;
  int field(int index) => int.parse(match[index] ?? '0');
  final year = field(1), month = field(2), day = field(3);
  final date = DateTime.utc(year, month, day);
  if (date.year != year ||
      date.month != month ||
      date.day != day ||
      field(4) > 23 ||
      field(5) > 59 ||
      field(6) > 59 ||
      field(7) > 23 ||
      field(8) > 59) {
    return null;
  }
  final parsed = DateTime.tryParse(value);
  if (parsed == null) return null;
  return parsed.isUtc
      ? parsed
      : DateTime.utc(
          parsed.year,
          parsed.month,
          parsed.day,
          parsed.hour,
          parsed.minute,
          parsed.second,
          parsed.millisecond,
          parsed.microsecond,
        );
}

void _validateMapping(TruthColumnMapping mapping) {
  if (mapping.columns.values.any((index) => index < 0)) {
    throw const FormatException('列索引不能为负数。');
  }
  if (mapping[TruthField.latitude] == null ||
      mapping[TruthField.longitude] == null) {
    throw const FormatException('请选择经度和纬度列。');
  }
  if (mapping[TruthField.utcTime] == null &&
      (mapping[TruthField.gpsWeek] == null ||
          mapping[TruthField.gpsSeconds] == null)) {
    throw const FormatException('请选择 UTC 时间列，或 GPS 周和周内秒列。');
  }
}

bool _hasCoordinates(TruthColumnMapping mapping) =>
    mapping[TruthField.latitude] != null &&
    mapping[TruthField.longitude] != null;

String _content(String line) =>
    line.trim().replaceFirst(_leadingJunkRegExp, '');

bool _isComment(String line) => line.trimLeft().startsWith(_commentRegExp);

String _detectDelimiter(String line) => line.contains(',')
    ? ','
    : line.contains('\t')
    ? '\t'
    : 'whitespace';

List<String> _split(String line, String delimiter) {
  if (delimiter == 'whitespace') {
    return line.trim().split(_whitespaceRegExp);
  }
  final parts = line.split(delimiter);
  for (var i = 0; i < parts.length; i++) {
    final trimmed = parts[i].trim();
    parts[i] = trimmed.contains('"')
        ? trimmed.replaceAll(_quoteRegExp, '')
        : trimmed;
  }
  return parts;
}

double? _finiteNumber(String text) {
  final trimmed = text.trim();
  final normalized = (trimmed.contains('D') || trimmed.contains('d'))
      ? trimmed.replaceAll(_fortranExpRegExp, 'e')
      : trimmed;
  final value = double.tryParse(normalized);
  return value != null && value.isFinite ? value : null;
}

bool _looksLikeData(List<String> tokens) =>
    tokens.any((token) => _finiteNumber(token) != null) ||
    tokens.any(
      (token) => token.contains('T') && DateTime.tryParse(token) != null,
    );

bool _isUnits(List<String> tokens) =>
    tokens.any((token) => token.contains('(deg)') || token.contains('(sec)'));
