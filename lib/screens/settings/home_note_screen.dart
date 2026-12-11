import 'package:flutter/material.dart';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/models/g1/note_slots.dart';
import 'package:g1_extended/models/home_note.dart';
import 'package:g1_extended/services/bluetooth_manager.dart';
import 'package:g1_extended/services/dashboard_controller.dart';
import 'package:g1_extended/services/home_assistant_service.dart';
import 'package:g1_extended/services/home_note_service.dart';

/// A few values of the house in one note of the glasses' dashboard.
///
/// Seen by raising the head, without asking: a server's state, a room's
/// temperature, an alarm. Each entity takes a short label and, if wanted,
/// another unit; an entity without a label follows the one before it, so
/// "asus ✓ 48 °C" is a connectivity sensor labelled "asus" and a
/// temperature with no label.
class HomeNoteScreen extends StatefulWidget {
  const HomeNoteScreen({super.key});

  @override
  State<HomeNoteScreen> createState() => _HomeNoteScreenState();
}

class _HomeNoteScreenState extends State<HomeNoteScreen> {
  final HomeNoteService _service = HomeNoteService.singleton;
  final HomeAssistantService _ha = HomeAssistantService.singleton;

  final _title = TextEditingController();

  bool _loading = true;
  bool _houseConnected = false;
  HomeNoteConfig _config = const HomeNoteConfig();
  Map<String, HaEntity?> _states = const {};
  DateTime? _readAt;
  int _width = HomeNoteFormat.widthFor(DashboardMode.dual);
  bool _minimal = false;

  List<HaEntity>? _available;
  bool _reading = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final config = await _service.config();
    final connected = await _ha.isConfigured();
    final states = await _service.lastStates();
    final readAt = await _service.lastReadAt();
    final (mode, _) = await DashboardController().storedLayout();
    if (!mounted) return;
    setState(() {
      _config = config;
      _title.text = config.title;
      _houseConnected = connected;
      _states = states;
      _readAt = readAt;
      _width = HomeNoteFormat.widthFor(mode);
      _minimal = mode == DashboardMode.minimal;
      _loading = false;
    });
  }

  Future<void> _update(HomeNoteConfig next, {bool read = false}) async {
    setState(() => _config = next);
    await _service.save(next);
    if (read) await _readNow();
    // Straight to the lens when this isolate holds the glasses; otherwise
    // the background service picks the change up within a minute.
    await BluetoothManager.singleton.writeNoteSlots();
  }

  Future<void> _readNow() async {
    if (!_houseConnected || _config.items.isEmpty) return;
    setState(() => _reading = true);
    final ok = await _service.refresh(config: _config);
    final states = await _service.lastStates();
    final readAt = await _service.lastReadAt();
    if (!mounted) return;
    setState(() {
      _reading = false;
      _states = states;
      _readAt = readAt;
    });
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Home Assistant did not answer. The last values are '
            'kept; see Debug > diagnostic report for the reason.'),
      ));
    }
  }

  Future<void> _add() async {
    if (_available == null) {
      setState(() => _reading = true);
      final entities = await _ha.states();
      if (!mounted) return;
      setState(() {
        _reading = false;
        _available = entities.isEmpty ? null : entities;
      });
      if (entities.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Nothing came back. Check the address and the token '
              'in Settings > Home Assistant.'),
        ));
        return;
      }
    }
    if (!mounted) return;

    final taken = {for (final item in _config.items) item.entityId};
    final picked = await showModalBottomSheet<HaEntity>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _EntityPicker(
        entities: [
          for (final e in _available!)
            if (!taken.contains(e.entityId)) e,
        ],
      ),
    );
    if (picked == null || !mounted) return;

    final item = await _edit(HomeNoteItem(
      entityId: picked.entityId,
      label: _shortName(picked.friendlyName),
    ), picked);
    if (item == null) return;

    _states = {..._states, picked.entityId: picked};
    await _update(
      _config.copyWith(items: [..._config.items, item]),
      read: true,
    );
  }

  /// A first guess at a label: the friendly name's first word, which is
  /// usually the device ("Chambre Température" → "Chambre").
  static String _shortName(String name) {
    final words = name.trim().split(RegExp(r'\s+'));
    return words.isEmpty ? name : words.first;
  }

  Future<HomeNoteItem?> _edit(HomeNoteItem item, HaEntity? entity) {
    final label = TextEditingController(text: item.label);
    final unit = TextEditingController(text: item.unit ?? '');
    var ownUnit = item.unit != null;

    return showDialog<HomeNoteItem>(
      context: context,
      builder: (dialog) => StatefulBuilder(
        builder: (dialog, setDialog) => AlertDialog(
          title: Text(entity?.friendlyName ?? item.entityId),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(item.entityId, style: Theme.of(dialog).textTheme.bodySmall),
              const SizedBox(height: 16),
              TextField(
                controller: label,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: 'Label on the lens',
                  helperText: 'Short. Empty: the value follows the previous '
                      'entity, in the same group.',
                  helperMaxLines: 3,
                  border: OutlineInputBorder(),
                ),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: ownUnit,
                title: const Text('Own unit'),
                subtitle: Text(ownUnit
                    ? 'Empty shows no unit.'
                    : 'Home Assistant\'s: ${entity?.unit ?? 'none'}'),
                onChanged: (value) => setDialog(() => ownUnit = value),
              ),
              if (ownUnit)
                TextField(
                  controller: unit,
                  decoration: const InputDecoration(
                    labelText: 'Unit',
                    hintText: '°C, °, %',
                    border: OutlineInputBorder(),
                  ),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(
                dialog,
                HomeNoteItem(
                  entityId: item.entityId,
                  label: label.text.trim(),
                  unit: ownUnit ? unit.text.trim() : null,
                ),
              ),
              child: const Text('OK'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _replace(int index, HomeNoteItem? item) async {
    final items = [..._config.items];
    if (item == null) {
      items.removeAt(index);
    } else {
      items[index] = item;
    }
    await _update(_config.copyWith(items: items));
  }

  Future<void> _moveUp(int index) async {
    if (index == 0) return;
    final items = [..._config.items];
    final item = items.removeAt(index);
    items.insert(index - 1, item);
    await _update(_config.copyWith(items: items));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final full = _config.items.length >= HomeNoteConfig.maxItems;

    return Scaffold(
      appBar: AppBar(title: const Text('Home Assistant on the dashboard')),
      floatingActionButton: _loading || !_houseConnected || full
          ? null
          : FloatingActionButton(
              onPressed: _reading ? null : _add,
              tooltip: 'Add an entity',
              child: const Icon(Icons.add),
            ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.only(bottom: 96),
              children: [
                if (!_houseConnected)
                  const Padding(
                    padding: EdgeInsets.all(16),
                    child: Text(
                      'Connect Home Assistant first, in Settings > Home '
                      'Assistant: switch it on, then fill in its address and '
                      'a long-lived access token.',
                    ),
                  ),
                SwitchListTile(
                  value: _config.enabled,
                  title: const Text('Show on the dashboard'),
                  subtitle: const Text(
                    'One note, read by raising your head. Read from Home '
                    'Assistant only while the glasses are connected, and '
                    'written to them only when it changed.',
                  ),
                  onChanged: !_houseConnected
                      ? null
                      : (value) => _update(
                            _config.copyWith(enabled: value),
                            read: value,
                          ),
                ),
                if (_minimal)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text(
                      'The dashboard is in its minimal layout, which shows no '
                      'notes: choose full or dual in Settings > Dashboard.',
                      style: theme.textTheme.bodySmall
                          ?.copyWith(color: theme.colorScheme.error),
                    ),
                  ),
                const Divider(),
                _Preview(
                  content: HomeNoteFormat.render(
                    _config.copyWith(enabled: true),
                    _states,
                    width: _width,
                    readAt: _readAt,
                    language: LensStrings.language,
                  ),
                  dropped: HomeNoteFormat.layout(
                    HomeNoteFormat.groups(_config.items, _states,
                        language: LensStrings.language),
                    width: _width,
                  ).dropped,
                  readAt: _readAt,
                  reading: _reading,
                  onRead: _houseConnected && _config.items.isNotEmpty
                      ? _readNow
                      : null,
                ),
                for (var i = 0; i < _config.items.length; i++)
                  _ItemTile(
                    item: _config.items[i],
                    entity: _states[_config.items[i].entityId],
                    first: i == 0,
                    onTap: () async {
                      final edited = await _edit(
                        _config.items[i],
                        _states[_config.items[i].entityId],
                      );
                      if (edited != null) await _replace(i, edited);
                    },
                    onUp: () => _moveUp(i),
                    onRemove: () => _replace(i, null),
                  ),
                if (_config.items.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text(
                      'No entity yet. Add up to ${HomeNoteConfig.maxItems}: '
                      'they share the note\'s four lines, joined by " · ".',
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                const Divider(height: 32),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: TextField(
                    controller: _title,
                    decoration: InputDecoration(
                      labelText: 'Note title',
                      hintText: LensText.homeNote.text,
                      border: const OutlineInputBorder(),
                    ),
                    onSubmitted: (value) =>
                        _update(_config.copyWith(title: value.trim())),
                    onTapOutside: (_) {
                      FocusScope.of(context).unfocus();
                      if (_title.text.trim() != _config.title) {
                        _update(_config.copyWith(title: _title.text.trim()));
                      }
                    },
                  ),
                ),
                ListTile(
                  title: const Text('Note slot'),
                  subtitle: const Text(
                    'A note you pinned yourself keeps its slot; this one '
                    'then takes the first free one.',
                  ),
                  trailing: DropdownButton<int>(
                    value: _config.slot,
                    items: [
                      const DropdownMenuItem(value: 0, child: Text('First free')),
                      for (var slot = 1; slot <= NoteSlots.count; slot++)
                        DropdownMenuItem(value: slot, child: Text('$slot')),
                    ],
                    onChanged: (value) =>
                        _update(_config.copyWith(slot: value ?? 0)),
                  ),
                ),
                ListTile(
                  title: const Text('Read every'),
                  subtitle: const Text(
                    'Only while the glasses are connected.',
                  ),
                  trailing: DropdownButton<int>(
                    value: HomeNoteConfig.intervals
                            .contains(_config.intervalMinutes)
                        ? _config.intervalMinutes
                        : 5,
                    items: [
                      for (final minutes in HomeNoteConfig.intervals)
                        DropdownMenuItem(
                          value: minutes,
                          child: Text(
                              minutes < 60 ? '$minutes min' : '1 h'),
                        ),
                    ],
                    onChanged: (value) => _update(
                        _config.copyWith(intervalMinutes: value ?? 5)),
                  ),
                ),
                SwitchListTile(
                  value: _config.live,
                  title: const Text('Live updates'),
                  subtitle: const Text(
                    'Keeps one connection open to Home Assistant (its '
                    'WebSocket API) and follows only these entities: an '
                    'on/off or an alarm reaches the lens at once, a number at '
                    'most every 30 seconds. The interval above is used while '
                    'that connection is down.',
                  ),
                  onChanged: !_houseConnected
                      ? null
                      : (value) => _update(_config.copyWith(live: value)),
                ),
              ],
            ),
    );
  }
}

class _Preview extends StatelessWidget {
  const _Preview({
    required this.content,
    required this.dropped,
    required this.readAt,
    required this.reading,
    required this.onRead,
  });

  final SlotContent? content;
  final int dropped;
  final DateTime? readAt;
  final bool reading;
  final VoidCallback? onRead;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    const lens = TextStyle(color: Color(0xFF7CFC8A), fontSize: 14, height: 1.4);
    String two(int n) => n.toString().padLeft(2, '0');

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.black,
              borderRadius: BorderRadius.circular(8),
            ),
            child: content == null
                ? const Text('Nothing to show yet.', style: lens)
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(content!.name,
                          style: lens.copyWith(fontWeight: FontWeight.bold)),
                      Text(content!.text, style: lens),
                    ],
                  ),
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              Expanded(
                child: Text(
                  [
                    readAt == null
                        ? 'Not read yet.'
                        : 'Read at ${two(readAt!.hour)}:${two(readAt!.minute)}.',
                    if (dropped > 0)
                      '$dropped group${dropped == 1 ? '' : 's'} left out: '
                          'shorten the labels or remove an entity.',
                  ].join(' '),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: dropped > 0 ? theme.colorScheme.error : null,
                  ),
                ),
              ),
              TextButton(
                onPressed: reading ? null : onRead,
                child: Text(reading ? 'Reading…' : 'Read now'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ItemTile extends StatelessWidget {
  const _ItemTile({
    required this.item,
    required this.entity,
    required this.first,
    required this.onTap,
    required this.onUp,
    required this.onRemove,
  });

  final HomeNoteItem item;
  final HaEntity? entity;
  final bool first;
  final VoidCallback onTap;
  final VoidCallback onUp;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final shown = HomeNoteFormat.value(entity, item,
        language: LensStrings.language);
    return ListTile(
      dense: true,
      title: Text(item.label.isEmpty
          ? (first ? shown : '↳ $shown')
          : '${item.label} $shown'),
      subtitle: Text(item.entityId),
      onTap: onTap,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!first)
            IconButton(
              icon: const Icon(Icons.arrow_upward),
              tooltip: 'Move up',
              onPressed: onUp,
            ),
          IconButton(
            icon: const Icon(Icons.close),
            tooltip: 'Remove',
            onPressed: onRemove,
          ),
        ],
      ),
    );
  }
}

/// Picks one entity, searchable: a real Home Assistant has hundreds.
class _EntityPicker extends StatefulWidget {
  const _EntityPicker({required this.entities});

  final List<HaEntity> entities;

  @override
  State<_EntityPicker> createState() => _EntityPickerState();
}

class _EntityPickerState extends State<_EntityPicker> {
  String _filter = '';

  @override
  Widget build(BuildContext context) {
    final needle = _filter.toLowerCase();
    final shown = needle.isEmpty
        ? widget.entities
        : widget.entities
            .where((e) =>
                e.friendlyName.toLowerCase().contains(needle) ||
                e.entityId.toLowerCase().contains(needle))
            .toList();

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.of(context).viewInsets.bottom,
        ),
        child: SizedBox(
          height: MediaQuery.of(context).size.height * 0.75,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: TextField(
                  autofocus: true,
                  decoration: const InputDecoration(
                    labelText: 'Search',
                    prefixIcon: Icon(Icons.search),
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (value) => setState(() => _filter = value),
                ),
              ),
              Expanded(
                child: ListView.builder(
                  itemCount: shown.length,
                  itemBuilder: (context, index) {
                    final entity = shown[index];
                    return ListTile(
                      title: Text(entity.friendlyName),
                      subtitle: Text('${entity.entityId} · ${entity.display}'),
                      onTap: () => Navigator.pop(context, entity),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
