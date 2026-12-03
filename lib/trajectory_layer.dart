import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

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
          : null;

  final _StyleKey key;
  final double halfExtent;
  final bool hasStroke;
  final Paint fillPaint;
  final Paint? strokePaint;
  final ui.Path? crossPath;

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

class _StylePalette {
  final Map<_StyleKey, int> _ids = {};
  final List<_ResolvedStyle> styles = [];

  int idFor(_StyleKey key) {
    final existing = _ids[key];
    if (existing != null) return existing;
    final id = styles.length;
    _ids[key] = id;
    styles.add(_ResolvedStyle(key));
    return id;
  }

  void clear() {
    _ids.clear();
    styles.clear();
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
  Crs? _crs;
  double? _projectionZoom;
  final _ProjectedTrack _track = _ProjectedTrack.empty();
  int _trackRevision = 0;
  final _buffers = _CullingBuffers();

  void _prepare(MapCamera camera) {
    // Web Mercator scales linearly from zoom zero. Cache the expensive
    // geographic projection across both pan and pinch gestures. Other CRSs
    // retain their exact projection at the current zoom.
    final zoom = camera.crs is Epsg3857 ? 0.0 : camera.zoom;
    final points = widget.points;
    final previous = _source;
    if (identical(previous, points) &&
        _crs == camera.crs &&
        _projectionZoom == zoom) {
      return;
    }

    final sameProjection =
        previous != null && _crs == camera.crs && _projectionZoom == zoom;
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
        previous.isNotEmpty &&
        points.length >= previous.length &&
        _isIdenticalPrefix(previous, points, previous.length)) {
      final oldLen = previous.length;
      _track.ensureCapacity(points.length);
      for (var i = oldLen; i < points.length; i++) {
        final p = points[i];
        final projected = camera.projectAtZoom(p.point, zoom);
        _track.x[i] = projected.dx;
        _track.y[i] = projected.dy;
        _track.halfSizes[i] = p.size / 2;
        _track.styleIndices[i] = _palette.idFor(p._styleKey);
      }
      _track.length = points.length;
      _track.updateBlocksFrom(oldLen);
      _trackRevision++;
      return;
    }

    // Fast path 2: sliding window shift by 1 (5000-point live ring buffer).
    if (sameProjection &&
        previous.length > 1 &&
        points.length == previous.length &&
        _isShiftedByOne(previous, points)) {
      final last = points.length - 1;
      _track.shiftLeftByOne();
      final p = points[last];
      final projected = camera.projectAtZoom(p.point, zoom);
      _track.x[last] = projected.dx;
      _track.y[last] = projected.dy;
      _track.halfSizes[last] = p.size / 2;
      _track.styleIndices[last] = _palette.idFor(p._styleKey);
      _track.rebuildAllBlocks();
      _trackRevision++;
      return;
    }

    // Fast path 3: style-only update (e.g. zoom level crossed detail threshold).
    if (sameProjection &&
        points.length == previous.length &&
        _hasSameLocations(previous, points)) {
      if (_palette.styles.length > _kMaxCachedStyles) _palette.clear();
      for (var i = 0; i < points.length; i++) {
        final p = points[i];
        _track.halfSizes[i] = p.size / 2;
        _track.styleIndices[i] = _palette.idFor(p._styleKey);
      }
      _track.rebuildBlockRadii();
      _trackRevision++;
      return;
    }

    // Full projection fallback.
    if (_palette.styles.length > _kMaxCachedStyles) _palette.clear();
    _track.ensureCapacity(points.length);
    for (var i = 0; i < points.length; i++) {
      final p = points[i];
      final projected = camera.projectAtZoom(p.point, zoom);
      _track.x[i] = projected.dx;
      _track.y[i] = projected.dy;
      _track.halfSizes[i] = p.size / 2;
      _track.styleIndices[i] = _palette.idFor(p._styleKey);
    }
    _track.length = points.length;
    _track.rebuildAllBlocks();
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
        child: RepaintBoundary(
          child: CustomPaint(
            size: camera.size,
            painter: _TrajectoryPainter(
              track: _track,
              trackRevision: _trackRevision,
              camera: camera,
              scale: camera.getZoomScale(camera.zoom, _projectionZoom!),
              styles: _palette.styles,
              buffers: _buffers,
            ),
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
  Float64List x = Float64List(0);
  Float64List y = Float64List(0);
  Float32List halfSizes = Float32List(0);
  Int32List styleIndices = Int32List(0);

  int blockCount = 0;
  Float64List blockMinX = Float64List(0);
  Float64List blockMaxX = Float64List(0);
  Float64List blockMinY = Float64List(0);
  Float64List blockMaxY = Float64List(0);
  Float32List blockMaxRadius = Float32List(0);
  Uint8List blockHasFinite = Uint8List(0);

  void clear() {
    length = 0;
    blockCount = 0;
  }

  void ensureCapacity(int needed) {
    if (x.length >= needed) return;
    final capacity = math.max(needed, math.max(256, x.length * 2));
    x = Float64List(capacity)..setRange(0, length, x);
    y = Float64List(capacity)..setRange(0, length, y);
    halfSizes = Float32List(capacity)..setRange(0, length, halfSizes);
    styleIndices = Int32List(capacity)..setRange(0, length, styleIndices);
  }

  void _ensureBlockCapacity(int needed) {
    if (blockMinX.length >= needed) return;
    final capacity = math.max(needed, math.max(16, blockMinX.length * 2));
    blockMinX = Float64List(capacity)..setRange(0, blockCount, blockMinX);
    blockMaxX = Float64List(capacity)..setRange(0, blockCount, blockMaxX);
    blockMinY = Float64List(capacity)..setRange(0, blockCount, blockMinY);
    blockMaxY = Float64List(capacity)..setRange(0, blockCount, blockMaxY);
    blockMaxRadius = Float32List(capacity)
      ..setRange(0, blockCount, blockMaxRadius);
    blockHasFinite = Uint8List(capacity)
      ..setRange(0, blockCount, blockHasFinite);
  }

  void shiftLeftByOne() {
    if (length <= 1) return;
    final keep = length - 1;
    x.setRange(0, keep, x, 1);
    y.setRange(0, keep, y, 1);
    halfSizes.setRange(0, keep, halfSizes, 1);
    styleIndices.setRange(0, keep, styleIndices, 1);
  }

  void rebuildAllBlocks() => updateBlocksFrom(0);

  void updateBlocksFrom(int startIndex) {
    if (length == 0) {
      blockCount = 0;
      return;
    }
    final nextBlockCount = (length + blockSize - 1) ~/ blockSize;
    _ensureBlockCapacity(nextBlockCount);
    final firstBlock = startIndex ~/ blockSize;
    for (var b = firstBlock; b < nextBlockCount; b++) {
      final start = b * blockSize;
      final end = math.min(start + blockSize, length);
      var minX = double.infinity;
      var maxX = double.negativeInfinity;
      var minY = double.infinity;
      var maxY = double.negativeInfinity;
      var maxR = 0.0;
      var hasFinite = 0;
      for (var i = start; i < end; i++) {
        final px = x[i];
        final py = y[i];
        if (!px.isFinite || !py.isFinite) continue;
        hasFinite = 1;
        if (px < minX) minX = px;
        if (px > maxX) maxX = px;
        if (py < minY) minY = py;
        if (py > maxY) maxY = py;
        final r = halfSizes[i];
        if (r > maxR) maxR = r;
      }
      blockMinX[b] = minX;
      blockMaxX[b] = maxX;
      blockMinY[b] = minY;
      blockMaxY[b] = maxY;
      blockMaxRadius[b] = maxR;
      blockHasFinite[b] = hasFinite;
    }
    blockCount = nextBlockCount;
  }

  void rebuildBlockRadii() {
    for (var b = 0; b < blockCount; b++) {
      final start = b * blockSize;
      final end = math.min(start + blockSize, length);
      var maxR = 0.0;
      for (var i = start; i < end; i++) {
        final r = halfSizes[i];
        if (r > maxR) maxR = r;
      }
      blockMaxRadius[b] = maxR;
    }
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
    required this.buffers,
  });

  final _ProjectedTrack track;
  final int trackRevision;
  final MapCamera camera;
  final double scale;
  final List<_ResolvedStyle> styles;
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
        canvas.save();
        canvas.translate(cx, cy);
        canvas.drawPath(path, style.fillPaint);
        if (style.hasStroke) {
          canvas.drawPath(path, style.strokePaint!);
        }
        canvas.restore();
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
    final radii = track.halfSizes;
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
        final radius = radii[i];
        if (py < -radius || py > viewH + radius) continue;

        final first = worldWidth == 0
            ? 0
            : ((-radius - px) / worldWidth).ceil();
        final last = worldWidth == 0
            ? 0
            : ((viewW + radius - px) / worldWidth).floor();
        final style = styles[styleIndices[i]];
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

    // Draw the collected newest-first list in reverse to restore original
    // ascending painter's order.
    for (var i = collected - 1; i >= 0; i--) {
      _drawSymbol(canvas, scratchX[i], scratchY[i], styles[scratchStyle[i]]);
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
    final invCell = 1.0 / effectiveCell;
    buffers.ensureGrid(cols * rows, _kMaxSymbolsPerFrame);
    final grid = buffers.grid;
    final touched = buffers.touchedCells;
    final scratchX = buffers.scratchX;
    final scratchY = buffers.scratchY;
    final scratchStyle = buffers.scratchStyle;

    final originX = origin.dx;
    final originY = origin.dy;
    final xs = track.x;
    final ys = track.y;
    final radii = track.halfSizes;
    final styleIndices = track.styleIndices;
    final maxRow = rows - 1;
    final maxCol = cols - 1;

    var touchedCount = 0;
    var kept = 0;
    var overflowed = false;

    outer:
    for (var b = track.blockCount - 1; b >= 0; b--) {
      if (track.blockHasFinite[b] == 0) continue;
      final maxR = track.blockMaxRadius[b];
      final topNoR = track.blockMinY[b] * scale - originY;
      final bottomNoR = track.blockMaxY[b] * scale - originY;
      if (bottomNoR + maxR < 0 || topNoR - maxR > viewH) continue;

      final leftNoR = track.blockMinX[b] * scale - originX;
      final rightNoR = track.blockMaxX[b] * scale - originX;
      final blockFirst = worldWidth == 0
          ? 0
          : ((-maxR - rightNoR) / worldWidth).ceil();
      final blockLast = worldWidth == 0
          ? 0
          : ((viewW + maxR - leftNoR) / worldWidth).floor();
      if (blockFirst > blockLast) continue;

      // If all points in this 256-point block project into the exact same
      // already-saturated screen cell, skip the entire block in O(1).
      if (blockFirst == blockLast) {
        final shift = blockFirst * worldWidth;
        var cxMin = ((leftNoR + shift) * invCell).floor() + 1;
        var cxMax = ((rightNoR + shift) * invCell).floor() + 1;
        var cyMin = (topNoR * invCell).floor() + 1;
        var cyMax = (bottomNoR * invCell).floor() + 1;
        if (cxMin < 0) cxMin = 0;
        if (cxMin > maxCol) cxMin = maxCol;
        if (cxMax < 0) cxMax = 0;
        if (cxMax > maxCol) cxMax = maxCol;
        if (cyMin < 0) cyMin = 0;
        if (cyMin > maxRow) cyMin = maxRow;
        if (cyMax < 0) cyMax = 0;
        if (cyMax > maxRow) cyMax = maxRow;
        if (cxMin == cxMax &&
            cyMin == cyMax &&
            grid[cyMin * cols + cxMin] >= maxPerCell) {
          continue;
        }
      }

      final start = b * _ProjectedTrack.blockSize;
      final end = math.min(start + _ProjectedTrack.blockSize, track.length);
      for (var i = end - 1; i >= start; i--) {
        final px = xs[i] * scale - originX;
        final py = ys[i] * scale - originY;
        if (!px.isFinite || !py.isFinite) continue;
        final radius = radii[i];
        if (py < -radius || py > viewH + radius) continue;

        var cy = (py * invCell).floor() + 1;
        if (cy < 0) {
          cy = 0;
        } else if (cy > maxRow) {
          cy = maxRow;
        }
        final rowOffset = cy * cols;

        final first = worldWidth == 0
            ? 0
            : ((-radius - px) / worldWidth).ceil();
        final last = worldWidth == 0
            ? 0
            : ((viewW + radius - px) / worldWidth).floor();
        final styleIndex = styleIndices[i];

        for (var world = first; world <= last; world++) {
          final localX = px + world * worldWidth;
          if (localX < -radius || localX > viewW + radius) continue;
          var cx = (localX * invCell).floor() + 1;
          if (cx < 0) {
            cx = 0;
          } else if (cx > maxCol) {
            cx = maxCol;
          }
          final cell = rowOffset + cx;
          final used = grid[cell];
          if (used >= maxPerCell) continue;
          if (kept >= _kMaxSymbolsPerFrame) {
            overflowed = true;
            break outer;
          }
          if (used == 0) {
            touched[touchedCount++] = cell;
          }
          grid[cell] = used + 1;
          scratchX[kept] = localX;
          scratchY[kept] = py;
          scratchStyle[kept] = styleIndex;
          kept++;
        }
      }
    }

    for (var i = 0; i < touchedCount; i++) {
      grid[touched[i]] = 0;
    }
    if (overflowed && abortOnOverflow) return -1;
    return kept;
  }

  @override
  bool shouldRepaint(covariant _TrajectoryPainter oldDelegate) =>
      trackRevision != oldDelegate.trackRevision ||
      camera != oldDelegate.camera ||
      scale != oldDelegate.scale;
}

class _CullingBuffers {
  Uint8List grid = Uint8List(0);
  Int32List touchedCells = Int32List(0);
  Float32List scratchX = Float32List(0);
  Float32List scratchY = Float32List(0);
  Int32List scratchStyle = Int32List(0);

  void ensureGrid(int gridCells, int maxSymbols) {
    if (grid.length < gridCells) {
      grid = Uint8List(gridCells);
    }
    if (touchedCells.length < maxSymbols) {
      touchedCells = Int32List(maxSymbols);
      scratchX = Float32List(maxSymbols);
      scratchY = Float32List(maxSymbols);
      scratchStyle = Int32List(maxSymbols);
    }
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
