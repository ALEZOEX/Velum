# Лицензии Android и исходники изменений

Архив `velum-android-notices.zip` сопровождает APK того же коммита.
В `NOTICE` указаны ревизия Velum, версия Go, ссылки на исходные ZIP всех
модулей из `mobile/xray.mod` и их суммы h1. В `licenses/` сохранены тексты
лицензий и уведомлений этих модулей, включая вложенные. Уведомления Flutter
находятся в `assets/flutter_assets/NOTICES.Z` внутри APK. Лицензии шрифтов
и значков также приложены в `app/assets/`.

## Исходники и изменения

- [sing-box v1.12.12](https://github.com/SagerNet/sing-box/tree/v1.12.12)
  включает условие об использовании названия и упоминании связи с проектом.
  Полный текст находится в `licenses/github.com/sagernet/sing-box@v1.12.12/LICENSE`.
  Скрипт `scripts/dns_transport_compat.py` меняет временную копию sing-box.
  Отмена одного DNS-запроса сохраняет общий UDP-сокет для остальных запросов.
  При сбросе сети или завершении работы транспорт закрывает сокет.
  Изменённый файл лежит в `modified/github.com/sagernet/sing-box@v1.12.12/dns/transport/udp.go`.
  Скрипт `scripts/android-engine-mod.py` также меняет `common/dialer/default.go`,
  чтобы отмена проверки прокси прерывала ожидание ответа SOCKS, HTTP CONNECT или WebSocket Upgrade.
  Это касается только отдельного TCP-сокета проверки.
  В `transport/v2rayhttp/conn.go` и `transport/v2raygrpclite/conn.go` он
  согласует появление потока с его отменой. Запоздалый ответ закрывается,
  общее HTTP/2-соединение остаётся доступным другим запросам.
  Сборка меняет `transport/v2raygrpclite/client.go` и `transport/v2rayhttp/client.go`
  и копирует `scripts/android-singbox/pool.go` в `transport/v2rayhttp/velum_pool.go`
  временной копии sing-box. При завершении сеанса проверки прокси закрываются
  физические соединения gRPC-lite и HTTP/2 поверх TLS, даже если они ещё
  не попали в пул. Изменённые и добавленные файлы sing-box лежат
  в `modified/github.com/sagernet/sing-box@v1.12.12/`.
- Для [wireguard-go v0.0.1-beta.7](https://github.com/SagerNet/wireguard-go/tree/v0.0.1-beta.7)
  в архиве есть `licenses/github.com/sagernet/wireguard-go@v0.0.1-beta.7/LICENSE`.
  Перед копированием очередного IP-адреса сборка восстанавливает длину
  буфера переиспользуемого UDP-адреса. Изменение находится в
  `modified/github.com/sagernet/wireguard-go@v0.0.1-beta.7/conn/bind_std.go`.
  Изменённый адаптер лежит в `modified/github.com/sagernet/sing-box@v1.12.12/transport/wireguard/endpoint.go`.
  Временная копия sing-box откладывает создание сетевого стека до запуска
  и проверяет результат открытия защищённых сокетов до подтверждения сеанса.
- [Xray-core v26.10.31](https://github.com/XTLS/Xray-core/tree/a4a3dff5b20c2faae567b742c172c7b95e75c083)
  поставляется под MPL 2.0. В Android-копии срок жизни пулов XHTTP, соединений
  и входящих SOCKS-сокетов привязан к сеансу VPN. Дополнение к Xray лежит
  в `scripts/android-xray/session.go`.
- В [sing-tun v0.7.3](https://github.com/SagerNet/sing-tun/tree/v0.7.3)
  исправлено отсоединение диспетчера. В [форке gVisor](https://github.com/SagerNet/gvisor/tree/7a9c0f5725fb)
  дескриптор события закрывается после завершения чтения.
- В [quic-go SagerNet](https://github.com/SagerNet/quic-go/tree/v0.52.0-sing-box-mod.3)
  импорты HTTP/3 переведены на [qpack v0.5.1](https://github.com/quic-go/qpack/tree/v0.5.1)
  под именем `velum/qpack051`. Xray использует [qpack v0.6.0](https://github.com/quic-go/qpack/tree/v0.6.0).

В `modified/` лежат изменённые и добавленные файлы Go из временных копий
модулей. Их можно сравнить с оригиналами по путям из `NOTICE`. В архив
также входят код JNI и подготовка конфигурации из `mobile/`, общий пакет
`daemon/profile/`, пакеты `daemon/wireguardprofile/` и `daemon/geodata/`,
скрипты подготовки и сборки. Ссылка на коммит Velum
указана в `NOTICE`. При передаче APK нужно отдельно
проверить доступность исходников и условия распространения всех компонентов.
Архив охватывает модули Go и перечисленные ресурсы приложения.

## Создание и проверка

Во время сборки ядра `mobile/.velum-android-modules` указывает на
временные копии модулей. Так в сведения Go внутри обеих библиотек
попадают одинаковые относительные пути без имени пользователя.
Вторую сборку запускайте в отдельном worktree. Занятый путь
останавливает сборку. После аварийного прерывания проверьте, что
сборка действительно завершена и ссылка принадлежит ей, прежде
чем удалять ссылку.

Запускайте из корня чистого коммита после `bash scripts/build-android-core.sh`,
используя ту же версию Go и тот же кеш модулей.

```bash
python3 -I scripts/package-android-notices.py dist/velum-android-notices.zip
unzip -q dist/velum-android-notices.zip -d dist/android-notices
(cd dist/android-notices && sha256sum -c SHA256SUMS)
```

Скрипт отключает загрузку модулей, повторяет подготовку временных копий
через `scripts/android-engine-mod.py` и сверяет исходные ZIP с
`mobile/xray.sum`. В ZIP попадают только отслеживаемые Git исходники
из указанных путей. Проверка `SHA256SUMS` обнаруживает повреждение файлов.
Для подтверждения происхождения сверяйте и контрольную сумму самого
архива с доверенной сборкой.
