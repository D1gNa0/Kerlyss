import '../../domain/repositories/audio_service_interface.dart';
import '../../core/services/error_reporter.dart';
import '../../data/datasources/local/just_audio_service.dart';
import '../../data/datasources/local/isar_database_service.dart';
import 'dart:async';
import 'dart:math';
import 'dart:io';
import '../../main.dart';
import 'package:path/path.dart' as p;


import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart' show AudioSource, LoopMode;
// Using custom AudioServiceInterface

import 'package:kerlyss/core/services/app_storage_paths.dart';
import 'package:kerlyss/core/services/logger_service.dart';
import 'package:kerlyss/core/services/playback_session_store.dart';
import 'package:kerlyss/core/services/youtube_proxy_server.dart';
import 'package:kerlyss/data/datasources/local/local_download_library.dart';
import 'package:kerlyss/data/datasources/remote/youtube_service.dart';
import 'package:kerlyss/data/repositories/repository_providers.dart';
import 'package:kerlyss/domain/repositories/song_repository.dart';
import 'package:kerlyss/domain/entities/audio_source_type.dart';
import 'package:kerlyss/presentation/state/downloaded_songs_provider.dart';
import '../../domain/entities/downloaded_song.dart';

import 'audio_state.dart';
import 'package:kerlyss/presentation/theme/aether_colors.dart';

final playbackErrorProvider = StateProvider<String?>((ref) => null);

final audioProvider = StateNotifierProvider<AudioNotifier, AudioState>((ref) {
  final localDownloadLibrary = ref.watch(localDownloadLibraryProvider);
  final audioService = JustAudioService();
  final youtubeService = ref.watch(youtubeServiceProvider);
  final isarService = ref.read(isarDatabaseServiceProvider);
  final songRepo = ref.read(songRepositoryProvider);

  ref.onDispose(YoutubeProxyServer.stop);

  return AudioNotifier(localDownloadLibrary, youtubeService, audioService, isarService, songRepo);
});


/// Audio engine backed by just_audio.
/// YouTube playback goes through a local proxy so the player only sees a plain
/// HTTP audio stream.
class AudioNotifier extends StateNotifier<AudioState> {
  final AudioServiceInterface _audioService;
  final LocalDownloadLibrary _localDownloadLibrary;
  final YoutubeService _youtubeService;
  final IsarDatabaseService _isarService;
  final SongRepository _songRepository;
  final PlaybackSessionStore _sessionStore = PlaybackSessionStore();

  final _frequencyController = StreamController<List<double>>.broadcast();
  Stream<List<double>> get frequencyStream => _frequencyController.stream;
  Timer? _visualizerTimer;
  Timer? _sessionPersistDebounce;
  int _playRequestId = 0;
  bool _isRestoringSession = false;
  bool _isNavigatingQueue = false;

  /// Request id of the queue that is being filled in the background (see _hydrateFullQueue), or null.
  /// While it runs, the engine's current index changes (songs are inserted before the playing one).
  /// Those events must be ignored, but Next / Previous must keep working, so this is NOT the
  /// same lock as [_isNavigatingQueue].
  int? _hydratingRequestId;

  /// Waits (at most 5 s) until a long queue has finished loading in the background, so
  /// inserting a song into the engine queue cannot land in the wrong place.
  Future<void> _waitForQueueLoaded() async {
    for (var i = 0; i < 50 && mounted && _hydratingRequestId != null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  /// When the user asked for the current song, to measure how long the start took.
  DateTime? _playRequestedAt;

  /// The song that was already retried once after a failed start (see _retryCurrentSongOnce).
  String _retriedSongId = '';

  /// The last play request, to ignore the same tap arriving twice (Android).
  String _lastPlayKey = '';
  DateTime _lastPlayAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _lastPersistedSecondMark = -1;
  DateTime? _forcePlayingUntil;

  /// Bumped every time the user pauses or a new play request starts. Lets a pending
  /// `_ensurePlaybackStarted` notice it is outdated and NOT re-start playback after a pause.
  int _playIntent = 0;

  /// Counts stream failures in a row so auto-skip never chains through the whole list.
  int _consecutiveStreamFailures = 0;

  /// True from the moment the user picks a song until its source is loaded. Engine events
  /// from the PREVIOUS song are ignored meanwhile, so the loading spinner doesn't flicker.
  bool _awaitingNewSource = false;

  // Furthest point reached in the current song. Used to tell a REAL end of song from a stream
  // failure that looks like "completed" (the live position can be reset to 0 when the player stops).
  Duration _maxPositionSeen = Duration.zero;
  String _maxPositionSongId = '';

  // Cached listing of the downloads folder (see _getDownloadsIndex).
  List<_DownloadedFile>? _downloadsIndex;
  DateTime? _downloadsIndexAt;
  final Map<String, bool> _fetchingBpm = {};

  final List<StreamSubscription<dynamic>> _subs = [];

  AudioNotifier(this._localDownloadLibrary, this._youtubeService, this._audioService, this._isarService, this._songRepository)

      : super(
          AudioState(

            currentSong: SongMetadata.empty(),
            status: PlaybackStatus.idle,
            position: Duration.zero,
            bufferedPosition: Duration.zero,
          ),
        ) {
    _init();
    _startVibrancyLoop();
      unawaited(_restorePlaybackSession());
  }

  void _init() {
    globalAudioHandler.onNextRequested = () async => next();
    globalAudioHandler.onPreviousRequested = () async => previous();

    _subs.add(_audioService.playbackStatusStream.listen((status) {
      if (!mounted) return;
      if (_awaitingNewSource &&
          (status == PlaybackStatus.playing || status == PlaybackStatus.paused || status == PlaybackStatus.ready)) {
        return;
      }
      if (status == PlaybackStatus.playing) _consecutiveStreamFailures = 0;

      // Ignore idle/buffering status if we are in a loading state to prevent flickering
      // This ensures the spinner stays until the engine is truly Ready or Playing.
      if (state.status == PlaybackStatus.loading && 
              (status == PlaybackStatus.idle || status == PlaybackStatus.buffering || status == PlaybackStatus.completed)) {
        return;
      }

          // During an explicit play intent, transient paused events from just_audio_windows
          // can appear before the stream settles. Ignore this short-lived oscillation.
          final now = DateTime.now();
          if (status == PlaybackStatus.paused &&
              _forcePlayingUntil != null &&
              now.isBefore(_forcePlayingUntil!)) {
            return;
          }

          if (status == state.status) {
            return;
          }

          Log.d('Audio status changed: $status (Current state: ${state.status})');

      state = state.copyWith(status: status);

          if (status == PlaybackStatus.playing) {
            _forcePlayingUntil = null;
            final requestedAt = _playRequestedAt;
            if (requestedAt != null) {
              _playRequestedAt = null;
              final startMs = DateTime.now().difference(requestedAt).inMilliseconds;
              // Slow starts go to the log file; normal ones stay out of it.
              if (startMs > 3000) {
                Log.event('Playback: "${state.currentSong.title}" took $startMs ms from tap to sound');
              } else {
                Log.d('Playback: started in $startMs ms');
              }
            }
          }

      // Detect premature completion (stream failure masquerading as "completed").
      // YouTube 403 errors often cause just_audio to treat the stream as ended.
      if (status == PlaybackStatus.completed) {
        final current = state.currentSong;
        // Furthest point reached in THIS song (the live position may already be reset to 0).
        final played = _maxPositionSongId == current.id ? _maxPositionSeen : Duration.zero;
        final dur = current.duration;
        // "Completed" but barely played anything = the stream failed (for example a YouTube 403),
        // not a real ending. Songs shorter than 10 s are ignored: they can really end within 5 s.
        final isPremature = dur.inSeconds >= 10 &&
            (played.inMilliseconds < dur.inMilliseconds * 0.05 || played.inSeconds < 5);
        if (isPremature && current.id.isNotEmpty) {
          Log.w('AudioNotifier: Premature completion detected (played: $played, dur: $dur). Treating as stream failure.');
          _handlePlaybackError('Premature completion (likely 403/stream error): played $played of $dur');
        } else {
          _schedulePersistSession();
        }
      } else if (status == PlaybackStatus.paused || status == PlaybackStatus.playing) {
        _schedulePersistSession();
      }
    }));

    _subs.add(_audioService.currentIndexStream.listen((index) {
      if (!mounted || index == null || _isNavigatingQueue || _isRestoringSession) return;
      if (_hydratingRequestId != null) return; // queue is being filled: indexes are shifting
      if (index != state.currentIndex && index >= 0 && index < state.playlist.length) {
        final nextSong = state.playlist[index];
        Log.d('▶️ [ENGINE_PLAYING] Audio engine switched active track to index $index -> "${nextSong.title}" by "${nextSong.artist}" (ID: ${nextSong.id})');
        state = state.copyWith(
          currentIndex: index,
          currentSong: nextSong,
        );
        _updateAudioFormatInfo(nextSong);
        globalAudioHandler.setMediaFromSong(nextSong);
        _schedulePersistSession();
        _checkAndFetchBpm(nextSong);

        // Paced pre-fetch: resolve next 1 song for instant gapless transitions
        _prefetchUpcomingSongs(index, count: 2);
      }
    }));


    _subs.add(_audioService.positionStream.listen((position) {
      if (!mounted) return;
      state = state.copyWith(position: position);

      final songId = state.currentSong.id;
      if (songId != _maxPositionSongId) {
        _maxPositionSongId = songId;
        _maxPositionSeen = Duration.zero;
      }
      if (position > _maxPositionSeen) _maxPositionSeen = position;

      // Persist at coarse position intervals to support resume without heavy disk churn.
      final second = position.inSeconds;
      if (_audioService.playing && second % 5 == 0 && second != _lastPersistedSecondMark) {
        _lastPersistedSecondMark = second;
        _schedulePersistSession();
      }
    }));

    _subs.add(_audioService.durationStream.listen((duration) {
      if (!mounted || duration == null) return;
      if (state.currentSong.duration != duration) {
        state = state.copyWith(
          currentSong: SongMetadata(
            id: state.currentSong.id,
            title: state.currentSong.title,
            artist: state.currentSong.artist,
            album: state.currentSong.album,
            artworkUrl: state.currentSong.artworkUrl,
            duration: duration,
            source: state.currentSong.source,
            bpm: state.currentSong.bpm,
          ),
        );
      }
    }));

    _subs.add(_audioService.bufferedPositionStream.listen((bufferedPosition) {
      if (!mounted) return;
      state = state.copyWith(bufferedPosition: bufferedPosition);
    }));

    if (_audioService is JustAudioService) {
      _subs.add(_audioService.errorStream.listen((error) {
        if (!mounted) return;
        Log.e('AudioNotifier: Playback error detected: $error');
        if (error.contains('cannot find the path specified') || error.contains('sourceNotSupportedError')) {
          if (state.currentSong.id.isNotEmpty && state.currentSong.title != 'Not Playing') {
            Log.w('AudioNotifier: Missing local file or unsupported path for "${state.currentSong.title}". Unlinking invalid path...');
            _isarService.getSongById(state.currentSong.id).then((dbSong) {
              if (dbSong != null && dbSong.localPath != null) {
                dbSong.localPath = null;
                _isarService.saveSong(dbSong);
              }
            }).catchError((e) {
              Log.w('Failed to clear invalid localPath: $e');
            });
          }
          if (state.currentIndex + 1 < state.playlist.length) {
            next();
          }
          return;
        }
        _handlePlaybackError(error);
      }));
    }

    _audioService.setVolume(1.0);
  }

  /// After a broken stream, move on to the next song (max 3 times in a row).
  void _autoSkipAfterFailure() {
    _consecutiveStreamFailures++;
    if (_consecutiveStreamFailures == 4) {
      // 4 broken songs in a row (not a network problem) usually means YouTube changed something.
      ErrorReporter.instance.reportLethal(
        kind: 'playback-repeated-failure',
        userMessage: 'Several songs in a row could not be played.',
        error: state.errorMessage ?? 'Repeated stream failures',
      );
    }
    if (_consecutiveStreamFailures > 3) return;
    if (state.currentIndex + 1 >= state.playlist.length) return;
    Future.delayed(const Duration(milliseconds: 1200), () {
      if (!mounted) return;
      if (state.status != PlaybackStatus.error) return; // user already did something else
      next();
    });
  }

  /// Handles a playback error (from errorStream or premature completion detection).
  /// Increments failure counter, updates UI, and triggers auto-skip if appropriate.
  void _handlePlaybackError(String error) {
    // NOTE: the failure counter is incremented once, inside _autoSkipAfterFailure().
    String userMessage = 'Playback failed';
    var shouldAutoSkip = true;
    if (error.contains('403') || error.contains('Forbidden') || error.contains('Premature completion')) {
      userMessage = 'Stream unavailable - skipping to the next song';
      YoutubeProxyServer.clearCaches();
      if (_retryCurrentSongOnce(error.contains('Premature') ? 'ended at 0:00' : 'HTTP 403')) return;
    } else if (error.contains('SocketException') || error.contains('Network')) {
      userMessage = 'Network error - check your connection';
      shouldAutoSkip = false;
    } else if (error.contains('timeout')) {
      userMessage = 'Connection timeout - try again';
      shouldAutoSkip = false;
    }
    state = state.copyWith(
      status: PlaybackStatus.error,
      errorMessage: userMessage,
    );
    if (shouldAutoSkip) _autoSkipAfterFailure();
  }

  /// Lower-cased file names in the downloads folder, cached for 30 s so building a
  /// queue doesn't re-scan the whole folder once per song.
  Future<List<_DownloadedFile>> _getDownloadsIndex(Directory dir) async {
    final cachedAt = _downloadsIndexAt;
    final cached = _downloadsIndex;
    if (cached != null && cachedAt != null && DateTime.now().difference(cachedAt) < const Duration(seconds: 30)) {
      return cached;
    }
    final entries = <_DownloadedFile>[];
    await for (final entity in dir.list(recursive: false)) {
      if (entity is File) {
        entries.add(_DownloadedFile(entity.path, p.basename(entity.path).toLowerCase()));
      }
    }
    _downloadsIndex = entries;
    _downloadsIndexAt = DateTime.now();
    return entries;
  }

  Future<void> _checkAndFetchBpm(SongMetadata song) async {
    if (song.bpm != null || song.id.isEmpty) return;
    if (_fetchingBpm[song.id] == true) return;

    _fetchingBpm[song.id] = true;
    Log.d('AudioNotifier: Background BPM fetch started for ${song.title}');
    try {
      final bpm = await _songRepository.fetchBpmRemotely(song.toEntity());
      if (bpm != null && mounted) {
        Log.d('AudioNotifier: Successfully retrieved BPM ($bpm) for ${song.title}');
        // Update the state if we are still playing the same song
        if (state.currentSong.id == song.id) {
          final updatedSong = SongMetadata(
            id: song.id,
            title: song.title,
            artist: song.artist,
            album: song.album,
            artworkUrl: song.artworkUrl,
            duration: song.duration,
            source: song.source,
            bpm: bpm,
          );
          
          state = state.copyWith(currentSong: updatedSong);
          
          // Also update the playlist so it persists
          final newPlaylist = List<SongMetadata>.from(state.playlist);
          if (state.currentIndex >= 0 && state.currentIndex < newPlaylist.length) {
            newPlaylist[state.currentIndex] = updatedSong;
            state = state.copyWith(playlist: newPlaylist);
          }
          
          _schedulePersistSession();
        }

        // Persist to database so we don't have to fetch it again
        await _songRepository.updateBpm(song.id, bpm);
      }
    } catch (e) {
      Log.e('AudioNotifier: Failed to fetch BPM in background: $e');
    } finally {
      _fetchingBpm.remove(song.id);
    }
  }

  /// Pre-fetches stream URIs for upcoming songs to enable instant playback.
  /// [currentIndex] is the currently playing song index.
  /// [count] is how many upcoming songs to pre-fetch (default: 3).
  Future<void> _prefetchUpcomingSongs(int currentIndex, {int count = 1}) async {
    if (currentIndex < 0 || state.playlist.isEmpty) return;

    int staggeredCount = 0;
    for (var i = 1; i <= count; i++) {
      final nextIndex = currentIndex + i;
      if (nextIndex >= state.playlist.length) break;

      final upcomingSong = state.playlist[nextIndex];

      // Only pre-fetch remote sources
      if (upcomingSong.source == AudioSourceType.deezer ||
          upcomingSong.source == AudioSourceType.youtube) {
        if (staggeredCount > 0) {
          await Future.delayed(const Duration(milliseconds: 1000));
        }
        staggeredCount++;
        unawaited(_prefetchSongStream(upcomingSong));
      }
    }
  }

  Future<void> _prefetchSongStream(SongMetadata song) async {
    try {
      final videoId = await _songRepository.resolveStreamUri(song.toEntity());

      // Pre-fetch the actual stream info through the proxy server on all platforms
      if (videoId.isNotEmpty) {
        YoutubeProxyServer.prefetchStream(videoId, _youtubeService.client);
      }
    } catch (e) {
      Log.d('AudioNotifier: Failed to pre-fetch stream for "${song.title}": $e');
    }
  }

  Future<void> _restorePlaybackSession() async {
    try {
      _isRestoringSession = true;
      final requestId = ++_playRequestId;

      final snapshot = await _sessionStore.load();
      if (!mounted || requestId != _playRequestId) {
        _isRestoringSession = false;
        return;
      }

      if (snapshot == null || snapshot.playlist.isEmpty) {
        _isRestoringSession = false;
        return;
      }

      final clampedIndex = min(max(snapshot.currentIndex, 0), snapshot.playlist.length - 1);
      final restoredSong = snapshot.playlist[clampedIndex];

      state = state.copyWith(status: PlaybackStatus.loading, clearError: true);

      _audioService.setVolume(snapshot.volume);

      final sources = await Future.wait(
        snapshot.playlist.map((song) => _buildAudioSource(song)),
      );

      if (!mounted || requestId != _playRequestId) {
        _isRestoringSession = false;
        return;
      }

      await _audioService.setAudioQueue(sources, initialIndex: clampedIndex, play: false);

      if (!mounted || requestId != _playRequestId) {
        _isRestoringSession = false;
        return;
      }

      if (snapshot.position > const Duration(milliseconds: 500)) {
        await _audioService.seek(snapshot.position, index: clampedIndex);
      }

      if (!mounted || requestId != _playRequestId) {
        _isRestoringSession = false;
        return;
      }

      state = state.copyWith(
        playlist: snapshot.playlist,
        originalPlaylist: snapshot.isShuffleEnabled ? snapshot.originalPlaylist : const [],
        currentIndex: clampedIndex,
        currentSong: restoredSong,
        position: snapshot.position,
        bufferedPosition: Duration.zero,
        volume: snapshot.volume,
        isShuffleEnabled: snapshot.isShuffleEnabled,
        isRepeatEnabled: snapshot.isRepeatEnabled,
      );

      _updateAudioFormatInfo(restoredSong);
      await _audioService.pause();
      if (mounted) {
        state = state.copyWith(status: PlaybackStatus.paused);
      }

      _isRestoringSession = false;
      _schedulePersistSession();
    } catch (e) {
      _isRestoringSession = false;
      if (mounted) {
        state = state.copyWith(status: PlaybackStatus.idle);
      }
      Log.e('AudioNotifier: Failed to restore playback session: $e');
      unawaited(_sessionStore.clear());
    }
  }

  void _schedulePersistSession() {
    _sessionPersistDebounce?.cancel();
    _sessionPersistDebounce = Timer(const Duration(milliseconds: 350), () {
      unawaited(_persistPlaybackSession());
    });
  }

  Future<void> _persistPlaybackSession() async {
    if (!mounted || state.playlist.isEmpty || state.currentIndex < 0 || state.currentIndex >= state.playlist.length) {
      return;
    }

    final snapshot = PlaybackSessionSnapshot(
      playlist: List<SongMetadata>.from(state.playlist),
      currentIndex: state.currentIndex,
      position: state.position,
      wasPlaying: _audioService.playing,
      volume: state.volume,
      isShuffleEnabled: state.isShuffleEnabled,
      isRepeatEnabled: state.isRepeatEnabled,
      originalPlaylist: List<SongMetadata>.from(state.originalPlaylist),
    );

    await _sessionStore.save(snapshot);
  }

  void _setPlaybackError(String context, Object error) {
    final cleanMsg = error.toString().replaceAll('Exception:', '').replaceAll('HttpException:', '').trim();
    Log.e('AudioNotifier: $context failed: $cleanMsg');
    if (!mounted) return;
    state = state.copyWith(
      status: PlaybackStatus.error,
      errorMessage: cleanMsg.isNotEmpty ? cleanMsg : 'Stream network or resolution error',
    );
  }

  void _syncStatusFromEngine() {
    if (!mounted) return;
    final resolved = _audioService.playing ? PlaybackStatus.playing : PlaybackStatus.paused;
    if (state.status != resolved) {
      state = state.copyWith(status: resolved);
    }
  }

  void _startVibrancyLoop() {
    _visualizerTimer?.cancel();
    _visualizerTimer = Timer.periodic(const Duration(milliseconds: 50), (_) {
      if (!mounted) return;
      if (state.status == PlaybackStatus.playing) {
        final bands = List.generate(16, (i) {
          final base = (1.0 - (i / 16.0)) * 0.4;
          return (base + (DateTime.now().millisecond % 1000) / 1000.0 * 0.6)
              .clamp(0.1, 1.0);
        });
        _frequencyController.add(bands);
      } else {
        _frequencyController.add(List.generate(16, (_) => 0.0));
      }
    });
  }

  /// Plays a single song immediately.
  Future<void> playSong(SongMetadata song) => playPlaylist([song], 0);

  /// Plays a playlist starting at [index].
  ///
  /// [shuffle]: `true` forces shuffle on, `false` forces it off, `null` (default)
  /// keeps whatever the user currently has. When shuffle is on, the tapped song
  /// plays first and the rest of the list is randomised; the original order is
  /// kept in [AudioState.originalPlaylist] so shuffle can be turned off again.
  Future<void> playPlaylist(List<SongMetadata> playlist, int index, {bool? shuffle}) async {
    try {
      if (index < 0 || index >= playlist.length) return;

      // The same tap can arrive twice (seen on Android). The second request would cancel the
      // first one half way, so it is ignored.
      final playKey = '${playlist[index].id}|$index|${playlist.length}';
      final playTime = DateTime.now();
      if (playKey == _lastPlayKey && playTime.difference(_lastPlayAt) < const Duration(milliseconds: 700)) {
        Log.d('🎵 [USER_CLICK] Ignored a duplicate play request for "${playlist[index].title}"');
        return;
      }
      _lastPlayKey = playKey;
      _lastPlayAt = playTime;
      _retriedSongId = ''; // a new user request may retry a failing song once again
      _playRequestedAt = playTime;

      final requestId = ++_playRequestId;
      _isRestoringSession = false;
      _isNavigatingQueue = true;
      final clickedSong = playlist[index];
      Log.d('🎵 [USER_CLICK] User clicked song "${clickedSong.title}" by "${clickedSong.artist}" (ID: ${clickedSong.id}, source: ${clickedSong.source}) at index $index of ${playlist.length}');

      // While shuffled, state.playlist is the shuffled order, so compare the
      // incoming (natural-order) list against the saved original order instead.
      final comparisonBase = (state.isShuffleEnabled && state.originalPlaylist.isNotEmpty)
          ? state.originalPlaylist
          : state.playlist;
      final shuffleUnchanged = shuffle == null || shuffle == state.isShuffleEnabled;

      final canReuseCurrentQueue = !_isRestoringSession &&
          shuffleUnchanged &&
          state.playlist.length == playlist.length &&
          state.playlist.isNotEmpty &&
          _audioService.queueLength == playlist.length && // Ensure hydration is fully complete
          _hasSamePlaylistOrder(comparisonBase, playlist);

      if (canReuseCurrentQueue) {
        final existingIndex = state.playlist.indexWhere((song) => song.id == clickedSong.id);
        if (existingIndex >= 0) {
          state = state.copyWith(
            currentIndex: existingIndex,
            currentSong: clickedSong,
            status: PlaybackStatus.loading, clearError: true,
          );
          _updateAudioFormatInfo(clickedSong);
          globalAudioHandler.setMediaFromSong(clickedSong);

          await _audioService.seek(Duration.zero, index: existingIndex);
          if (!mounted || requestId != _playRequestId) {
            _isNavigatingQueue = false;
            return;
          }
          await _ensurePlaybackStarted();
          _isNavigatingQueue = false;
          if (!mounted || requestId != _playRequestId) return;
          _syncStatusFromEngine();
          _schedulePersistSession();
          _checkAndFetchBpm(clickedSong);
          _prefetchUpcomingSongs(existingIndex, count: 2);
          _watchPlaybackStart(requestId);
          return;
        }
      }

      // Shuffle OFF: keep exact 1-to-1 playlist order [0, 1, 2, 3...].
      // Shuffle ON : tapped song first, everything else randomised.
      final useShuffle = shuffle ?? state.isShuffleEnabled;
      final doShuffle = useShuffle && playlist.length > 1;
      final queue = doShuffle ? _shuffledWithCurrentFirst(playlist, index) : playlist;
      final queueIndex = doShuffle ? 0 : index;

      state = state.copyWith(
        playlist: queue,
        originalPlaylist: doShuffle ? List<SongMetadata>.from(playlist) : const [],
        currentIndex: queueIndex,
        currentSong: clickedSong,
        isShuffleEnabled: useShuffle,
        status: PlaybackStatus.loading, clearError: true,
      );
      _awaitingNewSource = true;
      _updateAudioFormatInfo(clickedSong);
      globalAudioHandler.setMediaFromSong(clickedSong);

      // ── Progressive Streaming: Play First, Queue Later ──
      // Build ONLY the clicked song's AudioSource and start playback immediately.
      // The rest of the playlist is resolved lazily in the background so the user
      // hears audio within ~100-200ms instead of waiting for all N songs to resolve.
      final clickedSource = await _buildAudioSource(clickedSong);
      if (!mounted || requestId != _playRequestId) {
        _isNavigatingQueue = false;
        return;
      }

      // Load the single song and start playing it immediately
      await _audioService.setAudioQueue([clickedSource], initialIndex: 0, play: true);
      if (!mounted || requestId != _playRequestId) {
        _isNavigatingQueue = false;
        return;
      }
      _awaitingNewSource = false; // new song is loaded; engine events are trustworthy again
      await _ensurePlaybackStarted();
      _isNavigatingQueue = false;
      if (!mounted || requestId != _playRequestId) return;
      _syncStatusFromEngine();
      _schedulePersistSession();
      _checkAndFetchBpm(clickedSong);
      _watchPlaybackStart(requestId);

      // ── Background Queue Hydration ──
      // Now lazily resolve the remaining songs and rebuild the full queue.
      // The user is already hearing audio while this runs in the background.
      unawaited(_hydrateFullQueue(queue, queueIndex, requestId));
    } catch (e) {
      _isNavigatingQueue = false;
      _awaitingNewSource = false;
      _setPlaybackError('playPlaylist', e);
    }
  }

  /// Lazily builds the full audio queue in the background after the clicked
  /// song has already started playing (progressive streaming).
  ///
  /// Strategy to avoid the "first song no audio" bug on Android:
  /// - songs AFTER the clicked index are appended in order at the tail
  ///   (engine positions 1, 2, 3...) — no index shift to the playing item.
  /// - songs BEFORE the clicked index are inserted in REVERSE order, each
  ///   at position 0, so the playing item slides from engine-index 0 up to
  ///   engine-index `clickedIndex` one slot at a time. This matches the
  ///   logical playlist order without any mid-hydration out-of-order gaps.
  /// - [_hydratingRequestId] is set for the whole operation so the currentIndexStream
  ///   listener doesn't misfire while indices are shifting. (It is a separate guard on
  ///   purpose: holding [_isNavigatingQueue] made Next / Previous do nothing while a long
  ///   list was still being loaded.)
  Future<void> _hydrateFullQueue(List<SongMetadata> playlist, int clickedIndex, int requestId) async {
    _hydratingRequestId = requestId;
    try {
      if (playlist.length <= 1) {
        return; // Single song, nothing to hydrate
      }

      // ── Phase 1: songs AFTER clicked index → append at the tail ──
      // Engine indices: 1, 2, 3… (playing item stays at engine index 0)
      int afterOffset = 1;
      for (var i = clickedIndex + 1; i < playlist.length; i++) {
        if (!mounted || requestId != _playRequestId) return;
        final source = await _buildAudioSource(playlist[i]);
        if (!mounted || requestId != _playRequestId) return;
        await _audioService.insertIntoQueue(afterOffset, source);
        afterOffset++;
      }

      // ── Phase 2: songs BEFORE clicked index → reverse-insert at 0 ──
      // Inserting in reverse order (clickedIndex-1 down to 0) at position 0
      // each time: after all inserts the playing item ends up at engine index
      // `clickedIndex`, matching the logical playlist order.
      for (var i = clickedIndex - 1; i >= 0; i--) {
        if (!mounted || requestId != _playRequestId) return;
        final source = await _buildAudioSource(playlist[i]);
        if (!mounted || requestId != _playRequestId) return;
        await _audioService.insertIntoQueue(0, source);
      }

      if (mounted && requestId == _playRequestId) {
        state = state.copyWith(currentIndex: clickedIndex);
        // If Android stopped playing after inserts-before disturbed the buffer,
        // resume seamlessly rather than leaving the progress bar spinning silently.
        if (!_audioService.playing &&
            (state.status == PlaybackStatus.playing ||
                state.status == PlaybackStatus.buffering ||
                state.status == PlaybackStatus.loading)) {
          Log.d('🎵 [HYDRATE] Resuming playback after index shift on Android');
          unawaited(_ensurePlaybackStarted());
        }
        _prefetchUpcomingSongs(clickedIndex, count: 2);
        Log.d('🎵 [HYDRATE] Full queue loaded (${playlist.length} tracks) — zero-interruption hydration complete');
      }
    } catch (e) {
      Log.w('AudioNotifier: Background queue hydration failed (non-fatal): $e');
    } finally {
      // Only release the guard if no newer request has taken it
      if (_hydratingRequestId == requestId) _hydratingRequestId = null;
    }
  }

  /// Some players (just_audio_windows) sometimes ignore the first play command, or say
  /// "playing" while the position never moves; the user then has to pause and play by hand.
  /// For 12 seconds after a song starts this does that automatically (at most twice) and
  /// writes a log line, so the cause can be found later. It stops as soon as the sound runs,
  /// the user pauses, or another song is started.
  void _watchPlaybackStart(int requestId) {
    final intent = _playIntent;
    unawaited(() async {
      var nudges = 0;
      var frozenTicks = 0;
      var lastPosition = _audioService.position;
      for (var tick = 0; tick < 24; tick++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        if (!mounted || requestId != _playRequestId || intent != _playIntent) return;
        final status = state.status;
        if (status == PlaybackStatus.error || status == PlaybackStatus.completed) return;

        final position = _audioService.position;
        final moved = position > lastPosition;
        lastPosition = position;

        // Still resolving or buffering the stream: slow, but not stuck.
        if (status == PlaybackStatus.loading || status == PlaybackStatus.buffering) {
          frozenTicks = 0;
          continue;
        }
        if (_audioService.playing && moved) return; // running: all good

        if (_audioService.playing) {
          frozenTicks++;
        } else {
          frozenTicks = 3; // not playing at all: nudge right away
        }
        if (frozenTicks < 3) continue;
        if (nudges >= 2) return;
        nudges++;
        frozenTicks = 0;

        Log.event('Playback: start looks stuck for "${state.currentSong.title}" '
            '(status=${status.name}, enginePlaying=${_audioService.playing}, position=${position.inMilliseconds}ms), '
            'nudging ($nudges/2)');
        try {
          _forcePlayingUntil = DateTime.now().add(const Duration(milliseconds: 1500)); // hide the short pause
          if (_audioService.playing) {
            await _audioService.pause();
            await Future<void>.delayed(const Duration(milliseconds: 150));
          }
          if (!mounted || requestId != _playRequestId || intent != _playIntent) return;
          _forcePlayingUntil = DateTime.now().add(const Duration(milliseconds: 1500));
          await _audioService.play();
        } catch (e) {
          Log.w('Playback: nudge failed', e);
          return;
        }
      }
      if (mounted && requestId == _playRequestId && intent == _playIntent) {
        Log.w('Playback: "${state.currentSong.title}" is still not playing 12 s after the tap '
            '(status=${state.status.name}, enginePlaying=${_audioService.playing})');
      }
    }());
  }

  /// A song that failed right at the start (403, or "completed" at 0:00) is tried ONE more time
  /// before skipping it. The second try works most of the time: it is what pausing and playing
  /// by hand does, and by then the stream proxy has learned which stream type works.
  /// Returns true when a retry was started.
  bool _retryCurrentSongOnce(String reason) {
    final song = state.currentSong;
    final index = state.currentIndex;
    if (song.id.isEmpty || index < 0 || index >= state.playlist.length) return false;
    if (_retriedSongId == song.id) return false;
    if (_audioService.queueLength != state.playlist.length) return false; // queue not complete: skip normally
    _retriedSongId = song.id;
    Log.event('Playback: "${song.title}" failed to start ($reason), retrying once');
    final requestId = _playRequestId;
    unawaited(() async {
      try {
        state = state.copyWith(status: PlaybackStatus.loading, clearError: true);
        await _audioService.seek(Duration.zero, index: index).timeout(const Duration(seconds: 3));
        await _ensurePlaybackStarted();
        if (mounted && requestId == _playRequestId) _watchPlaybackStart(requestId);
      } catch (e) {
        _setPlaybackError('retryCurrentSong', e);
      }
    }());
    return true;
  }

  bool _hasSamePlaylistOrder(List<SongMetadata> current, List<SongMetadata> next) {
    if (current.length != next.length) return false;

    for (var i = 0; i < current.length; i++) {
      if (current[i].id != next[i].id) {
        return false;
      }
    }

    return true;
  }

  Future<void> _ensurePlaybackStarted() async {
    try {
      final intent = ++_playIntent;
      _forcePlayingUntil = DateTime.now().add(const Duration(milliseconds: 1200));
      await _audioService.play();

      final eq = globalAudioHandler.equalizer;
      if (eq != null) {
        try {
          final settings = await _isarService.getSettings();
          await eq.setEnabled(settings.equalizerEnabled);
          if (settings.equalizerEnabled) {
            final params = await eq.parameters;
            for (int i = 0; i < params.bands.length && i < settings.eqBandGains.length; i++) {
              await params.bands[i].setGain(settings.eqBandGains[i]);
            }
          }
        } catch (_) {}
      }

      // just_audio_windows occasionally drops the first play intent right after load.
      // Retry once to ensure user-initiated taps actually start playback.
      // The user may have paused (or started another track) while we were setting up.
      if (intent != _playIntent) {
        _syncStatusFromEngine();
        return;
      }

      if (!_audioService.playing) {
        await Future.delayed(const Duration(milliseconds: 120));
        if (intent != _playIntent) {
          _syncStatusFromEngine();
          return;
        }
        _forcePlayingUntil = DateTime.now().add(const Duration(milliseconds: 1200));
        await _audioService.play();
      }

      _syncStatusFromEngine();
    } catch (e) {
      _forcePlayingUntil = null;
      _setPlaybackError('ensurePlaybackStarted', e);
      rethrow;
    }
  }








  // ───────────────────────── Shuffle ─────────────────────────

  /// Random order of [list] with the song at [currentIndex] pinned at position 0
  /// (Fisher-Yates via List.shuffle), so the playing song never changes.
  List<SongMetadata> _shuffledWithCurrentFirst(List<SongMetadata> list, int currentIndex) {
    final current = list[currentIndex];
    final rest = List<SongMetadata>.from(list)..removeAt(currentIndex);
    rest.shuffle(Random());
    return [current, ..._spreadArtists(current.artist, rest)];
  }

  /// Keeps the random order but avoids two songs by the same artist back-to-back
  /// whenever possible (greedy pass: take the first song whose artist differs).
  List<SongMetadata> _spreadArtists(String previousArtist, List<SongMetadata> shuffled) {
    final remaining = List<SongMetadata>.from(shuffled);
    final result = <SongMetadata>[];
    var last = previousArtist.trim().toLowerCase();
    while (remaining.isNotEmpty) {
      var pick = remaining.indexWhere((s) {
        final a = s.artist.trim().toLowerCase();
        return a.isEmpty || a != last;
      });
      if (pick < 0) pick = 0; // only same-artist songs left
      final song = remaining.removeAt(pick);
      result.add(song);
      last = song.artist.trim().toLowerCase();
    }
    return result;
  }

  /// Keeps [AudioState.originalPlaylist] in sync when "play next" is used while shuffled.
  void _insertIntoOriginalAfterCurrent(SongMetadata song) {
    if (state.originalPlaylist.isEmpty) return;
    final origin = List<SongMetadata>.from(state.originalPlaylist);
    final at = origin.indexWhere((s) => s.id == state.currentSong.id);
    origin.insert(at >= 0 ? at + 1 : origin.length, song);
    state = state.copyWith(originalPlaylist: origin);
  }

  /// Plays [songs] in random order (random starting song too) and turns shuffle on.
  Future<void> shufflePlay(List<SongMetadata> songs) async {
    if (songs.isEmpty) return;
    final start = Random().nextInt(songs.length);
    await playPlaylist(songs, start, shuffle: true);
  }

  /// Turns shuffle on/off for the CURRENT queue without interrupting the song.
  Future<void> toggleShuffle() async {
    if (_isNavigatingQueue || _hydratingRequestId != null) return;

    final enable = !state.isShuffleEnabled;
    final playlist = state.playlist;
    final idx = state.currentIndex;

    // Nothing to reorder: just remember the preference.
    if (playlist.length < 2 || idx < 0 || idx >= playlist.length) {
      state = state.copyWith(isShuffleEnabled: enable);
      _schedulePersistSession();
      return;
    }

    if (enable) {
      final shuffled = _shuffledWithCurrentFirst(playlist, idx);
      state = state.copyWith(
        isShuffleEnabled: true,
        originalPlaylist: List<SongMetadata>.from(playlist),
        playlist: shuffled,
        currentIndex: 0,
      );
      await _rebuildEngineQueue(shuffled, 0);
    } else {
      final original = state.originalPlaylist;
      if (original.isEmpty) {
        // e.g. session restored without the original order: keep current order.
        state = state.copyWith(isShuffleEnabled: false);
      } else {
        final currentId = state.currentSong.id;
        final foundAt = original.indexWhere((s) => s.id == currentId);
        final newIdx = foundAt >= 0 ? foundAt : 0;
        state = state.copyWith(
          isShuffleEnabled: false,
          playlist: List<SongMetadata>.from(original),
          currentIndex: newIdx,
          clearOriginalPlaylist: true,
        );
        await _rebuildEngineQueue(state.playlist, newIdx);
      }
    }
    _schedulePersistSession();
  }

  /// Re-orders the engine queue to match [newPlaylist] while the song at
  /// [newCurrentIndex] keeps playing (it is the only item never removed).
  /// Uses the same "insert around the playing item" technique as _hydrateFullQueue.
  Future<void> _rebuildEngineQueue(List<SongMetadata> newPlaylist, int newCurrentIndex) async {
    final requestId = ++_playRequestId; // also cancels any in-flight hydration
    _isNavigatingQueue = true; // stop currentIndexStream from fighting us
    try {
      final engineIndex = _audioService.currentIndex ?? 0;
      final queueLen = _audioService.queueLength;

      // 1. Remove everything except the playing item.
      for (var i = queueLen - 1; i > engineIndex; i--) {
        await _audioService.removeFromQueue(i);
      }
      for (var i = engineIndex - 1; i >= 0; i--) {
        await _audioService.removeFromQueue(i);
      }

      // 2. Insert songs AFTER the playing one.
      var offset = 1;
      for (var i = newCurrentIndex + 1; i < newPlaylist.length; i++) {
        if (!mounted || requestId != _playRequestId) return;
        final source = await _buildAudioSource(newPlaylist[i]);
        if (!mounted || requestId != _playRequestId) return;
        await _audioService.insertIntoQueue(offset, source);
        offset++;
      }

      // 3. Insert songs BEFORE the playing one.
      for (var i = 0; i < newCurrentIndex; i++) {
        if (!mounted || requestId != _playRequestId) return;
        final source = await _buildAudioSource(newPlaylist[i]);
        if (!mounted || requestId != _playRequestId) return;
        await _audioService.insertIntoQueue(i, source);
      }

      if (mounted && requestId == _playRequestId) {
        state = state.copyWith(currentIndex: newCurrentIndex);
        _prefetchUpcomingSongs(newCurrentIndex, count: 2);
        Log.d('🔀 [SHUFFLE] Queue rebuilt (${newPlaylist.length} tracks), playing index $newCurrentIndex');
      }
    } catch (e) {
      Log.w('AudioNotifier: Queue rebuild failed: $e');
    } finally {
      // Only the newest request may release the lock.
      if (requestId == _playRequestId) _isNavigatingQueue = false;
    }
  }

  /// "Play next": right behind the playing song. The newest "Play next" plays first
  /// (like YouTube Music and Apple Music); "Add to queue" is the one that waits at the end.
  Future<void> addNext(SongMetadata song) async {
    if (state.playlist.isEmpty) {
      await playPlaylist([song], 0);
      return;
    }
    await _waitForQueueLoaded();
    final insertAt = min(state.playlist.length, state.currentIndex + 1);
    final newPlaylist = List<SongMetadata>.from(state.playlist);
    newPlaylist.insert(insertAt, song);
    state = state.copyWith(playlist: newPlaylist);
    _insertIntoOriginalAfterCurrent(song);

    final source = await _buildAudioSource(song);
    await _audioService.insertIntoQueue(insertAt, source);
    _schedulePersistSession();
  }

  /// "Add to queue": at the very end of the queue.
  Future<void> addLast(SongMetadata song) async {
    if (state.playlist.isEmpty) {
      await playPlaylist([song], 0);
      return;
    }
    await _waitForQueueLoaded();
    final newPlaylist = List<SongMetadata>.from(state.playlist);
    newPlaylist.add(song);
    state = state.copyWith(playlist: newPlaylist);
    if (state.originalPlaylist.isNotEmpty) {
      state = state.copyWith(originalPlaylist: [...state.originalPlaylist, song]);
    }

    final source = await _buildAudioSource(song);
    await _audioService.insertIntoQueue(newPlaylist.length - 1, source);
    _schedulePersistSession();
  }

  Future<void> reorderQueue(int oldIndex, int newIndex) async {
    if (oldIndex < 0 || oldIndex >= state.playlist.length) return;
    if (newIndex < 0 || newIndex > state.playlist.length) return;
    
    if (oldIndex < newIndex) newIndex -= 1;

    final newPlaylist = List<SongMetadata>.from(state.playlist);
    final item = newPlaylist.removeAt(oldIndex);
    newPlaylist.insert(newIndex, item);

    int newCurrentIndex = state.currentIndex;
    if (state.currentIndex == oldIndex) {
      newCurrentIndex = newIndex;
    } else if (oldIndex < state.currentIndex && newIndex >= state.currentIndex) {
      newCurrentIndex--;
    } else if (oldIndex > state.currentIndex && newIndex <= state.currentIndex) {
      newCurrentIndex++;
    }

    state = state.copyWith(playlist: newPlaylist, currentIndex: newCurrentIndex);
    await _audioService.moveInQueue(oldIndex, newIndex);
    _schedulePersistSession();
  }

  Future<void> removeFromQueue(int index) async {
    if (index < 0 || index >= state.playlist.length) return;
    final newPlaylist = List<SongMetadata>.from(state.playlist);
    final removedSong = newPlaylist.removeAt(index);
    if (state.originalPlaylist.isNotEmpty) {
      final origin = List<SongMetadata>.from(state.originalPlaylist);
      final originIdx = origin.indexWhere((s) => s.id == removedSong.id);
      if (originIdx >= 0) origin.removeAt(originIdx);
      state = state.copyWith(originalPlaylist: origin);
    }
    
    int newCurrentIndex = state.currentIndex;
    if (index < state.currentIndex) {
      newCurrentIndex--;
    } else if (index == state.currentIndex) {
      if (newPlaylist.isEmpty) {
        _audioService.pause();
        newCurrentIndex = -1;
      }
    }
    
    state = state.copyWith(playlist: newPlaylist, currentIndex: newCurrentIndex);
    await _audioService.removeFromQueue(index);
    _schedulePersistSession();
  }

  Future<void> next() async {
    try {
      if (_isNavigatingQueue) return;
      if (state.playlist.isEmpty) return;
      // The queue is still being filled in the background: seeking to an index the engine does
      // not have yet would fail, so load the target song with a full (re)load instead.
      if (_audioService.queueLength != state.playlist.length) {
        await playPlaylist(state.playlist, (state.currentIndex + 1) % state.playlist.length);
        return;
      }
      _isNavigatingQueue = true;
      final nextIndex = (state.currentIndex + 1) % state.playlist.length;
      final nextSong = state.playlist[nextIndex];
      Log.d('Audio: Seeking next track "${nextSong.title}" at index $nextIndex');
      state = state.copyWith(currentIndex: nextIndex, currentSong: nextSong);
      _updateAudioFormatInfo(nextSong);
      globalAudioHandler.setMediaFromSong(nextSong);
      await _audioService.seek(Duration.zero, index: nextIndex).timeout(const Duration(seconds: 3));
      await _ensurePlaybackStarted();
      _checkAndFetchBpm(nextSong);
      _prefetchUpcomingSongs(nextIndex, count: 2);
    } catch (e) {
      _setPlaybackError('next', e);
    } finally {
      _isNavigatingQueue = false;
    }
  }

  /// Jumps to [index] inside the CURRENT queue (used by the Up Next list).
  /// Unlike [playPlaylist] this never re-shuffles or re-orders the queue.
  Future<void> jumpToQueueIndex(int index) async {
    if (index < 0 || index >= state.playlist.length) return;
    if (_isNavigatingQueue) return;

    // Engine queue still being built in the background: fall back to a full (re)load.
    if (_audioService.queueLength != state.playlist.length) {
      await playPlaylist(state.playlist, index);
      return;
    }

    try {
      _isNavigatingQueue = true;
      final song = state.playlist[index];
      state = state.copyWith(currentIndex: index, currentSong: song, clearError: true);
      _updateAudioFormatInfo(song);
      globalAudioHandler.setMediaFromSong(song);
      await _audioService.seek(Duration.zero, index: index).timeout(const Duration(seconds: 3));
      await _ensurePlaybackStarted();
      _checkAndFetchBpm(song);
      _prefetchUpcomingSongs(index, count: 2);
      _schedulePersistSession();
    } catch (e) {
      _setPlaybackError('jumpToQueueIndex', e);
    } finally {
      _isNavigatingQueue = false;
    }
  }

  Future<void> previous() async {
    try {
      if (_isNavigatingQueue) return;
      if (state.playlist.isEmpty) return;
      if (_audioService.position <= const Duration(seconds: 4) && _audioService.queueLength != state.playlist.length) {
        await playPlaylist(state.playlist, (state.currentIndex - 1 + state.playlist.length) % state.playlist.length);
        return;
      }
      _isNavigatingQueue = true;
      if (_audioService.position > const Duration(seconds: 4)) {
        await _audioService.seek(Duration.zero).timeout(const Duration(seconds: 3));
        await _ensurePlaybackStarted();
        return;
      }

      final prevIndex = (state.currentIndex - 1 + state.playlist.length) % state.playlist.length;
      final prevSong = state.playlist[prevIndex];
      Log.d('Audio: Seeking previous track "${prevSong.title}" at index $prevIndex');
      state = state.copyWith(currentIndex: prevIndex, currentSong: prevSong);
      _updateAudioFormatInfo(prevSong);
      globalAudioHandler.setMediaFromSong(prevSong);
      await _audioService.seek(Duration.zero, index: prevIndex).timeout(const Duration(seconds: 3));
      await _ensurePlaybackStarted();
      _checkAndFetchBpm(prevSong);
      _prefetchUpcomingSongs(prevIndex, count: 2);
    } catch (e) {
      _setPlaybackError('previous', e);
    } finally {
      _isNavigatingQueue = false;
    }
  }

  Future<AudioSource> _buildAudioSource(SongMetadata song) async {
    Log.d('🛠️ [BUILD_SOURCE] Building AudioSource for "${song.title}" by "${song.artist}" (ID: ${song.id}, source: ${song.source})');
    // 1. Check Isar Database for local path
    String? localPath;
    try {
      final dbSong = await _isarService.getSongById(song.id);
      if (dbSong != null && dbSong.localPath != null) {
        localPath = dbSong.localPath;
      }
    } catch (e) {
      Log.w('AudioNotifier: Failed to lookup local path for ${song.id}: $e');
    }

    // Fallback: Check local downloads library directly by ID or sanitized title
    if (localPath == null) {
      try {
        final sanitizedTitle = YoutubeService.sanitizeFilePart(song.title);
        final downloadsDir = await AppStoragePaths.downloadsDirectory();
        if (await downloadsDir.exists()) {
          final rawId = song.id.replaceAll('deezer_', '').replaceAll('youtube_', '').replaceAll('jamendo_', '');
          final rawIdLower = rawId.toLowerCase();
          final titleLower = sanitizedTitle.toLowerCase();
          for (final file in await _getDownloadsIndex(downloadsDir)) {
            if ((rawIdLower.isNotEmpty && file.lowerName.contains(rawIdLower)) ||
                (sanitizedTitle.length > 2 && file.lowerName.contains(titleLower))) {
              localPath = file.path;
              Log.d('AudioNotifier: Local downloaded file HIT for "${song.title}" → $localPath');
              break;
            }
          }
        }
      } catch (e) {
        Log.w('AudioNotifier: Downloads folder scan error for ${song.title}: $e');
      }
    }
    
    if (localPath != null && File(localPath).existsSync()) {
      final normalizedPath = _normalizePath(localPath);
      return AudioSource.uri(Uri.file(normalizedPath), tag: song);
    }

    final sourceUrl = song.id;

    // 2. If it is already a direct file path (fallback)
    if (sourceUrl.startsWith('file://') || (sourceUrl.length > 3 && !sourceUrl.startsWith('http') && File(sourceUrl).existsSync())) {
      final finalPath = _normalizePath(sourceUrl.replaceFirst('file://', ''));
      return AudioSource.uri(Uri.file(finalPath), tag: song);
    }

    // 3. Streaming (Remote Source)
    if (AetherHttpOverrides.isOfflineMode) {
      throw const SocketException('Track is not downloaded for offline playback.');
    }

    final headers = {
      'User-Agent': AetherColors.androidUserAgent,
    };

    // Priority: check if the provided sourceUrl is a direct stream URL (not youtube)
    if (sourceUrl.startsWith('http') && !sourceUrl.contains('youtube.com') && !sourceUrl.contains('youtu.be')) {
      return AudioSource.uri(Uri.parse(sourceUrl), headers: headers, tag: song);
    }

    // 4. Deezer track: resolve to YouTube via smart background search
    if (sourceUrl.startsWith('deezer_')) {
      // Lazy Resolution: We pass the query directly to the proxy server!
      // This prevents the UI from freezing when loading playlists, as the heavy YouTube search
      // is deferred until the exact moment the audio player tries to buffer the song.
      final port = await YoutubeProxyServer.start(_youtubeService.client);
      final queryStr = Uri.encodeComponent('${song.artist} ${song.title}');
      
      // We pass the deezer_id to bypass the ID check, and pass the query to trigger lazy search
      final proxyUrl = 'http://127.0.0.1:$port/?query=$queryStr&deezer_id=${song.id}';
      
      return AudioSource.uri(Uri.parse(proxyUrl), tag: song);
    }

    // 5. Resolve YouTube if needed
    final uri = Uri.tryParse(sourceUrl);
    String? videoId;
    if (uri != null && (uri.host.contains('youtube') || uri.host.contains('youtu.be'))) {
      videoId = uri.queryParameters['v'] ?? (uri.pathSegments.isNotEmpty ? uri.pathSegments.last : null);
    } else if (!sourceUrl.startsWith('http')) {
      videoId = sourceUrl;
    }

    if (videoId != null && videoId.isNotEmpty) {
      // Universal Streaming Proxy: Works on all platforms (Windows, Android, iOS)
      try {
        final port = await YoutubeProxyServer.start(_youtubeService.client);
        final proxyUrl = 'http://127.0.0.1:$port/?id=$videoId';
        return AudioSource.uri(Uri.parse(proxyUrl), tag: song);
      } catch (e) {
        Log.w('AudioNotifier: Proxy failed for YouTube video "$videoId": $e. Trying direct stream.');
        try {
          final directUrl = await _youtubeService.getStreamUri(videoId);
          return AudioSource.uri(Uri.parse(directUrl), headers: headers, tag: song);
        } catch (directError) {
          Log.e('AudioNotifier: Both proxy and direct failed for "$videoId": $directError');
          rethrow;
        }
      }
    } else {
      return AudioSource.uri(Uri.parse(sourceUrl), headers: headers, tag: song);
    }
  }

  void updateCurrentSongBpm(int newBpm) {
    if (state.currentSong.id.isNotEmpty) {
      final updated = SongMetadata(
        id: state.currentSong.id,
        title: state.currentSong.title,
        artist: state.currentSong.artist,
        album: state.currentSong.album,
        artworkUrl: state.currentSong.artworkUrl,
        duration: state.currentSong.duration,
        source: state.currentSong.source,
        bpm: newBpm,
      );
      state = state.copyWith(currentSong: updated);
    }
  }

  Future<void> togglePlay() async {
    try {
      final isCurrentlyActive = _audioService.playing ||
          state.status == PlaybackStatus.playing ||
          state.status == PlaybackStatus.buffering ||
          state.status == PlaybackStatus.loading;
      if (isCurrentlyActive) {
        _playIntent++; // cancels any pending "ensure playing" retry
        _forcePlayingUntil = null;
        state = state.copyWith(status: PlaybackStatus.paused);
        await _audioService.pause();
        _syncStatusFromEngine();
      } else {
        state = state.copyWith(status: PlaybackStatus.playing);
        await _ensurePlaybackStarted();
      }
      _schedulePersistSession();
    } catch (e) {
      _setPlaybackError('togglePlay', e);
    }
  }

  Future<void> pause() async {
    try {
      _playIntent++; // cancels any pending "ensure playing" retry
      _forcePlayingUntil = null;
      state = state.copyWith(status: PlaybackStatus.paused);
      await _audioService.pause();
      _syncStatusFromEngine();
      _schedulePersistSession();
    } catch (e) {
      _setPlaybackError('pause', e);
    }
  }

  Future<void> play() async {
    try {
      state = state.copyWith(status: PlaybackStatus.playing);
      await _ensurePlaybackStarted();
      _schedulePersistSession();
    } catch (e) {
      _setPlaybackError('play', e);
    }
  }

  void seek(Duration position) {
    _audioService.seek(position);
    _schedulePersistSession();
  }

  void setVolume(double volume) {
    final clamped = volume.clamp(0.0, 1.0);
    _audioService.setVolume(clamped);
    state = state.copyWith(volume: clamped);
    _isarService.getSettings().then((m) {
      m.volume = clamped;
      _isarService.saveSettings(m);
    }).catchError((_) {});
    _schedulePersistSession();
  }

  void seekRelative(int seconds) {
    final currentPosition = _audioService.position;
    final duration = _audioService.duration ?? Duration.zero;
    final nextPosition = currentPosition + Duration(seconds: seconds);
    
    // Clamp to [0, duration]
    if (nextPosition < Duration.zero) {
      _audioService.seek(Duration.zero);
    } else if (nextPosition > duration) {
      _audioService.seek(duration);
    } else {
      _audioService.seek(nextPosition);
    }
    _schedulePersistSession();
  }

  void setRepeatMode(PlaybackRepeatMode mode) {
    state = state.copyWith(repeatMode: mode);
    final loopMode = switch (mode) {
      PlaybackRepeatMode.off => LoopMode.off,
      PlaybackRepeatMode.all => LoopMode.all,
      PlaybackRepeatMode.one => LoopMode.one,
    };
    try {
      globalAudioHandler.player.setLoopMode(loopMode);
    } catch (e) {
      Log.w('AudioNotifier: setLoopMode failed: $e');
    }
    Log.d('AudioNotifier: Repeat mode set to $mode');
    _schedulePersistSession();
  }

  void toggleRepeatMode() {
    final nextMode = switch (state.repeatMode) {
      PlaybackRepeatMode.off => PlaybackRepeatMode.all,
      PlaybackRepeatMode.all => PlaybackRepeatMode.one,
      PlaybackRepeatMode.one => PlaybackRepeatMode.off,
    };
    setRepeatMode(nextMode);
  }

  Future<void> replay() async {
    try {
      await _audioService.seek(Duration.zero);
      await _ensurePlaybackStarted();
    } catch (e) {
      Log.e('AudioNotifier: replay failed: $e');
    }
  }

  /// Normalizes file path separators for Windows.
  /// just_audio_windows passes paths directly to WMF which requires backslashes.
  String _normalizePath(String path) {
    if (Platform.isWindows) {
      return p.normalize(path).replaceAll('/', '\\');
    }
    return p.normalize(path);
  }

  Timer? _sleepTimer;

  void setSleepTimer(Duration? duration) {
    _sleepTimer?.cancel();
    if (duration == null) {
      state = state.copyWith(clearSleepTimer: true);
      Log.d('AudioNotifier: Sleep timer cancelled.');
      return;
    }

    final expireTime = DateTime.now().add(duration);
    state = state.copyWith(sleepTimerRemaining: duration);
    Log.d('AudioNotifier: Sleep timer set for ${duration.inMinutes}m.');

    _sleepTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      final remaining = expireTime.difference(DateTime.now());
      if (remaining.isNegative) {
        timer.cancel();
        _audioService.pause();
        state = state.copyWith(clearSleepTimer: true);
        Log.d('AudioNotifier: Sleep timer expired, playback paused.');
      } else {
        state = state.copyWith(sleepTimerRemaining: remaining);
      }
    });
  }

  void setEqPreset(String preset) {
    state = state.copyWith(eqPreset: preset);
    Log.d('AudioNotifier: Equalizer preset changed to "$preset".');
    
    final equalizer = globalAudioHandler.equalizer;
    if (equalizer != null) {
      // Define preset gains [60Hz, 230Hz, 910Hz, 4kHz, 14kHz]
      final Map<String, List<double>> presets = {
        'Flat': [0.0, 0.0, 0.0, 0.0, 0.0],
        'Bass Boost': [5.0, 3.0, 0.0, 0.0, -1.0],
        'Vocal': [-2.0, 0.0, 3.0, 4.0, 1.0],
        'Electronic': [4.0, 1.5, 0.0, 2.5, 3.5],
        'Rock': [3.0, 1.5, -1.0, 2.0, 4.0],
      };
      final gains = presets[preset] ?? presets['Flat']!;
      
      equalizer.setEnabled(true);
      // Apply asynchronously
      Future.microtask(() async {
        try {
          final params = await equalizer.parameters;
          for (int i = 0; i < params.bands.length && i < gains.length; i++) {
            await params.bands[i].setGain(gains[i]);
          }
        } catch (e) {
          Log.w('AudioNotifier: Failed to apply EQ preset gains: $e');
        }
      });
    }
  }

  Future<void> _updateAudioFormatInfo(SongMetadata song) async {
    if (song.id.isEmpty) {
      state = state.copyWith(
        clearAudioFormat: true,
        clearAudioBitrate: true,
        clearAudioSize: true,
      );
      return;
    }

    String? localPath;
    if (song.source == AudioSourceType.local) {
      if (File(song.id).existsSync()) {
        localPath = song.id;
      }
    }
    if (localPath == null) {
      try {
        final dbSong = await _isarService.getSongById(song.id);
        if (dbSong != null && dbSong.localPath != null && File(dbSong.localPath!).existsSync()) {
          localPath = dbSong.localPath;
        }
      } catch (_) {}
    }
    if (localPath == null) {
      try {
        final sanitizedTitle = YoutubeService.sanitizeFilePart(song.title);
        final downloadsDir = await AppStoragePaths.downloadsDirectory();
        if (await downloadsDir.exists()) {
          final rawId = song.id.replaceAll('deezer_', '').replaceAll('youtube_', '').replaceAll('jamendo_', '');
          await for (final entity in downloadsDir.list(recursive: false)) {
            if (entity is File) {
              final fileName = p.basename(entity.path).toLowerCase();
              if ((rawId.isNotEmpty && fileName.contains(rawId.toLowerCase())) ||
                  (sanitizedTitle.length > 2 && fileName.contains(sanitizedTitle.toLowerCase()))) {
                localPath = entity.path;
                break;
              }
            }
          }
        }
      } catch (_) {}
    }

    if (localPath != null) {
      try {
        final file = File(localPath);
        if (await file.exists()) {
          final sizeInBytes = await file.length();
          final ext = p.extension(localPath).replaceAll('.', '').toUpperCase();
          final format = ext.isEmpty ? 'Unknown' : ext;
          final durationMs = song.duration.inMilliseconds;
          
          double bitrateKbps = 0.0;
          if (durationMs > 0) {
            bitrateKbps = (sizeInBytes * 8) / durationMs;
          }
          
          if (!mounted || state.currentSong.id != song.id) return;
          state = state.copyWith(
            audioFormat: format,
            audioBitrate: '${bitrateKbps.round()} kbps',
            audioSize: '${(sizeInBytes / (1024 * 1024)).toStringAsFixed(1)} MB',
          );
          return;
        }
      } catch (e) {
        Log.e('AudioNotifier: Failed to resolve local audio info: $e');
      }
    }

    _checkRemoteAudioInfo(song.id);
  }

  void _checkRemoteAudioInfo(String songId) {
    final streamInfo = YoutubeProxyServer.getStreamInfoForSong(songId);
    if (streamInfo != null) {
      final sizeMb = streamInfo.size.totalBytes / (1024 * 1024);
      final bitrateKbps = streamInfo.bitrate.bitsPerSecond / 1000;
      final format = streamInfo.codec.subtype.toUpperCase();
      if (!mounted || state.currentSong.id != songId) return;
      state = state.copyWith(
        audioFormat: format,
        audioBitrate: '${bitrateKbps.round()} kbps',
        audioSize: '${sizeMb.toStringAsFixed(1)} MB',
      );
    } else {
      Future.delayed(const Duration(seconds: 1), () {
        if (!mounted) return;
        if (state.currentSong.id == songId) {
          final streamInfo = YoutubeProxyServer.getStreamInfoForSong(songId);
          if (streamInfo != null) {
            final sizeMb = streamInfo.size.totalBytes / (1024 * 1024);
            final bitrateKbps = streamInfo.bitrate.bitsPerSecond / 1000;
            final format = streamInfo.codec.subtype.toUpperCase();
            state = state.copyWith(
              audioFormat: format,
              audioBitrate: '${bitrateKbps.round()} kbps',
              audioSize: '${sizeMb.toStringAsFixed(1)} MB',
            );
          } else {
            state = state.copyWith(
              audioFormat: 'AAC/OPUS',
              audioBitrate: '160 kbps (Est)',
              audioSize: 'Streaming',
            );
          }
        }
      });
    }
  }

  @override
  void dispose() {
    _sleepTimer?.cancel();
    _sessionPersistDebounce?.cancel();
    unawaited(_persistPlaybackSession());

    for (final sub in _subs) {
      sub.cancel();
    }
    _visualizerTimer?.cancel();
    _frequencyController.close();
    _fetchingBpm.clear();
    super.dispose();
  }
}


/// One entry of the cached downloads-folder listing.
class _DownloadedFile {
  final String path;
  final String lowerName;
  const _DownloadedFile(this.path, this.lowerName);
}
