import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/network/api_auth.dart';
import '../../core/network/http_transport.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'fieldsurvey_channel.dart';

/// Maps a failure while resolving or using the bearer token to a result.
FieldSurveyActionResult fieldSurveyErrorResult(Object error) {
  if (error is MobileHttpException &&
      error.kind == MobileHttpErrorKind.httpStatus &&
      error.statusCode == 401) {
    return const FieldSurveyActionResult(
      ok: false,
      message: 'Your session has ended. Sign in again.',
    );
  }
  return FieldSurveyActionResult(
    ok: false,
    message: error is MobileHttpException
        ? error.userMessage
        : 'Something went wrong. Try again.',
  );
}

/// Shift UI screen for FieldSurvey LiDAR readiness, local surveys, capture
/// launcher, and upload status. Resolves the active app bearer token per action
/// and passes it to [FieldSurveyChannel] without storing credentials.
class FieldSurveyScreen extends StatefulWidget {
  const FieldSurveyScreen({
    super.key,
    required this.channel,
    required this.serverUrl,
    required this.auth,
  });

  final FieldSurveyChannel channel;
  final Uri serverUrl;
  final ApiAuth auth;

  @override
  State<FieldSurveyScreen> createState() => _FieldSurveyScreenState();
}

class _FieldSurveyScreenState extends State<FieldSurveyScreen> {
  FieldSurveyCapability? _capability;
  List<LocalSurveySummary> _surveys = const [];
  bool _loading = true;
  bool _starting = false;
  final Set<String> _uploadingIds = {};
  String? _statusMessage;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    setState(() => _loading = true);
    final capability = await widget.channel.checkCapability();
    final surveys = capability.supported
        ? await widget.channel.listLocalSurveys()
        : const <LocalSurveySummary>[];
    if (!mounted) return;
    setState(() {
      _capability = capability;
      _surveys = surveys;
      _loading = false;
    });
  }

  Future<FieldSurveyActionResult> _withToken(
    Future<FieldSurveyActionResult> Function(String token) action,
  ) async {
    try {
      return await widget.auth.run(action);
    } on Object catch (error) {
      return fieldSurveyErrorResult(error);
    }
  }

  Future<void> _startCapture() async {
    if (_starting) return;
    setState(() {
      _starting = true;
      _statusMessage = null;
    });
    final result = await _withToken(
      (token) => widget.channel.startSurvey(
        serverUrl: widget.serverUrl,
        bearerToken: token,
      ),
    );
    if (!mounted) return;
    setState(() {
      _starting = false;
      _statusMessage =
          result.message ??
          (result.ok ? 'Survey capture started.' : 'Could not start capture.');
    });
    if (result.ok) {
      await _refresh();
    }
  }

  Future<void> _uploadSurvey(LocalSurveySummary survey) async {
    if (!_uploadingIds.add(survey.id)) return;
    setState(() => _statusMessage = null);
    final result = await _withToken(
      (token) => widget.channel.uploadSurvey(
        surveyId: survey.id,
        serverUrl: widget.serverUrl,
        bearerToken: token,
      ),
    );
    if (!mounted) return;
    setState(() {
      _uploadingIds.remove(survey.id);
      _statusMessage =
          result.message ??
          (result.ok
              ? 'Uploaded "${survey.title}".'
              : 'Could not upload "${survey.title}".');
    });
    if (result.ok) {
      await _refresh();
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: Column(
        children: <Widget>[
          SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.small,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: Row(
                children: <Widget>[
                  ShiftCircleButton(
                    icon: Icons.chevron_left_rounded,
                    tooltip: 'Back',
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                  const SizedBox(width: ShiftSpacing.medium),
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text(
                        'FieldSurvey',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.narrow.pageTitle.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Expanded(
            child: _loading
                ? ListView(
                    padding: const EdgeInsets.all(ShiftSpacing.side),
                    children: <Widget>[
                      ShiftSkeleton.block(height: 96),
                      const SizedBox(height: ShiftSpacing.medium),
                      ShiftSkeleton.block(height: 56),
                    ],
                  )
                : RefreshIndicator(
                    onRefresh: _refresh,
                    child: ListView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: const EdgeInsets.only(
                        bottom: ShiftSpacing.xlarge,
                      ),
                      children: <Widget>[
                        _CapabilityCard(
                          capability:
                              _capability ??
                              const FieldSurveyCapability(
                                supported: false,
                                hasLidar: false,
                                reason:
                                    FieldSurveyCapability.lidarRequiredMessage,
                              ),
                          starting: _starting,
                          onStart: _startCapture,
                        ),
                        if (_statusMessage != null)
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: ShiftSpacing.side,
                              vertical: ShiftSpacing.small,
                            ),
                            child: Text(
                              _statusMessage!,
                              style: ShiftTypography.detail.toTextStyle(
                                color: palette.colors.muted,
                                platform: palette.platform,
                              ),
                            ),
                          ),
                        if (_capability?.supported == true) ...<Widget>[
                          const ShiftSectionHeader(title: 'Local surveys'),
                          if (_surveys.isEmpty)
                            const Padding(
                              padding: EdgeInsets.all(ShiftSpacing.side),
                              child: ShiftEmptyView(
                                title: 'No local surveys yet',
                                message: 'Start a LiDAR capture to record signal samples and upload them to ServiceRadar.',
                                icon: Icons.radar_rounded,
                              ),
                            )
                          else
                            for (
                              var i = 0;
                              i < _surveys.length;
                              i++
                            ) ...<Widget>[
                              if (i > 0) const ShiftHairlineDivider(),
                              _LocalSurveyRow(
                                survey: _surveys[i],
                                uploading: _uploadingIds.contains(
                                  _surveys[i].id,
                                ),
                                onUpload: () =>
                                    unawaited(_uploadSurvey(_surveys[i])),
                              ),
                            ],
                        ],
                      ],
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

class _CapabilityCard extends StatelessWidget {
  const _CapabilityCard({
    required this.capability,
    required this.starting,
    required this.onStart,
  });

  final FieldSurveyCapability capability;
  final bool starting;
  final VoidCallback onStart;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final statusToken = capability.supported
        ? palette.status.ok
        : palette.status.unknown;

    return Padding(
      padding: const EdgeInsets.all(ShiftSpacing.side),
      child: Card(
        child: Padding(
          padding: const EdgeInsets.all(ShiftSpacing.medium),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(
                    capability.hasLidar
                        ? Icons.view_in_ar_rounded
                        : Icons.sensors_off_rounded,
                    color: statusToken.foreground,
                  ),
                  const SizedBox(width: ShiftSpacing.small),
                  Expanded(
                    child: Text(
                      capability.supported
                          ? 'LiDAR ready'
                          : 'Unavailable on this device',
                      style: ShiftTypography.heading.toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: ShiftSpacing.small),
              Text(
                capability.supported
                    ? 'Capture room geometry and wireless signal samples directly to your connected ServiceRadar server.'
                    : (capability.reason ??
                          FieldSurveyCapability.lidarRequiredMessage),
                style: ShiftTypography.detail.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
              if (capability.supported) ...<Widget>[
                const SizedBox(height: ShiftSpacing.medium),
                FilledButton.icon(
                  onPressed: starting ? null : onStart,
                  icon: const Icon(Icons.play_arrow_rounded),
                  label: Text(starting ? 'Starting...' : 'Start survey'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _LocalSurveyRow extends StatelessWidget {
  const _LocalSurveyRow({
    required this.survey,
    required this.uploading,
    required this.onUpload,
  });

  final LocalSurveySummary survey;
  final bool uploading;
  final VoidCallback onUpload;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final statusLabel = survey.uploaded
        ? 'Uploaded'
        : '${survey.sampleCount} samples';
    return Row(
      children: <Widget>[
        Expanded(
          child: ShiftRow(
            title: survey.title,
            subtitle: statusLabel,
            leading: Icon(
              survey.uploaded
                  ? Icons.cloud_done_outlined
                  : Icons.cloud_upload_outlined,
              color: survey.uploaded
                  ? palette.status.ok.foreground
                  : palette.colors.muted,
            ),
          ),
        ),
        if (!survey.uploaded)
          Padding(
            padding: const EdgeInsets.only(right: ShiftSpacing.small),
            child: OutlinedButton(
              onPressed: uploading ? null : onUpload,
              child: Text(uploading ? 'Uploading...' : 'Upload'),
            ),
          ),
      ],
    );
  }
}
