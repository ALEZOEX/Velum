# WireGuard. Проверка формата для будущей интеграции

Пакет `velum/daemon/wireguardprofile` читает один клиентский профиль из
памяти и формирует один [endpoint для sing-box 1.12.12](https://github.com/SagerNet/sing-box/blob/v1.12.12/docs/configuration/endpoint/wireguard.md).
Он не вызывает `wg`, не выполняет команды из файла и не меняет сеть.
Приложение пока не импортирует такие профили и не устанавливает через них
соединение. Название протокола в фильтре серверов само по себе этого не
подтверждает. AmneziaWG требует отдельной реализации.

## Поддерживаемый ввод

Вход основан на форматах [wg](https://git.zx2c4.com/wireguard-tools/tree/src/man/wg.8)
и [wg-quick](https://git.zx2c4.com/wireguard-tools/tree/src/man/wg-quick.8).
Пакет принимает до 64 КиБ UTF-8. Допустимы BOM в начале, LF или CRLF,
пробелы и табуляция вокруг полей, комментарии после `#`. Вне комментариев
используется ASCII. Имена полей и секций регистронезависимы.
Сначала идёт ровно одна секция `[Interface]`, затем одна `[Peer]`.

| Секция | Поле | Что принимается |
|---|---|---|
| Interface | PrivateKey | Обязательно. Закрытый ключ клиента |
| Interface | Address | Обязательно. По одному адресу каждого используемого семейства. Сохраняются биты адреса узла в префиксе. Для адреса без маски подставляется /32 или /128 |
| Interface | DNS | До восьми IP-адресов, без поисковых доменов |
| Interface | MTU | От 1280 до 9000. По умолчанию 1408 |
| Peer | PublicKey | Обязательно. Публичный ключ удалённой стороны |
| Peer | PresharedKey | Дополнительный общий ключ |
| Peer | Endpoint | Обязательно. IPv4 или доменное имя с портом 1–65535. IPv6 указывается в квадратных скобках |
| Peer | AllowedIPs | Обязательно. До 256 сетевых префиксов, включая 0.0.0.0/0 и ::/0. Для каждого семейства должен быть локальный адрес |
| Peer | PersistentKeepalive | Секунды от 0 до 65535. Ноль и `off` отключают отправку |

`Address`, `DNS` и `AllowedIPs` допускают списки через запятую и несколько
строк с разными значениями. [Пользовательский стек закреплённой версии](https://github.com/SagerNet/sing-box/blob/v1.12.12/transport/wireguard/device_stack.go)
выбирает один исходный адрес на семейство. Поэтому два IPv4-адреса или
два IPv6-адреса интерфейса отклоняются. Для адресов узлов исключены зоны
IPv6, IPv4-mapped IPv6, loopback, link-local, multicast и неопределённые
адреса. Принимаются частные адреса. Домен должен состоять как минимум
из двух меток.

Ключи проверяются как 32 байта в стандартном Base64 с заполнением.
Отклоняются нулевые значения, повтор ключа в другом поле, собственный
публичный ключ и публичные ключи малого порядка. Это проверка формата
и совместимости X25519. Удалённая сторона не опрашивается.

При неизвестном поле, нескольких пирах или ошибке в значении профиль
отклоняется целиком. В частности, не поддерживаются `ListenPort`, `Table`,
`FwMark`, `SaveConfig`, скрипты `PreUp`, `PostUp`, `PreDown`, `PostDown`
и расширения AmneziaWG.

## Граница интеграции

- `Parse(data)` возвращает профиль либо ошибку без исходных значений.
  При чтении файла ограничьте размер до передачи данных пакету.
- `profile.EndpointJSON(tag)` возвращает JSON-объект для массива
  `endpoints` с `type = wireguard` и `system = false`. Имя тега содержит
  до 63 букв ASCII, цифр, точек, подчёркиваний и дефисов, первый символ
  буквенно-цифровой. **JSON содержит закрытый и общий ключи.** Не выводите
  исходный файл и JSON в журнал, ответ API или сообщение об ошибке.
- `profile.DNS()` возвращает копию списка DNS. У endpoint нет поля DNS.
  До включения профилей в приложение нужно явно согласовать выбор DNS,
  разрешение адреса пира и защиту внешнего UDP-сокета от петли маршрутизации.
- `profile.AllowedIPs()` возвращает копию списка префиксов пира.
  Маршруты ОС пакет не устанавливает. Для частичных сетей требуется
  отдельно определить поведение остальных направлений в политике Velum.

## Воспроизводимая проверка

Из каталога `daemon` выполните обычные проверки без скачивания ядра.

```bash
go test -race -count=1 -cover ./wireguardprofile
go vet -tags integration ./wireguardprofile
go test -run='^$' -fuzz '^FuzzParse$' -fuzztime=5000x -parallel=2 ./wireguardprofile
```

Контрольный тест использует заданный абсолютный путь к доверенному
sing-box 1.12.12 и запускает только `version` и `check -c stdin`.
В конфигурациях с адресами IPv4, IPv6 и DNS-именем используются
синтетические ключи. Для контрольной сборки на Linux нужны
[with_wireguard](https://github.com/SagerNet/sing-box/blob/v1.12.12/include/wireguard.go)
и `with_gvisor`. Пример сборки в отдельном каталоге с проверкой SHA
модуля по формату Go h1 приведён ниже.

```bash
(
  set -eu
  scratch=$(mktemp -d)
  export GOMODCACHE="$scratch/modules" GOWORK=off
  (cd "$scratch" && go mod download -json github.com/sagernet/sing-box@v1.12.12) > "$scratch/source.json"
  python3 -c 'import json,sys
if json.load(sys.stdin)["Sum"] != "h1:brSb4zdL5CfqXB0ss1jrT+srPUbKanyWhbswkte/z5Y=":
    sys.exit("Unexpected sing-box checksum")' < "$scratch/source.json"
  CGO_ENABLED=0 go build -C "$GOMODCACHE/github.com/sagernet/sing-box@v1.12.12" \
    -buildvcs=false -mod=readonly -trimpath -tags with_wireguard,with_gvisor \
    -ldflags '-s -w -X github.com/sagernet/sing-box/constant.Version=1.12.12' \
    -o "$scratch/sing-box" ./cmd/sing-box
  VELUM_WG_CORE="$scratch/sing-box" go test -tags integration -count=1 \
    -run '^TestPinnedSingBoxCheck$' -v ./wireguardprofile
)
```

Для отрицательного контроля со штатным Linux-ядром Velum без тега
`with_wireguard` используйте следующую команду из каталога `daemon`.

```bash
VELUM_WG_EXPECT_MISSING=1 VELUM_WG_CORE="$(realpath ../bin/sing-box)" \
  go test -tags integration -count=1 -run '^TestPinnedSingBoxCheck$' -v ./wireguardprofile
```

Оба варианта проверены на Linux x86_64. Штатное ядро вернуло ожидаемую
ошибку об отсутствии WireGuard. Контрольная сборка приняла три конфигурации.
[Команда check](https://github.com/SagerNet/sing-box/blob/v1.12.12/cmd/sing-box/cmd_check.go)
создаёт и закрывает экземпляр ядра. Рукопожатие, маршрутизация, DNS,
передача трафика и восстановление после разрыва остаются непроверенными.
