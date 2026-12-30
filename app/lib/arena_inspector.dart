import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'arena_icons.dart';
import 'arena_style.dart';
import 'client.dart';
import 'profile_title.dart';
import 'server_transport.dart';
import 'wireguard.dart';

class ArenaInspector extends StatefulWidget {
  const ArenaInspector({
    super.key,
    required this.client,
    required this.index,
    required this.onAction,
  });
  final VelumClient client;
  final int index;
  final ValueChanged<String> onAction;
  @override
  State<ArenaInspector> createState() => _ArenaInspectorState();
}

class _ArenaInspectorState extends State<ArenaInspector> {
  late final original = widget.client.profiles[widget.index];
  bool? copiedSni;

  Future<void> copySni(Profile profile, String name) async {
    if (!widget.client.profiles.contains(profile)) return;
    try {
      await Clipboard.setData(ClipboardData(text: name));
      if (mounted) setState(() => copiedSni = true);
    } on PlatformException {
      if (mounted) setState(() => copiedSni = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.client,
    builder: (context, _) {
      final index = widget.client.indexOf(original);
      final p = index < 0 ? null : widget.client.profiles[index];
      if (p == null ||
          p.uri != original.uri ||
          p.name != original.name ||
          p.providerSuffix != original.providerSuffix) {
        return AlertDialog(
          scrollable: true,
          content: const Text(
            'Профиль изменился или удалён. Выберите сервер заново.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Закрыть'),
            ),
          ],
        );
      }
      if (p.wireGuard) {
        return AlertDialog(
          scrollable: true,
          title: Text(safeProfileTitle(p)),
          content: Text(
            'WireGuard · UDP · ${Uri.parse(p.uri).authority}\n\n$wireGuardHint\n\n$wireGuardSecret',
          ),
          actions: [
            TextButton(
              onPressed: () => widget.onAction('favorite'),
              child: Text(p.favorite ? 'Убрать из избранного' : 'В избранное'),
            ),
            for (final (action, label) in const [
              ('rename', 'Переименовать'),
              ('delete', 'Удалить'),
            ])
              TextButton(
                onPressed: () {
                  Navigator.pop(context);
                  widget.onAction(action);
                },
                child: Text(label),
              ),
            FilledButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Закрыть'),
            ),
          ],
        );
      }
      final info = _describe(p);
      final colors = Theme.of(context).colorScheme;
      return Dialog(
        backgroundColor: colors.dialogSurface,
        insetPadding: const EdgeInsets.all(16),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(24),
          side: BorderSide(color: colors.secondary.withValues(alpha: .22)),
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: 512,
            maxHeight: MediaQuery.sizeOf(context).height * .88,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    ArenaGlyph('Globe', size: 20, color: colors.secondary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        info.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: p.favorite
                          ? 'Убрать из избранного'
                          : 'В избранное',
                      onPressed: () => widget.onAction('favorite'),
                      icon: ArenaGlyph(
                        'Star',
                        color: p.favorite
                            ? colors.isDark
                                  ? const Color(0xfffacc15)
                                  : colors.warningInk
                            : colors.onSurfaceVariant,
                      ),
                    ),
                    if (p.subscriptionId == null)
                      arenaLabeledIconButton(
                        label: 'Удалить сервер',
                        onPressed: () {
                          Navigator.pop(context);
                          widget.onAction('delete');
                        },
                        icon: ArenaGlyph(
                          'Trash2',
                          color: colors.isDark
                              ? const Color(0xfffda4af)
                              : colors.error,
                        ),
                      ),
                    IconButton(
                      tooltip: 'Закрыть параметры',
                      onPressed: () => Navigator.pop(context),
                      icon: const ArenaGlyph('X'),
                    ),
                  ],
                ),
                Text(
                  info.transport,
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const Divider(),
                for (final field in info.fields) ...[
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          field.label,
                          style: Theme.of(context).textTheme.labelMedium
                              ?.copyWith(color: colors.secondary),
                        ),
                      ),
                      if (field.copySni)
                        arenaLabeledIconButton(
                          label: switch (copiedSni) {
                            null => 'Скопировать SNI',
                            true => 'SNI скопирован',
                            false => 'Не удалось скопировать SNI. Повторить',
                          },
                          icon: ArenaGlyph(
                            copiedSni == true ? 'Check' : 'Copy',
                          ),
                          onPressed: () => copySni(p, field.value),
                        ),
                    ],
                  ),
                  SelectableText(
                    field.value,
                    style: const TextStyle(
                      fontFamily: 'ArenaMono',
                      fontSize: 14,
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                const Divider(),
                const SizedBox(height: 8),
                const Text(
                  'QR-код, ссылка и JSON содержат ключи доступа. При редактировании ссылка тоже будет видна.',
                ),
                const SizedBox(height: 8),
                _Access(key: ObjectKey(p), profile: p, client: widget.client),
                TextButton(
                  onPressed: () {
                    Navigator.pop(context);
                    widget.onAction('edit');
                  },
                  child: const Text(
                    'Изменить профиль',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

class _Field {
  const _Field(this.label, this.value, {this.copySni = false});
  final String label;
  final String value;
  final bool copySni;
}

typedef _Info = ({String title, String transport, List<_Field> fields});

_Info _describe(Profile profile) {
  final uri = Uri.parse(profile.uri);
  final vmess = displayVmessFields(profile.uri, uri);
  final transport = serverTransport(profile);
  final protocol = profile.protocol;
  const unavailable = 'Параметры недоступны';
  try {
    if (isVmessJson(uri) && vmess == null ||
        uri.queryParametersAll.values.any((values) => values.length != 1)) {
      return (title: protocol, transport: unavailable, fields: []);
    }
    final fields = vmess ?? uri.queryParameters;
    // Provider labels and DNS fields can repeat secrets from other fields.
    // Reuse the title filter for encoded logins and legacy VMess IDs.
    final login = Uri.decodeComponent(uri.userInfo);
    final secrets = [
      for (final part in login.split(':'))
        if (part.length >= 4) part.toLowerCase(),
      for (final entry in fields.entries)
        if (const {
              'id',
              'password',
              'token',
              'pbk',
              'sid',
              'privatekey',
              'private-key',
              'private_key',
              'obfs-password',
              'path',
              'servicename',
            }.contains(entry.key.toLowerCase()) &&
            entry.value is String &&
            entry.value != '' &&
            entry.value != '/')
          (entry.value as String).toLowerCase(),
    ];
    bool sensitive(String value) =>
        secrets.any(value.toLowerCase().contains) ||
        safeProfileTitle(
              profile.copyWith(name: value),
              parsed: uri,
              vmess: vmess,
            ) !=
            value;
    final server = Profile.serverLabel(uri, vmess);
    final port = Profile.portNumber(profile.uri, uri, vmess);
    final address = server.contains(':') ? '[$server]' : server;
    final valid = Profile.validServerName(server) && !sensitive(server);
    final tlsDefault =
        const {'https', 'hy2', 'hysteria2', 'trojan'}.contains(uri.scheme) &&
        const {null, ''}.contains(fields['security']);
    final security = [...transport.security, if (tlsDefault) 'TLS'];
    final tls = security.contains('TLS');
    final explicit = Profile.explicitSni(uri, vmess);
    // An empty result can mean conflicting aliases. Only infer the DNS
    // default when no name was provided, never from an HTTP authority.
    final supplied = fields.entries.any(
      (e) =>
          const {
            'sni',
            'servername',
            'server_name',
            'peer',
          }.contains(e.key.toLowerCase()) &&
          e.value != '',
    );
    final name = explicit.isEmpty && !supplied && tls && valid
        ? server
        : explicit;
    final ip = InternetAddress.tryParse(name) != null;
    final host = fields['host'];

    return (
      title: sensitive(profile.name) ? protocol : profile.name,
      transport: [protocol, transport.name, ...security].join(' · '),
      fields: [
        _Field(
          'Адрес сервера',
          valid && port > 0 && port <= 65535 ? '$address:$port' : 'Адрес скрыт',
        ),
        if (tls || security.contains('REALITY'))
          if (name.isEmpty ||
              name.toLowerCase() == 'frommitm' ||
              sensitive(name))
            const _Field('SNI', 'Не задано или некорректно')
          else
            _Field(
              ip
                  ? 'IP-адрес для TLS'
                  : explicit.isEmpty
                  ? 'SNI из адреса сервера'
                  : 'SNI из профиля',
              name,
              copySni: !ip,
            )
        else if (supplied)
          const _Field('SNI', 'TLS выключен'),
        if (const {
          'XHTTP',
          'WS',
          'HTTPUpgrade',
          'HTTP/2',
        }.contains(transport.name))
          _Field(
            'Host / :authority',
            host == null || host == ''
                ? 'Не задан отдельно'
                : host is String && _validAuthority(host) && !sensitive(host)
                ? host
                : 'Host скрыт',
          ),
      ],
    );
  } on FormatException {
    return (title: protocol, transport: unavailable, fields: []);
  }
}

bool _validAuthority(String value) {
  final parts = value.split(':');
  if (parts.length > 2 ||
      !parts.first.contains('.') ||
      !Profile.validServerName(parts.first)) {
    return false;
  }
  if (parts.length == 1) return true;
  final port = int.tryParse(parts.last) ?? 0;
  return RegExp(r'^\d{1,5}$').hasMatch(parts.last) && port > 0 && port <= 65535;
}

enum _View { summary, link, json }

class _Access extends StatefulWidget {
  const _Access({super.key, required this.profile, required this.client});
  final Profile profile;
  final VelumClient client;

  @override
  State<_Access> createState() => _AccessState();
}

class _AccessState extends State<_Access> {
  late final AppLifecycleListener lifecycle;
  _View view = _View.summary;
  Key session = UniqueKey();
  String? feedback;

  @override
  void initState() {
    super.initState();
    lifecycle = AppLifecycleListener(onInactive: () => change(_View.summary));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (ModalRoute.isCurrentOf(context) != true) {
      session = UniqueKey();
      view = _View.summary;
      feedback = null;
    }
  }

  @override
  void dispose() {
    lifecycle.dispose();
    super.dispose();
  }

  void change(_View next) => setState(() {
    session = UniqueKey();
    view = next;
    feedback = null;
  });

  bool current(Key key) =>
      mounted &&
      session == key &&
      ModalRoute.isCurrentOf(context) == true &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
      widget.client.profiles.contains(widget.profile);

  Future<void> copy(Key key, String source) async {
    if (!current(key)) return;
    try {
      await Clipboard.setData(ClipboardData(text: source));
      if (current(key)) setState(() => feedback = 'Скопировано');
    } on PlatformException {
      if (current(key)) setState(() => feedback = 'Не удалось скопировать');
    }
  }

  @override
  Widget build(BuildContext context) {
    final key = session;
    if (view == _View.summary) {
      return Wrap(
        key: key,
        alignment: WrapAlignment.center,
        spacing: 8,
        children: [
          for (final (next, label) in const [
            (_View.link, 'Показать QR и ссылку'),
            (_View.json, 'Показать JSON'),
          ])
            OutlinedButton(
              onPressed: () {
                if (current(key)) change(next);
              },
              child: Text(label),
            ),
        ],
      );
    }
    if (!current(key)) return const SizedBox.shrink();
    final link = view == _View.link;
    final source = link
        ? widget.profile.uri
        : const JsonEncoder.withIndent('  ').convert(widget.profile.toJson());
    return Column(
      key: key,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextButton(
          onPressed: () => change(_View.summary),
          child: const Text('Скрыть данные доступа'),
        ),
        if (link)
          if (utf8.encode(source).length > 2953)
            const Text('Ссылка слишком длинная для QR-кода.')
          else
            Center(
              child: QrImageView(
                data: source,
                size: 252,
                backgroundColor: Colors.white,
                padding: const EdgeInsets.all(32),
                semanticsLabel: 'QR-код профиля',
              ),
            ),
        const SizedBox(height: 8),
        FilledButton(
          onPressed: () => copy(key, source),
          child: Text(
            feedback ?? (link ? 'Копировать ссылку' : 'Копировать JSON'),
          ),
        ),
        const SizedBox(height: 8),
        ExcludeSemantics(
          child: SelectableText(
            source,
            style: const TextStyle(fontFamily: 'ArenaMono', fontSize: 12),
          ),
        ),
      ],
    );
  }
}
