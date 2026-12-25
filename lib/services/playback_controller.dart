import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import '../models/youtube_search_item.dart';
import 'audio_handler.dart';
import 'chunked_youtube_audio_source.dart';
import 'storage_service.dart';
import 'youtube_service.dart';

enum PlaybackLoopMode { off, all, one }

class PlaybackController extends ChangeNotifier {
  PlaybackController({
    required YoutubeService youtubeService,
    StorageService? storageService,
    AudioPlayer? player,
    ShunoAudioHandler? audioHandler,
    bool pauseOnBackground = false,
  }) : _youtubeService = youtubeService,
       _storageService = storageService,
       _player = player,
       _audioHandler = audioHandler,
       _pauseOnBackground = pauseOnBackground,
       _playbackSpeed = storageService?.playbackSpeed ?? 1.0;

  final YoutubeService _youtubeService;
  final StorageService? _storageService;
  final ShunoAudioHandler? _audioHandler;
  final bool _pauseOnBackground;
  AudioPlayer? _player;
  double _playbackSpeed;

  StreamSubscription<PlayerState>? _stateSubscription;
  StreamSubscription<PlayerException>? _errorSubscription;
  StreamSubscription<Duration>? _positionSubscription;
  StreamSubscription<Duration?>? _durationSubscription;
  StreamSubscription<Duration>? _bufferedSubscription;

  final List<YoutubeSearchItem> _history = [];
  final List<YoutubeSearchItem> _userQueue = [];
  final List<YoutubeSearchItem> _contextQueue = [];
  final List<YoutubeSearchItem> _autoQueue = [];

  YoutubeSearchItem? _selected;
  String? _error;
  bool _loading = false;
  bool _disposed = false;
  bool _foreground = true;
  int _request = 0;
  bool _isHandlingTrackCompletion = false;
  bool _isStagingAutoplay = false;

  PlaybackLoopMode _loopMode = PlaybackLoopMode.off;
  bool _isShuffle = false;
  List<YoutubeSearchItem> _originalQueueOrder = [];

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Duration _bufferedPosition = Duration.zero;
  late final ValueNotifier<Duration> _positionNotifier =
      ValueNotifier<Duration>(_position);
  late final ValueNotifier<Duration> _durationNotifier =
      ValueNotifier<Duration>(_duration);
  late final ValueNotifier<Duration> _bufferedPositionNotifier =
      ValueNotifier<Duration>(_bufferedPosition);

  Timer? _sleepTimer;
  Timer? _sleepTimerTicker;
  DateTime? _sleepTimerEndTime;
  bool _sleepAtEndOfTrack = false;
  DateTime _lastPositionSave = DateTime.fromMillisecondsSinceEpoch(0);

  List<YoutubeSearchItem> get userQueue => List.unmodifiable(_userQueue);
  List<YoutubeSearchItem> get contextQueue => List.unmodifiable(_contextQueue);
  List<YoutubeSearchItem> get autoQueue => List.unmodifiable(_autoQueue);

  List<YoutubeSearchItem> get queue {
    final list = <YoutubeSearchItem>[];
    list.addAll(_history);
    if (_selected != null) {
      list.add(_selected!);
    }
    list.addAll(_userQueue);
    list.addAll(_contextQueue);
    list.addAll(_autoQueue);
    return List.unmodifiable(list);
  }

  int get currentIndex =>
      (_selected == null && _history.isEmpty) ? -1 : _history.length;

  bool isUserQueued(String id) => _userQueue.any((item) => item.id == id);
  YoutubeSearchItem? get selected => _selected;
  String? get error => _error;
  bool get isLoading => _loading;
  bool get isBuffering => _player?.processingState == ProcessingState.buffering;
  bool get isCompleted => _player?.processingState == ProcessingState.completed;
  bool get isPlaying =>
      (_player?.playing ?? false) && !isCompleted && _error == null;

  PlaybackLoopMode get loopMode => _loopMode;
  bool get isShuffle => _isShuffle;
  Duration get position => _position;
  Duration get duration => _duration;
  Duration get bufferedPosition => _bufferedPosition;
  ValueListenable<Duration> get positionNotifier => _positionNotifier;
  ValueListenable<Duration> get durationNotifier => _durationNotifier;
  ValueListenable<Duration> get bufferedPositionNotifier =>
      _bufferedPositionNotifier;
  ShunoAudioHandler? get audioHandler => _audioHandler;

  bool get hasNext =>
      _userQueue.isNotEmpty ||
      _contextQueue.isNotEmpty ||
      _autoQueue.isNotEmpty ||
      (_loopMode == PlaybackLoopMode.all && queue.isNotEmpty) ||
      (_storageService != null && _storageService.autoplay);
  bool get hasPrevious => _history.isNotEmpty || _position.inSeconds > 3;

  @override
  void notifyListeners() {
    _syncAudioHandler();
    super.notifyListeners();
  }

  void _syncAudioHandler() {
    final handler = _audioHandler;
    if (handler == null || _disposed) return;
    handler.syncPlaybackState(
      isPlaying: isPlaying,
      isLoading: _loading,
      isBuffering: isBuffering,
      isCompleted: isCompleted,
      position: _position,
      bufferedPosition: _bufferedPosition,
      speed: _playbackSpeed,
      error: _error,
      currentIndex: currentIndex >= 0 ? currentIndex : null,
      hasPrevious: hasPrevious,
      hasNext: hasNext,
    );
  }

  bool get hasSleepTimer => _sleepTimer != null || _sleepAtEndOfTrack;
  bool get isSleepAtEndOfTrack => _sleepAtEndOfTrack;
  Duration? get sleepTimerRemaining {
    if (_sleepTimerEndTime == null) return null;
    final diff = _sleepTimerEndTime!.difference(DateTime.now());
    return diff.isNegative ? Duration.zero : diff;
  }

  String? get sleepTimerRemainingFormatted {
    if (_sleepAtEndOfTrack) return 'End of track';
    final rem = sleepTimerRemaining;
    if (rem == null) return null;
    final minutes = rem.inMinutes;
    final seconds = rem.inSeconds % 60;
    if (minutes > 0) {
      return '${minutes}m ${seconds}s';
    }
    return '${seconds}s';
  }

  void setSleepTimer(Duration? duration, {bool endOfTrack = false}) {
    cancelSleepTimer();
    if (endOfTrack) {
      _sleepAtEndOfTrack = true;
      notifyListeners();
      return;
    }
    if (duration != null && duration > Duration.zero) {
      _sleepTimerEndTime = DateTime.now().add(duration);
      _sleepTimer = Timer(duration, () {
        cancelSleepTimer();
        _player?.pause();
        notifyListeners();
      });
      _sleepTimerTicker = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!_disposed) {
          notifyListeners();
        }
      });
      notifyListeners();
    }
  }

  void cancelSleepTimer() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTimerTicker?.cancel();
    _sleepTimerTicker = null;
    _sleepTimerEndTime = null;
    _sleepAtEndOfTrack = false;
    notifyListeners();
  }

  double get playbackSpeed => _playbackSpeed;

  Future<void> setPlaybackSpeed(double speed) async {
    if (speed <= 0 || _playbackSpeed == speed) return;
    _playbackSpeed = speed;
    if (_player != null) {
      await _player!.setSpeed(speed);
    }
    await _storageService?.setPlaybackSpeed(speed);
    notifyListeners();
  }

  void _saveOfflinePositionIfNeeded(Duration pos, {bool force = false}) {
    final sel = _selected;
    if (sel == null || _storageService == null) return;
    if (!_storageService.isDownloaded(sel.id)) return;

    final now = DateTime.now();
    if (force || now.difference(_lastPositionSave).inSeconds >= 3) {
      _lastPositionSave = now;
      _storageService.updatePlaybackPosition(sel.id, pos);
    }
  }

  AudioPlayer _preparePlayer() {
    final player = _player ??= AudioPlayer();
    if (_playbackSpeed != 1.0) {
      player.setSpeed(_playbackSpeed);
    }
    _stateSubscription ??= player.playerStateStream.listen((state) {
      if (_disposed) return;
      if (state.processingState == ProcessingState.completed) {
        Future.microtask(_onTrackCompleted);
      }
      notifyListeners();
    });

    _errorSubscription ??= player.errorStream.listen((_) {
      if (!_disposed) {
        _error = 'Playback failed. Check your connection or try another video.';
        notifyListeners();
      }
    });

    _positionSubscription ??= player.positionStream.listen((pos) {
      if (!_disposed) {
        _position = pos;
        _positionNotifier.value = pos;
        _saveOfflinePositionIfNeeded(pos);
      }
    });

    _durationSubscription ??= player.durationStream.listen((dur) {
      if (!_disposed && dur != null) {
        _duration = dur;
        _durationNotifier.value = dur;
        if (_selected != null) {
          _audioHandler?.updateMediaItemFromSearchItem(
            _selected!.copyWith(duration: dur),
          );
        }
        notifyListeners();
      }
    });

    _bufferedSubscription ??= player.bufferedPositionStream.listen((buf) {
      if (!_disposed) {
        _bufferedPosition = buf;
        _bufferedPositionNotifier.value = buf;
        _syncAudioHandler();
      }
    });

    return player;
  }

  List<YoutubeSearchItem> get upNext =>
      List.unmodifiable([..._userQueue, ..._contextQueue, ..._autoQueue]);

  List<YoutubeSearchItem> get previousTracks => List.unmodifiable(_history);

  void clearUpNext() {
    if (_userQueue.isEmpty && _contextQueue.isEmpty && _autoQueue.isEmpty) return;
    _userQueue.clear();
    _contextQueue.clear();
    _autoQueue.clear();
    _audioHandler?.updateQueueFromSearchItems(queue);
    notifyListeners();
  }

  void clearUserQueue() {
    if (_userQueue.isEmpty) return;
    _userQueue.clear();
    _audioHandler?.updateQueueFromSearchItems(queue);
    notifyListeners();
  }

  void preWarmTrack(String videoId, {bool highQuality = true}) {
    if (_disposed) return;
    unawaited(
      _youtubeService
          .resolveAudioUrl(videoId, highQuality: highQuality)
          .catchError((_) => Uri()),
    );
  }

  Future<void> playItem(YoutubeSearchItem item, {Duration? initialPosition}) async {
    if (_disposed || _loading) return;
    if (_selected?.id == item.id) {
      if (initialPosition != null) {
        await seek(initialPosition);
      }
      return;
    }

    _userQueue.removeWhere((e) => e.id == item.id);
    _contextQueue.removeWhere((e) => e.id == item.id);
    _history.removeWhere((e) => e.id == item.id);
    // Spotify behavior: purge transient autoplay recommendations when user plays a new track
    _autoQueue.clear();

    if (_selected != null) {
      _history.add(_selected!);
    }
    _selected = item;
    _audioHandler?.updateQueueFromSearchItems(queue);
    notifyListeners();
    await _loadAndPlay(item, initialPosition: initialPosition);
  }

  Future<void> playQueue(
    List<YoutubeSearchItem> items, {
    int initialIndex = 0,
  }) async {
    if (items.isEmpty) return;
    _history.clear();
    _userQueue.clear();
    _contextQueue.clear();
    _autoQueue.clear();
    _originalQueueOrder = List.of(items);
    final clampedIndex = initialIndex.clamp(0, items.length - 1);
    _history.addAll(items.take(clampedIndex));
    final current = items[clampedIndex];
    _selected = current;
    _contextQueue.addAll(items.skip(clampedIndex + 1));
    _audioHandler?.updateQueueFromSearchItems(queue);
    notifyListeners();
    await _loadAndPlay(current);
  }

  void addToQueue(YoutubeSearchItem item) {
    _userQueue.removeWhere((e) => e.id == item.id);
    _contextQueue.removeWhere((e) => e.id == item.id);
    _autoQueue.removeWhere((e) => e.id == item.id);
    _userQueue.add(item);
    _audioHandler?.updateQueueFromSearchItems(queue);
    notifyListeners();
    if (_selected == null && !_loading) {
      playItem(item);
    }
  }

  void playNext(YoutubeSearchItem item) {
    if (_selected == null) {
      playItem(item);
      return;
    }
    _userQueue.removeWhere((e) => e.id == item.id);
    _contextQueue.removeWhere((e) => e.id == item.id);
    _autoQueue.removeWhere((e) => e.id == item.id);
    _userQueue.insert(0, item);
    _audioHandler?.updateQueueFromSearchItems(queue);
    notifyListeners();
  }

  void removeAt(int index) {
    final total = queue;
    if (index < 0 || index >= total.length) return;

    if (index < _history.length) {
      _history.removeAt(index);
      _audioHandler?.updateQueueFromSearchItems(queue);
      notifyListeners();
      return;
    }

    final currentIndexPos = _history.length;
    if (index == currentIndexPos) {
      if (_userQueue.isNotEmpty || _contextQueue.isNotEmpty || _autoQueue.isNotEmpty) {
        unawaited(skipToNext());
      } else if (_history.isNotEmpty) {
        final prev = _history.removeLast();
        _selected = prev;
        _audioHandler?.updateQueueFromSearchItems(queue);
        notifyListeners();
        unawaited(_loadAndPlay(prev));
      } else {
        clearQueue();
      }
      return;
    }

    var upNextIndex = index - (currentIndexPos + 1);
    if (upNextIndex < _userQueue.length) {
      _userQueue.removeAt(upNextIndex);
    } else {
      upNextIndex -= _userQueue.length;
      if (upNextIndex < _contextQueue.length) {
        _contextQueue.removeAt(upNextIndex);
      } else {
        upNextIndex -= _contextQueue.length;
        if (upNextIndex < _autoQueue.length) {
          _autoQueue.removeAt(upNextIndex);
        }
      }
    }
    _audioHandler?.updateQueueFromSearchItems(queue);
    notifyListeners();
  }

  void reorder(int oldIndex, int newIndex) {
    final total = queue;
    if (oldIndex < 0 || oldIndex >= total.length) return;
    if (newIndex > oldIndex) newIndex--;
    final clampedNewIndex = newIndex.clamp(0, total.length - 1);
    if (oldIndex == clampedNewIndex) return;

    final currentIndexPos = _history.length;
    final upNextStart = currentIndexPos + 1;

    if (oldIndex >= upNextStart && clampedNewIndex >= upNextStart) {
      final upNextList = [..._userQueue, ..._contextQueue, ..._autoQueue];
      final relOld = oldIndex - upNextStart;
      final relNew = (clampedNewIndex - upNextStart).clamp(0, upNextList.length - 1);
      if (relOld >= 0 && relOld < upNextList.length) {
        final item = upNextList.removeAt(relOld);
        upNextList.insert(relNew, item);

        final targetUserCount = (relNew < _userQueue.length || relOld < _userQueue.length)
            ? (_userQueue.length + (relOld >= _userQueue.length ? 1 : 0))
            : _userQueue.length;
        final safeUserCount = targetUserCount.clamp(0, upNextList.length);
        _userQueue.clear();
        _userQueue.addAll(upNextList.take(safeUserCount));
        _contextQueue.clear();
        _contextQueue.addAll(upNextList.skip(safeUserCount));
        _autoQueue.clear();
      }
    }
    _audioHandler?.updateQueueFromSearchItems(queue);
    notifyListeners();
  }

  void clearQueue() {
    _history.clear();
    _userQueue.clear();
    _contextQueue.clear();
    _autoQueue.clear();
    _selected = null;
    _audioHandler?.updateMediaItemFromSearchItem(null);
    _audioHandler?.updateQueueFromSearchItems(const []);
    _player?.stop();
    notifyListeners();
  }

  Future<void> _loadAndPlay(
    YoutubeSearchItem item, {
    Duration? initialPosition,
  }) async {
    if (_disposed) return;
    final request = ++_request;

    // Save playback position of outgoing offline track if any
    if (_selected != null && _storageService != null && _position > Duration.zero) {
      _saveOfflinePositionIfNeeded(_position, force: true);
    }

    _selected = item;
    _error = null;
    _loading = true;
    _position = initialPosition ?? Duration.zero;
    _positionNotifier.value = _position;
    _duration = item.duration ?? Duration.zero;
    _durationNotifier.value = _duration;
    _audioHandler?.updateMediaItemFromSearchItem(item);
    _audioHandler?.updateQueueFromSearchItems(queue);
    notifyListeners();

    try {
      final player = _preparePlayer();
      await player.stop();
      if (_disposed) return;

      AudioSource audioSource;
      final isOffline = _storageService?.isDownloaded(item.id) ?? false;
      final downloadItem = _storageService?.getDownload(item.id);

      // Determine initial seek position: explicit or stored progress
      Duration? startPos = initialPosition;
      if (startPos == null &&
          isOffline &&
          downloadItem != null &&
          downloadItem.hasPlaybackProgress) {
        startPos = downloadItem.lastPosition;
      }
      if (startPos != null) {
        _position = startPos;
        _positionNotifier.value = startPos;
      }

      final mediaItem = MediaItem(
        id: item.id,
        album: item.channelName,
        title: item.title,
        artUri: item.thumbnailUrl.isNotEmpty
            ? Uri.tryParse(item.thumbnailUrl)
            : null,
        duration: item.duration,
      );

      if (isOffline &&
          downloadItem != null &&
          File(downloadItem.localPath).existsSync()) {
        audioSource = AudioSource.file(downloadItem.localPath, tag: mediaItem);
        await player.setAudioSource(
          audioSource,
          initialPosition: startPos,
        ).timeout(
          const Duration(seconds: 20),
        );
      } else {
        final highQuality = (_storageService?.audioQuality ?? 'high') == 'high';
        final url = await _youtubeService.resolveAudioUrl(
          item.id,
          highQuality: highQuality,
        );
        if (_disposed) return;

        final streamInfo = url.host.contains('googlevideo.com')
            ? _youtubeService.getCachedAudioStream(url)
            : null;
        if (streamInfo != null && streamInfo.contentLength > 0) {
          audioSource = ChunkedYouTubeAudioSource(
            url: streamInfo.url,
            totalBytes: streamInfo.contentLength,
            contentType: streamInfo.contentType,
            tag: mediaItem,
          );
        } else {
          audioSource = AudioSource.uri(
            url,
            tag: mediaItem,
          );
        }
        await player.setAudioSource(
          audioSource,
          initialPosition: startPos,
        ).timeout(
          const Duration(seconds: 20),
        );
      }
      if (_playbackSpeed != 1.0) {
        await player.setSpeed(_playbackSpeed);
      }

      if (_disposed || request != _request) return;
      _loading = false;
      notifyListeners();

      // Record in play history
      unawaited(_storageService?.addToHistory(item));

      if ((_foreground || !_pauseOnBackground) && _error == null) {
        unawaited(_play(request));
      }
      unawaited(_stageAutoplayNextTrackIfNeeded());
    } catch (error, stack) {
      if (_disposed || request != _request) return;
      debugPrint('Audio load failed: $error\n$stack');
      _youtubeService.clearCachedUrl(item.id);
      final errStr = error.toString();
      _error = errStr.contains('403')
          ? 'YouTube restricted playback for this video (403). Try another video.'
          : (errStr.contains('429') || errStr.contains('RequestLimitExceededException'))
          ? 'YouTube is temporarily rate-limiting requests. Please wait a moment.'
          : error is TimeoutException
          ? 'Audio loading timed out. Check your connection and retry.'
          : 'Could not play this video. Check your connection or try another video.';
      try {
        await _player?.stop();
      } catch (_) {}
      if (!_disposed) {
        _loading = false;
        notifyListeners();
      }
    }
  }

  Future<void> togglePlayback() async {
    if (_disposed || _loading || _selected == null) return;
    if (_error != null) {
      await _loadAndPlay(_selected!);
      return;
    }
    final player = _player;
    if (player == null) return;
    try {
      if (isPlaying) {
        _saveOfflinePositionIfNeeded(_position, force: true);
        await player.pause();
      } else {
        if (isCompleted) await player.seek(Duration.zero);
        if (!_disposed && (_foreground || !_pauseOnBackground)) {
          unawaited(_play(_request));
        }
        unawaited(_stageAutoplayNextTrackIfNeeded());
      }
    } catch (_) {
      if (!_disposed) {
        _error = 'Playback failed. Tap retry to reload this video.';
        notifyListeners();
      }
    }
  }

  Future<void> skipToNext() async {
    if (_disposed || _loading) return;

    // 1. Try remaining tracks in userQueue, contextQueue, autoQueue in order of priority
    while (_userQueue.isNotEmpty || _contextQueue.isNotEmpty || _autoQueue.isNotEmpty) {
      final YoutubeSearchItem candidate;
      if (_userQueue.isNotEmpty) {
        candidate = _userQueue.removeAt(0);
      } else if (_contextQueue.isNotEmpty) {
        candidate = _contextQueue.removeAt(0);
      } else {
        candidate = _autoQueue.removeAt(0);
      }

      if (_selected != null) {
        _history.add(_selected!);
      }
      _selected = candidate;
      _audioHandler?.updateQueueFromSearchItems(queue);
      notifyListeners();
      await _loadAndPlay(candidate);
      if (_error == null) {
        return;
      }
      // If loading this track failed and autoplay is not active, stop and show error
      if (_storageService?.autoplay != true) {
        return;
      }
      // Autoplay is active: skip past the unplayable track and try next
    }

    if (_loopMode == PlaybackLoopMode.all && queue.isNotEmpty) {
      final allTracks = List<YoutubeSearchItem>.from(queue);
      if (allTracks.isNotEmpty) {
        _history.clear();
        _userQueue.clear();
        _contextQueue.clear();
        _autoQueue.clear();
        final first = allTracks.first;
        _selected = first;
        _contextQueue.addAll(allTracks.skip(1));
        _audioHandler?.updateQueueFromSearchItems(queue);
        notifyListeners();
        await _loadAndPlay(first);
        return;
      }
    }

    // 2. Autoplay fallback: fetch related videos if enabled and nothing staged yet
    if ((_storageService != null && _storageService.autoplay) && _selected != null) {
      try {
        final current = _selected!;
        final related = await _youtubeService.getRelatedVideos(current);
        if (_disposed) return;
        final existingIds = queue.map((q) => q.id).toSet();
        final unplayed = related.where((r) => !existingIds.contains(r.id)).toList();

        // Multi-candidate fallback: try up to 3 candidates so 403 or dead links don't kill autoplay
        for (final candidate in unplayed.take(3)) {
          if (_disposed) return;
          if (_selected != null) {
            _history.add(_selected!);
          }
          _selected = candidate;
          _audioHandler?.updateQueueFromSearchItems(queue);
          notifyListeners();
          await _loadAndPlay(candidate);
          if (_error == null) {
            return;
          }
        }
      } catch (e) {
        if (kDebugMode) debugPrint('Autoplay fetch failed: $e');
      }
    }

    // Otherwise stop playback
    await _player?.stop();
  }

  Future<void> _stageAutoplayNextTrackIfNeeded() async {
    if (_disposed || _isStagingAutoplay) return;
    final storage = _storageService;
    if (storage == null || !storage.autoplay) return;
    if (_loopMode != PlaybackLoopMode.off) return;

    // Only stage when no upcoming tracks remain in any queue tier
    if (_userQueue.isNotEmpty || _contextQueue.isNotEmpty || _autoQueue.isNotEmpty) return;
    final current = _selected;
    if (current == null) return;

    _isStagingAutoplay = true;
    try {
      final related = await _youtubeService.getRelatedVideos(current);
      if (_disposed) return;
      if (_storageService?.autoplay != true) return;
      if (_loopMode != PlaybackLoopMode.off) return;
      if (_userQueue.isNotEmpty || _contextQueue.isNotEmpty || _autoQueue.isNotEmpty) return;
      if (_selected?.id != current.id) return;

      final existingIds = queue.map((q) => q.id).toSet();
      final unplayed = related.where((r) => !existingIds.contains(r.id)).toList();
      if (unplayed.isNotEmpty) {
        final nextItem = unplayed.first;
        _autoQueue.add(nextItem);
        _audioHandler?.updateQueueFromSearchItems(queue);
        notifyListeners();

        // Pre-warm audio stream resolution while network and wake-lock are active
        final highQuality = (_storageService?.audioQuality ?? 'high') == 'high';
        preWarmTrack(nextItem.id, highQuality: highQuality);
      }
    } catch (e) {
      if (kDebugMode) debugPrint('Autoplay staging failed: $e');
    } finally {
      _isStagingAutoplay = false;
    }
  }

  Future<void> skipToPrevious() async {
    if (_disposed || _loading) return;

    if (_position.inSeconds > 3) {
      await seek(Duration.zero);
      return;
    }

    if (_history.isNotEmpty) {
      final prev = _history.removeLast();
      if (_selected != null) {
        _contextQueue.insert(0, _selected!);
      }
      _selected = prev;
      _audioHandler?.updateQueueFromSearchItems(queue);
      notifyListeners();
      await _loadAndPlay(prev);
    } else {
      await seek(Duration.zero);
    }
  }

  Future<void> seek(Duration position) async {
    if (_disposed || _player == null) return;
    try {
      _position = position;
      _positionNotifier.value = position;
      await _player!.seek(position);
      _saveOfflinePositionIfNeeded(position, force: true);
      notifyListeners();
    } catch (_) {}
  }

  void setLoopMode(PlaybackLoopMode mode) {
    _loopMode = mode;
    notifyListeners();
  }

  void toggleLoopMode() {
    switch (_loopMode) {
      case PlaybackLoopMode.off:
        setLoopMode(PlaybackLoopMode.all);
        break;
      case PlaybackLoopMode.all:
        setLoopMode(PlaybackLoopMode.one);
        break;
      case PlaybackLoopMode.one:
        setLoopMode(PlaybackLoopMode.off);
        break;
    }
  }

  void toggleShuffle() {
    _isShuffle = !_isShuffle;
    if (_isShuffle) {
      _originalQueueOrder = List.of(queue);
      _contextQueue.shuffle();
    } else {
      if (_originalQueueOrder.isNotEmpty) {
        final currentId = _selected?.id;
        final remaining = _originalQueueOrder.where((e) => e.id != currentId).toList();
        _contextQueue.clear();
        _contextQueue.addAll(remaining);
      }
    }
    _audioHandler?.updateQueueFromSearchItems(queue);
    notifyListeners();
  }

  Future<void> _onTrackCompleted() async {
    if (_disposed || _isHandlingTrackCompletion) return;
    _isHandlingTrackCompletion = true;
    try {
      // Reset offline progress for completed track
      if (_selected != null && _storageService != null) {
        _storageService.clearPlaybackPosition(_selected!.id);
      }

      // Check sleep at end of track
      if (_sleepAtEndOfTrack) {
        cancelSleepTimer();
        await _player?.pause();
        return;
      }

      if (_loopMode == PlaybackLoopMode.one) {
        await seek(Duration.zero);
        unawaited(_play(_request));
        return;
      }
      if (_userQueue.isNotEmpty ||
          _contextQueue.isNotEmpty ||
          _autoQueue.isNotEmpty ||
          (_loopMode == PlaybackLoopMode.all && queue.isNotEmpty) ||
          (_storageService != null && _storageService.autoplay)) {
        await skipToNext();
      }
    } finally {
      _isHandlingTrackCompletion = false;
    }
  }

  Future<void> _play(int request) async {
    try {
      await _player!.play();
    } catch (_) {
      if (!_disposed && request == _request) {
        _error = 'Playback failed. Tap retry to reload this video.';
        notifyListeners();
      }
    }
  }

  Future<void> setForeground(bool foreground) async {
    _foreground = foreground;
    if (_pauseOnBackground && !_disposed && !foreground) {
      try {
        await _player?.pause();
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _request++;
    if (_selected != null && _position > Duration.zero) {
      _saveOfflinePositionIfNeeded(_position, force: true);
    }
    cancelSleepTimer();
    _audioHandler?.detachController();
    unawaited(_stateSubscription?.cancel());
    unawaited(_errorSubscription?.cancel());
    unawaited(_positionSubscription?.cancel());
    unawaited(_durationSubscription?.cancel());
    unawaited(_bufferedSubscription?.cancel());
    unawaited(_player?.dispose());
    _positionNotifier.dispose();
    _durationNotifier.dispose();
    _bufferedPositionNotifier.dispose();
    super.dispose();
  }
}
