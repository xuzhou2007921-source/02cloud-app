// 3.0.0+305: keep interface diagnostics when the exported log is truncated,
// and fold repeated DNS / no-available-interface lines.
import 'package:cloud/src/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('diagnostic lines survive tail truncation', () {
    final body = [
      'interface monitor start: begin',
      'default interface wlan0 index=12',
      'getInterfaces: [wlan0#12]',
      'interface candidate rejected: wlan0 reason=no-interface-index',
      'no usable underlying network (watchdog)',
      for (var i = 0; i < 900; i++) 'dns $i: no available network interface',
    ].join('\n');
    final exported = formatLogExport(
      appVersion: '3.0.0+305',
      time: DateTime(2026, 12, 31, 21, 16),
      nodeLabel: 'n',
      modeLabel: 'rule',
      healthLabel: '连接异常',
      body: body,
    );
    expect(exported, contains('（诊断摘要，截断前保留）'));
    expect(exported, contains('interface monitor start: begin'));
    expect(exported, contains('default interface wlan0 index=12'));
    expect(exported, contains('getInterfaces: [wlan0#12]'));
    expect(exported, contains('interface candidate rejected: wlan0'));
    expect(exported, contains('no usable underlying network (watchdog)'));
    expect(exported, contains('只保留最后'));
  });

  test('repeated interface errors are folded', () {
    final folded = foldRepeatedLogLines(
      [
        'dns: no available network interface',
        'dns: no available network interface',
        'dns: no available network interface',
        'other',
      ].join('\n'),
    );
    expect(folded, contains('（重复 3 次）'));
    expect(folded, contains('other'));
  });
}
