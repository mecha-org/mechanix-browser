import 'package:flutter_test/flutter_test.dart';
import 'package:mechanix_browser/core/utils/helpers.dart';

void main() {
  group('isCompleteUrl', () {
    test('accepts full URLs, including ones with a fragment', () {
      expect(isCompleteUrl('https://example.com'), isTrue);
      expect(isCompleteUrl('http://localhost:8765/long.html#auto'), isTrue);
      expect(isCompleteUrl('https://example.com/a?b=1#top'), isTrue);
      expect(isCompleteUrl('  https://example.com  '), isTrue);
    });

    test('accepts host-less schemes that load directly', () {
      expect(isCompleteUrl('about:blank'), isTrue);
      expect(isCompleteUrl('file:///home/mecha/long.html'), isTrue);
      expect(isCompleteUrl('data:text/html,hi'), isTrue);
    });

    test('rejects bare hosts and search text', () {
      expect(isCompleteUrl('example.com'), isFalse);
      expect(isCompleteUrl('localhost:8765/long.html'), isFalse);
      expect(isCompleteUrl('flutter widgets'), isFalse);
      expect(isCompleteUrl('javascript:alert(1)'), isFalse);
      expect(isCompleteUrl(''), isFalse);
    });
  });
}
