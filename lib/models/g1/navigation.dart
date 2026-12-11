import 'dart:convert';
import 'dart:typed_data';
import 'package:g1_extended/models/g1/hash_commands.dart';
import 'package:g1_extended/utils/glasses_text.dart';

/// The glasses' own navigation screen, command 0x0A: a turn arrow from the
/// glasses' built-in set, the distance to it, the road, and the trip's
/// remaining time and distance.
///
/// The official app drives it from its own route; this app drives it from
/// the navigation app's notification. Frames as the official Even app 1.6.5
/// builds them; see docs/protocol/notes-notifications-dashboard-navigation.md,
/// section 7.
abstract final class NavigationProtocol {
  static const int command = 0x0A;
  static const int startSub = 0x00;
  static const int routeSub = 0x01;
  static const int heartbeatSub = 0x04;
  static const int exitSub = 0x05;
  static const int arriveSub = 0x06;

  /// The small map, 136 by 136: two one-bit planes, 4624 bytes.
  static const int smallMapSub = 0x02;

  /// The wide map, 488 by 136: two one-bit planes, 16592 bytes.
  static const int wideMapSub = 0x03;

  static const int smallMapBytes = 4624;
  static const int wideMapBytes = 16592;

  /// Map bytes per packet, as the official app cuts them.
  static const int mapChunk = 185;

  /// The two maps, blank, as the frames that carry them; [nextSeq] numbers
  /// each frame.
  ///
  /// Analysed in firmware 1.6.6: after the start the screen shows a waiting
  /// animation, and only leaves it for the arrow, the road and the
  /// distances once both maps have arrived whole. Blank maps are the least
  /// that does it: the small one sent at its full 4624 bytes is taken as it
  /// is (any other length would be read as compressed), the wide one has no
  /// other form. An unlit pixel draws nothing.
  static List<Uint8List> blankMaps(int Function() nextSeq) => [
        ...mapFrames(smallMapSub, Uint8List(smallMapBytes), nextSeq),
        ...mapFrames(wideMapSub, Uint8List(wideMapBytes), nextSeq),
      ];

  /// `0A len16 seq sub total16 index16 [00 for the wide map] chunk`, index
  /// from 1.
  static List<Uint8List> mapFrames(
      int sub, List<int> data, int Function() nextSeq) {
    final total = (data.length + mapChunk - 1) ~/ mapChunk;
    return [
      for (var i = 0; i < total; i++)
        _framed(nextSeq(), sub, [
          total & 0xFF,
          (total >> 8) & 0xFF,
          (i + 1) & 0xFF,
          ((i + 1) >> 8) & 0xFF,
          if (sub == wideMapSub) 0x00,
          ...data.sublist(i * mapChunk,
              (i + 1) * mapChunk > data.length ? data.length : (i + 1) * mapChunk),
        ]),
    ];
  }

  /// Whether the glasses answer map frame [frame] at all.
  ///
  /// Verified in emulation of the firmware 1.6.6 and of the one of
  /// 2024-11-14: each temple answers the first and the last frame of each
  /// map, and nothing in between (8 answers for 230 writes). Waiting for
  /// the others only ran out the clock on each of them.
  static bool mapFrameAnswered(List<int> frame) {
    if (frame.length < 9) return true;
    final total = frame[5] | frame[6] << 8;
    final index = frame[7] | frame[8] << 8;
    return index <= 1 || index >= total;
  }

  /// Whether a map frame was taken: its answer echoes the header and ends
  /// with 0.
  static bool mapTaken(List<int> reply, Uint8List sent) =>
      matches(reply, sent) && reply.last == 0;

  /// Opens the navigation screen: `0A 06 00 seq 00 01`.
  static Uint8List start({required int seq}) => _short(seq, startSub, 0x01);

  /// Keeps the screen alive; the official app sends one a second, to the
  /// right temple only.
  static Uint8List heartbeat({required int seq, required int beat}) =>
      _short(seq, heartbeatSub, beat);

  /// Closes the navigation screen: `0A 06 00 seq 05 01`.
  static Uint8List exit({required int seq}) => _short(seq, exitSub, 0x01);

  /// What the screen shows. [x] and [y] place the position on the overview
  /// map, which this app does not send, so they stay at zero.
  static Uint8List route({
    required int seq,
    required int icon,
    int x = 0,
    int y = 0,
    String remainingTime = '',
    String remainingDistance = '',
    String roadName = '',
    String nextDirectionDistance = '',
    String speed = '',
  }) =>
      _framed(seq, routeSub, [
        icon & 0xFF,
        x & 0xFF,
        (x >> 8) & 0xFF,
        y & 0xFF,
        (y >> 8) & 0xFF,
        // The short fields may be drawn in the glasses' label font, which
        // stops the firmware on a character it lacks: see GlassesText.label.
        ...field(GlassesText.label(remainingTime), 23),
        ...field(GlassesText.label(remainingDistance), 23),
        ...field(GlassesText.prepare(roadName), 63),
        ...field(GlassesText.label(nextDirectionDistance), 23),
        ...field(GlassesText.label(speed), 23),
      ]);

  /// The arrival message: flag 2 when the trip is complete, 1 when the
  /// destination has been reached.
  static Uint8List arrive({
    required int seq,
    required String text,
    bool complete = false,
  }) =>
      // Analysed in the firmware 1.6.6: 64 bytes or more are refused.
      _framed(seq, arriveSub, [complete ? 2 : 1, ...field(text, 63)]);

  /// The answer to [sent]: same command, sequence and sub-command. Picks
  /// the reply out of the stream; whether it says yes is [succeeded].
  static bool matches(List<int> reply, Uint8List sent) =>
      reply.length >= 6 &&
      reply[0] == command &&
      reply[3] == sent[3] &&
      reply[4] == sent[4];

  /// Whether the glasses took [sent], judged as the official app judges
  /// it: status byte 5 is 0 for open, route and arrival, but 1 for exit.
  /// Like the teleprompter, these frames do not answer with 0xC9.
  static bool succeeded(List<int> reply, Uint8List sent) =>
      matches(reply, sent) && reply[5] == (sent[4] == exitSub ? 1 : 0);

  /// A heartbeat answer. The official app does not check its sequence,
  /// only the command and the sub-command.
  static bool isHeartbeatReply(List<int> reply) =>
      reply.length >= 6 && reply[0] == command && reply[4] == heartbeatSub;

  /// What a heartbeat answer says: byte 5 is non-zero while the glasses
  /// still show the navigation screen. A zero is how they report that it
  /// is gone — the official app then ends navigation, "by device".
  static bool heartbeatSaysAlive(List<int> reply) => reply[5] != 0;

  /// UTF-8 cut to [max] bytes with an ellipsis, as the official app does,
  /// never mid-character, then the zero that ends the field.
  static List<int> field(String raw, int max) {
    final text = HashCommands.neutralize(raw).trim();
    var bytes = utf8.encode(text);
    if (bytes.length > max) {
      var runes = text.runes.toList();
      do {
        runes = runes.sublist(0, runes.length - 1);
        bytes = utf8.encode('${String.fromCharCodes(runes).trimRight()}…');
      } while (bytes.length > max && runes.isNotEmpty);
    }
    return [...bytes, 0x00];
  }

  static Uint8List _short(int seq, int sub, int value) => Uint8List.fromList(
      [command, 0x06, 0x00, seq % 255, sub, value & 0xFF]);

  static Uint8List _framed(int seq, int sub, List<int> body) {
    final length = 5 + body.length;
    return Uint8List.fromList([
      command,
      length & 0xFF,
      (length >> 8) & 0xFF,
      seq % 255,
      sub,
      ...body,
    ]);
  }
}

/// The glasses' built-in turn arrows, by the index the official app sends
/// (docs/protocol/notes-notifications-dashboard-navigation.md, section 7.8).
///
/// The official app maps each Mapbox turn icon to one of these; this app
/// reads the navigation app's wording instead, in French or English.
/// Roundabout arrows come in pairs: the even index turns counterclockwise,
/// as in right-hand traffic, the odd one clockwise.
abstract final class NavigationIcon {
  static const int unknown = 1;
  static const int straight = 2;
  static const int right = 3;
  static const int left = 4;
  static const int slightRight = 5;
  static const int slightLeft = 6;
  static const int sharpRight = 7;
  static const int sharpLeft = 8;
  static const int uTurnCounterclockwise = 9;
  static const int uTurnClockwise = 10;
  static const int merge = 11;
  static const int roundaboutSharpRight = 12;
  static const int roundaboutRight = 14;
  static const int roundaboutSlightRight = 16;
  static const int roundaboutStraight = 18;
  static const int roundaboutSlightLeft = 20;
  static const int roundaboutLeft = 22;
  static const int roundaboutSharpLeft = 24;
  static const int roundaboutUTurn = 26;
  static const int roundaboutCounterclockwise = 28;
  static const int roundaboutClockwise = 29;
  static const int roundaboutExit = 30;
  static const int mergeRight = 32;
  static const int mergeLeft = 33;
  static const int forkRight = 34;
  static const int forkLeft = 35;

  /// The arrow for an instruction. [leftHandTraffic] turns roundabouts and
  /// U-turns the other way round.
  ///
  /// The kind of junction is read first, then the direction: "at the
  /// roundabout, make a U-turn" is a roundabout arrow, not a U-turn, and a
  /// motorway exit on the left must not point right.
  ///
  /// Only the manoeuvre is read, not the road it leads to: "Avenue du
  /// Rond-Point" or "Rampart St" say nothing about the turn. And the
  /// destination being "on the right" is not a turn to take.
  static int forInstruction(String instruction, {bool leftHandTraffic = false}) {
    final road = NavigationRoute._towards.firstMatch(instruction);
    final manoeuvre =
        road == null ? instruction : instruction.substring(0, road.start);
    final text = ' ${plain(manoeuvre)} ';
    bool says(List<String> words) => words.any(text.contains);
    if (says(['destination'])) return unknown;
    final turn = _turn(text);
    final side = _side(text);

    if (says(['rond-point', 'rond point', 'giratoire', 'roundabout',
        'traffic circle', 'rotary'])) {
      final leaving = says(['quittez le', 'sortez du', 'exit the roundabout',
          'exit the traffic circle', 'leave the roundabout']);
      final ccw = leaving
          ? roundaboutExit
          : switch (turn) {
              _Turn.straight => roundaboutStraight,
              _Turn.slightRight => roundaboutSlightRight,
              _Turn.right => roundaboutRight,
              _Turn.sharpRight => roundaboutSharpRight,
              _Turn.slightLeft => roundaboutSlightLeft,
              _Turn.left => roundaboutLeft,
              _Turn.sharpLeft => roundaboutSharpLeft,
              _Turn.uTurn => roundaboutUTurn,
              _Turn.none => roundaboutCounterclockwise,
            };
      return leftHandTraffic ? ccw + 1 : ccw;
    }
    if (turn == _Turn.uTurn) {
      return leftHandTraffic ? uTurnClockwise : uTurnCounterclockwise;
    }
    if (side != null &&
        says(['embranchement', 'bifurcation', 'fourche', ' fork',
          'restez a', 'serrez a', 'gardez la', 'tenez la', 'la voie de',
          'keep '])) {
      return side == _Side.right ? forkRight : forkLeft;
    }
    if (says(['inserez', 'rejoignez', 'merge'])) {
      return switch (side) {
        _Side.right => mergeRight,
        _Side.left => mergeLeft,
        null => merge,
      };
    }
    if (says(['sortie', 'bretelle', ' exit', ' ramp'])) {
      return side == _Side.left ? slightLeft : slightRight;
    }
    return switch (turn) {
      _Turn.straight => straight,
      _Turn.slightRight => slightRight,
      _Turn.right => right,
      _Turn.sharpRight => sharpRight,
      _Turn.slightLeft => slightLeft,
      _Turn.left => left,
      _Turn.sharpLeft => sharpLeft,
      _Turn.uTurn => uTurnCounterclockwise,
      _Turn.none => unknown,
    };
  }

  // Whole words only: "Bright Street" says nothing about turning right.
  static final RegExp _right =
      RegExp(r'(?:\ba |\bsur (?:la|votre) |\bde )droite\b|\bright\b');
  static final RegExp _left =
      RegExp(r'(?:\ba |\bsur (?:la|votre) |\bde )gauche\b|\bleft\b');

  /// Which way the text points, by whichever side it names first.
  static _Side? _side(String text) {
    final r = _right.firstMatch(text)?.start;
    final l = _left.firstMatch(text)?.start;
    if (r == null) return l == null ? null : _Side.left;
    if (l == null) return _Side.right;
    return r < l ? _Side.right : _Side.left;
  }

  static _Turn _turn(String text) {
    bool says(List<String> words) => words.any(text.contains);
    final side = _side(text);
    if (says(['demi-tour', 'demi tour', 'u-turn', 'u turn'])) return _Turn.uTurn;
    if (side != null && says(['fortement', 'sharp'])) {
      return side == _Side.right ? _Turn.sharpRight : _Turn.sharpLeft;
    }
    if (side != null && says(['legerement', 'slight', 'bear '])) {
      return side == _Side.right ? _Turn.slightRight : _Turn.slightLeft;
    }
    if (side != null) return side == _Side.right ? _Turn.right : _Turn.left;
    if (says(['tout droit', 'continuez', 'continue', 'straight',
        'dirigez-vous', 'prenez la direction', ' head ', ' depart '])) {
      return _Turn.straight;
    }
    return _Turn.none;
  }

  /// Lower case, French accents and curly apostrophes removed, so wording
  /// matches either way.
  static String plain(String text) {
    const from = 'àâäáéèêëíìîïóòôöúùûüçœ’';
    const to = "aaaaeeeeiiiioooouuuuco'";
    final buffer = StringBuffer();
    for (final char in text.toLowerCase().split('')) {
      final i = from.indexOf(char);
      buffer.write(i < 0 ? char : to[i]);
    }
    return buffer.toString();
  }
}

enum _Side { right, left }

enum _Turn {
  straight,
  slightRight,
  right,
  sharpRight,
  slightLeft,
  left,
  sharpLeft,
  uTurn,
  none,
}

/// One turn instruction, read from a navigation app's notification.
class NavigationRoute {
  const NavigationRoute({
    required this.icon,
    this.distance = '',
    this.road = '',
    this.remainingTime = '',
    this.remainingDistance = '',
    this.arrived = false,
  });

  final int icon;

  /// Distance to the turn, as the app wrote it: "200 m", "1,2 km".
  final String distance;

  /// The road, or failing that the instruction itself.
  final String road;

  /// Time left, or failing that the arrival time: "18 min", "14:32".
  final String remainingTime;

  /// Distance left to the destination: "5,2 km".
  final String remainingDistance;

  /// The navigation app says the trip is over.
  final bool arrived;

  /// Whether this reads as guidance at all. A navigation app keeps other
  /// ongoing notifications — location sharing, a GPS search — which carry
  /// neither a distance nor a manoeuvre and must not open the screen.
  bool get isGuidance =>
      distance.isNotEmpty || icon != NavigationIcon.unknown || arrived;

  static final RegExp _distance = RegExp(
    r'(\d+(?:[.,]\d+)?)\s?(km|m|mi|ft|yd)\b',
    caseSensitive: false,
  );

  /// A distance and whatever joins it to the rest: "Dans 300 m, ",
  /// "In 0.2 mi ", "0 yd - ".
  static final RegExp _distancePrefix = RegExp(
    r'^(?:dans|in)?\s*\d+(?:[.,]\d+)?\s?(?:km|m|mi|ft|yd)\b\s*[-–·,:]?\s*',
    caseSensitive: false,
  );

  /// Where a manoeuvre ends and the road it leads to begins.
  /// Whole words only: "Versailles" or "Ontario St" do not start a road.
  static final RegExp _towards = RegExp(
    r"\s(?:onto|towards?|to stay on|on(?! the (?:left|right))|"
    r"sur(?! (?:la|votre) (?:droite|gauche|voie))|vers|dans|"
    r"en direction d(?:e|u|es)|pour (?:prendre|rester sur|rejoindre))\b\s*|"
    r"\sen direction d['’]\s*",
    caseSensitive: false,
  );

  static final RegExp _clock =
      RegExp(r'\b\d{1,2}[:h]\d{2}(?:\s?[ap]\.?\s?m\b\.?)?', caseSensitive: false);
  static final RegExp _duration = RegExp(
    r'\b\d+\s?h(?:\s?\d+(?:\s?min)?)?\b|\b\d+\s?min\b',
    caseSensitive: false,
  );

  /// Reads the notification's two fields, whichever holds what.
  ///
  /// Google Maps has used several layouts: the distance as title and the
  /// road as text, with the trip summary ("10 min · 3,2 km · 12:36 ETA")
  /// beside them; or the whole manoeuvre as title ("Turn right onto
  /// Main St"). Every field is classified rather than assumed.
  static NavigationRoute? parse(
    String? title,
    String? content, {
    bool leftHandTraffic = false,
  }) {
    final fields = [title, content]
        .map((f) => f?.trim() ?? '')
        .where((f) => f.isNotEmpty)
        .toList();
    if (fields.isEmpty) return null;

    var remainingTime = '';
    var remainingDistance = '';
    final guidance = <String>[];
    for (final field in fields) {
      final summary = _summary(field);
      if (summary == null) {
        guidance.add(field);
      } else {
        remainingTime = summary.$1;
        remainingDistance = summary.$2;
      }
    }

    final all = guidance.join(' ');
    final plain = NavigationIcon.plain(all);
    final arrived = [
      'vous etes arrive',
      'destination atteinte',
      'arrivee a destination',
      'you have arrived',
      "you've arrived",
      'arrived at',
    ].any(plain.contains);

    final distance = _distance.firstMatch(all);

    // The field that names a manoeuvre, with the distance in front of it
    // taken away: "Dans 300 m, tournez à droite sur Rue X".
    var icon = NavigationIcon.unknown;
    String? manoeuvre;
    for (final field in guidance) {
      final found =
          NavigationIcon.forInstruction(field, leftHandTraffic: leftHandTraffic);
      if (found != NavigationIcon.unknown) {
        icon = found;
        manoeuvre = field.replaceFirst(_distancePrefix, '');
        break;
      }
    }

    // The road: what the manoeuvre leads to, else the field that is more
    // than a distance, else the manoeuvre itself.
    var road = '';
    if (manoeuvre != null) {
      final at = _towards.firstMatch(manoeuvre);
      if (at != null) road = manoeuvre.substring(at.end).trim();
    }
    if (road.isEmpty) {
      road = guidance
          .map((f) => f.replaceFirst(_distancePrefix, '').trim())
          .firstWhere(
            (f) => f.isNotEmpty && f != manoeuvre,
            orElse: () => manoeuvre ?? '',
          );
    }

    return NavigationRoute(
      icon: icon,
      distance:
          distance == null ? '' : '${distance.group(1)} ${distance.group(2)}',
      road: road,
      remainingTime: remainingTime,
      remainingDistance: remainingDistance,
      arrived: arrived,
    );
  }

  /// The time and distance left, when [field] is a trip summary: parts
  /// joined by middle dots, or an arrival time ("Arrivée prévue à 14:32",
  /// "Arrive 8:39 p.m.", "12:36 ETA").
  static (String, String)? _summary(String field) {
    final plain = NavigationIcon.plain(field);
    final clock = _clock.firstMatch(field);
    final parts = field.split(RegExp(r'\s*[·•]\s*'));
    final saysArrival = RegExp(r'\beta\b|\barriv').hasMatch(plain);
    final isSummary = (clock != null && saysArrival) ||
        (parts.length >= 2 &&
            parts.every((p) =>
                _duration.hasMatch(p) ||
                _distance.hasMatch(p) ||
                _clock.hasMatch(p)));
    if (!isSummary) return null;

    // A clock time is not a duration, even though "14h32" reads as one.
    final withoutClock = field.replaceAll(_clock, ' ');
    final duration = _duration.firstMatch(withoutClock)?.group(0) ?? '';
    final distance = _distance.firstMatch(withoutClock);
    return (
      duration.isNotEmpty ? duration : clock?.group(0) ?? '',
      distance == null ? '' : '${distance.group(1)} ${distance.group(2)}',
    );
  }

  @override
  bool operator ==(Object other) =>
      other is NavigationRoute &&
      other.icon == icon &&
      other.distance == distance &&
      other.road == road &&
      other.remainingTime == remainingTime &&
      other.remainingDistance == remainingDistance &&
      other.arrived == arrived;

  @override
  int get hashCode => Object.hash(
      icon, distance, road, remainingTime, remainingDistance, arrived);

  @override
  String toString() => 'NavigationRoute($icon, $distance, $road, '
      '$remainingTime, $remainingDistance${arrived ? ', arrived' : ''})';
}
