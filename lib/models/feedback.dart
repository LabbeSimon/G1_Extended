import 'dart:convert';

/// What kind of message the user is sending.
enum FeedbackType {
  feature('feature', 'Feature request'),
  opinion('opinion', 'Opinion'),
  bug('bug', 'Bug');

  const FeedbackType(this.wire, this.label);

  /// The value the server expects.
  final String wire;
  final String label;

  static FeedbackType fromWire(String? value) => FeedbackType.values
      .firstWhere((t) => t.wire == value, orElse: () => FeedbackType.opinion);
}

/// The technical details a user may choose to attach.
///
/// Three lines and nothing else: no model, no identifier, no serial. Each
/// one is optional, and a missing one is simply not sent.
class FeedbackTechInfo {
  const FeedbackTechInfo({this.app, this.android, this.firmware});

  /// "1.2.4 (45)".
  final String? app;

  /// "Android 14 (SDK 34)".
  final String? android;

  /// "V 1.4.5", or one version per temple when they differ.
  final String? firmware;

  static const int maxFieldLength = 64;

  bool get isEmpty => app == null && android == null && firmware == null;

  Map<String, String> toJson() => {
        if (app != null) 'app': _clip(app!),
        if (android != null) 'android': _clip(android!),
        if (firmware != null) 'firmware': _clip(firmware!),
      };

  factory FeedbackTechInfo.fromJson(Map<String, dynamic> json) =>
      FeedbackTechInfo(
        app: json['app'] as String?,
        android: json['android'] as String?,
        firmware: json['firmware'] as String?,
      );

  static String _clip(String value) => value.length <= maxFieldLength
      ? value
      : value.substring(0, maxFieldLength);
}

/// One message, exactly as it goes to the server.
///
/// The proof of work is not part of it: it is solved, attached and thrown
/// away at each send attempt, so nothing about it is ever kept.
class FeedbackPayload {
  const FeedbackPayload({
    required this.id,
    required this.type,
    required this.message,
    required this.createdAt,
    this.rating,
    this.email,
    this.tech,
  });

  /// Random v4 UUID: lets the server store a retried message only once.
  final String id;
  final FeedbackType type;
  final String message;
  final DateTime createdAt;
  final int? rating;
  final String? email;
  final FeedbackTechInfo? tech;

  static const int schema = 1;

  /// Characters, as the user counts them on screen.
  static const int maxMessageLength = 2000;
  static const int maxEmailLength = 254;

  /// The server refuses anything bigger than 8 KiB; keep a margin for the
  /// proof of work (about 140 bytes) added at send time.
  static const int maxBodyBytes = 7900;

  /// Null when the message can be sent, otherwise what to tell the user.
  static String? messageError(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return 'Write a few words first.';
    if (text.runes.length > maxMessageLength) {
      return 'Keep it under $maxMessageLength characters.';
    }
    return null;
  }

  /// Null when the address is blank (it is optional) or plausible.
  ///
  /// Close to what the server's FILTER_VALIDATE_EMAIL accepts: ASCII, one
  /// @, a dotted domain. Anything stricter would only refuse real people.
  static String? emailError(String raw) {
    final email = raw.trim();
    if (email.isEmpty) return null;
    if (email.length > maxEmailLength || !_email.hasMatch(email)) {
      return 'That address does not look right. Leave it empty if you '
          'do not want a reply.';
    }
    return null;
  }

  static final RegExp _email = RegExp(
    r"^[A-Za-z0-9!#$%&'*+/=?^_`{|}~-]+(\.[A-Za-z0-9!#$%&'*+/=?^_`{|}~-]+)*"
    r'@[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?'
    r'(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$',
  );

  static String? ratingError(int? rating) =>
      rating == null || (rating >= 1 && rating <= 5)
          ? null
          : 'A rating goes from 1 to 5.';

  /// Builds a payload from what the form holds, trimmed and normalised.
  /// Throws [ArgumentError] if anything is invalid: check the errors first.
  factory FeedbackPayload.fromForm({
    required String id,
    required FeedbackType type,
    required String message,
    int? rating,
    String email = '',
    FeedbackTechInfo? tech,
    DateTime? now,
  }) {
    final problem =
        messageError(message) ?? emailError(email) ?? ratingError(rating);
    if (problem != null) throw ArgumentError(problem);

    final trimmedEmail = email.trim();
    final payload = FeedbackPayload(
      id: id,
      type: type,
      message: message.trim().replaceAll('\r\n', '\n'),
      rating: rating,
      email: trimmedEmail.isEmpty ? null : trimmedEmail,
      tech: tech == null || tech.isEmpty ? null : tech,
      createdAt: (now ?? DateTime.now()).toUtc(),
    );
    if (payload.encodedBytes > maxBodyBytes) {
      throw ArgumentError('The message is too long to send.');
    }
    return payload;
  }

  /// The JSON body. Optional fields are left out rather than sent empty, so
  /// the preview shows exactly what leaves the phone.
  Map<String, dynamic> toJson() => {
        'schema': schema,
        'id': id,
        'type': type.wire,
        'message': message,
        if (rating != null) 'rating': rating,
        if (email != null) 'email': email,
        if (tech != null) 'tech': tech!.toJson(),
        'createdAt': _isoSeconds(createdAt),
      };

  factory FeedbackPayload.fromJson(Map<String, dynamic> json) =>
      FeedbackPayload(
        id: json['id'] as String,
        type: FeedbackType.fromWire(json['type'] as String?),
        message: json['message'] as String,
        rating: json['rating'] as int?,
        email: json['email'] as String?,
        tech: json['tech'] is Map
            ? FeedbackTechInfo.fromJson(
                Map<String, dynamic>.from(json['tech'] as Map))
            : null,
        createdAt: DateTime.tryParse(json['createdAt'] as String? ?? '') ??
            DateTime.now().toUtc(),
      );

  /// The body with the solved puzzle attached, ready to POST.
  String encodeWithProof({required String challenge, required int nonce}) =>
      jsonEncode({...toJson(), 'challenge': challenge, 'nonce': nonce});

  int get encodedBytes => utf8.encode(jsonEncode(toJson())).length;

  /// Whole seconds, UTC: the milliseconds say nothing useful.
  static String _isoSeconds(DateTime time) {
    final utc = time.toUtc();
    return DateTime.utc(utc.year, utc.month, utc.day, utc.hour, utc.minute,
            utc.second)
        .toIso8601String();
  }
}
