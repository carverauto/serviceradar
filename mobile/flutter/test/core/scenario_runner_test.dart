import 'dart:convert';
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

  test('runs every scenario registered for mobile parity', () {
    final manifest =
        jsonDecode(File('../features.json').readAsStringSync()) as Map;
    final registered = (manifest['features'] as List)
        .expand((feature) => (feature['scenarios'] as List).cast<String>())
        .toSet();
    expect(scenarioFiles, unorderedEquals(registered));
  });

  final runner = ScenarioRunner(contractsDir: contractsDir);

  for (final name in scenarioFiles) {
    test('scenario $name passes', () async {
      await runner.runFile(name);
    });
  }
}
