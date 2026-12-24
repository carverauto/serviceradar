import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:serviceradar_mobile/core/scenario/scenario_runner.dart';

void main() {
  final contractsDir = Directory('../../contracts/mobile');
  final scenariosDir = Directory('../../contracts/mobile/scenarios');

  final scenarioFiles =
      scenariosDir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.json'))
          .map((f) => f.uri.pathSegments.last)
          .toList()
        ..sort();

  test('discovers all 15 staging scenarios', () {
    expect(scenarioFiles.length, 15);
  });

  final runner = ScenarioRunner(contractsDir: contractsDir);

  for (final name in scenarioFiles) {
    test('scenario $name passes', () async {
      await runner.runFile(name);
    });
  }
}
