import 'dart:math' as math;
import 'dart:typed_data';

class GgaSentenceExtractor {
  static const List<int> _gnggaPrefix = [
    0x24, // $
    0x47, // G
    0x4e, // N
    0x47, // G
    0x47, // G
    0x41, // A
    0x2c, // ,
  ];
  static const List<int> _gpggaPrefix = [
    0x24, // $
    0x47, // G
    0x50, // P
    0x47, // G
    0x47, // G
    0x41, // A
    0x2c, // ,
  ];
  static const int _maxSentenceLength = 1024;
  static const List<int> _gbggaPrefix = [
    0x24, // $
    0x47, // G
    0x42, // B
    0x47, // G
    0x47, // G
    0x41, // A
    0x2c, // ,
  ];

  Uint8List _buffer = Uint8List(0);
  int _head = 0;
  int _tail = 0;

  void _append(List<int> data) {
    final addLen = data.length;
    if (addLen == 0) return;
    final remaining = _tail - _head;
    if (_head > 0 && _buffer.length - _tail < addLen) {
      if (remaining > 0) {
        _buffer.setRange(0, remaining, _buffer, _head);
      }
      _head = 0;
      _tail = remaining;
    }
    if (_buffer.length - _tail < addLen) {
      final needed = remaining + addLen;
      final cap = math.max(256, math.max(_buffer.length * 2, needed));
      final next = Uint8List(cap);
      if (remaining > 0) {
        next.setRange(0, remaining, _buffer, _head);
      }
      _buffer = next;
      _head = 0;
      _tail = remaining;
    }
    _buffer.setRange(_tail, _tail + addLen, data);
    _tail += addLen;
  }

  List<String> add(List<int> data) {
    _append(data);
    final sentences = <String>[];

    while (true) {
      final start = _findStart(_head);
      if (start < 0) {
        _keepPossiblePrefix();
        break;
      }

      _head = start;
      final nextStart = _findStart(_head + 1);
      final checksumMarker = _indexOfByte(0x2a, _head + _gnggaPrefix.length);
      if (nextStart >= 0 &&
          (checksumMarker < 0 || nextStart < checksumMarker)) {
        _head = nextStart;
        continue;
      }

      if (checksumMarker < 0) {
        if (_tail - _head > _maxSentenceLength) {
          _head++;
          continue;
        }
        break;
      }

      final sentenceEnd = checksumMarker + 3;
      if (sentenceEnd - _head > _maxSentenceLength) {
        _head++;
        continue;
      }
      if (_tail < sentenceEnd) {
        break;
      }

      if (!_isHexDigit(_buffer[checksumMarker + 1]) ||
          !_isHexDigit(_buffer[checksumMarker + 2]) ||
          !_isPrintableAscii(_head, sentenceEnd)) {
        _head++;
        continue;
      }

      sentences.add(String.fromCharCodes(_buffer, _head, sentenceEnd));
      _head = sentenceEnd;
    }

    final remaining = _tail - _head;
    if (remaining == 0) {
      _head = 0;
      _tail = 0;
    } else if (_head > 4096) {
      _buffer.setRange(0, remaining, _buffer, _head);
      _head = 0;
      _tail = remaining;
    }

    return sentences;
  }

  int _indexOfByte(int byte, int from) {
    for (var i = from; i < _tail; i++) {
      if (_buffer[i] == byte) return i;
    }
    return -1;
  }

  int _findStart(int from) {
    final limit = _tail - _gnggaPrefix.length;
    for (var i = from; i <= limit; i++) {
      if (_buffer[i] == 0x24 &&
          (_matchesAt(i, _gnggaPrefix) ||
              _matchesAt(i, _gpggaPrefix) ||
              _matchesAt(i, _gbggaPrefix))) {
        return i;
      }
    }
    return -1;
  }

  bool _matchesAt(int index, List<int> prefix) {
    for (var i = 1; i < prefix.length; i++) {
      if (_buffer[index + i] != prefix[i]) {
        return false;
      }
    }
    return true;
  }

  bool _isPrintableAscii(int start, int end) {
    for (var i = start; i < end; i++) {
      final b = _buffer[i];
      if (b < 0x20 || b > 0x7e) {
        return false;
      }
    }
    return true;
  }

  void _keepPossiblePrefix() {
    final bytesToKeep = _gnggaPrefix.length - 1;
    final remaining = _tail - _head;
    if (remaining > bytesToKeep) {
      _head = _tail - bytesToKeep;
    }
  }

  static bool _isHexDigit(int byte) {
    return (byte >= 0x30 && byte <= 0x39) ||
        (byte >= 0x41 && byte <= 0x46) ||
        (byte >= 0x61 && byte <= 0x66);
  }
}
