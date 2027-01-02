import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'rtk_core_loader.dart';

typedef RtkFreeNative = Void Function(Pointer<Void> ptr);
typedef _AllocNative = Pointer<Void> Function(Size size);
typedef _AllocDart = Pointer<Void> Function(int size);
typedef _FreeDart = void Function(Pointer<Void> ptr);

/// CRT-safe allocator backed directly by `rtk_alloc` / `rtk_free` exported by
/// `rtk_core`, eliminating any `package:ffi` dependency and cross-CRT heap bugs.
class RtkNativeMemory {
  RtkNativeMemory._();

  static final _allocFn = RtkCoreLoader.library
      .lookupFunction<_AllocNative, _AllocDart>('rtk_alloc', isLeaf: true);
  static final _freeFn = RtkCoreLoader.library
      .lookupFunction<RtkFreeNative, _FreeDart>('rtk_free', isLeaf: true);
  static final Pointer<NativeFunction<RtkFreeNative>> freePtr =
      RtkCoreLoader.library.lookup<NativeFunction<RtkFreeNative>>('rtk_free');

  static Pointer<T> alloc<T extends NativeType>(int byteCount) {
    final ptr = _allocFn(byteCount <= 0 ? 1 : byteCount);
    if (ptr == nullptr) {
      throw OutOfMemoryError();
    }
    return ptr.cast<T>();
  }

  static void free(Pointer<NativeType> ptr) {
    if (ptr != nullptr) {
      _freeFn(ptr.cast<Void>());
    }
  }

  static Pointer<Uint8> toNativeUtf8(String value, {int? outLen}) {
    final bytes = utf8.encode(value);
    final ptr = alloc<Uint8>(bytes.length + 1);
    final view = ptr.asTypedList(bytes.length + 1);
    view.setRange(0, bytes.length, bytes);
    view[bytes.length] = 0;
    return ptr;
  }

  static Uint8List _fixedScratch = Uint8List(1028);

  static String fromNativeUtf8(Pointer<Uint8> ptr, [int? length]) {
    if (ptr == nullptr) return '';
    final int len;
    if (length != null) {
      if (length <= 0) return '';
      len = length;
    } else {
      var n = 0;
      while (ptr[n] != 0) {
        n++;
      }
      if (n == 0) return '';
      len = n;
    }
    final bytes = ptr.asTypedList(len);
    var ascii = true;
    for (var i = 0; i < len; i++) {
      if (bytes[i] > 0x7F) {
        ascii = false;
        break;
      }
    }
    if (ascii) {
      return String.fromCharCodes(bytes);
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  static String fromNativeUtf8Fixed(Array<Uint8> arr, int maxLen) {
    if (maxLen > _fixedScratch.length) {
      _fixedScratch = Uint8List(maxLen);
    }
    final buf = _fixedScratch;
    var len = 0;
    var ascii = true;
    while (len < maxLen) {
      final b = arr[len];
      if (b == 0) break;
      if (b > 0x7F) ascii = false;
      buf[len++] = b;
    }
    if (len == 0) return '';
    if (ascii) {
      return String.fromCharCodes(buf, 0, len);
    }
    return utf8.decode(Uint8List.sublistView(buf, 0, len), allowMalformed: true);
  }

  static String fromNativeCStr(Pointer<Char> ptr, [int? length]) =>
      fromNativeUtf8(ptr.cast<Uint8>(), length);
}

/// Scoped arena releasing all temporary native allocations deterministically.
class RtkArena {
  final List<Pointer<Void>> _ptrs = [];

  Pointer<T> allocBytes<T extends NativeType>(int byteCount) {
    final ptr = RtkNativeMemory.alloc<T>(byteCount);
    _ptrs.add(ptr.cast<Void>());
    return ptr;
  }

  Pointer<Uint8> copyBytes(List<int> bytes) {
    final ptr = allocBytes<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    if (bytes.isNotEmpty) {
      ptr.asTypedList(bytes.length).setAll(0, bytes);
    }
    return ptr;
  }

  Pointer<Double> copyDoubles(List<double> values) {
    final ptr = allocBytes<Double>((values.isEmpty ? 1 : values.length) * 8);
    if (values.isNotEmpty) {
      ptr.asTypedList(values.length).setAll(0, values);
    }
    return ptr;
  }

  Pointer<Double> copyFloat64List(Float64List values) {
    final ptr = allocBytes<Double>((values.isEmpty ? 1 : values.length) * 8);
    if (values.isNotEmpty) {
      ptr.asTypedList(values.length).setRange(0, values.length, values);
    }
    return ptr;
  }

  Pointer<Int64> copyInt64List(Int64List values) {
    final ptr = allocBytes<Int64>((values.isEmpty ? 1 : values.length) * 8);
    if (values.isNotEmpty) {
      ptr.asTypedList(values.length).setRange(0, values.length, values);
    }
    return ptr;
  }

  Pointer<Int32> copyInt32List(Int32List values) {
    final ptr = allocBytes<Int32>((values.isEmpty ? 1 : values.length) * 4);
    if (values.isNotEmpty) {
      ptr.asTypedList(values.length).setRange(0, values.length, values);
    }
    return ptr;
  }

  Pointer<Uint16> copyUint16List(Uint16List values) {
    final ptr = allocBytes<Uint16>((values.isEmpty ? 1 : values.length) * 2);
    if (values.isNotEmpty) {
      ptr.asTypedList(values.length).setRange(0, values.length, values);
    }
    return ptr;
  }

  Pointer<Uint8> copyUint8List(Uint8List values) {
    final ptr = allocBytes<Uint8>(values.isEmpty ? 1 : values.length);
    if (values.isNotEmpty) {
      ptr.asTypedList(values.length).setRange(0, values.length, values);
    }
    return ptr;
  }

  Pointer<Int8> copyInt8List(Int8List values) {
    final ptr = allocBytes<Int8>(values.isEmpty ? 1 : values.length);
    if (values.isNotEmpty) {
      ptr.asTypedList(values.length).setRange(0, values.length, values);
    }
    return ptr;
  }

  Pointer<Char> toUtf8(String value) {
    final bytes = utf8.encode(value);
    final ptr = allocBytes<Uint8>(bytes.length + 1);
    final view = ptr.asTypedList(bytes.length + 1);
    view.setRange(0, bytes.length, bytes);
    view[bytes.length] = 0;
    return ptr.cast<Char>();
  }

  (Pointer<Char>, int) toUtf8WithLen(String value) {
    final bytes = utf8.encode(value);
    final ptr = allocBytes<Uint8>(bytes.length + 1);
    final view = ptr.asTypedList(bytes.length + 1);
    view.setRange(0, bytes.length, bytes);
    view[bytes.length] = 0;
    return (ptr.cast<Char>(), bytes.length);
  }

  void releaseAll() {
    for (var i = _ptrs.length - 1; i >= 0; i--) {
      RtkNativeMemory.free(_ptrs[i]);
    }
    _ptrs.clear();
  }
}

T withRtkArena<T>(T Function(RtkArena arena) action) {
  final arena = RtkArena();
  try {
    return action(arena);
  } finally {
    arena.releaseAll();
  }
}
