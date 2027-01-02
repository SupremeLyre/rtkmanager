import 'dart:ffi' hide Size;
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';

enum TrajectoryShape { circle, square, cross }

/// A non-interactive observation. Original samples and their drawing order are
/// retained; interactive device pins belong in a separate MarkerLayer.
@immutable
class TrajectoryPoint {
  const TrajectoryPoint({
    required this.point,
    required this.shape,
    required this.size,
    required this.color,
    required this.borderColor,
    required this.strokeWidth,
    required this.fillOpacity,
  });

  final LatLng point;
  final TrajectoryShape shape;
  final double size;
  final Color color;
  final Color borderColor;
  final double strokeWidth;
  final double fillOpacity;

  _StyleKey get _styleKey => (
    shape: shape,
    size: size,
    color: color.withValues(alpha: fillOpacity),
    border: borderColor,
    stroke: strokeWidth,
  );
}

typedef _StyleKey = ({
  TrajectoryShape shape,
  double size,
  Color color,
  Color border,
  double stroke,
});

/// Pre-configured paint and cached vector geometry for a unique symbol style.
///
/// Rendering culled symbols directly with vector primitives avoids offscreen
/// `toImageSync` atlas textures and `drawRawAtlas`, which trigger access
/// violations in Intel Xe/Arc D3D11 drivers (`igd10umt64xe.DLL`) under Windows
/// Impeller when combined with concurrent `TileLayer` texture uploads.
class _ResolvedStyle {
  _ResolvedStyle(this.key)
    : halfExtent = math.max(0.0, (key.size - key.stroke) / 2),
      hasStroke = key.stroke > 0 && key.border.a > 0,
      fillPaint = Paint()
        ..color = key.color
        ..style = PaintingStyle.fill,
      strokePaint = key.stroke > 0 && key.border.a > 0
          ? (Paint()
              ..color = key.border
              ..style = PaintingStyle.stroke
              ..strokeWidth = key.stroke)
          : null,
      crossPath = key.shape == TrajectoryShape.cross
          ? _buildCenteredCrossPath(key.size, key.stroke)
          : null,
      pointPaint = (key.stroke <= 0 || key.border.a <= 0) &&
              (key.shape == TrajectoryShape.circle ||
                  key.shape == TrajectoryShape.square)
          ? (Paint()
              ..color = key.color
              ..strokeWidth = key.size
              ..strokeCap = key.shape == TrajectoryShape.circle
                  ? StrokeCap.round
                  : StrokeCap.square)
          : null;

  final _StyleKey key;
  final double halfExtent;
  final bool hasStroke;
  final Paint fillPaint;
  final Paint? strokePaint;
  final ui.Path? crossPath;
  final Paint? pointPaint;

  static ui.Path _buildCenteredCrossPath(double extent, double stroke) {
    final half = extent / 2;
    final outer = math.max(0.0, half - stroke / 2);
    final halfBar = extent * 0.14;
    return ui.Path()
      ..moveTo(-halfBar, -outer)
      ..lineTo(halfBar, -outer)
      ..lineTo(halfBar, -halfBar)
      ..lineTo(outer, -halfBar)
      ..lineTo(outer, halfBar)
      ..lineTo(halfBar, halfBar)
      ..lineTo(halfBar, outer)
      ..lineTo(-halfBar, outer)
      ..lineTo(-halfBar, halfBar)
      ..lineTo(-outer, halfBar)
      ..lineTo(-outer, -halfBar)
      ..lineTo(-halfBar, -halfBar)
      ..close();
  }
}

typedef TrajectoryStyleSpec = ({
  TrajectoryShape shape,
  double size,
  Color color,
  Color borderColor,
  double strokeWidth,
  double fillOpacity,
});

/// Optional zero-allocation view accepted by [TrajectoryLayer] so callers do
/// not have to materialize an eager `List<TrajectoryPoint>` for large tracks.
abstract interface class CompactTrajectoryPoints
    implements List<TrajectoryPoint> {
  Object get geometryToken;
  int get geometryRevision;
  int get droppedPrefixCount;
  int get styleRevision;
  double latitudeAt(int index);
  double longitudeAt(int index);
  int styleIndexAt(int index);
  int get styleCount;
  TrajectoryStyleSpec styleAt(int styleIndex);
}

_StyleKey _styleKeyFromSpec(TrajectoryStyleSpec spec) => (
  shape: spec.shape,
  size: spec.size,
  color: spec.color.withValues(alpha: spec.fillOpacity),
  border: spec.borderColor,
  stroke: spec.strokeWidth,
);

class _StylePalette {
  final Map<_StyleKey, int> _ids = {};
  final List<_ResolvedStyle> styles = [];
  Float32List halfSizes = Float32List(0);

  void _ensureHalfSizeCapacity(int count) {
    if (halfSizes.length >= count) return;
    final cap = math.max(count, math.max(32, halfSizes.length * 2));
    halfSizes = Float32List(cap)..setRange(0, halfSizes.length, halfSizes);
  }

  int idFor(_StyleKey key) {
    final existing = _ids[key];
    if (existing != null) return existing;
    final id = styles.length;
    if (id >= 65535) return 0;
    _ids[key] = id;
    styles.add(_ResolvedStyle(key));
    _ensureHalfSizeCapacity(styles.length);
    halfSizes[id] = key.size * 0.5;
    return id;
  }

  void replaceFromCompact(CompactTrajectoryPoints points) {
    _ids.clear();
    styles.clear();
    final count = points.styleCount;
    _ensureHalfSizeCapacity(count);
    for (var i = 0; i < count; i++) {
      final key = _styleKeyFromSpec(points.styleAt(i));
      _ids[key] = i;
      styles.add(_ResolvedStyle(key));
      halfSizes[i] = key.size * 0.5;
    }
  }

  void clear() {
    _ids.clear();
    styles.clear();
    halfSizes = Float32List(0);
  }
}

/// Draws trajectory samples on one canvas instead of laying out a widget for
/// every visible sample on every map gesture.
class TrajectoryLayer extends StatefulWidget {
  const TrajectoryLayer({super.key, required this.points});

  /// Supply a new list when observations, styles, or layer visibility change.
  final List<TrajectoryPoint> points;

  @override
  State<TrajectoryLayer> createState() => _TrajectoryLayerState();
}

class _TrajectoryLayerState extends State<TrajectoryLayer> {
  static const int _kMaxCachedStyles = 256;

  final _palette = _StylePalette();
  List<TrajectoryPoint>? _source;
  Object? _compactToken;
  int _compactGeometryRev = -1;
  int _compactStyleRev = -1;
  int _compactDroppedPrefix = -1;
  int _compactLength = 0;
  Crs? _crs;
  double? _projectionZoom;
  final _ProjectedTrack _track = _ProjectedTrack.empty();
  int _trackRevision = 0;
  final _buffers = _CullingBuffers();

  @override
  void dispose() {
    _track.clear();
    _palette.clear();
    _buffers.clear();
    _source = null;
    _compactToken = null;
    super.dispose();
  }

  void _prepare(MapCamera camera) {
    // Web Mercator scales linearly from zoom zero. Cache the expensive
    // geographic projection across both pan and pinch gestures. Other CRSs
    // retain their exact projection at the current zoom.
    final zoom = camera.crs is Epsg3857 ? 0.0 : camera.zoom;
    final points = widget.points;
    if (points is CompactTrajectoryPoints) {
      _prepareCompact(camera, points, zoom);
      return;
    }

    final sameProjection =
        _compactToken == null &&
        _source != null &&
        _crs == camera.crs &&
        _projectionZoom == zoom;
    final previous = _source;
    _compactToken = null;
    _compactGeometryRev = -1;
    _compactStyleRev = -1;
    _compactDroppedPrefix = -1;
    _compactLength = 0;

    if (identical(previous, points) &&
        _crs == camera.crs &&
        _projectionZoom == zoom) {
      return;
    }

    _source = points;
    _crs = camera.crs;
    _projectionZoom = zoom;

    if (points.isEmpty) {
      _track.clear();
      if (_palette.styles.length > _kMaxCachedStyles) _palette.clear();
      _trackRevision++;
      return;
    }

    // Fast path 1: incremental append (live stream or chunked offline import).
    if (sameProjection &&
        previous != null &&
        previous.isNotEmpty &&
        points.length >= previous.length &&
        _isIdenticalPrefix(previous, points, previous.length)) {
      final oldLen = previous.length;
      _track.ensureCapacity(points.length);
      final useInlineMercator =
          camera.crs.runtimeType == Epsg3857 && zoom == 0.0;
      for (var i = oldLen; i < points.length; i++) {
        final p = points[i];
        if (useInlineMercator) {
          _projectEpsg3857Zoom0(
            p.point.latitude,
            p.point.longitude,
            _track.x,
            _track.y,
            i,
          );
        } else {
          final projected = camera.projectAtZoom(p.point, zoom);
          _track.x[i] = projected.dx;
          _track.y[i] = projected.dy;
        }
        _track.styleIndices[i] = _palette.idFor(p._styleKey);
      }
      _track.length = points.length;
      _track.updateBlocksFrom(oldLen, _palette.halfSizes);
      _trackRevision++;
      return;
    }

    // Fast path 2: sliding window shift by 1 (5000-point live ring buffer).
    if (sameProjection &&
        previous != null &&
        previous.length > 1 &&
        points.length == previous.length &&
        _isShiftedByOne(previous, points)) {
      final last = points.length - 1;
      _track.shiftLeftByOne();
      final p = points[last];
      if (camera.crs.runtimeType == Epsg3857 && zoom == 0.0) {
        _projectEpsg3857Zoom0(
          p.point.latitude,
          p.point.longitude,
          _track.x,
          _track.y,
          last,
        );
      } else {
        final projected = camera.projectAtZoom(p.point, zoom);
        _track.x[last] = projected.dx;
        _track.y[last] = projected.dy;
      }
      _track.styleIndices[last] = _palette.idFor(p._styleKey);
      _track.rebuildAllBlocks(_palette.halfSizes);
      _trackRevision++;
      return;
    }

    // Fast path 3: style-only update (e.g. zoom level crossed detail threshold).
    if (sameProjection &&
        previous != null &&
        points.length == previous.length &&
        _hasSameLocations(previous, points)) {
      if (_palette.styles.length > _kMaxCachedStyles) _palette.clear();
      for (var i = 0; i < points.length; i++) {
        final p = points[i];
        _track.styleIndices[i] = _palette.idFor(p._styleKey);
      }
      _track.rebuildBlockRadii(_palette.halfSizes);
      _trackRevision++;
      return;
    }

    // Full projection fallback.
    if (_palette.styles.length > _kMaxCachedStyles) _palette.clear();
    _track.ensureCapacity(points.length);
    if (camera.crs.runtimeType == Epsg3857 && points.isNotEmpty) {
      _projectBatchList(points, 0, points.length, zoom);
      for (var i = 0; i < points.length; i++) {
        _track.styleIndices[i] = _palette.idFor(points[i]._styleKey);
      }
    } else {
      for (var i = 0; i < points.length; i++) {
        final p = points[i];
        final projected = camera.projectAtZoom(p.point, zoom);
        _track.x[i] = projected.dx;
        _track.y[i] = projected.dy;
        _track.styleIndices[i] = _palette.idFor(p._styleKey);
      }
    }
    _track.length = points.length;
    _track.rebuildAllBlocks(_palette.halfSizes);
    _trackRevision++;
  }

  void _projectBatchList(
    List<TrajectoryPoint> points,
    int start,
    int end,
    double zoom,
  ) {
    final count = end - start;
    if (count <= 0) return;
    withRtkArena((arena) {
      final latPtr = arena.allocBytes<Double>(count * 8);
      final lonPtr = arena.allocBytes<Double>(count * 8);
      final lats = latPtr.asTypedList(count);
      final lons = lonPtr.asTypedList(count);
      for (var i = 0; i < count; i++) {
        final pt = points[start + i].point;
        lats[i] = pt.latitude;
        lons[i] = pt.longitude;
      }
      RtkCoreBindings.instance.epsg3857ProjectBatch(
        latPtr,
        lonPtr,
        count,
        zoom,
        _track.xPtr + start,
        _track.yPtr + start,
      );
    });
  }

  void _projectBatchCompact(
    CompactTrajectoryPoints points,
    int start,
    int end,
    double zoom,
  ) {
    final count = end - start;
    if (count <= 0) return;
    withRtkArena((arena) {
      final latPtr = arena.allocBytes<Double>(count * 8);
      final lonPtr = arena.allocBytes<Double>(count * 8);
      final lats = latPtr.asTypedList(count);
      final lons = lonPtr.asTypedList(count);
      for (var i = 0; i < count; i++) {
        final idx = start + i;
        lats[i] = points.latitudeAt(idx);
        lons[i] = points.longitudeAt(idx);
      }
      RtkCoreBindings.instance.epsg3857ProjectBatch(
        latPtr,
        lonPtr,
        count,
        zoom,
        _track.xPtr + start,
        _track.yPtr + start,
      );
    });
  }

  static const double _epsg3857MaxLat = SphericalMercator.maxLatitude;
  static const double _degToRad = math.pi / 180.0;
  static const double _invTwoPi = 0.5 / math.pi;

  @pragma('vm:prefer-inline')
  static void _projectEpsg3857Zoom0(
    double lat,
    double lon,
    Float64List xs,
    Float64List ys,
    int i,
  ) {
    final clampedLat = lat < -_epsg3857MaxLat
        ? -_epsg3857MaxLat
        : (lat > _epsg3857MaxLat ? _epsg3857MaxLat : lat);
    final sinLat = math.sin(clampedLat * _degToRad);
    xs[i] = 256.0 * (lon / 360.0 + 0.5);
    ys[i] =
        256.0 * (0.5 - 0.5 * math.log((1.0 + sinLat) / (1.0 - sinLat)) * _invTwoPi);
  }

  void _prepareCompact(
    MapCamera camera,
    CompactTrajectoryPoints points,
    double zoom,
  ) {
    final token = points.geometryToken;
    final geomRev = points.geometryRevision;
    final styleRev = points.styleRevision;
    final dropped = points.droppedPrefixCount;
    final len = points.length;
    final sameProjection = _crs == camera.crs && _projectionZoom == zoom;
    final sameToken = sameProjection && identical(_compactToken, token);
    final useInlineMercator =
        camera.crs.runtimeType == Epsg3857 && zoom == 0.0;

    if (sameToken &&
        _compactGeometryRev == geomRev &&
        _compactStyleRev == styleRev &&
        _compactDroppedPrefix == dropped &&
        _compactLength == len) {
      return;
    }

    _source = null;
    _crs = camera.crs;
    _projectionZoom = zoom;

    if (len == 0) {
      _compactToken = token;
      _compactGeometryRev = geomRev;
      _compactStyleRev = styleRev;
      _compactDroppedPrefix = dropped;
      _compactLength = 0;
      _track.clear();
      _palette.clear();
      _trackRevision++;
      return;
    }

    final styleChanged = !sameToken || _compactStyleRev != styleRev;
    if (styleChanged || _palette.styles.length != points.styleCount) {
      _palette.replaceFromCompact(points);
    }

    // Style-only update (e.g. zoom crossed detail threshold): O(styleCount).
    if (sameToken &&
        _compactGeometryRev == geomRev &&
        _compactDroppedPrefix == dropped &&
        _compactLength == len) {
      _compactStyleRev = styleRev;
      _track.rebuildBlockRadii(_palette.halfSizes);
      _trackRevision++;
      return;
    }

    // Incremental append fast path.
    if (sameToken &&
        _compactDroppedPrefix == dropped &&
        len >= _compactLength &&
        _track.length == _compactLength) {
      final oldLen = _compactLength;
      _track.ensureCapacity(len);
      if (camera.crs.runtimeType == Epsg3857 && len > oldLen) {
        _projectBatchCompact(points, oldLen, len, zoom);
        final si = _track.styleIndices;
        for (var i = oldLen; i < len; i++) {
          si[i] = points.styleIndexAt(i);
        }
      } else {
        for (var i = oldLen; i < len; i++) {
          final projected = camera.projectAtZoom(
            LatLng(points.latitudeAt(i), points.longitudeAt(i)),
            zoom,
          );
          _track.x[i] = projected.dx;
          _track.y[i] = projected.dy;
          _track.styleIndices[i] = points.styleIndexAt(i);
        }
      }
      _track.length = len;
      if (styleChanged) {
        _track.rebuildAllBlocks(_palette.halfSizes);
      } else {
        _track.updateBlocksFrom(oldLen, _palette.halfSizes);
      }
      _compactGeometryRev = geomRev;
      _compactStyleRev = styleRev;
      _compactLength = len;
      _trackRevision++;
      return;
    }

    // Sliding window shift-by-1 fast path (live 5000-point ring buffer).
    if (sameToken &&
        dropped == _compactDroppedPrefix + 1 &&
        len == _compactLength &&
        len > 1 &&
        _track.length == len) {
      final last = len - 1;
      _track.shiftLeftByOne();
      if (useInlineMercator) {
        _projectEpsg3857Zoom0(
          points.latitudeAt(last),
          points.longitudeAt(last),
          _track.x,
          _track.y,
          last,
        );
      } else {
        final projected = camera.projectAtZoom(
          LatLng(points.latitudeAt(last), points.longitudeAt(last)),
          zoom,
        );
        _track.x[last] = projected.dx;
        _track.y[last] = projected.dy;
      }
      _track.styleIndices[last] = points.styleIndexAt(last);
      _track.rebuildAllBlocks(_palette.halfSizes);
      _compactGeometryRev = geomRev;
      _compactStyleRev = styleRev;
      _compactDroppedPrefix = dropped;
      _trackRevision++;
      return;
    }

    // Full compact projection fallback (no TrajectoryPoint allocations).
    _track.ensureCapacity(len);
    if (camera.crs.runtimeType == Epsg3857 && len > 0) {
      _projectBatchCompact(points, 0, len, zoom);
      final si = _track.styleIndices;
      for (var i = 0; i < len; i++) {
        si[i] = points.styleIndexAt(i);
      }
    } else {
      for (var i = 0; i < len; i++) {
        final projected = camera.projectAtZoom(
          LatLng(points.latitudeAt(i), points.longitudeAt(i)),
          zoom,
        );
        _track.x[i] = projected.dx;
        _track.y[i] = projected.dy;
        _track.styleIndices[i] = points.styleIndexAt(i);
      }
    }
    _track.length = len;
    _track.rebuildAllBlocks(_palette.halfSizes);
    _compactToken = token;
    _compactGeometryRev = geomRev;
    _compactStyleRev = styleRev;
    _compactDroppedPrefix = dropped;
    _compactLength = len;
    _trackRevision++;
  }

  static bool _isIdenticalPrefix(
    List<TrajectoryPoint> previous,
    List<TrajectoryPoint> next,
    int count,
  ) {
    if (!identical(previous[0], next[0]) ||
        !identical(previous[count - 1], next[count - 1])) {
      return false;
    }
    for (var i = 1; i < count - 1; i++) {
      if (!identical(previous[i], next[i])) return false;
    }
    return true;
  }

  static bool _isShiftedByOne(
    List<TrajectoryPoint> previous,
    List<TrajectoryPoint> next,
  ) {
    final len = previous.length;
    if (!identical(previous[1], next[0]) ||
        !identical(previous[len - 1], next[len - 2])) {
      return false;
    }
    for (var i = 2; i < len - 1; i++) {
      if (!identical(previous[i], next[i - 1])) return false;
    }
    return true;
  }

  static bool _hasSameLocations(
    List<TrajectoryPoint> previous,
    List<TrajectoryPoint> next,
  ) {
    final len = previous.length;
    if (previous[0].point != next[0].point ||
        previous[len - 1].point != next[len - 1].point) {
      return false;
    }
    for (var i = 1; i < len - 1; i++) {
      if (previous[i].point != next[i].point) return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final camera = MapCamera.of(context);
    _prepare(camera);
    return MobileLayerTransformer(
      child: IgnorePointer(
        child: CustomPaint(
          size: camera.size,
          painter: _TrajectoryPainter(
            track: _track,
            trackRevision: _trackRevision,
            camera: camera,
            scale: camera.getZoomScale(camera.zoom, _projectionZoom!),
            styles: _palette.styles,
            styleHalfSizes: _palette.halfSizes,
            buffers: _buffers,
          ),
        ),
      ),
    );
  }
}

class _ProjectedTrack {
  static const int blockSize = 256;

  _ProjectedTrack.empty();

  int length = 0;
  int _cap = 0;
  Pointer<Double> xPtr = nullptr;
  Pointer<Double> yPtr = nullptr;
  Pointer<Uint16> styleIndicesPtr = nullptr;
  Float64List x = Float64List(0);
  Float64List y = Float64List(0);
  Uint16List styleIndices = Uint16List(0);

  int blockCount = 0;
  int _blockCap = 0;
  Pointer<Double> blockMinXPtr = nullptr;
  Pointer<Double> blockMaxXPtr = nullptr;
  Pointer<Double> blockMinYPtr = nullptr;
  Pointer<Double> blockMaxYPtr = nullptr;
  Pointer<Float> blockMaxRadiusPtr = nullptr;
  Pointer<Uint8> blockHasFinitePtr = nullptr;
  Float64List blockMinX = Float64List(0);
  Float64List blockMaxX = Float64List(0);
  Float64List blockMinY = Float64List(0);
  Float64List blockMaxY = Float64List(0);
  Float32List blockMaxRadius = Float32List(0);
  Uint8List blockHasFinite = Uint8List(0);

  void clear() {
    length = 0;
    blockCount = 0;
    _cap = 0;
    _blockCap = 0;
    RtkNativeMemory.free(xPtr);
    RtkNativeMemory.free(yPtr);
    RtkNativeMemory.free(styleIndicesPtr);
    xPtr = nullptr;
    yPtr = nullptr;
    styleIndicesPtr = nullptr;
    x = Float64List(0);
    y = Float64List(0);
    styleIndices = Uint16List(0);

    RtkNativeMemory.free(blockMinXPtr);
    RtkNativeMemory.free(blockMaxXPtr);
    RtkNativeMemory.free(blockMinYPtr);
    RtkNativeMemory.free(blockMaxYPtr);
    RtkNativeMemory.free(blockMaxRadiusPtr);
    RtkNativeMemory.free(blockHasFinitePtr);
    blockMinXPtr = nullptr;
    blockMaxXPtr = nullptr;
    blockMinYPtr = nullptr;
    blockMaxYPtr = nullptr;
    blockMaxRadiusPtr = nullptr;
    blockHasFinitePtr = nullptr;
    blockMinX = Float64List(0);
    blockMaxX = Float64List(0);
    blockMinY = Float64List(0);
    blockMaxY = Float64List(0);
    blockMaxRadius = Float32List(0);
    blockHasFinite = Uint8List(0);
  }

  void ensureCapacity(int needed) {
    if (_cap >= needed) return;
    final grown = _cap < 65536 ? math.max(256, _cap * 2) : _cap + (_cap >> 1);
    final capacity = math.max(needed, grown);
    final nxPtr = RtkNativeMemory.alloc<Double>(capacity * 8);
    final nyPtr = RtkNativeMemory.alloc<Double>(capacity * 8);
    final nsPtr = RtkNativeMemory.alloc<Uint16>(capacity * 2);
    final nx = nxPtr.asTypedList(capacity);
    final ny = nyPtr.asTypedList(capacity);
    final ns = nsPtr.asTypedList(capacity);
    if (length > 0) {
      nx.setRange(0, length, x);
      ny.setRange(0, length, y);
      ns.setRange(0, length, styleIndices);
    }
    RtkNativeMemory.free(xPtr);
    RtkNativeMemory.free(yPtr);
    RtkNativeMemory.free(styleIndicesPtr);
    xPtr = nxPtr;
    yPtr = nyPtr;
    styleIndicesPtr = nsPtr;
    x = nx;
    y = ny;
    styleIndices = ns;
    _cap = capacity;
  }

  void _ensureBlockCapacity(int needed) {
    if (_blockCap >= needed) return;
    final capacity = math.max(needed, math.max(16, _blockCap * 2));
    final nMinXPtr = RtkNativeMemory.alloc<Double>(capacity * 8);
    final nMaxXPtr = RtkNativeMemory.alloc<Double>(capacity * 8);
    final nMinYPtr = RtkNativeMemory.alloc<Double>(capacity * 8);
    final nMaxYPtr = RtkNativeMemory.alloc<Double>(capacity * 8);
    final nMaxRPtr = RtkNativeMemory.alloc<Float>(capacity * 4);
    final nFinPtr = RtkNativeMemory.alloc<Uint8>(capacity);
    final nMinX = nMinXPtr.asTypedList(capacity);
    final nMaxX = nMaxXPtr.asTypedList(capacity);
    final nMinY = nMinYPtr.asTypedList(capacity);
    final nMaxY = nMaxYPtr.asTypedList(capacity);
    final nMaxR = nMaxRPtr.asTypedList(capacity);
    final nFin = nFinPtr.asTypedList(capacity);
    if (blockCount > 0) {
      nMinX.setRange(0, blockCount, blockMinX);
      nMaxX.setRange(0, blockCount, blockMaxX);
      nMinY.setRange(0, blockCount, blockMinY);
      nMaxY.setRange(0, blockCount, blockMaxY);
      nMaxR.setRange(0, blockCount, blockMaxRadius);
      nFin.setRange(0, blockCount, blockHasFinite);
    }
    RtkNativeMemory.free(blockMinXPtr);
    RtkNativeMemory.free(blockMaxXPtr);
    RtkNativeMemory.free(blockMinYPtr);
    RtkNativeMemory.free(blockMaxYPtr);
    RtkNativeMemory.free(blockMaxRadiusPtr);
    RtkNativeMemory.free(blockHasFinitePtr);
    blockMinXPtr = nMinXPtr;
    blockMaxXPtr = nMaxXPtr;
    blockMinYPtr = nMinYPtr;
    blockMaxYPtr = nMaxYPtr;
    blockMaxRadiusPtr = nMaxRPtr;
    blockHasFinitePtr = nFinPtr;
    blockMinX = nMinX;
    blockMaxX = nMaxX;
    blockMinY = nMinY;
    blockMaxY = nMaxY;
    blockMaxRadius = nMaxR;
    blockHasFinite = nFin;
    _blockCap = capacity;
  }

  void shiftLeftByOne() {
    if (length <= 1) return;
    final keep = length - 1;
    x.setRange(0, keep, x, 1);
    y.setRange(0, keep, y, 1);
    styleIndices.setRange(0, keep, styleIndices, 1);
  }

  void rebuildAllBlocks(Float32List styleHalfSizes) =>
      updateBlocksFrom(0, styleHalfSizes);

  void updateBlocksFrom(int startIndex, Float32List styleHalfSizes) {
    if (length == 0) {
      blockCount = 0;
      return;
    }
    final nextBlockCount = (length + blockSize - 1) ~/ blockSize;
    _ensureBlockCapacity(nextBlockCount);
    blockCount = nextBlockCount;
    withRtkArena((arena) {
      final hsPtr = arena.allocBytes<Float>(math.max(1, styleHalfSizes.length) * 4);
      if (styleHalfSizes.isNotEmpty) {
        hsPtr.asTypedList(styleHalfSizes.length).setRange(
          0,
          styleHalfSizes.length,
          styleHalfSizes,
        );
      }
      RtkCoreBindings.instance.trackUpdateBlocks(
        xPtr,
        yPtr,
        styleIndicesPtr,
        length,
        startIndex,
        hsPtr,
        styleHalfSizes.length,
        blockMinXPtr,
        blockMaxXPtr,
        blockMinYPtr,
        blockMaxYPtr,
        blockMaxRadiusPtr,
        blockHasFinitePtr,
        blockCount,
      );
    });
  }

  void rebuildBlockRadii(Float32List styleHalfSizes) {
    if (blockCount == 0 || length == 0) return;
    withRtkArena((arena) {
      final hsPtr = arena.allocBytes<Float>(math.max(1, styleHalfSizes.length) * 4);
      if (styleHalfSizes.isNotEmpty) {
        hsPtr.asTypedList(styleHalfSizes.length).setRange(
          0,
          styleHalfSizes.length,
          styleHalfSizes,
        );
      }
      RtkCoreBindings.instance.trackRebuildBlockRadii(
        styleIndicesPtr,
        length,
        hsPtr,
        styleHalfSizes.length,
        blockMaxRadiusPtr,
        blockCount,
      );
    });
  }
}

class _TrajectoryPainter extends CustomPainter {
  // Small tracks are drawn verbatim without screen-space overdraw culling.
  static const int _kCullingThreshold = 512;
  // Cap per-frame drawn vector symbols so extreme dense/overlapping logs keep
  // steady high frame rates without excessive GPU work.
  static const int _kMaxSymbolsPerFrame = 4096;
  static const int _kMaxGridCells = 524288;

  const _TrajectoryPainter({
    required this.track,
    required this.trackRevision,
    required this.camera,
    required this.scale,
    required this.styles,
    required this.styleHalfSizes,
    required this.buffers,
  });

  final _ProjectedTrack track;
  final int trackRevision;
  final MapCamera camera;
  final double scale;
  final List<_ResolvedStyle> styles;
  final Float32List styleHalfSizes;
  final _CullingBuffers buffers;

  @override
  void paint(Canvas canvas, Size size) {
    if (track.length == 0 || size.isEmpty) return;
    final origin = camera.pixelOrigin;
    final worldWidth = camera.getWorldWidthAtZoom();
    if (!scale.isFinite ||
        scale <= 0 ||
        !origin.dx.isFinite ||
        !origin.dy.isFinite ||
        !worldWidth.isFinite ||
        worldWidth < 0) {
      return;
    }

    canvas.clipRect(Offset.zero & size);

    if (track.length <= _kCullingThreshold) {
      _paintUnculled(canvas, size, origin, worldWidth);
    } else {
      _paintCulled(canvas, size, origin, worldWidth);
    }
  }

  void _drawSymbol(Canvas canvas, double cx, double cy, _ResolvedStyle style) {
    final half = style.halfExtent;
    switch (style.key.shape) {
      case TrajectoryShape.circle:
        final center = Offset(cx, cy);
        canvas.drawCircle(center, half, style.fillPaint);
        if (style.hasStroke) {
          canvas.drawCircle(center, half, style.strokePaint!);
        }
      case TrajectoryShape.square:
        final rect = Rect.fromLTRB(
          cx - half,
          cy - half,
          cx + half,
          cy + half,
        );
        canvas.drawRect(rect, style.fillPaint);
        if (style.hasStroke) {
          canvas.drawRect(rect, style.strokePaint!);
        }
      case TrajectoryShape.cross:
        final path = style.crossPath!;
        canvas.translate(cx, cy);
        canvas.drawPath(path, style.fillPaint);
        if (style.hasStroke) {
          canvas.drawPath(path, style.strokePaint!);
        }
        canvas.translate(-cx, -cy);
    }
  }

  void _paintUnculled(
    Canvas canvas,
    Size size,
    Offset origin,
    double worldWidth,
  ) {
    final originX = origin.dx;
    final originY = origin.dy;
    final viewW = size.width;
    final viewH = size.height;
    final xs = track.x;
    final ys = track.y;
    final styleIndices = track.styleIndices;

    for (var b = 0; b < track.blockCount; b++) {
      if (track.blockHasFinite[b] == 0) continue;
      final maxR = track.blockMaxRadius[b];
      final top = track.blockMinY[b] * scale - originY - maxR;
      final bottom = track.blockMaxY[b] * scale - originY + maxR;
      if (bottom < 0 || top > viewH) continue;
      final leftNoR = track.blockMinX[b] * scale - originX;
      final rightNoR = track.blockMaxX[b] * scale - originX;
      final blockFirst = worldWidth == 0
          ? 0
          : ((-maxR - rightNoR) / worldWidth).ceil();
      final blockLast = worldWidth == 0
          ? 0
          : ((viewW + maxR - leftNoR) / worldWidth).floor();
      if (blockFirst > blockLast) continue;

      final start = b * _ProjectedTrack.blockSize;
      final end = math.min(start + _ProjectedTrack.blockSize, track.length);
      for (var i = start; i < end; i++) {
        final px = xs[i] * scale - originX;
        final py = ys[i] * scale - originY;
        if (!px.isFinite || !py.isFinite) continue;
        final styleIndex = styleIndices[i];
        final style = styles[styleIndex];
        final radius = styleHalfSizes[styleIndex];
        if (py < -radius || py > viewH + radius) continue;

        final first = worldWidth == 0
            ? 0
            : ((-radius - px) / worldWidth).ceil();
        final last = worldWidth == 0
            ? 0
            : ((viewW + radius - px) / worldWidth).floor();
        for (var world = first; world <= last; world++) {
          final localX = px + world * worldWidth;
          if (localX < -radius || localX > viewW + radius) continue;
          _drawSymbol(canvas, localX, py, style);
        }
      }
    }
  }

  void _paintCulled(
    Canvas canvas,
    Size size,
    Offset origin,
    double worldWidth,
  ) {
    // First pass: 2 logical-pixel cells keeping at most 2 topmost samples per
    // cell. Two translucent samples at 0.88 opacity already reach >98.5% alpha,
    // so additional samples buried on the same pixel only waste GPU fill rate.
    var collected = _collectTopmost(
      size: size,
      origin: origin,
      worldWidth: worldWidth,
      cellSize: 2.0,
      maxPerCell: 2,
      abortOnOverflow: true,
    );
    if (collected < 0) {
      // Pathological viewport-filling dense cloud: widen cell size once so the
      // entire visible track stays represented within the symbol budget.
      final areaPerSymbol =
          (size.width * size.height) / (_kMaxSymbolsPerFrame * 0.75);
      final fallbackCell = math.max(4.0, math.sqrt(areaPerSymbol));
      collected = _collectTopmost(
        size: size,
        origin: origin,
        worldWidth: worldWidth,
        cellSize: fallbackCell,
        maxPerCell: 1,
        abortOnOverflow: false,
      );
    }
    if (collected <= 0) return;

    final scratchX = buffers.scratchX;
    final scratchY = buffers.scratchY;
    final scratchStyle = buffers.scratchStyle;
    final rawPoints = buffers.rawPoints;

    // Draw the collected newest-first list in reverse to restore original
    // ascending painter's order, batching consecutive stroke-free runs.
    var i = collected - 1;
    while (i >= 0) {
      final styleIndex = scratchStyle[i];
      final style = styles[styleIndex];
      final pointPaint = style.pointPaint;
      if (pointPaint != null) {
        var runLen = 0;
        var j = i;
        while (j >= 0 && scratchStyle[j] == styleIndex) {
          final offset = runLen << 1;
          rawPoints[offset] = scratchX[j];
          rawPoints[offset + 1] = scratchY[j];
          runLen++;
          j--;
        }
        if (runLen >= 2) {
          canvas.drawRawPoints(
            ui.PointMode.points,
            Float32List.sublistView(rawPoints, 0, runLen << 1),
            pointPaint,
          );
        } else {
          _drawSymbol(canvas, scratchX[i], scratchY[i], style);
        }
        i = j;
      } else {
        _drawSymbol(canvas, scratchX[i], scratchY[i], style);
        i--;
      }
    }
  }

  /// Collects visible symbol centers walking newest-to-oldest into [buffers]
  /// scratch arrays. Returns `-1` when [abortOnOverflow] is true and the
  /// per-frame symbol budget is exceeded.
  int _collectTopmost({
    required Size size,
    required Offset origin,
    required double worldWidth,
    required double cellSize,
    required int maxPerCell,
    required bool abortOnOverflow,
  }) {
    final viewW = size.width;
    final viewH = size.height;
    var effectiveCell = cellSize;
    var cols = (viewW / effectiveCell).ceil() + 2;
    var rows = (viewH / effectiveCell).ceil() + 2;
    if (cols * rows > _kMaxGridCells) {
      effectiveCell = math.sqrt((viewW * viewH) / _kMaxGridCells);
      cols = (viewW / effectiveCell).ceil() + 2;
      rows = (viewH / effectiveCell).ceil() + 2;
    }
    buffers.ensureGrid(cols * rows, _kMaxSymbolsPerFrame);
    buffers.ensureHalfSizes(styleHalfSizes);
    return RtkCoreBindings.instance.trackCullTopmost(
      track.xPtr,
      track.yPtr,
      track.styleIndicesPtr,
      track.length,
      track.blockMinXPtr,
      track.blockMaxXPtr,
      track.blockMinYPtr,
      track.blockMaxYPtr,
      track.blockMaxRadiusPtr,
      track.blockHasFinitePtr,
      track.blockCount,
      buffers.halfSizesPtr,
      styleHalfSizes.length,
      viewW,
      viewH,
      origin.dx,
      origin.dy,
      scale,
      worldWidth,
      cellSize,
      maxPerCell,
      _kMaxSymbolsPerFrame,
      _kMaxGridCells,
      abortOnOverflow ? 1 : 0,
      buffers.gridPtr,
      buffers.gridCap,
      buffers.touchedCellsPtr,
      buffers.scratchXPtr,
      buffers.scratchYPtr,
      buffers.scratchStylePtr,
    );
  }

  @override
  bool shouldRepaint(covariant _TrajectoryPainter oldDelegate) =>
      trackRevision != oldDelegate.trackRevision ||
      camera != oldDelegate.camera ||
      scale != oldDelegate.scale;
}

class _CullingBuffers {
  Pointer<Uint8> gridPtr = nullptr;
  int gridCap = 0;
  Pointer<Int32> touchedCellsPtr = nullptr;
  Pointer<Float> scratchXPtr = nullptr;
  Pointer<Float> scratchYPtr = nullptr;
  Pointer<Int32> scratchStylePtr = nullptr;
  Pointer<Float> halfSizesPtr = nullptr;
  int _halfSizesCap = 0;
  int _symCap = 0;

  Uint8List grid = Uint8List(0);
  Int32List touchedCells = Int32List(0);
  Float32List scratchX = Float32List(0);
  Float32List scratchY = Float32List(0);
  Int32List scratchStyle = Int32List(0);
  Float32List rawPoints = Float32List(0);

  void ensureHalfSizes(Float32List src) {
    final len = src.length;
    if (len == 0) return;
    if (_halfSizesCap < len) {
      RtkNativeMemory.free(halfSizesPtr);
      _halfSizesCap = math.max(16, len * 2);
      halfSizesPtr = RtkNativeMemory.alloc<Float>(_halfSizesCap * 4);
    }
    halfSizesPtr.asTypedList(len).setRange(0, len, src);
  }

  void ensureGrid(int gridCells, int maxSymbols) {
    if (gridCap < gridCells) {
      RtkNativeMemory.free(gridPtr);
      gridPtr = RtkNativeMemory.alloc<Uint8>(gridCells);
      gridCap = gridCells;
      grid = gridPtr.asTypedList(gridCells);
      grid.fillRange(0, gridCells, 0);
    }
    if (_symCap < maxSymbols) {
      RtkNativeMemory.free(touchedCellsPtr);
      RtkNativeMemory.free(scratchXPtr);
      RtkNativeMemory.free(scratchYPtr);
      RtkNativeMemory.free(scratchStylePtr);
      touchedCellsPtr = RtkNativeMemory.alloc<Int32>(maxSymbols * 4);
      scratchXPtr = RtkNativeMemory.alloc<Float>(maxSymbols * 4);
      scratchYPtr = RtkNativeMemory.alloc<Float>(maxSymbols * 4);
      scratchStylePtr = RtkNativeMemory.alloc<Int32>(maxSymbols * 4);
      _symCap = maxSymbols;
      touchedCells = touchedCellsPtr.asTypedList(maxSymbols);
      scratchX = scratchXPtr.asTypedList(maxSymbols);
      scratchY = scratchYPtr.asTypedList(maxSymbols);
      scratchStyle = scratchStylePtr.asTypedList(maxSymbols);
      rawPoints = Float32List(maxSymbols * 2);
    }
  }

  void clear() {
    RtkNativeMemory.free(gridPtr);
    RtkNativeMemory.free(touchedCellsPtr);
    RtkNativeMemory.free(scratchXPtr);
    RtkNativeMemory.free(scratchYPtr);
    RtkNativeMemory.free(scratchStylePtr);
    RtkNativeMemory.free(halfSizesPtr);
    gridPtr = nullptr;
    touchedCellsPtr = nullptr;
    scratchXPtr = nullptr;
    scratchYPtr = nullptr;
    scratchStylePtr = nullptr;
    halfSizesPtr = nullptr;
    gridCap = 0;
    _symCap = 0;
    _halfSizesCap = 0;
    grid = Uint8List(0);
    touchedCells = Int32List(0);
    scratchX = Float32List(0);
    scratchY = Float32List(0);
    scratchStyle = Int32List(0);
    rawPoints = Float32List(0);
  }
}

/// Uses the same symbols as the trajectory canvas for the map legend.
class TrajectorySymbolPainter extends CustomPainter {
  const TrajectorySymbolPainter({
    required this.shape,
    required this.color,
    required this.borderColor,
    this.strokeWidth = 0.8,
    this.fillOpacity = 0.88,
  });

  final TrajectoryShape shape;
  final Color color;
  final Color borderColor;
  final double strokeWidth;
  final double fillOpacity;

  @override
  void paint(Canvas canvas, Size size) => _paintPoint(canvas, (
    shape: shape,
    size: size.shortestSide,
    color: color.withValues(alpha: fillOpacity),
    border: borderColor,
    stroke: strokeWidth,
  ));

  @override
  bool shouldRepaint(covariant TrajectorySymbolPainter oldDelegate) =>
      shape != oldDelegate.shape ||
      color != oldDelegate.color ||
      borderColor != oldDelegate.borderColor ||
      strokeWidth != oldDelegate.strokeWidth ||
      fillOpacity != oldDelegate.fillOpacity;
}

void _paintPoint(Canvas canvas, _StyleKey style) {
  final inset = style.stroke / 2;
  final extent = style.size;
  final rect = Rect.fromLTWH(
    inset,
    inset,
    extent - style.stroke,
    extent - style.stroke,
  );
  final path = ui.Path();
  switch (style.shape) {
    case TrajectoryShape.circle:
      path.addOval(rect);
    case TrajectoryShape.square:
      path.addRect(rect);
    case TrajectoryShape.cross:
      final center = extent / 2;
      final halfBar = extent * 0.14;
      path
        ..moveTo(center - halfBar, inset)
        ..lineTo(center + halfBar, inset)
        ..lineTo(center + halfBar, center - halfBar)
        ..lineTo(extent - inset, center - halfBar)
        ..lineTo(extent - inset, center + halfBar)
        ..lineTo(center + halfBar, center + halfBar)
        ..lineTo(center + halfBar, extent - inset)
        ..lineTo(center - halfBar, extent - inset)
        ..lineTo(center - halfBar, center + halfBar)
        ..lineTo(inset, center + halfBar)
        ..lineTo(inset, center - halfBar)
        ..lineTo(center - halfBar, center - halfBar)
        ..close();
  }
  canvas.drawPath(path, Paint()..color = style.color);
  if (style.stroke > 0 && style.border.a > 0) {
    canvas.drawPath(
      path,
      Paint()
        ..color = style.border
        ..style = PaintingStyle.stroke
        ..strokeWidth = style.stroke,
    );
  }
}
