# Состав интеграции desktop-alpha

В `main` сохранена история `integration/desktop-alpha` по `abcd24f` включительно. Fast-forward от `0c2e2cd` добавил 84 коммита. Исходная интеграция начинается с F11 `1a65f8c`. Ранее через F10 `695285d` включён F2 `57a3bfc`, общий предок с F15 — `0c2e2cd`. Локальные GUI и gVisor сохранены с их исходными SHA. Ветка Arena в интеграцию не входила. Временные checkpoint-коммиты отдельных рабочих каталогов не нужны для сборки.

## Разрешение конфликтов

- В `scripts/install-linux-service.sh` сохранена точка входа F15. Генератор `unit_bytes` в `scripts/linux_service_installer.py` управляет обоими этапами восстановления F2 и каталогами runtime. Прежний unit допускается только при точном совпадении. Скрипты сверяют манифест, занятость и незавершённое восстановление перед заменой. [Испытания](linux-systemd-recovery.md).
- В `.github/workflows/check.yml` сохранены отдельные проверки установщика, systemd и сетевых пространств имён. [Упаковка](packaging.md) проверяет Linux FD и gVisor отдельно от Windows.
- Для F13 демон входит в Job до запуска ядра. Мобильное ядро разделяет проверку URI с desktop и получает собственный TUN от ОС. Оба решения описаны в [ADR 1](adr/0001-runtime-ownership.md).

## Граф объединения

В каждой строке сначала коммит интеграции, затем его родители по порядку. Второй родитель указывает на сохранённую ветку разработки. Срез включает объединения по `2bb2204` включительно. Последующие коммиты видны через `git log --first-parent --reverse --format="%h %p %s" 2bb2204..main`.

```text
e0b28ce 1a65f8c 15a6bd2 Merge F15 installer with F2 recovery, legacy unit verification and isolated CI
1410230 e0b28ce 8a9bb49 Merge branch 'fix/linux-tun-firewall' into integration/desktop-alpha
2a7e4a4 1410230 5684d6a Merge branch 'fix/profile-switch' into integration/desktop-alpha
be5e0ca 2a7e4a4 c783fcb Merge branch 'alpha/windows-job' into integration/desktop-alpha
cc96f16 be5e0ca refactor(profile): share validated outbound, DNS and routing generation across runtimes
f84361c cc96f16 ci(windows): verify Flutter SDK extraction with the inbox ZIP reader
f05a111 f84361c 91ae957 Merge branch 'alpha/desktop-pack' into integration/desktop-alpha
7830603 f05a111 0d291c0 Merge branch 'alpha/vm-cycle' into integration/desktop-alpha
9272e48 7830603 b9eccde Merge branch 'alpha/mobile-flutter' into integration/desktop-alpha
7ed16ad 9272e48 77015f2 Merge branch 'alpha/network-qa' into integration/desktop-alpha
d539ac5 7ed16ad test(profile): name fields in shared route rule fixtures for go vet
8027c4a d539ac5 ced075f Merge branch 'alpha/windows-runtime' into integration/desktop-alpha
5dd7578 8027c4a 587ef24 Merge branch 'alpha/android-fixture' into integration/desktop-alpha
97bc01e 5dd7578 369a1e2 Merge branch 'alpha/desktop-ux' into integration/desktop-alpha
53936d0 97bc01e feat(android): build a pinned libbox engine with protected JNI sockets and shared profile validation
20e4c8f 53936d0 151ead3 Merge branch 'alpha/android-ci' into integration/desktop-alpha
6edea57 20e4c8f 03b9ffd Merge branch 'alpha/linux-gui-vm' into integration/desktop-alpha
461734e 6edea57 feat(android): run the mobile client through VpnService with foreground, consent and recovery
a37b93f 461734e 284a4ad Merge branch 'alpha/mobile-recovery-ux' into integration/desktop-alpha
13c824f a37b93f fix(android): resolve VPN permission against the activity and read atomic session files on API 26+
07a5c56 13c824f 38905dc Merge branch 'alpha/android-transports' into integration/desktop-alpha
d550b18 07a5c56 ci(android): use platform-tools instead of the removed SDK tools package
92d703f d550b18 fix(android): open the private libbox cache and publish the selected physical link before dialing
14518dc 92d703f 10b3b5d Merge branch 'alpha/android-e2e' into integration/desktop-alpha
b101cba 14518dc fix(android): stop the old gVisor reader and reuse one TUN across network and profile changes
8f56826 b101cba test(android): verify Wi-Fi recovery and read the complete Vision response before closing stdin
aacc02a 8f56826 docs: map supported features, test evidence, ownership and release gates in both desktop packages
cc2400e aacc02a fix(android): guard system restore and keep command errors visible across status polls
4a65699 cc2400e fix(linux): load bundled plugins relative to their directory and check RUNPATH in CI
04a9b52 4a65699 fix(profiles): import and export VMess UUID URIs accepted by the shared core
454d4f9 04a9b52 test(android): verify live Vision traffic through Wi-Fi and cellular handovers
de65801 454d4f9 02b2f7f Merge branch 'alpha/linux-restart' into integration/desktop-alpha
93238db de65801 b36d96e Merge branch 'alpha/windows-feedback' into integration/desktop-alpha
483ba86 93238db 6829888 Merge branch 'alpha/active-profile' into integration/desktop-alpha
36ba90f 483ba86 docs: record desktop service checks, session identity and integration history
9003bb6 36ba90f ci(windows): exercise the exact packaged binaries in isolated Job and Wintun tests
a085e52 9003bb6 test(windows): wait for the connected route before probing Wintun
21639a4 a085e52 fix(daemon): reserve distinct core and XHTTP ports and probe the SOCKS5 handshake
2bb2204 21639a4 6bdc717 Merge live Vision and XHTTP switch regression checks
```
