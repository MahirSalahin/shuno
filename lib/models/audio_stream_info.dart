class AudioStreamInfo {
  const AudioStreamInfo({
    required this.url,
    required this.contentLength,
    required this.contentType,
    required this.fileExtension,
  });

  final Uri url;
  final int contentLength;
  final String contentType;
  final String fileExtension;
}
