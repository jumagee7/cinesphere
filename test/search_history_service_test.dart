import 'package:cinesphere/core/services/search_history_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
      'remembers recent searches, moves duplicates to the top, and trims input',
      () async {
    await SearchHistoryService.remember('  Dune   Part Two ');
    await SearchHistoryService.remember('Arrival');
    final searches = await SearchHistoryService.remember('dune part two');

    expect(searches, ['dune part two', 'Arrival']);
    expect(await SearchHistoryService.load(), searches);
  });

  test('keeps only the five most recent non-empty searches', () async {
    for (var index = 1; index <= 6; index++) {
      await SearchHistoryService.remember('Search $index');
    }

    expect(await SearchHistoryService.remember('   '), [
      'Search 6',
      'Search 5',
      'Search 4',
      'Search 3',
      'Search 2',
    ]);
  });
}
