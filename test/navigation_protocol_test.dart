import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:g1_extended/models/g1/navigation.dart';

/// The glasses' navigation screen, frame by frame, as the official app 1.6.5
/// builds it (docs/protocol/notes-notifications-dashboard-navigation.md).
void main() {
  group('Frames', () {
    test('open, heartbeat and close are six bytes', () {
      expect(NavigationProtocol.start(seq: 7), [0x0A, 0x06, 0x00, 7, 0x00, 0x01]);
      expect(NavigationProtocol.heartbeat(seq: 8, beat: 3),
          [0x0A, 0x06, 0x00, 8, 0x04, 3]);
      expect(NavigationProtocol.exit(seq: 300), [0x0A, 0x06, 0x00, 45, 0x05, 0x01]);
    });

    test('a route carries the icon, the position and five strings', () {
      final frame = NavigationProtocol.route(
        seq: 1,
        icon: NavigationIcon.right,
        x: 0x0102,
        y: 3,
        roadName: 'Rue de la Paix',
        nextDirectionDistance: '200 m',
        speed: '48 km/h',
      );

      expect(frame.sublist(0, 10),
          [0x0A, frame.length & 0xFF, frame.length >> 8, 1, 0x01, 3, 0x02, 0x01, 3, 0]);
      final strings = utf8.decode(frame.sublist(10)).split('\u0000');
      expect(strings.take(5), ['', '', 'Rue de la Paix', '200 m', '48 km/h']);
    });

    test('long fields are cut with an ellipsis, never mid-character', () {
      final road = NavigationProtocol.field('Avenue de la République française ' * 3, 63);
      expect(road.length, lessThanOrEqualTo(64));
      expect(road.last, 0);
      expect(utf8.decode(road.sublist(0, road.length - 1)), endsWith('…'));
    });

    test('arrival carries its flag and text', () {
      expect(NavigationProtocol.arrive(seq: 2, text: 'OK'),
          [0x0A, 9, 0x00, 2, 0x06, 1, 0x4F, 0x4B, 0]);
    });

    test('a long arrival text is cut below the 64 bytes the glasses take',
        () {
      final frame = NavigationProtocol.arrive(seq: 2, text: 'é' * 200);
      final text = frame.sublist(6);
      expect(text.last, 0);
      expect(text.length - 1, lessThan(64));
    });

    test('open, route and arrival succeed on a zero status', () {
      final sent = NavigationProtocol.start(seq: 5);
      expect(NavigationProtocol.matches([0x0A, 6, 0, 5, 0, 0xC9], sent), isTrue);
      expect(NavigationProtocol.succeeded([0x0A, 6, 0, 5, 0, 0], sent), isTrue);
      expect(NavigationProtocol.succeeded([0x0A, 6, 0, 5, 0, 1], sent), isFalse);
      expect(NavigationProtocol.succeeded([0x0A, 6, 0, 5, 0, 0xC9], sent), isFalse);
      expect(NavigationProtocol.matches([0x0A, 6, 0, 6, 0, 0], sent), isFalse,
          reason: 'another exchange');
      expect(NavigationProtocol.matches([0x0A, 6, 0, 5, 1, 0], sent), isFalse,
          reason: 'another sub-command');
    });

    test('exit succeeds on a status of one', () {
      final sent = NavigationProtocol.exit(seq: 9);
      expect(NavigationProtocol.succeeded([0x0A, 6, 0, 9, 5, 1], sent), isTrue);
      expect(NavigationProtocol.succeeded([0x0A, 6, 0, 9, 5, 0], sent), isFalse);
    });

    test('a heartbeat answer says whether the screen is still up', () {
      expect(NavigationProtocol.isHeartbeatReply([0x0A, 6, 0, 77, 4, 1]), isTrue,
          reason: 'any sequence');
      expect(NavigationProtocol.isHeartbeatReply([0x0A, 6, 0, 77, 1, 1]), isFalse);
      expect(NavigationProtocol.heartbeatSaysAlive([0x0A, 6, 0, 1, 4, 1]), isTrue);
      expect(NavigationProtocol.heartbeatSaysAlive([0x0A, 6, 0, 1, 4, 0]), isFalse);
    });
  });

  group('Arrows from the wording', () {
    int icon(String text, {bool left = false}) =>
        NavigationIcon.forInstruction(text, leftHandTraffic: left);

    test('French', () {
      expect(icon('Tournez à droite vers Rue de la Paix'), NavigationIcon.right);
      expect(icon('Tournez à gauche'), NavigationIcon.left);
      expect(icon('Prenez légèrement à gauche'), NavigationIcon.slightLeft);
      expect(icon('Tournez fortement à droite'), NavigationIcon.sharpRight);
      expect(icon('Au rond-point, prenez la 2e sortie'),
          NavigationIcon.roundaboutCounterclockwise);
      expect(icon('Faites demi-tour'), NavigationIcon.uTurnCounterclockwise);
      expect(icon('Restez à droite'), NavigationIcon.forkRight);
      expect(icon('Prenez la sortie 12'), NavigationIcon.slightRight);
      expect(icon('Insérez-vous à gauche'), NavigationIcon.mergeLeft);
      expect(icon('Continuez tout droit'), NavigationIcon.straight);
    });

    test('English', () {
      expect(icon('Turn left onto Main St'), NavigationIcon.left);
      expect(icon('Slight right'), NavigationIcon.slightRight);
      expect(icon('Keep left at the fork'), NavigationIcon.forkLeft);
      expect(icon('Make a U-turn'), NavigationIcon.uTurnCounterclockwise);
    });

    test('the road a turn leads to says nothing about the turn', () {
      expect(icon('Tournez à droite sur Avenue du Rond-Point'),
          NavigationIcon.right);
      expect(icon('Turn left onto Rampart St'), NavigationIcon.left);
      expect(icon('Turn left at Ontario St'), NavigationIcon.left);
      expect(icon('Route Départementale 906'), NavigationIcon.unknown);
      expect(icon('Depart toward Main St'), NavigationIcon.straight);
    });

    test('the destination on one side is not a turn', () {
      expect(icon('Votre destination se trouve sur la droite'),
          NavigationIcon.unknown);
      expect(icon('Your destination is on the right'), NavigationIcon.unknown);
    });

    test('a lane on one side', () {
      expect(icon('Restez sur la voie de gauche pour prendre la sortie'),
          NavigationIcon.forkLeft);
    });

    test('driving on the left turns roundabouts and U-turns around', () {
      expect(icon('At the roundabout, take the 1st exit', left: true),
          NavigationIcon.roundaboutClockwise);
      expect(icon('Make a U-turn', left: true), NavigationIcon.uTurnClockwise);
    });

    test('anything else is the plain arrow', () {
      expect(icon('Rue de Rivoli'), NavigationIcon.unknown);
    });

    test('a roundabout keeps its direction', () {
      expect(icon('Au rond-point, continuez tout droit'),
          NavigationIcon.roundaboutStraight);
      expect(icon('Au rond-point, tournez à gauche'), NavigationIcon.roundaboutLeft);
      expect(icon('At the roundabout, turn right onto A4'),
          NavigationIcon.roundaboutRight);
      expect(icon('Au rond-point, faites demi-tour'), NavigationIcon.roundaboutUTurn);
      expect(icon('At the roundabout, make a U-turn', left: true),
          NavigationIcon.roundaboutUTurn + 1);
      expect(icon('Quittez le rond-point'), NavigationIcon.roundaboutExit);
      expect(icon('Au giratoire, prenez la 3e sortie'),
          NavigationIcon.roundaboutCounterclockwise);
    });

    test('exits and ramps lean the way they leave', () {
      expect(icon('Prenez la sortie à gauche vers Lyon'), NavigationIcon.slightLeft);
      expect(icon('Take the exit on the left toward A1'), NavigationIcon.slightLeft);
      expect(icon('Take exit 12 toward Paris'), NavigationIcon.slightRight);
      expect(icon('Take the ramp to I-95 N'), NavigationIcon.slightRight);
    });

    test('forks and merges', () {
      expect(icon("Restez à gauche à l'embranchement"), NavigationIcon.forkLeft);
      expect(icon('À la bifurcation, prenez à droite'), NavigationIcon.forkRight);
      expect(icon('Merge onto A6'), NavigationIcon.merge);
      expect(icon('Rejoignez la A6 sur la droite'), NavigationIcon.mergeRight);
    });

    test('setting off is straight ahead', () {
      expect(icon('Head toward Castlemore Ave'), NavigationIcon.straight);
      expect(icon('Head north on Main St'), NavigationIcon.straight);
      expect(icon('Dirigez-vous vers le nord sur Rue X'), NavigationIcon.straight);
      expect(icon('Continuez sur la D3'), NavigationIcon.straight);
    });

    test('a road name that contains a side is not a turn', () {
      expect(icon('Continue onto Bright Street'), NavigationIcon.straight);
      expect(icon('Wrightwood Avenue'), NavigationIcon.unknown);
      expect(icon('Turn left onto Wright Street'), NavigationIcon.left);
    });

    test('sharp and slight, in both languages', () {
      expect(icon('Turn sharp left'), NavigationIcon.sharpLeft);
      expect(icon('Bear right onto B1'), NavigationIcon.slightRight);
      expect(icon('Tournez légèrement à droite'), NavigationIcon.slightRight);
      expect(icon('Tournez fortement à gauche'), NavigationIcon.sharpLeft);
    });

    test('every arrow sent is one of the 35', () {
      for (final text in [
        'Au rond-point, tournez fortement à gauche',
        'At the roundabout, make a U-turn',
        'Quittez le rond-point',
        'Keep left',
        'Merge left',
      ]) {
        for (final left in [false, true]) {
          expect(icon(text, left: left), inInclusiveRange(1, 35), reason: text);
        }
      }
    });
  });

  group('Reading a notification', () {
    test('distance in one field, instruction in the other', () {
      final route = NavigationRoute.parse('200 m', 'Tournez à droite vers Rue de la Paix')!;
      expect(route.icon, NavigationIcon.right);
      expect(route.distance, '200 m');
      expect(route.road, 'Rue de la Paix');
      expect(route.arrived, isFalse);
      expect(route.isGuidance, isTrue);
    });

    test('the classic card: distance as title, road as text', () {
      final route = NavigationRoute.parse('300 m', 'Rue de la République')!;
      expect(route.icon, NavigationIcon.unknown);
      expect(route.distance, '300 m');
      expect(route.road, 'Rue de la République');
      expect(route.isGuidance, isTrue);
    });

    test('the whole manoeuvre as title, nothing else', () {
      final route = NavigationRoute.parse('Head toward Castlemore Ave', null)!;
      expect(route.icon, NavigationIcon.straight);
      expect(route.road, 'Castlemore Ave');
      expect(route.distance, isEmpty);
    });

    test('a distance in front of the manoeuvre', () {
      final route = NavigationRoute.parse(
          'Dans 300 m, tournez à gauche sur Avenue Foch', '')!;
      expect(route.icon, NavigationIcon.left);
      expect(route.distance, '300 m');
      expect(route.road, 'Avenue Foch');
    });

    test('distance and road in one field', () {
      final route = NavigationRoute.parse('0 yd - High St', null)!;
      expect(route.distance, '0 yd');
      expect(route.road, 'High St');
    });

    test('the trip summary gives the time and distance left', () {
      final route = NavigationRoute.parse(
          '70 m', 'Rue Victor Hugo', )!;
      expect(route.remainingTime, isEmpty);

      final summary = NavigationRoute.parse(
          'Turn right onto Main St', '10 min · 3.2 km · 12:36 AM ETA')!;
      expect(summary.icon, NavigationIcon.right);
      expect(summary.road, 'Main St');
      expect(summary.distance, isEmpty, reason: 'the 3.2 km is the trip, not the turn');
      expect(summary.remainingTime, '10 min');
      expect(summary.remainingDistance, '3.2 km');
    });

    test('an arrival time alone stands in for the time left', () {
      expect(
          NavigationRoute.parse('Tournez à droite', 'Arrivée prévue à 14:32')!
              .remainingTime,
          '14:32');
      expect(NavigationRoute.parse('Head north', 'Arrive 8:39 p.m.')!.remainingTime,
          '8:39 p.m.');
      final french = NavigationRoute.parse('1,2 km', '1 h 05 · 84 km · 14h32')!;
      expect(french.remainingTime, '1 h 05');
      expect(french.remainingDistance, '84 km');
      expect(french.distance, '1,2 km');
    });

    test('another ongoing notification is not guidance', () {
      expect(
          NavigationRoute.parse('Partage de position', 'Marie voit votre position')!
              .isGuidance,
          isFalse);
      expect(NavigationRoute.parse('Google Maps', 'Recherche du GPS…')!.isGuidance,
          isFalse);
    });

    test('equal readings are equal', () {
      expect(NavigationRoute.parse('200 m', 'Rue X'),
          NavigationRoute.parse('200 m', 'Rue X'));
      expect(NavigationRoute.parse('200 m', 'Rue X'),
          isNot(NavigationRoute.parse('150 m', 'Rue X')));
    });

    test('a connector inside a word does not start the road', () {
      expect(
          NavigationRoute.parse('Prenez la sortie Versailles-Chantiers', null)!
              .road,
          'Prenez la sortie Versailles-Chantiers');
      expect(NavigationRoute.parse('Serrez à gauche Surville', null)!.road,
          'Serrez à gauche Surville');
    });

    test('a curly apostrophe before the town', () {
      expect(
          NavigationRoute.parse(
                  'Prenez la sortie en direction d’Orléans', null)!
              .road,
          'Orléans');
    });

    test('a decimal distance with a comma', () {
      expect(NavigationRoute.parse('Dans 1,2 km', 'Restez à gauche')!.distance,
          '1,2 km');
    });

    test('arrival', () {
      expect(NavigationRoute.parse('Vous êtes arrivé', '12 Rue X')!.arrived, isTrue);
    });

    test('nothing to read is nothing', () {
      expect(NavigationRoute.parse(null, '  '), isNull);
    });
  });

  test('frames are bytes', () {
    expect(NavigationProtocol.start(seq: 0), isA<Uint8List>());
  });
}
