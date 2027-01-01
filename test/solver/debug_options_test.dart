import 'package:flutter_test/flutter_test.dart';
import 'package:pacman_roll/router.dart';

void main() {
  group('gameUriWithOptions', () {
    test('adds the level default seed when solver mode is enabled', () {
      final Uri uri = gameUriWithOptions(
        Uri.parse('/?level=6'),
        autoSolve: true,
      );

      expect(uri.queryParameters[autoSolveUrlKey], 'true');
      expect(uri.queryParameters[seedUrlKey], '1600');
    });

    test('updates an implicit default seed when changing levels', () {
      final Uri uri = gameUriWithOptions(
        Uri.parse('/?level=6&fastrun=true&seed=1600'),
        levelNum: 7,
      );

      expect(uri.queryParameters[levelUrlKey], '7');
      expect(uri.queryParameters[seedUrlKey], '1700');
    });

    test('preserves explicit and batch seeds', () {
      final Uri explicitSeed = gameUriWithOptions(
        Uri.parse('/?level=6&fastrun=true&seed=1900'),
        levelNum: 7,
      );
      final Uri batchSeed = gameUriWithOptions(
        Uri.parse('/?level=6&fastrun=true&seed=all'),
        levelNum: 7,
      );

      expect(explicitSeed.queryParameters[seedUrlKey], '1900');
      expect(batchSeed.queryParameters[seedUrlKey], 'all');
    });
  });
}
