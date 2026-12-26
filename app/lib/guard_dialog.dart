import 'package:flutter/material.dart';

import 'client.dart';

class GuardDialog extends StatefulWidget {
  const GuardDialog({super.key, required this.client});

  final VelumClient client;

  @override
  State<GuardDialog> createState() => _GuardDialogState();
}

class _GuardDialogState extends State<GuardDialog> {
  late (int, int) _session;
  late Future<GuardJournal> _journal;
  GuardFilter? _filter;
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _load() {
    _checking = false;
    _filter = null;
    _session = widget.client.diagnosticSession;
    _journal = widget.client.guardJournal();
  }

  @override
  void didUpdateWidget(GuardDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.client != widget.client) _load();
  }

  Future<void> _verify(GuardJournal state) async {
    if (_checking || _session != widget.client.diagnosticSession) return;
    final route = ModalRoute.of(context);
    final journal = _journal;
    setState(() {
      _checking = true;
      _filter = null;
    });
    final result = await widget.client.verifyGuard(state);
    if (!mounted ||
        route?.isActive == false ||
        journal != _journal ||
        _session != widget.client.diagnosticSession) {
      return;
    }
    setState(() {
      _checking = false;
      _filter = result;
    });
  }

  String _filterDescription() {
    if (_checking) return 'Сверяем таблицу nftables…';
    return switch (_filter) {
      GuardFilter.match =>
        'При последней сверке таблица nftables совпала с журналом.',
      GuardFilter.mismatch =>
        'При последней сверке таблица nftables отличалась от журнала.',
      GuardFilter.unavailable =>
        'Сверка таблицы nftables недоступна. Попробуйте позже.',
      GuardFilter.unconfirmed =>
        'Не удалось подтвердить совпадение таблицы nftables с журналом.',
      _ => 'Velum сравнит таблицу nftables с журналом без проверки трафика.',
    };
  }

  String _description(GuardJournal state) {
    final message = switch (state) {
      GuardJournal.absent => 'Для текущей сети в журнале нет записи.',
      GuardJournal.pinned => 'Журнал проверен. Туннель пока не выбран.',
      GuardJournal.selected =>
        'Туннель совпадает с записью. Блокировка трафика не проверялась.',
      GuardJournal.stale => 'Прежний туннель исчез или сменился.',
      GuardJournal.unconfirmed => 'Не удалось подтвердить состояние. Проверьте службу, журнал и маршруты Velum.',
    };
    if ((state == GuardJournal.pinned || state == GuardJournal.stale) &&
        !_checking &&
        (_filter == null || _filter == GuardFilter.match) &&
        widget.client.running &&
        widget.client.mode == 'tun') {
      return '$message Чтобы разрешить трафик через текущий туннель, администратору нужно проверить сеанс и выполнить allow-tun.';
    }
    return message;
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.client,
    builder: (context, _) {
      final changed = _session != widget.client.diagnosticSession;
      return FutureBuilder<GuardJournal>(
        future: changed ? null : _journal,
        builder: (context, snapshot) {
          final loading = snapshot.connectionState == ConnectionState.waiting;
          final state = snapshot.data ?? GuardJournal.unconfirmed;
          final canVerify =
              !changed &&
              !loading &&
              state != GuardJournal.absent &&
              state != GuardJournal.unconfirmed &&
              _filter != GuardFilter.journalChanged;
          return AlertDialog(
            scrollable: true,
            title: const Text('Сетевой фильтр Linux'),
            content: SizedBox(
              width: 410,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Фильтром управляет администратор. Здесь показана последняя проверка журнала и выбранного туннеля.',
                  ),
                  const SizedBox(height: 16),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      changed
                          ? 'Подключение изменилось. Обновите данные.'
                          : loading
                          ? 'Читаем журнал…'
                          : _filter == GuardFilter.journalChanged
                          ? 'Состояние журнала изменилось. Обновите данные.'
                          : _description(state),
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
                  const SizedBox(height: 16),
                  if (canVerify) ...[
                    TextButton(
                      onPressed: _checking ? null : () => _verify(state),
                      child: const Text('Сверить фильтр'),
                    ),
                    Semantics(
                      liveRegion: true,
                      child: Text(_filterDescription()),
                    ),
                  ],
                  if (!canVerify ||
                      _filter == GuardFilter.mismatch ||
                      _filter == GuardFilter.unavailable ||
                      _filter == GuardFilter.unconfirmed)
                    const Text(
                      'Чтобы проверить правила nftables, попросите администратора выполнить команду status утилиты velum_guard.py.',
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: loading ? null : () => setState(_load),
                child: const Text('Обновить'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Закрыть'),
              ),
            ],
          );
        },
      );
    },
  );
}
