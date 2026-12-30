import 'package:flutter/material.dart';

import 'client.dart';
import 'guard_dialog.dart';

/// The connection screen rebuilds on status polls. Read the small journal
/// only on entry, session changes and return from the management dialog.
class ConnectionGuard extends StatefulWidget {
  const ConnectionGuard({super.key, required this.client});

  final VelumClient client;

  @override
  State<ConnectionGuard> createState() => _ConnectionGuardState();
}

class _ConnectionGuardState extends State<ConnectionGuard> {
  // Retain only the fact that a lock was observed across tab switches.
  // Never reuse a previous session's TUN selection or generation.
  static final _seen = Expando<bool>();
  (int, int)? _session;
  GuardReading _reading = unknownGuard;
  int _revision = 0;
  bool _dialog = false;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(ConnectionGuard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.client != oldWidget.client || _session != _currentSession) {
      _load();
    }
  }

  (int, int)? get _currentSession =>
      widget.client.supportsKillSwitch ? widget.client.diagnosticSession : null;

  void _load() {
    final revision = ++_revision;
    _session = _currentSession;
    _reading = unknownGuard;
    _loading = !_dialog && _session != null;
    if (!_loading) return;
    final client = widget.client;
    client.readGuard().then((reading) {
      if (!mounted || revision != _revision || _session != _currentSession) {
        return;
      }
      if (reading.state != GuardJournal.unconfirmed) {
        _seen[client] = reading.state != GuardJournal.absent;
      }
      setState(() {
        _reading = reading;
        _loading = false;
      });
    });
  }

  Future<void> _open() async {
    if (_dialog) return;
    final client = widget.client;
    setState(() {
      _dialog = true;
      _load();
    });
    try {
      await showDialog<void>(
        context: context,
        builder: (_) => GuardDialog(client: client),
      );
    } finally {
      if (mounted) {
        setState(() {
          _dialog = false;
          _load();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final client = widget.client;
    if (_seen[client] != true || _dialog || _loading) {
      return const SizedBox.shrink();
    }
    final selected =
        _reading.state == GuardJournal.selected &&
        client.running &&
        client.mode == 'tun';
    final message = switch (_reading.state) {
      GuardJournal.unconfirmed => 'Kill Switch ранее был включён по журналу. Сейчас состояние неизвестно.',
      _ when client.state == 'error' || _reading.state == GuardJournal.stale => 'Kill Switch по журналу · туннель не подтверждён. Сеть может быть заблокирована.',
      _ when selected => 'Kill Switch по журналу · выбран туннель VPN',
      _ when client.running || _reading.state == GuardJournal.selected => 'Kill Switch по журналу · проверьте туннель. Сеть может быть заблокирована.',
      _ when !_reading.managed =>
        'Kill Switch по журналу · ручная блокировка сети без VPN',
      _ => 'Kill Switch по журналу · блокировка сети без VPN',
    };
    return TextButton.icon(
      onPressed: _open,
      icon: const Icon(Icons.lock_outline, size: 16),
      label: Text(message, textAlign: TextAlign.center),
    );
  }
}
