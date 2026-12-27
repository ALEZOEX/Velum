# Проверка category-ads и win-spy от 27 декабря 2026 года

Оба файла взяты из [geo/geosite в MetaCubeX/meta-rules-dat](https://github.com/MetaCubeX/meta-rules-dat/tree/45a96d80ce08dff8da0a4b8e3832ca5c6ebf0088/geo/geosite).
Пересчитаны идентификаторы закреплённого коммита
`45a96d80ce08dff8da0a4b8e3832ca5c6ebf0088`, деревьев от корня до
`geo/geosite` и обоих файлов. Коммит без подписи. Проверка подтверждает
совпадение с выбранной ревизией. SHA-256 и размеры исходных JSON сверены
с [каталогом](../daemon/geodata/catalog.go).

| Файл | Git blob | Байт | Записей |
| --- | --- | ---: | ---: |
| category-ads.json | `16f62e4e9543ae141ef2680d9d001db32dd9785c` | 25 014 | 858 |
| win-spy.json | `908bc3671d47e058c19f1a40b0ee656da5bd12e3` | 12 516 | 327 |

В каждом файле одно правило формата 2. В category-ads есть 161 точное имя
(например, `analytics.google.com`), 696 суффиксов (включая `doubleclick.net`)
и одно регулярное выражение для имён вида `speed.coe.ad.us.prod.hosts.ooklaserver.net`.
Выражение разрешено только для category-ads. В win-spy все 327 записей —
суффиксы. Помимо `telemetry.microsoft.com`, в списке есть `msedge.net`
и `presence.teams.live.com`. Блокировка может затронуть сервисы Microsoft.

Для повтора из каталога `daemon` укажите в `VELUM_GEO_SNAPSHOTS`
абсолютный путь к [снимку всех 47 файлов](geodata.md#автономная-проверка-снимков).

```sh
go test -race -count=1 -tags geo_review \
  -run '^(TestCatalog|TestCategoryAdsScalarRegex|TestApprovedExpressionsStayBoundToDataset|TestReviewedSnapshots|TestCatalogExpansion|TestImportReviewedFiles|TestReviewedCatalogBundle)$' \
  ./geodata ./internal/geoexport
```
