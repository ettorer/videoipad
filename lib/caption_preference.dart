class CaptionPreference {
  const CaptionPreference({
    required this.off,
    this.language,
    this.title,
  });

  final bool off;
  final String? language;
  final String? title;

  bool get isEmpty =>
      !off &&
      (language == null || language!.trim().isEmpty) &&
      (title == null || title!.trim().isEmpty);
}

class CaptionTrackChoice {
  const CaptionTrackChoice({
    required this.id,
    this.language,
    this.title,
  });

  final String id;
  final String? language;
  final String? title;
}

CaptionTrackChoice? matchCaptionTrack(
  CaptionPreference preference,
  List<CaptionTrackChoice> tracks,
) {
  if (preference.off || preference.isEmpty) {
    return null;
  }

  final language = preference.language?.trim().toLowerCase();
  if (language != null && language.isNotEmpty) {
    for (final track in tracks) {
      if ((track.language ?? '').trim().toLowerCase() == language) {
        return track;
      }
    }
  }

  final title = preference.title?.trim().toLowerCase();
  if (title != null && title.isNotEmpty) {
    for (final track in tracks) {
      if ((track.title ?? '').trim().toLowerCase() == title) {
        return track;
      }
    }
  }

  return null;
}
