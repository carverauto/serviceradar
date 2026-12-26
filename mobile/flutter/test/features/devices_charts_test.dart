import 'package:fl_chart/fl_chart.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:serviceradar_mobile/core/models/device.dart';
import 'package:serviceradar_mobile/features/devices/devices.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

Widget _wrap(Widget child) => MaterialApp(
  theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
  home: child,
);

void _usePhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(1170, 2532);
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

List<PortSeriesPoint> _buildSyntheticPortSeries({
  required DateTime start,
  required Duration step,
}) => <PortSeriesPoint>[
  PortSeriesPoint(timestamp: start, inBps: 24.5e6, outBps: 12.0e6),
  PortSeriesPoint(timestamp: start.add(step), inBps: 118.0e6, outBps: 64.0e6),
  PortSeriesPoint(
    timestamp: start.add(step * 2),
    inBps: 42.8e6,
    outBps: 19.4e6,
  ),
];

class _RangeScriptedDataSource extends DevicesDataSource {
  _RangeScriptedDataSource({required this.seriesForRange});

  final List<PortSeriesPoint> Function(PortTimeRange range) seriesForRange;

  @override
  Future<DeviceFleetSnapshot> loadFleet({required DateTime now}) =>
      throw UnimplementedError();

  @override
  Future<List<DeviceRecord>> searchDevices(
    String query, {
    int limit = maxVisibleDeviceRows,
  }) => throw UnimplementedError();

  @override
  Future<DeviceDetailData> loadDeviceDetail(
    String deviceUid, {
    PortTimeRange range = PortTimeRange.last24h,
  }) => throw UnimplementedError();

  @override
  Future<List<DeviceMeasure>> loadDeviceMeasures(
    String deviceUid, {
    required PortTimeRange range,
  }) => throw UnimplementedError();

  @override
  Future<List<PortSeriesPoint>> loadPortSeries(
    String deviceUid,
    InterfaceRecord port, {
    required PortTimeRange range,
  }) async => seriesForRange(range);
}

void main() {
  group('device chart formatters', () {
    test('formatBitrate covers zero, non-finite, bps, Kbps, Mbps, Gbps', () {
      expect(formatBitrate(0), '0');
      expect(formatBitrate(double.nan), '0');
      expect(formatBitrate(double.infinity), '0');
      expect(formatBitrate(512.4), '512 bps');
      expect(formatBitrate(999), '999 bps');
      expect(formatBitrate(1500), '1.5 Kbps');
      expect(formatBitrate(24000), '24 Kbps');
      expect(formatBitrate(120400), '120 Kbps');
      expect(formatBitrate(42.8e6), '42.8 Mbps');
      expect(formatBitrate(64e6), '64 Mbps');
      expect(formatBitrate(118.4e6), '118 Mbps');
      expect(formatBitrate(1.24e9), '1.2 Gbps');
      expect(formatBitrate(10e9), '10 Gbps');
      expect(formatBitrate(120.4e9), '120 Gbps');
    });

    test(
      'formatMetricAxisValue handles bps, %, ms, B/s, and compact units',
      () {
        expect(formatMetricAxisValue(0, unit: 'bps'), '0');
        expect(formatMetricAxisValue(42.8e6, unit: 'bps'), '42.8 Mbps');
        expect(formatMetricAxisValue(2.5e9, unit: 'bits/s'), '2.5 Gbps');

        expect(formatMetricAxisValue(0, unit: '%'), '0.0%');
        expect(formatMetricAxisValue(7.4, unit: '%'), '7.4%');
        expect(formatMetricAxisValue(42.6, unit: '%'), '43%');
        expect(formatMetricAxisValue(100, unit: '%'), '100%');

        expect(formatMetricAxisValue(0, unit: 'ms'), '0.0 ms');
        expect(formatMetricAxisValue(12.4, unit: 'ms'), '12.4 ms');
        expect(formatMetricAxisValue(145.6, unit: 'ms'), '146 ms');

        expect(formatMetricAxisValue(0, unit: 'B/s'), '0 B/s');
        expect(formatMetricAxisValue(512, unit: 'B/s'), '512 B/s');
        expect(formatMetricAxisValue(4.2e3, unit: 'B/s'), '4.2 KB/s');
        expect(formatMetricAxisValue(18.5e6, unit: 'B/s'), '18.5 MB/s');
        expect(formatMetricAxisValue(120e9, unit: 'B/s'), '120 GB/s');

        expect(formatMetricAxisValue(1500), '1.5k');
        expect(formatMetricAxisValue(2.4e6, unit: 'pps'), '2.4M pps');
        expect(formatMetricAxisValue(1.2e9, unit: 'pkts'), '1.2B pkts');
        expect(formatMetricAxisValue(42, unit: 'errs'), '42 errs');
        expect(formatMetricAxisValue(double.nan, unit: '%'), '0');
      },
    );

    test(
      'formatChartTimestamp switches between HH:mm and MMM d in local time',
      () {
        final ts = DateTime.utc(2026, 6, 15, 14, 30);
        final local = ts.toLocal();
        expect(
          formatChartTimestamp(ts, multiDay: false),
          DateFormat('HH:mm').format(local),
        );
        expect(
          formatChartTimestamp(ts, multiDay: true),
          DateFormat('MMM d').format(local),
        );
        expect(
          formatChartTooltipTimestamp(ts, multiDay: true),
          DateFormat('MMM d HH:mm').format(local),
        );
      },
    );
  });

  group('PortDetailScreen chart upgrades', () {
    const port = InterfaceRecord(
      deviceId: 'sw-01',
      interfaceUid: 'if-1',
      ifIndex: 1,
      ifName: 'xe-0/0/1',
      ifAdminStatus: 1,
      ifOperStatus: 1,
    );

    testWidgets(
      'renders Y-axis bitrates, X-axis timestamps, legend stats, direction filtering, and formatted tooltips',
      (tester) async {
        _usePhoneViewport(tester);
        final start = DateTime.utc(2026, 6, 15, 12, 0);
        final hourSeries = _buildSyntheticPortSeries(
          start: start,
          step: const Duration(minutes: 30),
        );
        final weekStart = DateTime.utc(2026, 6, 8, 12, 0);
        final weekSeries = _buildSyntheticPortSeries(
          start: weekStart,
          step: const Duration(days: 3, hours: 12),
        );

        final source = _RangeScriptedDataSource(
          seriesForRange: (range) =>
              range == PortTimeRange.last7d ? weekSeries : hourSeries,
        );

        await tester.pumpWidget(
          _wrap(
            PortDetailScreen(
              deviceUid: 'sw-01',
              deviceName: 'core-sw-01.example.invalid',
              classifiedPort: const ClassifiedPort(port: port),
              initialSeries: hourSeries,
              dataSource: source,
              now: start.add(const Duration(hours: 1)),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Legend shows both In and Out with current and peak formatted bitrates.
        expect(
          find.byKey(const ValueKey<String>('port_legend_in')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('port_legend_out')),
          findsOneWidget,
        );
        expect(find.textContaining('42.8 Mbps'), findsOneWidget);
        expect(find.textContaining('peak 118 Mbps'), findsOneWidget);
        expect(find.textContaining('19.4 Mbps'), findsOneWidget);
        expect(find.textContaining('peak 64 Mbps'), findsOneWidget);

        // X-axis renders local HH:mm start and end timestamps.
        expect(
          find.text(
            formatChartTimestamp(hourSeries.first.timestamp, multiDay: false),
          ),
          findsOneWidget,
        );
        expect(
          find.text(
            formatChartTimestamp(hourSeries.last.timestamp, multiDay: false),
          ),
          findsOneWidget,
        );

        // Y-axis titles enabled with reservedSize 58 and bottomTitles reservedSize 22.
        final lineChart = tester.widget<LineChart>(find.byType(LineChart));
        final data = lineChart.data;
        expect(data.titlesData.leftTitles.sideTitles.showTitles, isTrue);
        expect(data.titlesData.leftTitles.sideTitles.reservedSize, 58);
        expect(data.titlesData.bottomTitles.sideTitles.showTitles, isTrue);
        expect(data.titlesData.bottomTitles.sideTitles.reservedSize, 22);
        expect(data.lineBarsData.length, 2);
        expect(data.lineBarsData[0].belowBarData.show, isTrue);
        expect(data.lineBarsData[1].belowBarData.show, isTrue);

        // Touch tooltip uses Shift ink background and formats timestamp + bitrates.
        expect(data.lineTouchData.enabled, isTrue);
        expect(data.lineTouchData.handleBuiltInTouches, isTrue);
        final tooltip = data.lineTouchData.touchTooltipData;
        expect(tooltip.fitInsideHorizontally, isTrue);
        expect(tooltip.fitInsideVertically, isTrue);
        final palette = ShiftPalette.fromBrightness(
          Brightness.light,
          TargetPlatform.iOS,
        );
        final touched = <LineBarSpot>[
          LineBarSpot(data.lineBarsData[0], 0, data.lineBarsData[0].spots[1]),
          LineBarSpot(data.lineBarsData[1], 1, data.lineBarsData[1].spots[1]),
        ];
        expect(tooltip.getTooltipColor(touched.first), palette.colors.ink);
        final items = tooltip.getTooltipItems(touched);
        expect(items.length, 2);
        final firstText = items[0]!.children!
            .map((c) => c.toPlainText())
            .join();
        final secondText = items[1]!.children!
            .map((c) => c.toPlainText())
            .join();
        expect(
          firstText,
          contains(
            formatChartTooltipTimestamp(
              hourSeries[1].timestamp,
              multiDay: false,
            ),
          ),
        );
        expect(firstText, contains('In: 118 Mbps'));
        expect(secondText, 'Out: 64 Mbps');

        // Y-axis renders '0' and formatted Mbps labels.
        expect(find.text('0'), findsOneWidget);
        expect(find.text(formatBitrate(data.maxY)), findsOneWidget);

        // Switch direction to In -> hides Out legend and keeps only 1 bar.
        await tester.tap(find.byKey(const ValueKey<String>('port_dir_In')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('port_legend_in')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('port_legend_out')),
          findsNothing,
        );
        expect(
          tester
              .widget<LineChart>(find.byType(LineChart))
              .data
              .lineBarsData
              .length,
          1,
        );

        // Switch direction to Out -> hides In legend and tooltip labels bar 0 as Out.
        await tester.tap(find.byKey(const ValueKey<String>('port_dir_Out')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('port_legend_in')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey<String>('port_legend_out')),
          findsOneWidget,
        );
        final outData = tester.widget<LineChart>(find.byType(LineChart)).data;
        expect(outData.lineBarsData.length, 1);
        final outItems = outData.lineTouchData.touchTooltipData.getTooltipItems(
          <LineBarSpot>[
            LineBarSpot(
              outData.lineBarsData[0],
              0,
              outData.lineBarsData[0].spots[2],
            ),
          ],
        );
        final outTooltipText = outItems[0]!.children!
            .map((c) => c.toPlainText())
            .join();
        expect(outTooltipText, contains('Out: 19.4 Mbps'));
        expect(outTooltipText, isNot(contains('In:')));

        // Switch range to 7d -> X-axis switches to MMM d format.
        await tester.tap(find.byKey(const ValueKey<String>('port_range_7d')));
        await tester.pumpAndSettle();
        expect(
          find.text(
            formatChartTimestamp(weekSeries.first.timestamp, multiDay: true),
          ),
          findsOneWidget,
        );
        expect(
          find.text(
            formatChartTimestamp(weekSeries.last.timestamp, multiDay: true),
          ),
          findsOneWidget,
        );
      },
    );
  });

  group('DeviceDetailScreen metric chart upgrades', () {
    testWidgets(
      'renders formatted Y-axis ticks, X-axis time window labels, and formatted tooltips',
      (tester) async {
        _usePhoneViewport(tester);
        final now = DateTime.utc(2026, 6, 15, 16, 0);
        const device = DeviceRecord(
          uid: 'srv-01',
          hostname: 'app-srv-01.example.invalid',
          ip: '192.0.2.20',
          deviceType: 'server',
          availabilityState: 'available',
        );
        const detail = DeviceDetailData(
          device: device,
          measures: <DeviceMeasure>[
            DeviceMeasure(
              label: 'CPU',
              value: '37',
              unit: '%',
              samples: <double>[20, 48, 37],
            ),
            DeviceMeasure(
              label: 'Memory',
              value: '64',
              unit: '%',
              samples: <double>[58, 61, 64],
            ),
          ],
        );

        await tester.pumpWidget(
          _wrap(
            DeviceDetailScreen(device: device, initialDetail: detail, now: now),
          ),
        );
        await tester.pumpAndSettle();

        final chartBox = tester.getSize(
          find.byKey(const ValueKey<String>('device_metrics_chart')),
        );
        expect(chartBox.height, 156);

        final lineChart = tester.widget<LineChart>(find.byType(LineChart));
        final data = lineChart.data;
        expect(data.titlesData.leftTitles.sideTitles.showTitles, isTrue);
        expect(data.titlesData.leftTitles.sideTitles.reservedSize, 52);
        expect(data.titlesData.bottomTitles.sideTitles.showTitles, isTrue);
        expect(data.titlesData.bottomTitles.sideTitles.reservedSize, 20);

        // Y-axis renders percentage ticks.
        expect(find.text('0.0%'), findsOneWidget);
        expect(
          find.text(formatMetricAxisValue(data.maxY, unit: '%')),
          findsOneWidget,
        );

        // X-axis renders start (24h ago), midpoint, and 'now'.
        final start = now.subtract(PortTimeRange.last24h.duration);
        final mid = now.subtract(const Duration(hours: 12));
        expect(
          find.text(formatChartTimestamp(start, multiDay: false)),
          findsWidgets,
        );
        expect(
          find.text(formatChartTimestamp(mid, multiDay: false)),
          findsOneWidget,
        );
        expect(find.text('now'), findsOneWidget);

        // Tooltip formats series name and unit instead of raw float.
        final tooltip = data.lineTouchData.touchTooltipData;
        expect(tooltip.fitInsideHorizontally, isTrue);
        expect(tooltip.fitInsideVertically, isTrue);
        final touched = <LineBarSpot>[
          LineBarSpot(data.lineBarsData[0], 0, data.lineBarsData[0].spots[2]),
          LineBarSpot(data.lineBarsData[1], 1, data.lineBarsData[1].spots[2]),
        ];
        final items = tooltip.getTooltipItems(touched);
        expect(items[0]!.text, 'CPU: 37%');
        expect(items[1]!.text, 'Memory: 64%');
      },
    );
  });
}
