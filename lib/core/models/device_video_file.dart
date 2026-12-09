class DeviceVideoFile {
  final int id;
  final String uri;
  final String displayName;
  final String relativePath;
  final int sizeBytes;
  final int durationMs;

  const DeviceVideoFile({
    required this.id,
    required this.uri,
    required this.displayName,
    required this.relativePath,
    required this.sizeBytes,
    required this.durationMs,
  });

  factory DeviceVideoFile.fromMap(Map<Object?, Object?> map) {
    final id = map['id'];
    final uri = map['uri'];
    final displayName = map['displayName'];
    final relativePath = map['relativePath'];
    if (id is! num ||
        uri is! String ||
        !uri.startsWith('content://') ||
        displayName is! String ||
        relativePath is! String) {
      throw const FormatException('Invalid video entry returned by MediaStore');
    }

    return DeviceVideoFile(
      id: id.toInt(),
      uri: uri,
      displayName: displayName,
      relativePath: relativePath,
      sizeBytes: (map['sizeBytes'] as num?)?.toInt() ?? 0,
      durationMs: (map['durationMs'] as num?)?.toInt() ?? 0,
    );
  }
}
