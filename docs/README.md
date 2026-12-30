# Velum · документация разработки

Первый вопрос при проверке сборки — какие функции действительно пропускают трафик на нужной ОС. Смотрите [матрицу функций](feature-matrix.md), [план M0–M6](roadmap.md) и [порядок проверок](testing.md). См. [историю интеграции](integration.md) и [журнал проверок](verification.md). Прежняя [alpha](alpha-status.md) оставлена для истории.

- [Назначение Velum](product.md) · [Дизайн и поведение интерфейса](design.md)
- [Архитектура и границы платформ](architecture.md) · [Решения](adr/0001-runtime-ownership.md) · [Безопасность](security.md) · [Правила DNS](adr/0004-dns-policy.md)
- [WireGuard на Linux, Windows и Android, импорт и хранение ключей](wireguard.md)
- [Как импортировать подписку и проверить количество серверов, SNI и Host](subscription-import.md)
- [Загрузка и обновление на Linux](linux.md) · [Первый запуск на Arch](help/arch-start-ru.md) · [Как пустить игры напрямую на Linux и Windows](help/desktop-games-ru.md)
- [Вижу только часть серверов](help/subscription-count-ru.md) · [Правила подписки](adr/0009-subscription-policy.md) · [Игры на Android](help/android-apps-ru.md) · [Как Android применяет выбор](adr/0011-android-subscription-apps.md)
- [Редактор маршрутов](routing.md) · [Happ и INCY](routing-exchange.md) · [Обновление геобаз](geodata.md) · [Порядок применения](adr/0005-route-policy.md) · [Процессы Linux](adr/0010-linux-process-routing.md)
- [Android · установка геобаз и выбор профиля](help/geo-quickstart-ru.md)
- [Примеры профилей Geo](examples/routing/README.md) · [Установка нескольких геобаз из одного файла](adr/0007-offline-geo.md)
- [Kill Switch на Linux](linux-guard.md) · [Как устроена блокировка](adr/0013-linux-managed-guard.md) · [DNS во время TUN](adr/0012-linux-resolver-filter.md) · [Стенд Windows WFP](windows-guard.md) · [Испытания Epic Games Launcher](epic-games-windows.md)
- [Установить Android preview.12](android.md#установка-preview12) · [Обновление Velum из приложения](android.md#обновление-в-приложении) · [Как проверяется APK](adr/0008-android-updates.md)
- [Диагностика Android и Lockdown](android-protection.md) · [Сканирование QR](android-qr.md)
- [Работа с исходниками](development.md) · [Сборка, установка и выпуск](releasing.md)
- Linux — [служба](linux-service.md), [владение TUN](linux-tun-ownership.md), [проверка systemd](linux-systemd-recovery.md), [проверка распакованного GUI](linux-gui-vm.md), [direct CIDR](linux-direct-cidr.md), [смена адреса сервера](dynamic-endpoint.md)
- Windows — [установка и ограничения](windows.md), [ACL](windows-service-acl.md), [аудит F1](windows-service-acl-review.md), [испытание Wintun](windows-runtime.md), [стенд выбора приложения](windows-owner-lab.md)
- Android — [мобильная служба и испытания](android.md), [сквозной тест](android-vpn-test.md), [SOCKS5 и DNS](android-peer.md), [Vision и Hysteria2](android-transports.md), [XHTTP](android-xhttp.md), [сборка Xray](adr/0003-android-xray.md), [лицензии Android](android-licenses.md), [смена ядра и FD](adr/0002-android-tun-detach.md)
- Desktop — [интерфейс](arena-flutter.md) и [закрытие окна, трей и восстановление](window-lifecycle.md)

При изменении поведения обновляйте описание платформы и строку матрицы в том же наборе изменений. Прикладывайте к результату проверок ОС, ревизию, способ проверки и ограничения.
