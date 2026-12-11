/// What goes into one of the glasses' four note slots.
class SlotContent {
  const SlotContent({
    required this.name,
    required this.text,
    this.fromUser = false,
  });

  final String name;
  final String text;

  /// True for something the wearer typed, which outranks anything generated.
  final bool fromUser;

  bool get isEmpty => name.isEmpty && text.isEmpty;

  @override
  bool operator ==(Object other) =>
      other is SlotContent &&
      other.name == name &&
      other.text == text &&
      other.fromUser == fromUser;

  @override
  int get hashCode => Object.hash(name, text, fromUser);
}

/// Decides which of the four hardware note slots holds what.
///
/// The glasses keep exactly four notes, and two parts of this app each used
/// to write all four as though they owned them. The dashboard rewrote slots
/// one upward every sixty seconds and deleted whatever was left over; the
/// quick notes replayed the wearer's own text on every reconnection. Both
/// were correct in isolation and together they destroyed each other's work
/// on a one minute cycle, which is why a note written by hand would vanish
/// after a while, or on coming back to the app, apparently at random.
///
/// The rule is that something typed by a person is never overwritten by
/// something generated. Everything else fills in around it.
class NoteSlots {
  const NoteSlots._();

  /// The firmware exposes slots 1 to 4.
  static const int count = 4;

  /// Works out the final contents of every slot.
  ///
  /// [userNotes] is keyed by the slot the wearer chose; empty entries are
  /// ignored and release their slot. [generated] fills what remains, in
  /// order, and is truncated rather than allowed to displace anything.
  ///
  /// [hint] is the line telling a newcomer how to dictate a note. It is
  /// shown only when the wearer has no notes of their own — once there is
  /// one, the instruction has been followed and it is just a slot spent
  /// telling someone something they know.
  ///
  /// [placed] is generated content that asked for a slot of its own (the
  /// Home Assistant note, when the wearer picked its slot). It goes there
  /// unless the wearer's own note holds it, in which case it takes the
  /// first free slot ahead of the rest of [generated].
  ///
  /// Returns every slot from 1 to [count]. A null value means the slot
  /// should be cleared.
  static Map<int, SlotContent?> plan({
    Map<int, SlotContent> userNotes = const {},
    Map<int, SlotContent> placed = const {},
    List<SlotContent> generated = const [],
    SlotContent? hint,
  }) {
    final result = <int, SlotContent?>{
      for (var slot = 1; slot <= count; slot++) slot: null,
    };

    for (final entry in userNotes.entries) {
      final slot = entry.key;
      if (slot < 1 || slot > count) continue;
      if (entry.value.isEmpty) continue;
      result[slot] = SlotContent(
        name: entry.value.name,
        text: entry.value.text,
        fromUser: true,
      );
    }

    final displaced = <SlotContent>[];
    for (final entry in placed.entries) {
      final slot = entry.key;
      if (entry.value.isEmpty) continue;
      if (slot >= 1 && slot <= count && result[slot] == null) {
        result[slot] = entry.value;
      } else {
        displaced.add(entry.value);
      }
    }

    final free = [
      for (var slot = 1; slot <= count; slot++)
        if (result[slot] == null) slot,
    ];

    var next = 0;
    for (final item in [...displaced, ...generated]) {
      if (next >= free.length) break;
      if (item.isEmpty) continue;
      result[free[next++]] = item;
    }

    final hasOwnNotes = result.values.any((c) => c?.fromUser ?? false);
    if (hint != null && !hint.isEmpty && !hasOwnNotes && next < free.length) {
      result[free[next]] = hint;
    }

    return result;
  }
}

/// Remembers what each note slot was last given, so that only what changed
/// is written again.
///
/// Every sync used to rewrite all four slots, eight writes over the radio
/// each minute for notes that had not changed. The glasses keep their notes
/// in flash, so a note already there needs nothing more; what does need a
/// rewrite is a new link (the pair may have been reset or used by another
/// phone), which [forget] covers, and, to stay on the safe side of anything
/// the app cannot see, any slot not written for [maxAge].
class NoteSlotCache {
  NoteSlotCache({this.maxAge = const Duration(minutes: 30)});

  final Duration maxAge;

  final Map<int, ({SlotContent? content, DateTime at})> _written = {};

  /// The slots of [plan] whose content differs from what was last written,
  /// or that were never written, or not for [maxAge].
  List<int> changed(Map<int, SlotContent?> plan, {DateTime? now}) {
    final at = now ?? DateTime.now();
    return [
      for (final entry in plan.entries)
        if (!_isCurrent(entry.key, entry.value, at)) entry.key,
    ];
  }

  bool _isCurrent(int slot, SlotContent? content, DateTime now) {
    final last = _written[slot];
    if (last == null) return false;
    if (now.difference(last.at) >= maxAge) return false;
    return last.content == content;
  }

  /// [content] reached both temples in [slot]; null for a slot cleared.
  void wrote(int slot, SlotContent? content, {DateTime? now}) =>
      _written[slot] = (content: content, at: now ?? DateTime.now());

  /// A write that may not have landed: the slot is written again next time.
  void failed(int slot) => _written.remove(slot);

  /// Everything is written again next time: a new link, or lenses known to
  /// disagree.
  void forget() => _written.clear();
}
