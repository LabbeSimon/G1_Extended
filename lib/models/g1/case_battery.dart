import 'package:flutter/foundation.dart';

/// Where a case battery reading came from.
///
/// One source only. Analysed in the firmware 1.6.6, the case's level reaches
/// the glasses from the case itself, and the glasses pass it on in a single
/// way: the event `F5 0F <percentage>`, sent only while they sit in the
/// case (with `F5 0E` for whether the case is charging). Out of the case
/// nothing reports it, so the last reading stays the last known one.
///
/// A second source used to be read here: byte 3 of the polled `2C` reply.
/// That byte is a value copied from the other temple, never the case, so
/// it is no longer read.
enum CaseBatterySource {
  /// Spontaneous state change, `F5 0F <percentage>`.
  stateChange,
}

@immutable
class CaseBattery {
  final int percentage;
  final CaseBatterySource source;
  final DateTime at;

  const CaseBattery({
    required this.percentage,
    required this.source,
    required this.at,
  });

  @override
  String toString() => '$percentage% (${source.name})';
}

/// Reads the charging case's level out of the frame that carries it.
abstract final class CaseBatteryParser {
  /// Spontaneous state changes arrive under the 0xF5 command.
  static const int stateChangeCommand = 0xF5;

  /// The subcommand that carries the case level.
  static const int caseBatterySubcommand = 0x0F;

  /// Percentages are 0x00 to 0x64 in this protocol.
  static const int maxPercentage = 0x64;

  /// Reads `F5 0F <percentage>`.
  static CaseBattery? fromStateChange(List<int> data, {DateTime? at}) {
    if (data.length < 3) return null;
    if (data[0] != stateChangeCommand) return null;
    if (data[1] != caseBatterySubcommand) return null;

    final value = data[2];
    // A byte outside the documented range is not a percentage, and treating
    // it as one would put a plausible-looking wrong number on screen.
    if (value > maxPercentage) return null;

    return CaseBattery(
      percentage: value,
      source: CaseBatterySource.stateChange,
      at: at ?? DateTime.now(),
    );
  }
}
