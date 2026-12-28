import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'arena_icons.dart';
import 'arena_orb.dart';
import 'client.dart';
import 'live_routes.dart';
import 'mobile_actions.dart';
import 'mobile_traffic.dart';

// The Android bridge reports failures as text. Only exact, known messages
// select a category. Neither the original message nor any suffix is copied.
enum _Issue {
  network(
    'Нет доступной сети',
    'Проверьте Wi-Fi или мобильные данные. Если сеть требует входа, откройте страницу авторизации.',
  ),
  handoff(
    'Сеть сменилась при подключении',
    'Дождитесь устойчивого сигнала и повторите подключение.',
  ),
  dns(
    'Не удалось определить адрес сервера',
    'Проверьте подключение к сети и адрес в профиле. Попробуйте другую сеть.',
  ),
  permission(
    'Нет разрешения VPN',
    'Подключитесь снова и подтвердите запрос Android. Проверьте, не назначен ли другой постоянный VPN.',
  ),
  tunnel(
    'Не удалось создать VPN-интерфейс',
    'Проверьте разрешение и настройки постоянного VPN в Android.',
  ),
  apps(
    'Нужно проверить список приложений',
    'Если VPN включён, отключите его. Заново выберите приложения в разделе «Приложения VPN».',
  ),
  allApps(
    'Выбор приложений несовместим с профилем',
    'Чтобы сохранить выбор приложений, используйте профиль с другим протоколом. Для WireGuard отключите VPN и выберите «Все приложения» в разделе «Приложения VPN».',
  ),
  layout(
    'Настройки туннеля не применены',
    'Чтобы изменить MTU, IPv6 или список приложений, отключите VPN и подключитесь снова.',
  ),
  profile(
    'Профиль отклонён',
    'Проверьте параметры профиля или выберите другой сервер.',
  );

  const _Issue(this.label, this.advice);
  final String label;
  final String advice;

  static _Issue? from(Object? message) => switch (message) {
    'Нет доступной сети. Проверьте Wi-Fi или мобильные данные.' => network,
    'Сеть изменилась во время подключения.' => handoff,
    'Не удалось определить IP сервера.' => dns,
    'Android не разрешил подключение VPN.' ||
    'Android не разрешил подключение VPN. Откройте Velum и разрешите VPN.' ||
    'Разрешение VPN отозвано.' ||
    'Android отозвал разрешение VPN. Подключитесь заново.' => permission,
    'Android не создал VPN-интерфейс. Проверьте разрешение и постоянный VPN.' =>
      tunnel,
    'Список приложений изменился. Отключите VPN и заново выберите приложения.' ||
    'Проверьте список приложений VPN. Пакет мог измениться или быть удалён.' =>
      apps,
    'Для WireGuard выберите «Все приложения» в настройках VPN.' ||
    'Для WireGuard выберите все приложения в настройках VPN.' => allApps,
    'Для изменения MTU, IPv6 или приложений сначала отключите VPN.' => layout,
    'Настройки сервера отклонены ядром.' ||
    'Проверьте адрес сервера и параметры профиля.' => profile,
    _ => null,
  };
}

class MobileDiagnostics extends StatelessWidget {
  const MobileDiagnostics({super.key, required this.client});
  final VelumClient client;

  Future<void> _copy(BuildContext context, String summary) async {
    String feedback;
    try {
      await Clipboard.setData(ClipboardData(text: summary));
      feedback = 'Сводка скопирована';
    } catch (_) {
      feedback = 'Не удалось скопировать сводку';
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(feedback)));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Диагностика')),
    body: SafeArea(
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: ListenableBuilder(
            listenable: client,
            builder: (context, _) => _details(context),
          ),
        ),
      ),
    ),
  );

  Widget _details(BuildContext context) {
    final theme = Theme.of(context);
    final state = client.disconnecting
        ? 'disconnecting'
        : client.busy
        ? 'pending'
        : client.state;
    final active = state == 'running';
    final (title, advice) = switch (state) {
      'running' => (
        'Туннель запущен',
        'Если сайт не открывается, проверьте выбор приложений и правила маршрутизации.',
      ),
      'disconnected' => (
        'VPN выключен',
        client.profiles.isEmpty
            ? 'Сначала добавьте сервер или подписку.'
            : 'На вкладке «VPN» нажмите кнопку подключения.',
      ),
      'pending' when client.running => (
        'Смена сервера',
        'Дождитесь ответа службы, чтобы узнать состояние нового подключения.',
      ),
      'pending' || 'connecting' => (
        'Подключение',
        'Дождитесь ответа службы и подтвердите запрос Android, если он появится.',
      ),
      'reconnecting' when client.status['scopeInvalid'] == true => (
        'Туннель приостановлен',
        _Issue.apps.advice,
      ),
      'reconnecting' => (
        'Повторное подключение',
        'Проверьте Wi-Fi или мобильные данные. Служба повторит попытку автоматически.',
      ),
      'disconnecting' => ('Отключение', 'Дождитесь остановки туннеля.'),
      'error' => (
        'Ошибка подключения',
        'Проверьте сеть и повторите подключение. Если ошибка повторится, попробуйте другой сервер.',
      ),
      _ => (
        'Статус VPN неизвестен',
        'Туннель может быть активен. Обновите статус кнопкой на вкладке «VPN».',
      ),
    };

    // Offline can retain the complete previous snapshot, including errors.
    final issue = switch (state) {
      'error' || 'reconnecting' || 'disconnected' || 'running' =>
        client.status['scopeInvalid'] == true
            ? _Issue.apps
            : _Issue.from(client.message) ??
                  _Issue.from(client.status['error']),
      _ => null,
    };
    final uptime = client.status['uptimeSeconds'];
    final sample = client.status['traffic'];
    final traffic = switch (sample) {
      {'source': final String source, 'bytes': final int bytes}
          when active &&
              bytes > 0 &&
              (source == 'tun' || source == 'uid') &&
              (uptime == null || uptime is int && uptime >= 0) =>
        (appOnly: source == 'uid', bytes: bytes),
      _ => null,
    };
    // The clipboard gets fixed labels only. Timings and amounts stay on screen.
    final summary = [
      title,
      if (active)
        client.verified ? 'Интернет проверен' : 'Доступ в интернет не проверен',
      if (issue != null) 'Последняя ошибка · ${issue.label}',
      if (active)
        traffic == null
            ? 'Счётчик · нет данных'
            : traffic.appOnly
            ? 'Счётчик · приложение (UID)'
            : 'Счётчик · VPN-интерфейс',
    ];
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MobileCard(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (index, line) in summary.indexed)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Text(
                        line,
                        style: index == 0 ? theme.textTheme.titleMedium : null,
                      ),
                    ),
                  const Divider(height: 20),
                  Text(issue?.advice ?? advice),
                ],
              ),
            ),
          ),
          if (active) ...[
            const SizedBox(height: 16),
            if (uptime is int && uptime >= 0)
              Text(
                'Время сеанса · ${arenaDuration(uptime)}',
                textAlign: TextAlign.center,
              ),
            if (traffic != null)
              MobileTraffic(
                diagnostics: true,
                key: ValueKey((client.liveRouteSession, traffic.appOnly)),
                uptime: uptime is int ? uptime : null,
                appOnly: traffic.appOnly,
                bytes: traffic.bytes,
                downloadRate: sample['downloadRate'],
                uploadRate: sample['uploadRate'],
              )
            else
              const Text(
                'Замер пока недоступен. Это не означает, что трафика нет.',
                textAlign: TextAlign.center,
              ),
            if (client.liveRouteSession != null) ...[
              const SizedBox(height: 16),
              OutlinedButton.icon(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => LiveRoutes(client: client),
                ),
                icon: const Icon(Icons.hub_outlined),
                label: const Text('Активные маршруты'),
              ),
            ],
          ],
          const SizedBox(height: 20),
          FilledButton.icon(
            onPressed: () => _copy(context, summary.join('\n')),
            icon: const ArenaGlyph('Copy', size: 18),
            label: const Text('Скопировать сводку'),
          ),
          const SizedBox(height: 8),
          Text(
            'В буфер попадут только состояние VPN, категория ошибки и тип счётчика.',
            style: theme.textTheme.bodySmall,
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }
}
