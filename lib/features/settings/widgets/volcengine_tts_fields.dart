import 'package:flutter/material.dart';

import '../../../core/services/tts/network_tts.dart';
import '../../../l10n/app_localizations.dart';
import 'voice_service_widgets.dart';

/// The two versions have different catalogs. Only custom voices need a text field.
class VolcengineTtsFields extends StatelessWidget {
  const VolcengineTtsFields({
    super.key,
    required this.desktop,
    required this.model,
    required this.baseUrl,
    required this.voiceId,
    required this.customVoiceField,
    required this.onChanged,
  });

  final bool desktop;
  final TextEditingController model;
  final TextEditingController baseUrl;
  final TextEditingController voiceId;
  final Widget customVoiceField;
  final VoidCallback onChanged;

  static String? validationError(
    AppLocalizations l10n, {
    required String model,
    required String baseUrl,
    required String voiceId,
  }) {
    if (baseUrl.trim().isNotEmpty &&
        !VolcengineTtsOptions.validBaseUrl(baseUrl)) {
      return l10n.ttsServicesBaseUrlInvalid;
    }
    if (VolcengineTtsModel.byId(model)?.acceptsVoice(voiceId) != true) {
      return l10n.ttsServicesVoiceIdInvalid;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final version = VolcengineTtsModel.byId(model.text)!;
    final preset = version.voices.containsKey(voiceId.text) ? voiceId.text : '';
    final row = desktop
        ? VoiceServiceSelectRow<String>.new
        : VoiceServiceMobileSelectRow<String>.new;
    return Column(
      children: [
        row(
          label: l10n.ttsServicesFieldModelLabel,
          value: version.id,
          options: VolcengineTtsModel.values.map((v) => v.id).toList(),
          labelFor: (id) =>
              id == VolcengineTtsModel.v3.id ? 'Seed TTS 3.0' : 'Seed TTS 2.0',
          onSelected: (id) {
            if (id == version.id) return;
            final next = VolcengineTtsModel.byId(id)!;
            if (version.usesDefaultBaseUrl(baseUrl.text)) {
              baseUrl.text = next.baseUrl;
            }
            model.text = next.id;
            voiceId.text = next.defaultVoiceId;
            onChanged();
          },
        ),
        if (desktop) const SizedBox(height: 6),
        row(
          label: l10n.ttsServicesFieldVoiceLabel,
          value: preset,
          options: [...version.voices.keys, ''],
          labelFor: (id) =>
              l10n.ttsServicesVolcengineVoice(version.voices[id] ?? ''),
          onSelected: (id) {
            if (id == preset) return;
            voiceId.text = id;
            onChanged();
          },
        ),
        if (preset.isEmpty) customVoiceField,
      ],
    );
  }
}
