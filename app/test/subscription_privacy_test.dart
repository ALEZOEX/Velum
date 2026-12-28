import 'package:flutter_test/flutter_test.dart';
import 'package:velum/subscription_privacy.dart';

void main() {
  test('diagnostics retain only known text, HTTP status and row counts', () {
    const secret = 'https://example.invalid/path?auth=private';
    for (final safe in [
      'Сервер вернул неполный ответ подписки.',
      'Подписка вернула HTTP 302. Перенаправления отключены.',
      profileFileTooLargeMessage,
      'Обновление получило меньше серверов (2 вместо 5). Проверьте ответ подписки.',
      'Провайдер не вернул JSON Xray. Проверьте поддержку полного списка.',
    ]) {
      expect(safeSubscriptionReviewMessage(safe), safe);
    }
    for (final unsafe in [
      secret,
      '$profileFileTooLargeMessage $secret',
      'Сервер вернул неполный ответ подписки. $secret',
      'Обновление получило меньше серверов (2 вместо 5). Проверьте ответ подписки. $secret',
      'Authorization: Bearer private',
    ]) {
      expect(safeSubscriptionReviewMessage(unsafe), isNull);
    }
    expect(
      safeSubscriptionReviewMessage(
        'Импорт отменён. Некорректная запись 2 из 4. $secret',
      ),
      'Импорт отменён. Некорректная запись 2 из 4. Проверьте протокол и формат ссылки.',
    );
    expect(
      safeSubscriptionReviewMessage(
        'Импорт отменён. JSON-профиль 2 из 4 содержит $secret',
      ),
      'JSON-профиль 2 из 4 несовместим с Velum.',
    );
  });
}
