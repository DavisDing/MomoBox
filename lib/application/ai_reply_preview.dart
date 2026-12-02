import 'dart:convert';

/// Extracts only display text from an unfinished model response. The
/// assistant envelope puts "reply" first so operation data stays hidden.
class AiReplyPreview {
  AiReplyPreview(this.onText, {required this.allowEnvelope});

  final void Function(String) onText;
  final bool allowEnvelope;
  static final _replyStart = RegExp(r'^\{\s*"reply"\s*:\s*"');
  static final _stringContent = RegExp(
    r'(?:[^"\\\x00-\x1f]|\\["\\/bfnrt]|'
    r'\\u[dD][89aAbB][\da-fA-F]{2}\\u[dD][c-fC-F][\da-fA-F]{2}|'
    r'\\u(?![dD][89aAbB])[\da-fA-F]{4})*',
  );

  String _pending = '';
  bool _plainText = false;
  bool _readingReply = false;
  bool _finished = false;

  void add(String delta) {
    if (_finished) return;
    if (_plainText) {
      onText(delta);
      return;
    }
    _pending += delta;
    if (!_readingReply) {
      final start = _pending.trimLeft();
      if (start.isEmpty) return _waitForPrefix();
      switch (start[0]) {
        case '{':
          if (!allowEnvelope) return _finish();
          final match = _replyStart.matchAsPrefix(start);
          if (match == null) return _waitForPrefix();
          _readingReply = true;
          _pending = start.substring(match.end);
        case '[':
        case '"':
        case '\x60':
          return _finish();
        default:
          _plainText = true;
          _pending = '';
          onText(start);
          return;
      }
    }

    final end = _stringContent.matchAsPrefix(_pending)!.end;
    if (end > 0) {
      final fragment = _pending.substring(0, end);
      final text = jsonDecode('"$fragment"') as String;
      _pending = _pending.substring(end);
      onText(text);
    }
    if (_pending.startsWith('"') || _pending.length > 12) _finish();
  }

  void _waitForPrefix() {
    if (_pending.length > 1024) _finish();
  }

  void _finish() {
    _finished = true;
    _pending = '';
  }
}
