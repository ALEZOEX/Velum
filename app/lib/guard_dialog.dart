import 'package:flutter/material.dart';

import 'client.dart';
import 'linux_service.dart';

class GuardDialog extends StatefulWidget {
  const GuardDialog({super.key, required this.client});

  final VelumClient client;

  @override
  State<GuardDialog> createState() => _GuardDialogState();
}

class _GuardDialogState extends State<GuardDialog> {
  late (int, int) _session;
  late Future<GuardReading> _journal;
  GuardFilter? _filter;
  bool _checking = false;
  bool _working = false;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _load() {
    _checking = false;
    _filter = null;
    _session = widget.client.diagnosticSession;
    _journal = widget.client.readGuard();
    _notice = null;
  }

  @override
  void didUpdateWidget(GuardDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.client != widget.client) _load();
  }

  Future<void> _verify(GuardReading reading) async {
    if (_checking || _session != widget.client.diagnosticSession) return;
    final route = ModalRoute.of(context);
    final journal = _journal;
    setState(() {
      _checking = true;
      _notice = null;
      _filter = null;
    });
    final result = await widget.client.verifyGuardReading(reading);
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

  static const _helper =
      '/usr/bin/python3 -IS ${LinuxServiceController.guardScript}';
  static const _rescue =
      'Если служба недоступна, отключите VPN. В локальной консоли от root '
      'проверьте состояние командой\n$_helper status\n'
      'При незавершённой операции выполните\n$_helper recover\n'
      'После восстановления повторите проверку командой\n$_helper status\n'
      'Если правила не совпадают с журналом, остановитесь. '
      'Не очищайте firewall.\n'
      'Чтобы разрешить прямой выход в сеть, выполните\n$_helper disable --confirm-unlock';

  Future<bool> _confirm(GuardAction action, LinuxGuardPlan? plan) async {
    final (title, text, accept) = switch (action) {
      GuardAction.enable => (
        'Заблокировать сеть на компьютере?',
        'Вне VPN процессы root сохранят доступ к серверу ${plan!.endpoint} '
            '(${plan.protocol.toUpperCase()}, порт ${plan.port}) через ${plan.interface}.\n\n'
            'Даже при работающем VPN фильтр заблокирует прямой трафик '
            'приложений из списка исключений, внешний DNS и DHCP. '
            'Удалённый доступ, включая SSH, может сразу оборваться. '
            'Включайте только с локальной консоли.\n\n'
            'После включения подключите выбранный профиль TUN. '
            'При отключении, сбое и выходе из Velum сеть останется заблокированной '
            'до ручного отключения Kill Switch или перезагрузки Linux.\n\n$_rescue',
        'Заблокировать сеть',
      ),
      GuardAction.disable => (
        'Отключить Kill Switch?',
        'Приложения смогут выходить в сеть напрямую, в том числе отправлять DNS-запросы без VPN.',
        'Разрешить прямой доступ',
      ),
      GuardAction.recover => (
        'Восстановить журнал?',
        'Velum сверит незавершённую операцию с правилами nftables. '
            'Сами правила не изменятся. Проверьте результат перед подключением.',
        'Сверить и восстановить',
      ),
    };
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            scrollable: true,
            title: Text(title),
            content: SizedBox(width: 460, child: SelectableText(text)),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Отмена'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(accept),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _change(GuardAction action, GuardReading before) async {
    if (_working || _checking || _session != widget.client.diagnosticSession) {
      return;
    }
    final route = ModalRoute.of(context);
    final journal = _journal;
    bool current() =>
        mounted && route?.isCurrent != false && journal == _journal;
    setState(() {
      _working = true;
      _notice = null;
    });
    try {
      final result = await widget.client.changeGuard(
        action,
        before,
        current: current,
        confirm: (plan) => _confirm(action, plan),
      );
      if (!current() || result == null) return;
      setState(() {
        _filter = result.filter;
        _journal = Future.value(result.reading);
        _notice = switch (result.authorization) {
          GuardAuthorizationFailure.dismissed =>
            'Подтверждение в Polkit отменено. Состояние журнала показано ниже.',
          GuardAuthorizationFailure.unavailable =>
            'Polkit не подтвердил действие. Если окно с запросом пароля '
                'не появилось, проверьте агент авторизации Polkit в вашем сеансе.',
          null when !result.confirmed => 'Изменение не подтверждено. Проверьте службу, права администратора и журнал.',
          null => switch (action) {
            GuardAction.enable =>
              'Kill Switch включён. Подключите выбранный профиль TUN.',
            GuardAction.disable => 'Kill Switch отключён.',
            GuardAction.recover => 'Журнал сверен с правилами.',
          },
        };
      });
    } on FormatException catch (error) {
      if (current()) {
        setState(() {
          _load();
          _notice = error.message;
        });
      }
    } catch (_) {
      if (current()) {
        setState(() => _notice = 'Проверьте службу и обновите данные.');
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _finishDisconnect() async {
    final client = widget.client;
    if (_working ||
        _checking ||
        client.busy ||
        client.state != 'error' ||
        _session != client.diagnosticSession) {
      return;
    }
    setState(() => _working = true);
    try {
      await client.disconnect();
      await client.refresh();
    } finally {
      if (mounted) {
        setState(() {
          _working = false;
          _load();
          if (!client.canChangeGuard) {
            _notice = 'Отключение не подтверждено. Проверьте состояние службы.';
          }
        });
      }
    }
  }

  Widget _controls(GuardReading reading) {
    final client = widget.client;
    if (!client.supportsKillSwitch) {
      return const Text(
        'Для управления Kill Switch запустите или обновите системную службу Velum.',
      );
    }
    if (client.state == 'error') {
      return FilledButton(
        onPressed: _working || _checking || client.busy
            ? null
            : _finishDisconnect,
        child: const Text('Завершить отключение'),
      );
    }
    if (!reading.managed &&
        reading.state != GuardJournal.absent &&
        reading.state != GuardJournal.unconfirmed) {
      return const Text(
        'Фильтр настроен вручную. Управление доступно в консоли.',
      );
    }
    if (!client.canChangeGuard) {
      return const Text(
        'Для изменения Kill Switch отключите VPN и дождитесь завершения операций.',
      );
    }
    if (reading.state == GuardJournal.absent && !client.canPlanGuard) {
      return const Text(
        'Для включения выберите сервер и режим TUN с системной службой.',
      );
    }
    final (action, label) = switch (reading.state) {
      GuardJournal.absent => (GuardAction.enable, 'Включить Kill Switch'),
      GuardJournal.unconfirmed => (GuardAction.recover, 'Восстановить журнал'),
      _ => (GuardAction.disable, 'Отключить Kill Switch'),
    };
    return FilledButton(
      onPressed: _working || _checking ? null : () => _change(action, reading),
      child: Text(label),
    );
  }

  String _filterDescription() {
    if (_checking) return 'Сверяем таблицу nftables…';
    return switch (_filter) {
      GuardFilter.match =>
        'При последней сверке таблица nftables совпала с журналом.',
      GuardFilter.mismatch => 'При последней сверке таблица nftables отличалась от журнала. Приостановите настройку до выяснения причин.',
      GuardFilter.unavailable =>
        'Сверка таблицы nftables недоступна. Попробуйте позже.',
      GuardFilter.unconfirmed =>
        'Не удалось подтвердить совпадение таблицы nftables с журналом.',
      _ => 'Velum сравнит таблицу nftables с журналом без проверки трафика.',
    };
  }

  String _description(GuardReading reading) {
    final state = reading.state;
    if (reading.managed) {
      if (state == GuardJournal.selected) {
        return 'Kill Switch включён по журналу. Туннель выбран.';
      }
      final message = state == GuardJournal.stale
          ? 'Kill Switch включён по журналу. Текущий туннель не подтверждён.'
          : 'Kill Switch включён по журналу. При отключении VPN блокировка сохраняется.';
      if (_checking || (_filter != null && _filter != GuardFilter.match)) {
        return message;
      }
      return '$message Подключите закреплённый профиль TUN.';
    }
    final message = switch (state) {
      GuardJournal.absent => 'Для текущей сети в журнале нет записи.',
      GuardJournal.pinned =>
        'Сервер закреплён в журнале. Туннель пока не выбран.',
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
      return FutureBuilder<GuardReading>(
        future: changed ? null : journal,
        builder: (context, snapshot) {
          final loading = snapshot.connectionState == ConnectionState.waiting;
          final reading = snapshot.connectionState == ConnectionState.done
              ? snapshot.data ?? unknownGuard
              : unknownGuard;
          final state = reading.state;
          final canVerify =
              !changed &&
              !loading &&
              state != GuardJournal.absent &&
              state != GuardJournal.unconfirmed &&
              _filter != GuardFilter.journalChanged;
          return PopScope(
            canPop: !_working,
            child: AlertDialog(
              scrollable: true,
              title: const Text('Kill Switch'),
              content: SizedBox(
                width: 410,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (!changed &&
                        !loading &&
                        _filter != GuardFilter.journalChanged) ...[
                      if (_working)
                        const Text('Проверяем параметры Kill Switch…')
                      else
                        _controls(reading),
                      if (state == GuardJournal.absent &&
                          widget.client.canChangeGuard &&
                          widget.client.canPlanGuard)
                        const Text(
                          'Перед подтверждением служба определит IP сервера через текущую сеть.',
                        ),
                      if (_notice != null)
                        Semantics(liveRegion: true, child: Text(_notice!)),
                      const SizedBox(height: 12),
                    ],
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
                            : _description(reading),
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                    ),
                    const SizedBox(height: 16),
                    if (canVerify) ...[
                      TextButton(
                        onPressed: _checking || _working
                            ? null
                            : () {
                                if (journal == _journal) _verify(reading);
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
                    if (!loading &&
                        (reading.managed || state == GuardJournal.unconfirmed))
                      const SelectableText(_rescue),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: loading || _working
                      ? null
                      : () {
                          if (journal == _journal) {
                            setState(_load);
                          }
                        },
                  child: const Text('Обновить'),
                ),
                TextButton(
                  onPressed: _working ? null : () => Navigator.pop(context),
                  child: const Text('Закрыть'),
                ),
              ],
            ),
          );
        },
      );
    },
  );
}
