import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';

const _tags = ['🇯🇵 東京 + %2F', '🇫🇮 Хельсинки'];

Map<String, Object> _group(int i, String label, {List<String> tags = _tags}) =>
    {
      i.isEven ? 'remarks' : 'name': label,
      'outbounds': [
        for (final (j, tag) in tags.indexed)
          {
            'tag': tag,
            'protocol': 'vless',
            'settings': {
              'address': '192.0.2.1',
              'port': 443,
              'id': '00000000-0000-4000-8000-000000000001',
            },
            'streamSettings': {
              'network': 'tcp',
              'security': 'tls',
              'tlsSettings': {'serverName': 'front-$i-$j.invalid'},
            },
          },
      ],
    };

void main() {
  test('Localized groups survive growth and reorder at the name limit', () {
    final groups = [
      for (var i = 0; i < 94; i++)
        _group(i, i < 2 ? 'Север $i' : 'Узел ${'🇯🇵' * 47}$i'),
    ];
    final pair = parseSubscription(jsonEncode(groups.first));
    expect(pair.profiles.map((p) => p.name), _tags);

    Map<String, (String, String)> imported(List<Object> rows) {
      final result = parseSubscription(jsonEncode(rows), subscriptionId: 'p');
      expect(result.received, 188);
      expect(result.profiles.map((p) => p.id).toSet(), hasLength(188));
      expect(result.profiles.map((p) => p.name).toSet(), hasLength(188));
      for (final profile in result.profiles) {
        expect(profile.name.length, lessThanOrEqualTo(200));
        expect(profile.name, isNot(contains('\uFFFD')));
        expect(Uri.parse(profile.uri).queryParameters['security'], 'tls');
      }
      return {for (final p in result.profiles) p.sni: (p.name, p.id)};
    }

    final current = imported(groups);
    expect(current, hasLength(188));
    for (var i = 0; i < 94; i++) {
      for (final (j, tag) in _tags.indexed) {
        final name = current['front-$i-$j.invalid']!.$1;
        if (i < 2) expect(name, 'Север $i · $tag');
        if (i >= 2) {
          expect(name.split('…').first, matches(RegExp(r'^Узел (🇯🇵)+$')));
        }
        expect(name, endsWith(tag));
      }
    }
    expect(imported(groups.reversed.toList()), current);
  });

  test('A literal 200-unit tag still wins when a suffix would overflow', () {
    final title = 'Я' * (200 - 3 - _tags.first.length);
    final literal = '$title · ${_tags.first}';
    final groups = [_group(0, title), _group(1, 'Другой')];
    final original = parseSubscription(jsonEncode(groups));
    expect(original.profiles.first.name, literal);
    groups.add(_group(0, 'Копия', tags: [literal, 'Дополнительный']));
    final changed = parseSubscription(jsonEncode(groups));
    final generated = changed.profiles.first.name;
    expect(generated, endsWith(' (2)'));
    groups.add(_group(0, 'Ещё', tags: [generated, 'Резерв']));
    for (final rows in [groups, groups.reversed.toList()]) {
      final result = parseSubscription(jsonEncode(rows));
      expect(result.profiles, hasLength(8));
      expect(
        result.profiles.map((p) => p.name),
        containsAll([
          literal,
          generated,
          generated.replaceFirst(' (2)', ' (3)'),
        ]),
      );
    }
  });

  test('Long tags and groups remain distinct at a shared endpoint', () {
    final common = '👩‍💻' * 39;
    final tags = ['$common A', '$common B'];
    final rows = [
      _group(0, '$common 1', tags: tags),
      _group(0, '$common 2', tags: tags),
    ];
    final result = parseSubscription(jsonEncode(rows));
    expect(result.profiles.map((p) => p.name).toSet(), hasLength(4));
    for (final p in result.profiles) {
      expect(p.name.length, lessThanOrEqualTo(200));
      for (final part in p.name.split(' · ')) {
        expect(part.split('…').first, matches(RegExp(r'^(👩‍💻)+$')));
      }
    }
    rows.add(_group(0, 'Я' * 201, tags: tags));
    expect(() => parseSubscription(jsonEncode(rows)), throwsFormatException);
  });
}
