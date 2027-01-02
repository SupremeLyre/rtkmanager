import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ffi';

import 'native/rtk_core_bindings.dart';
import 'native/rtk_ffi_memory.dart';

class GgaSentenceExtractor implements Finalizable {
  static final NativeFinalizer _nativeFinalizer = NativeFinalizer(
    RtkCoreBindings.instance.ggaExtractorDestroyPtr,
  );
  static final NativeFinalizer _memFinalizer = NativeFinalizer(
    RtkNativeMemory.freePtr,
  );

  GgaSentenceExtractor()
    : _handle = RtkCoreBindings.instance.ggaExtractorCreate() {
    if (_handle == nullptr) {
      throw StateError('Failed to allocate native RtkGgaExtractor');
    }
    _nativeFinalizer.attach(this, _handle.cast<Void>(), detach: this);
    _outBufPtr = RtkNativeMemory.alloc<Pointer<Char>>(8);
    _outOffsetsPtr = RtkNativeMemory.alloc<Pointer<Int32>>(8);
    _outLengthsPtr = RtkNativeMemory.alloc<Pointer<Int32>>(8);
    _outCountPtr = RtkNativeMemory.alloc<Int32>(4);
    _memFinalizer.attach(this, _outBufPtr.cast<Void>());
    _memFinalizer.attach(this, _outOffsetsPtr.cast<Void>());
    _memFinalizer.attach(this, _outLengthsPtr.cast<Void>());
    _memFinalizer.attach(this, _outCountPtr.cast<Void>());
  }

  final Pointer<RtkGgaExtractorHandle> _handle;
  late final Pointer<Pointer<Char>> _outBufPtr;
  late final Pointer<Pointer<Int32>> _outOffsetsPtr;
  late final Pointer<Pointer<Int32>> _outLengthsPtr;
  late final Pointer<Int32> _outCountPtr;
  Pointer<Uint8> _scratchPtr = nullptr;
  int _scratchCap = 0;
  Object _scratchToken = Object();

  void _ensureScratch(int len) {
    if (len <= _scratchCap) return;
    final newCap = math.max(512, math.max(_scratchCap * 2, len));
    if (_scratchPtr != nullptr) {
      _memFinalizer.detach(_scratchToken);
      RtkNativeMemory.free(_scratchPtr);
    }
    _scratchPtr = RtkNativeMemory.alloc<Uint8>(newCap);
    _scratchCap = newCap;
    _scratchToken = Object();
    _memFinalizer.attach(this, _scratchPtr.cast<Void>(), detach: _scratchToken);
  }

  List<String> add(List<int> data) {
    final len = data.length;
    if (len == 0) return const [];
    _ensureScratch(len);
    final view = _scratchPtr.asTypedList(len);
    if (data is Uint8List) {
      view.setRange(0, len, data);
    } else {
      for (var i = 0; i < len; i++) {
        view[i] = data[i];
      }
    }
    final rc = RtkCoreBindings.instance.ggaExtractorFeed(
      _handle,
      _scratchPtr,
      len,
      _outBufPtr,
      _outOffsetsPtr,
      _outLengthsPtr,
      _outCountPtr,
    );
    if (rc != RtkStatus.ok) {
      throw StateError('rtk_gga_extractor_feed failed: $rc');
    }
    final count = _outCountPtr.value;
    if (count <= 0) return const [];
    final buf = _outBufPtr.value.cast<Uint8>();
    final offsets = _outOffsetsPtr.value;
    final lengths = _outLengthsPtr.value;
    final sentences = List<String>.filled(count, '', growable: true);
    for (var i = 0; i < count; i++) {
      final off = offsets[i];
      final slen = lengths[i];
      sentences[i] = String.fromCharCodes(buf.asTypedList(off + slen), off, off + slen);
    }
    return sentences;
  }

  void dispose() {
    if (_scratchPtr != nullptr) {
      _memFinalizer.detach(_scratchToken);
      RtkNativeMemory.free(_scratchPtr);
      _scratchPtr = nullptr;
      _scratchCap = 0;
    }
  }
}
