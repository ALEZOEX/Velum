# Пакеты Velum для Linux и Windows x64

Для установки скачайте архив своей системы и `SHA256SUMS` из одного
доверенного предварительного выпуска. Сверьте SHA-256 до распаковки.
Контрольная сумма позволяет проверить целостность скачанного файла.
Подписи пакетов в этом процессе нет.

| Архив | Что запускать после распаковки |
| --- | --- |
| `velum-linux-x64.tar.gz` | `bundle/velum` от обычного пользователя |
| `velum-linux-arch-x64.tar.gz` и другие варианты с названием дистрибутива | `bundle/velum` от обычного пользователя |
| `velum-windows-x64.zip` | `velum.exe` из отдельной папки, куда распакован весь ZIP |

В каждом архиве есть Flutter GUI с нативными библиотеками и ресурсами,
`bin/velumd`, `bin/sing-box` 1.12.12, `bin/xray` 26.10.31 для XHTTP
(на Windows с расширением `.exe`), инструкции и лицензии. Условия
сторонних компонентов перечислены в `NOTICE`. Токен создаётся локально.
Не переносите между версиями исполняемые файлы по отдельности.

Для правил приложений Linux TUN обновите установленную службу вместе с GUI.
Установщик копирует демон и ядро из пакета. Упаковщик проверяет файлы без
их запуска. Для Linux он ищет в данных сборки sing-box замену зависимости
`github.com/sagernet/sing` v0.7.13 на `./velum-sing-udp2-owner1` (devel). Windows отклоняет
замены с префиксом `./velum-sing`. Для нового ядра демон TUN сообщает
`linuxTunUdpLease: true` и `linuxTunUdpLeaseVersion: 2`. Прежний адаптер мог
считать два живых процесса на одном UDP-порту одним владельцем. Этот случай
проверяют отдельно в изолированной сети. Установленная служба должна также
сообщить `linuxServiceOwnerVersion: 1`. При подготовке подключения с правилами
приложений демон проверяет доступность [помощника systemd](linux-service.md#как-служба-определяет-приложение).

## Запуск готового пакета

На Linux нужны GTK 3, X11/Xi, EGL и OpenGL ES 2. При отсутствии
`libGLESv2.so.2` окно может закрыться до первого кадра даже при успешной
проверке зависимостей через `ldd`. В Ubuntu 24.04 библиотеку даёт
пакет `libgles2`.
Зависимости зависят от дистрибутива сборщика. Например, локальный
вариант на Arch требует для трея символов GLIBC_2.38 и GLIBCXX_3.4.32.
Проверяйте `readelf --version-info bundle/lib/libcnativeapi.so`.
Для плагинов в `bundle/lib` допускается только относительный путь
поиска `$ORIGIN`. Это можно проверить через `readelf -d`. Основной
архив CI собирается на Ubuntu x64. Для варианта под конкретный дистрибутив
замените имя архива в первой строке. Откройте терминал в пустой папке,
куда скачали один архив и `SHA256SUMS` из того же предварительного выпуска.

```bash
archive=velum-linux-x64.tar.gz
awk -v file="$archive" 'NF == 2 && $2 == file' SHA256SUMS | sha256sum --strict -c - &&
  tar -xzf "$archive" &&
  ./bundle/velum
```

Начиная с Linux preview.1 Velum при первом запуске создаёт локальный токен. Если
служба уже работает, используйте её. Иначе на главном экране выберите
«Локальный прокси» → «Запустить без службы». После подключения укажите
SOCKS5 с разрешением имён через прокси в нужном приложении. По умолчанию
это `127.0.0.1:2080`. Остальные приложения могут продолжать выход напрямую.
Для установки и миграции службы см. [первый запуск на Linux](linux.md).

Для меню приложений и панелей Wayland Linux-архив содержит
`share/applications/org.velum.velum.desktop` и значок
`share/icons/hicolor/256x256/apps/org.velum.velum.png`. Они соответствуют
идентификатору GTK. Для системного пакета разместите оба файла в тех же
каталогах относительно префикса установки и обеспечьте запуск именно этого
`velum` из `PATH` графического сеанса. Для переносимой копии можно указать
полные пути к файлам в полях `Exec`, `TryExec` и `Icon` персональной копии
ярлыка. Распаковка архива и запуск клиента сами ярлык не устанавливают.

Для системного TUN сначала остановите локальный демон. Из проверенной
копии `bundle` с уже подготовленным токеном выполните
`sudo ./scripts/install-linux-service.sh`. Удаление выполняется командой
`sudo ./scripts/uninstall-linux-service.sh`. Нужны systemd, Polkit, Bash,
Python 3 и доступный `/dev/net/tun`. Сохраните расположение `bin/`,
`scripts/` и `packaging/linux/`. Модуль `linux_service_installer.py`,
обработчик Polkit и policy входят в пакет. Для первого запуска из
пользовательской папки нужна ручная установка службы. Порядок обновления
и восстановления описан в [инструкции Linux](linux-service.md).

В Windows сверяйте результат `Get-FileHash .\velum-windows-x64.zip -Algorithm SHA256`
с `SHA256SUMS`. Нужны локальный NTFS для службы и
[Microsoft Visual C++ Redistributable x64](https://learn.microsoft.com/en-us/cpp/windows/latest-supported-vc-redist).
Wintun входит в Windows-сборку sing-box. Запускайте GUI с обычными правами.
Для установки службы используйте кнопку в GUI либо запустите из корня
распакованного архива в повышенном PowerShell
`.\scripts\install-windows-service.ps1 -Action install`.
Для удаления замените `install` на `uninstall`. Доступ к токену получает
учётная запись, от имени которой подтверждено повышение прав.
См. `README-WINDOWS.txt` и [инструкцию Windows](windows.md).

## Сборка из исходников

Выполняйте команды из корня репозитория того же тега. В CI используются
Flutter 3.47.9 и Go 1.27.3. Нужен Python 3 с поддержкой zlib. На Linux
понадобятся также команда `patch`, Clang, CMake, Ninja, pkg-config,
заголовочные файлы GTK 3, X11 и Xi.

```bash
CGO_ENABLED=0 make core xray daemon
(cd app && flutter pub get && flutter build linux --release)
python3 scripts/package-desktop.py linux
```

Цель `make core` в Linux проверяет хеш модуля, в отдельной копии подключает
FD-адаптер и [поиск владельца сокета](../patches/README.md#linux-process-routing), затем собирает
sing-box с `with_utls,with_quic,with_clash_api,with_gvisor,with_wireguard`. Установка
обычной версии из Go module cache без патча для Linux TUN не подходит.

Обе платформы используют `scripts/build-desktop-core.py`. Скрипт проверяет
содержимое модулей, копирует `wireguard-go v0.0.1-beta.7` в закрытый
временный каталог и [исправляет заполнение IPv6-адреса](../patches/README.md).
На Windows код создания TUN остаётся исходным. Упаковщик требует запись
о замене на `./velum-wireguard-go` в метаданных обоих бинарников. Этот
признак выявляет случайную подмену сборки. Он не удостоверяет её происхождение.

Для Windows CI собирает три серверных компонента на Linux x64. Команды
ниже рассчитаны на Bash. Скрипт Xray проверяет SHA-256 архива до записи
бинарника. Лицензия Wintun берётся из [официального ZIP](https://www.wintun.net/).
Образ DLL в архиве сверяется с модулем, из которого собирается sing-box.

```bash
set -euo pipefail
mkdir -p bin
make daemon-windows
CGO_ENABLED=0 GOARCH=amd64 python3 -IB scripts/build-desktop-core.py --target windows
cp "$(go env GOMODCACHE)/github.com/sagernet/sing-box@v1.12.12/LICENSE" bin/LICENSE.sing-box
python3 scripts/fetch-xray.py --windows
curl -fsSLo bin/wintun.zip https://www.wintun.net/builds/wintun-0.14.1.zip
echo '07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51  bin/wintun.zip' | sha256sum -c -
unzip -p bin/wintun.zip wintun/bin/amd64/wintun.dll | cmp - "$(go env GOMODCACHE)/github.com/sagernet/sing-tun@v0.7.3/internal/wintun/amd64/wintun.dll"
unzip -p bin/wintun.zip wintun/LICENSE.txt >bin/LICENSE.wintun
```

Скопируйте `bin/*.exe`, `bin/LICENSE.sing-box`, `bin/LICENSE.xray.exe` и
`bin/LICENSE.wintun` в `bin` той же ревизии на машине Windows x64 с Flutter
и средствами разработки Windows desktop для Visual Studio. В PowerShell
выполните следующие команды.

```powershell
cd app
flutter pub get
flutter build windows --release
cd ..
python scripts/package-desktop.py windows
```

Упаковщик берёт GUI из `app/build/linux/x64/release/bundle` или
`app/build/windows/x64/runner/Release`. Пути можно переопределить флагами
`--bundle`, `--bin-dir` и `--output-dir`. Для sing-box используется
`bin/LICENSE.sing-box` либо файл из Go module cache. Проверяются заголовки
исполняемых файлов x64, флаги sing-box, наличие поля TUN FD только на Linux
и обязательные файлы. Упаковщик перечитывает каждый файл архива, сверяет
его SHA-256 с исходным файлом и проверяет режимы доступа в tar. После
проверки он помещает архив в `dist/` и печатает его SHA-256.
Тесты с инертными данными запускаются командой
`python3 scripts/tests/package_desktop_test.py`.

## CI и публикация

При push в `main` workflow `Build` собирает оба GUI
на соответствующих ОС и выдаёт артефакты `desktop-linux` и `desktop-windows`.
Каждый содержит архив и файл `.sha256`. Сборки Debian, Arch, Fedora и openSUSE
проверяются на каждом push в main, на тегах `v*` и при ручном запуске.
Их артефакты `velum-linux-<дистрибутив>-x64` содержат каждый свою пару
архива и контрольной суммы. У разных сборок имя файла одинаковое.
Для проверки берите сумму из того же ZIP.
Ни один push не создаёт GitHub Release.

Для выпуска уже существующего проверенного тега `vX.Y.Z-alpha` или
`vX.Y.Z-alpha.N` сопровождающий явно запускает workflow на этом теге.
Например, для тега `v0.2.0-alpha.1` команда выглядит так.

```bash
gh workflow run build.yml --ref v0.2.0-alpha.1 -f publish=true
```

Ручная проверка сборки остаётся обязательной. Для публикации берутся оба архива успешного Build при push в main для того же SHA. Именно этот ZIP испытан на Windows. Локальная пересборка одного коммита может дать другие байты. Скрипт `scripts/stage-desktop-release.sh` проверяет SHA-256 обоих архивов и сверяет хеш ZIP, коммит, результаты и SHA-256 бинарников с [отчётами proxy, wintun, xhttp, wireguard, vision и scm](windows-runtime.md). Если архив или отчёт отсутствует, публикация прекращается.
Workflow повторно сверяет тег с проверенным коммитом и создаёт GitHub
prerelease с двумя основными архивами и `SHA256SUMS`. Параметр `publish`
по умолчанию выключен. Для ручного запуска версия workflow с этим
параметром должна присутствовать в теге, а workflow должен быть доступен
в основной ветке репозитория.

Проверка ZIP запускает сетевые фикстуры в одноразовых Windows VM. Работа TUN, UAC, Polkit и восстановление DNS и маршрутов на машине пользователя требуют отдельных испытаний.

## Документация в архиве

Из `docs/README.md` открываются локальные инструкции для всех платформ.
Ссылки на исходный код ведут на GitHub. Новые инструкции включайте явно
в список `files_for` в `scripts/package-desktop.py`. Тест
`python3 -I scripts/tests/package_desktop_test.py` проверяет переходы между
Markdown-документами в собранных tar.gz и ZIP. Личные заметки из рабочего
каталога не должны попадать в дистрибутив по маске.
