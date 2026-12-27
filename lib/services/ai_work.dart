enum AiWork {
  subtitles('Dịch phụ đề'),
  revision('Dịch lại phụ đề'),
  imported('Dịch phụ đề từ file'),
  summary('Tóm tắt bối cảnh'),
  title('Làm tiêu đề'),
  tags('Làm tag, thể loại và diễn viên'),
  review('Tự kiểm bản dịch'),
  page('Dịch trang web'),
  language('Nhận diện ngôn ngữ file');

  const AiWork(this.label);
  final String label;
}

/// Missing profiles inherit the existing translation or summary settings.
class AiWorkProfile {
  const AiWorkProfile({
    required this.provider,
    required this.model,
    this.fallbackProvider = '',
    this.fallbackModel = '',
    this.requestsPerMinute = 0,
    this.prompt = '',
  });

  final String provider, model, fallbackProvider, fallbackModel, prompt;
  final int requestsPerMinute;

  Map<String, Object> toJson() => {
    'provider': provider,
    'model': model,
    'fallbackProvider': fallbackProvider,
    'fallbackModel': fallbackModel,
    'rpm': requestsPerMinute,
    'prompt': prompt,
  };

  static AiWorkProfile? fromJson(Object? json) {
    if (json is! Map) return null;
    String field(String key) => (json[key] as String? ?? '').trim();
    final provider = field('provider');
    final model = field('model');
    if (provider.isEmpty || model.isEmpty) return null;
    return AiWorkProfile(
      provider: provider,
      model: model,
      fallbackProvider: field('fallbackProvider'),
      fallbackModel: field('fallbackModel'),
      requestsPerMinute: (json['rpm'] as int? ?? 0).clamp(0, 6000),
      prompt: field('prompt'),
    );
  }
}
