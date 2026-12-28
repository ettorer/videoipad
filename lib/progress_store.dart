int? parseProgressMs(String? raw) {
  if (raw == null) {
    return null;
  }
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    return null;
  }
  return int.tryParse(trimmed);
}

String encodeProgressMs(int positionMs) => '$positionMs\n';
