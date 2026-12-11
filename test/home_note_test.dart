import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/models/home_note.dart';
import 'package:g1_extended/services/ha_live_states.dart';
import 'package:g1_extended/services/home_assistant_service.dart';
import 'package:g1_extended/services/home_note_service.dart';
import 'package:g1_extended/utils/lens_font.dart';

/// The house on the dashboard: a few values in one note, read without
/// asking. What matters is that the note says the right thing in the room
/// the lens has, and that it is not written again when nothing changed.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  HaEntity entity(
    String id,
    String state, {
    String? unit,
    String? deviceClass,
    String? name,
  }) =>
      HaEntity(
        entityId: id,
        state: state,
        friendlyName: name ?? id,
        unit: unit,
        deviceClass: deviceClass,
      );

  const fr = LensLanguage.french;
  const en = LensLanguage.english;

  String value(HaEntity? e, {String? unit, LensLanguage language = fr}) =>
      HomeNoteFormat.value(
        e,
        HomeNoteItem(entityId: e?.entityId ?? 'sensor.x', unit: unit),
        language: language,
        now: DateTime(2026, 12, 11, 10),
      );

  group('A value as the lens shows it', () {
    test('a temperature, French decimals and a space before the unit', () {
      expect(value(entity('sensor.t', '19.53', unit: '°C')), '19,5 °C');
      expect(value(entity('sensor.t', '19.53', unit: '°C'), language: en),
          '19.5 °C');
    });

    test('no trailing zero, no decimals from a hundred up', () {
      expect(value(entity('sensor.t', '53.0', unit: '°C')), '53 °C');
      expect(value(entity('sensor.p', '1017.7', unit: 'hPa')), '1018 hPa');
      expect(value(entity('sensor.z', '-0.04', unit: '°C')), '0 °C');
    });

    test('percent: spaced in French, stuck in English', () {
      expect(value(entity('sensor.cpu', '36.54', unit: '%')), '36,5 %');
      expect(value(entity('sensor.cpu', '36.54', unit: '%'), language: en),
          '36.5%');
    });

    test('the unit can be replaced, or removed', () {
      final cpu = entity('sensor.cpu_temp', '48.0', unit: '°C');
      expect(value(cpu, unit: '°'), '48°');
      expect(value(cpu, unit: ''), '48');
    });

    test('a value Home Assistant does not have is a dash', () {
      expect(value(null), '—');
      expect(value(entity('sensor.t', 'unavailable', unit: '°C')), '—');
      expect(value(entity('sensor.t', 'unknown')), '—');
    });

    test('connectivity is a check mark or a cross', () {
      expect(value(entity('binary_sensor.asus', 'on',
          deviceClass: 'connectivity')), '✓');
      expect(value(entity('binary_sensor.asus', 'off',
          deviceClass: 'connectivity')), '×');
      expect(value(entity('switch.fan', 'on')), '✓');
    });

    test('a problem sensor that is on is an alert, off is fine', () {
      expect(value(entity('binary_sensor.leak', 'on',
          deviceClass: 'moisture')), '!');
      expect(value(entity('binary_sensor.leak', 'off',
          deviceClass: 'moisture')), '✓');
    });

    test('an alarm panel says armed, disarmed or ALARM in the lens language',
        () {
      expect(value(entity('alarm_control_panel.home', 'armed_away')), 'armée');
      expect(value(entity('alarm_control_panel.home', 'disarmed')), 'désarmée');
      expect(value(entity('alarm_control_panel.home', 'triggered')),
          'ALARME !');
      expect(
          value(entity('alarm_control_panel.home', 'triggered'), language: en),
          'ALARM!');
    });

    test('a time today is its hour; this week, its day', () {
      final today = DateTime(2026, 12, 11, 17, 49);
      final tuesday = DateTime(2026, 12, 15, 7, 0);
      expect(
          value(entity('sensor.next_alarm', today.toUtc().toIso8601String(),
              deviceClass: 'timestamp')),
          '17:49');
      expect(
          value(entity('sensor.next_alarm', tuesday.toUtc().toIso8601String(),
              deviceClass: 'timestamp')),
          'mar. 07:00');
    });

    test('a long text state is cut, not run off the line', () {
      final shown = value(entity('sensor.status',
          'a very long status text that would never fit'));
      expect(shown.length, lessThanOrEqualTo(20));
      expect(shown.endsWith('…'), isTrue);
    });
  });

  group('The note laid out', () {
    final asus = entity('binary_sensor.site_local_apache', 'on',
        deviceClass: 'connectivity');
    final cpuTemp = entity('sensor.temperature_cpu_serveur', '48.0',
        unit: '°C', deviceClass: 'temperature');
    final room = entity('sensor.chambre_temperature', '19.53',
        unit: '°C', deviceClass: 'temperature');
    final states = {
      for (final e in [asus, cpuTemp, room]) e.entityId: e,
    };
    const items = [
      HomeNoteItem(entityId: 'binary_sensor.site_local_apache', label: 'asus'),
      HomeNoteItem(entityId: 'sensor.temperature_cpu_serveur'),
      HomeNoteItem(entityId: 'sensor.chambre_temperature', label: 'Chambre'),
    ];
    const config = HomeNoteConfig(enabled: true, items: items);
    final width = HomeNoteFormat.widthFor(DashboardMode.dual);

    test('an entity without a label follows the one before it', () {
      expect(HomeNoteFormat.groups(items, states, language: fr),
          ['asus ✓ 48 °C', 'Chambre 19,5 °C']);
    });

    test('groups share a line while it is wide enough', () {
      final note = HomeNoteFormat.render(config, states,
          width: width,
          readAt: DateTime(2026, 12, 11, 10),
          now: DateTime(2026, 12, 11, 10, 1),
          language: fr)!;
      expect(note.text, 'asus ✓ 48 °C · Chambre 19,5 °C');
      expect(note.name, 'Maison');
      expect(LensFont.measure(note.text), lessThanOrEqualTo(width));
    });

    test('every glyph is one the glasses draw', () {
      final note = HomeNoteFormat.render(config, {
        ...states,
        'sensor.chambre_temperature': null,
      }, width: width, language: fr)!;
      for (final rune in '${note.name}\n${note.text}'.runes) {
        if (rune == 0x0A) continue;
        expect(LensFont.isBuiltIn(rune), isTrue,
            reason: 'U+${rune.toRadixString(16)} is not in the lens font');
      }
    });

    test('no line is wider than the note, nor more than four lines', () {
      final many = [
        for (var i = 0; i < HomeNoteConfig.maxItems; i++)
          HomeNoteItem(entityId: 'sensor.n$i', label: 'Capteur numéro $i'),
      ];
      final values = {
        for (var i = 0; i < HomeNoteConfig.maxItems; i++)
          'sensor.n$i': entity('sensor.n$i', '${1000 + i}.5', unit: 'kWh'),
      };
      for (final w in [width, 296]) {
        final groups = HomeNoteFormat.groups(many, values, language: fr);
        final layout = HomeNoteFormat.layout(groups, width: w);
        expect(layout.lines.length, lessThanOrEqualTo(HomeNoteFormat.maxLines));
        for (final line in layout.lines) {
          expect(LensFont.measure(line), lessThanOrEqualTo(w), reason: line);
        }
        // What does not fit is counted, never cut in half.
        expect(layout.dropped, greaterThan(0));
        expect(layout.lines.join(' · ').split(' · ').length + layout.dropped,
            groups.length);
      }
    });

    test('a group wider than the note is cut on its own line', () {
      final layout = HomeNoteFormat.layout(
          ['Une étiquette beaucoup trop longue pour le verre 12 °C'],
          width: 296);
      expect(layout.lines, hasLength(1));
      expect(LensFont.measure(layout.lines.single), lessThanOrEqualTo(296));
      expect(layout.lines.single.endsWith('…'), isTrue);
    });

    test('old values carry the time they were read', () {
      final readAt = DateTime(2026, 12, 11, 14, 5);
      final fresh = HomeNoteFormat.render(config, states,
          width: width,
          readAt: readAt,
          now: readAt.add(const Duration(minutes: 10)),
          language: fr)!;
      final old = HomeNoteFormat.render(config, states,
          width: width,
          readAt: readAt,
          now: readAt.add(const Duration(minutes: 12)),
          language: fr)!;
      expect(fresh.name, 'Maison');
      expect(old.name, 'Maison · 14:05');
      // And that time does not move while the house stays away.
      final later = HomeNoteFormat.render(config, states,
          width: width,
          readAt: readAt,
          now: readAt.add(const Duration(hours: 2)),
          language: fr)!;
      expect(later, old);
    });

    test('never read: a dash where the time would be', () {
      final note = HomeNoteFormat.render(config, const {},
          width: width, language: en)!;
      expect(note.name, 'Home · —');
      expect(note.text, 'asus — — · Chambre —');
    });

    test('off, or with nothing chosen, there is no note', () {
      expect(
          HomeNoteFormat.render(const HomeNoteConfig(items: items), states,
              width: width),
          isNull);
      expect(
          HomeNoteFormat.render(const HomeNoteConfig(enabled: true), states,
              width: width),
          isNull);
    });
  });

  group('The choice of entities', () {
    test('survives a round trip, in order, labels and units included', () {
      const config = HomeNoteConfig(
        enabled: true,
        items: [
          HomeNoteItem(entityId: 'binary_sensor.a', label: 'asus'),
          HomeNoteItem(entityId: 'sensor.b', unit: '°'),
          HomeNoteItem(entityId: 'sensor.c', label: 'Chambre', unit: ''),
        ],
        title: 'Serveurs',
        slot: 3,
        intervalMinutes: 10,
        live: true,
      );
      final back = HomeNoteConfig.fromJson(
          jsonDecode(jsonEncode(config.toJson())));
      expect(back.items, config.items);
      expect(back.items[1].unit, '°');
      expect(back.items[2].unit, '');
      expect(back.items[0].unit, isNull);
      expect(back.title, 'Serveurs');
      expect(back.slot, 3);
      expect(back.intervalMinutes, 10);
      expect(back.live, isTrue);
    });

    test('keeps at most eight, and refuses what is not an entity', () {
      final back = HomeNoteConfig.fromJson({
        'enabled': true,
        'items': [
          {'entity': 'not an entity'},
          for (var i = 0; i < 12; i++) {'entity': 'sensor.n$i'},
        ],
        'slot': 9,
        'interval': 0,
      });
      expect(back.items, hasLength(HomeNoteConfig.maxItems));
      expect(back.items.first.entityId, 'sensor.n0');
      expect(back.slot, 0);
      expect(back.intervalMinutes, 5);
    });
  });

  group('Live updates', () {
    test('entities arrive whole, then change one field at a time', () {
      final states = <String, HaEntity>{};
      expect(
          HaLiveStates.apply(states, {
            'a': {
              'sensor.cpu': {
                's': '48.0',
                'a': {
                  'unit_of_measurement': '°C',
                  'friendly_name': 'CPU',
                  'device_class': 'temperature',
                },
              },
            },
          }),
          isTrue);
      expect(states['sensor.cpu']!.state, '48.0');
      expect(states['sensor.cpu']!.unit, '°C');

      expect(
          HaLiveStates.apply(states, {
            'c': {
              'sensor.cpu': {
                '+': {'s': '49.0', 'lc': 1.0},
              },
            },
          }),
          isTrue);
      expect(states['sensor.cpu']!.state, '49.0');
      expect(states['sensor.cpu']!.unit, '°C', reason: 'attributes kept');

      expect(
          HaLiveStates.apply(states, {
            'c': {
              'sensor.cpu': {
                '+': {'lu': 2.0},
              },
            },
          }),
          isFalse,
          reason: 'a new timestamp alone changes nothing on the lens');

      expect(HaLiveStates.apply(states, {'r': ['sensor.cpu']}), isTrue);
      expect(states, isEmpty);
    });

    test('the socket address follows the REST one', () {
      expect(HaLiveStates.endpoint('192.168.1.20:8123').toString(),
          'ws://192.168.1.20:8123/api/websocket');
      expect(HaLiveStates.endpoint('https://ha.example.fr/lovelace').toString(),
          'wss://ha.example.fr/api/websocket');
    });

    test('on/off and alarms are urgent, numbers can wait', () {
      HaEntity s(String state) => entity('sensor.x', state);
      expect(HomeNoteService.urgentChange({'sensor.x': s('48')},
          {'sensor.x': s('49')}), isFalse);
      expect(HomeNoteService.urgentChange({'sensor.x': s('on')},
          {'sensor.x': s('off')}), isTrue);
      expect(HomeNoteService.urgentChange({'sensor.x': s('48')},
          {'sensor.x': s('unavailable')}), isTrue);
      expect(HomeNoteService.urgentChange({'sensor.x': s('48')},
          {'sensor.x': null}), isTrue);
    });
  });

  group('Running in the background', () {
    final service = HomeNoteService.singleton;
    late List<http.Request> sent;
    late Map<String, Map<String, Object?>> house;
    late int writes;
    var connected = true;

    const configured = HomeNoteConfig(
      enabled: true,
      items: [
        HomeNoteItem(entityId: 'binary_sensor.asus', label: 'asus'),
        HomeNoteItem(entityId: 'sensor.cpu_temp'),
        HomeNoteItem(entityId: 'sensor.chambre', label: 'Chambre'),
      ],
    );

    setUp(() {
      sent = [];
      writes = 0;
      connected = true;
      LensStrings.use(LensLanguage.french);
      house = {
        'binary_sensor.asus': {
          'entity_id': 'binary_sensor.asus',
          'state': 'on',
          'attributes': {'device_class': 'connectivity'},
        },
        'sensor.cpu_temp': {
          'entity_id': 'sensor.cpu_temp',
          'state': '48.0',
          'attributes': {'unit_of_measurement': '°C'},
        },
        'sensor.chambre': {
          'entity_id': 'sensor.chambre',
          'state': '19.5',
          'attributes': {'unit_of_measurement': '°C'},
        },
      };
      HomeAssistantService.clientFactory = () => MockClient((request) async {
            sent.add(request);
            final id = request.url.pathSegments.last;
            final body = house[id];
            if (body == null) return http.Response('', 404);
            return http.Response(jsonEncode(body), 200,
                headers: {'content-type': 'application/json; charset=utf-8'});
          });
      SharedPreferences.setMockInitialValues({
        'home_assistant_enabled': true,
        'home_assistant_base_url': 'http://ha.local:8123',
        HomeNoteService.configKey: jsonEncode(configured.toJson()),
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
        (call) async => call.method == 'read' ? 'a-long-lived-token' : null,
      );
      service.reset();
      service.start(
        isConnected: () => connected,
        write: () async => writes++,
      );
    });

    tearDown(() {
      service.reset();
      HomeAssistantService.clientFactory = null;
      LensStrings.use(LensLanguage.english);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
        null,
      );
    });

    test('reads, writes once, and writes nothing more while nothing changes',
        () async {
      final t0 = DateTime.now();
      await service.tick(now: t0);
      expect(sent, hasLength(3));
      expect(writes, 1);
      final note = (await service.placement())!;
      expect(note.content.text, 'asus ✓ 48 °C · Chambre 19,5 °C');
      expect(note.slot, 0);

      // A minute later: no read due, nothing written.
      await service.tick(now: t0.add(const Duration(minutes: 1)));
      expect(sent, hasLength(3));
      expect(writes, 1);

      // Five minutes later: read again, the same values, nothing written.
      await service.tick(now: t0.add(const Duration(minutes: 6)));
      expect(sent, hasLength(6));
      expect(writes, 1);

      // The room warms up: written.
      house['sensor.chambre']!['state'] = '20.1';
      await service.tick(now: t0.add(const Duration(minutes: 12)));
      expect(writes, 2);
      expect((await service.placement())!.content.text,
          'asus ✓ 48 °C · Chambre 20,1 °C');
    });

    test('nothing is asked of the house while the glasses are away', () async {
      connected = false;
      await service.tick();
      expect(sent, isEmpty);
      expect(writes, 0);
    });

    test('a failed read keeps the last values and is logged once', () async {
      final t0 = DateTime.now();
      await service.tick(now: t0);
      expect(writes, 1);

      HomeAssistantService.clientFactory = () => MockClient((request) async {
            sent.add(request);
            return http.Response('', 401);
          });
      await service.tick(now: t0.add(const Duration(minutes: 6)));
      await service.tick(now: t0.add(const Duration(minutes: 12)));

      final note = (await service.placement())!;
      expect(note.content.text, 'asus ✓ 48 °C · Chambre 19,5 °C');
      final log = (await service.report())['log'] as List;
      expect(log.where((l) => '$l'.contains('HTTP 401')), hasLength(1));
      expect(log.join(), isNot(contains('a-long-lived-token')));
      expect(log.join(), isNot(contains('ha.local')));
    });

    test('the cards it replaces become its first entities', () async {
      SharedPreferences.setMockInitialValues({
        'home_assistant_enabled': true,
        HomeNoteService.legacyEntitiesKey: ['sensor.outside'],
      });
      final config = await service.config();
      expect(config.enabled, isTrue);
      expect(config.items.single.entityId, 'sensor.outside');
      expect(config.items.single.label, 'outside');
    });

    test('Home Assistant switched off: no note at all', () async {
      SharedPreferences.setMockInitialValues({
        'home_assistant_enabled': false,
        HomeNoteService.configKey: jsonEncode(configured.toJson()),
      });
      expect(await service.placement(), isNull);
      await service.tick();
      expect(sent, isEmpty);
    });
  });
}
