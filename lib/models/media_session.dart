/// Where a player is, as far as its media session says.
enum MediaPlayback {
  playing,

  /// Between two states — loading, skipping, connecting. Counted as playing:
  /// it is what the wearer asked for and what they will hear in a moment.
  buffering,
  paused,
  stopped,
  unknown;

  bool get isPlaying => this == playing || this == buffering;

  /// Android's PlaybackState.STATE_* values.
  static MediaPlayback fromAndroid(int? state) => switch (state) {
        3 || 4 || 5 => playing, // playing, fast forwarding, rewinding
        6 || 8 || 9 || 10 || 11 => buffering, // buffering, connecting, skipping
        2 => paused,
        0 || 1 || 7 => stopped, // none, stopped, error
        _ => unknown,
      };
}

/// What the player is asked to do.
enum MediaCommand {
  /// Nothing changes; the lens shows what is playing.
  show,
  playPause,
  next,
  previous,
}

/// One player's session: what it plays and where it is.
class MediaSessionInfo {
  const MediaSessionInfo({
    required this.package,
    this.title,
    this.artist,
    this.album,
    this.duration,
    this.position,
    this.playback = MediaPlayback.unknown,
  });

  /// The player's Android package, e.g. com.spotify.music.
  final String package;
  final String? title;
  final String? artist;
  final String? album;

  /// Null when the player does not say — a live stream, a radio.
  final Duration? duration;

  /// Null when the player does not say.
  final Duration? position;

  final MediaPlayback playback;

  bool get isPlaying => playback.isPlaying;

  /// True when there is something to put on the lens.
  bool get hasTrack =>
      (title?.trim().isNotEmpty ?? false) ||
      (artist?.trim().isNotEmpty ?? false);

  /// Reads what the native side sends, tolerating whatever is missing: a
  /// session can exist before its player has said anything about it.
  static MediaSessionInfo? fromMap(Map<Object?, Object?> map) {
    final package = map['package'];
    if (package is! String || package.isEmpty) return null;

    String? text(String key) {
      final value = map[key];
      if (value is! String) return null;
      final trimmed = value.trim();
      return trimmed.isEmpty ? null : trimmed;
    }

    Duration? millis(String key, {required bool zeroIsUnknown}) {
      final value = map[key];
      if (value is! int || value < 0) return null;
      if (zeroIsUnknown && value == 0) return null;
      return Duration(milliseconds: value);
    }

    final state = map['state'];
    return MediaSessionInfo(
      package: package,
      title: text('title'),
      artist: text('artist'),
      album: text('album'),
      // MediaMetadata answers zero for a duration it was never given.
      duration: millis('durationMs', zeroIsUnknown: true),
      position: millis('positionMs', zeroIsUnknown: false),
      playback: MediaPlayback.fromAndroid(state is int ? state : null),
    );
  }

  /// The session worth showing and driving, among all the active ones.
  ///
  /// Android lists sessions most relevant first, but "relevant" includes a
  /// player paused an hour ago that kept its session. Something actually
  /// playing wins, because that is what the wearer hears; then the player
  /// that just spoke ([prefer], the one whose notification arrived); then
  /// Android's own order. A session with nothing to show is never chosen:
  /// there is no track to put on the lens and, usually, nothing to resume.
  static MediaSessionInfo? pick(
    List<MediaSessionInfo> sessions, {
    String? prefer,
  }) {
    final candidates = sessions.where((s) => s.hasTrack).toList();
    if (candidates.isEmpty) return null;

    for (final session in candidates) {
      if (session.isPlaying) return session;
    }
    if (prefer != null) {
      for (final session in candidates) {
        if (session.package == prefer) return session;
      }
    }
    return candidates.first;
  }

  /// What the session will look like once [command] has landed, so the lens
  /// can answer the gesture at once instead of waiting on the player.
  ///
  /// Only play and pause are predictable. A skip changes the track, which
  /// only the player knows; the caller asks again after a moment for those.
  MediaSessionInfo expectedAfter(MediaCommand command) {
    if (command != MediaCommand.playPause) return this;
    return MediaSessionInfo(
      package: package,
      title: title,
      artist: artist,
      album: album,
      duration: duration,
      position: position,
      playback: isPlaying ? MediaPlayback.paused : MediaPlayback.playing,
    );
  }

  /// The action string the native side understands.
  ///
  /// Play and pause are sent as what they are when the state is known: a
  /// toggle sent to a player whose state moved in the meantime would do the
  /// opposite of what the lens just said.
  static String wireFor(MediaCommand command, MediaSessionInfo? session) =>
      switch (command) {
        MediaCommand.playPause => session == null ||
                session.playback == MediaPlayback.unknown
            ? 'playPause'
            : (session.isPlaying ? 'pause' : 'play'),
        MediaCommand.next => 'next',
        MediaCommand.previous => 'previous',
        MediaCommand.show => '',
      };
}
