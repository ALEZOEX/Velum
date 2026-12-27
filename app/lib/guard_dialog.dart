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
        'При последней сверке таблица nftables отличалась от журнала. Приостановите настройку до выяснения причин.',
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
      GuardJournal.pinned => 'Сервер закреплён в журнале. Туннель пока не выбран.',
      GuardJournal.selected =>
        'Туннель совпадает с записью. Маршруты Velum проверены.',
      GuardJournal.stale => 'Прежний туннель или сеанс изменился либо исчез. Даже при совпадении правил разрешение относится к прежнему туннелю.',
      GuardJournal.unconfirmed => 'Не удалось подтвердить состояние. Проверьте службу, журнал и маршруты Velum.',
    };
    if ((state == GuardJournal.pinned || state == GuardJournal.stale) &&
        !_checking &&
        _filter == GuardFilter.match &&
        widget.client.running &&
        widget.client.mode == 'tun') {
      return '$message Попросите администратора в локальной консоли проверить текущий сеанс и маршруты через velum_guard.py status. Только после проверки он может разрешить текущий туннель через allow-tun.';
    }
    return message;
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.client,
    builder: (context, _) {
      final changed = _session != widget.client.diagnosticSession;
      final journal = _journal;
      return FutureBuilder<GuardJournal>(
        future: changed ? null : journal,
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
                    'Блокировка трафика не проверялась. Совпадение правил '
                    'с журналом не подтверждает защиту сети.',
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'После перезагрузки Linux фильтр Velum нужно включить '
                    'вручную. Запуск VPN сам по себе его не включает.',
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
                      onPressed: _checking
                          ? null
                          : () {
                              if (journal == _journal) _verify(state);
                            },
                      child: const Text('Сверить фильтр'),
                    ),
                    Semantics(
                      liveRegion: true,
                      child: Text(_filterDescription()),
                    ),
                  ],
                  if ((!canVerify && !loading) ||
                      _filter == GuardFilter.mismatch ||
                      _filter == GuardFilter.unavailable ||
                      _filter == GuardFilter.unconfirmed)
                    const Text(
                      'Попросите администратора проверить правила nftables в локальной консоли командой velum_guard.py status.',
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: loading
                    ? null
                    : () {
                        if (journal == _journal) {
                          setState(_load);
                        }
                      },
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
