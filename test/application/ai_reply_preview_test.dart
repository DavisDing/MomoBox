import 'package:flutter_test/flutter_test.dart';
import 'package:momo_box/application/ai_reply_preview.dart';

void main() {
  test('shows the reply as JSON escapes arrive across chunks', () {
    final displayed = StringBuffer();
    final preview = AiReplyPreview(displayed.write, allowEnvelope: true);
    preview.add('{"re');
    expect(displayed.toString(), isEmpty);
    preview.add(r'ply":"第一行\n\uD83');
    expect(displayed.toString(), '第一行\n');
    preview.add(r'D\uDE00：\"确认\"","action":{"kind":"consume"}}');
    expect(displayed.toString(), '第一行\n😀："确认"');
  });

  test('structured plan with an empty reply stays hidden', () {
    final displayed = StringBuffer();
    final preview = AiReplyPreview(displayed.write, allowEnvelope: true);
    preview.add('{"reply":"","action":null,"meal":');
    preview.add('{"dish":"番茄炒蛋"}}');
    expect(displayed.toString(), isEmpty);
  });

  test('image responses stream natural language', () {
    final displayed = StringBuffer();
    final preview = AiReplyPreview(displayed.write, allowEnvelope: false);
    preview.add('图中有');
    preview.add('两台设备。');
    expect(displayed.toString(), '图中有两台设备。');
  });
}
