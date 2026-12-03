import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../domain/entities/song_entity.dart';
import '../../state/recommendations_provider.dart';
import '../../common/aether_song_tile.dart';
import '../../common/vercel_hover_button.dart';

import '../../state/audio_state.dart';
import '../../state/audio_provider.dart';
import '../../state/library_provider.dart';
import '../../state/playlist_provider.dart';
import '../../state/download_state_provider.dart';
import '../../theme/aether_colors.dart';
import '../../../core/services/toast_service.dart';


class DiscoveryRecommendationsView extends ConsumerStatefulWidget {
  final Function(SongEntity) onDownload;
  final Function(BuildContext, WidgetRef, SongEntity) onAddToPlaylist;

  const DiscoveryRecommendationsView({
    super.key,
    required this.onDownload,
    required this.onAddToPlaylist,
  });

  @override
  ConsumerState<DiscoveryRecommendationsView> createState() => _DiscoveryRecommendationsViewState();
}

class _DiscoveryRecommendationsViewState extends ConsumerState<DiscoveryRecommendationsView> {
  /// Debounce guard: ignore taps within 600ms of the previous one to prevent
  /// Android double-tap from firing two concurrent playPlaylist() calls.
  DateTime? _lastTapTime;

  bool _guardTap() {
    final now = DateTime.now();
    if (_lastTapTime != null && now.difference(_lastTapTime!) < const Duration(milliseconds: 600)) {
      return false; // too soon — skip
    }
    _lastTapTime = now;
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(recommendationsProvider);
    final library = ref.watch(libraryProvider);
    final downloadState = ref.watch(downloadStateProvider);

    final favoriteIds = library.favoriteSongs.map((s) => s.id).toSet();
    final downloadedIds = downloadState.alreadyDownloadedIds;
    final localDownloadedIds = library.allSongs
      .where((s) => s.localPath != null)
      .map((s) => s.id)
      .toSet();
    final excludedIds = {
      ...favoriteIds,
      ...downloadedIds,
      ...localDownloadedIds,
    };

    final filteredTrending = state.trendingSongs
      .where((song) => !excludedIds.contains(song.id))
        .toList();

    final filteredSimilar = state.similarSongs
      .where((song) => !excludedIds.contains(song.id))
        .toList();

    final visibleReasons = <String, String>{
      for (final song in filteredSimilar)
        song.id: state.similarReasons[song.id] ?? 'ARTIST MATCH',
    };
    final hasPersonalizedReason = visibleReasons.values.any((r) => r != 'TRENDING FALLBACK');

    final hasLibrary = library.allSongs.isNotEmpty;

    String subtitle;
    switch (state.mode) {
      case RecommendationMode.currentTrack:
        final active = ref.watch(audioProvider).currentSong;
        final hasActiveSong = active.id.isNotEmpty && active.title.isNotEmpty && active.artist.isNotEmpty;
        subtitle = hasActiveSong
            ? 'Similar to "${active.title}" by ${active.artist}'
            : 'Play a song to get matching recommendations';
        break;
      case RecommendationMode.currentArtist:
        final active = ref.watch(audioProvider).currentSong;
        final hasActiveArtist = active.id.isNotEmpty && active.artist.isNotEmpty;
        subtitle = hasActiveArtist
            ? 'Radio feed for ${active.artist}'
            : 'Play a song to get artist radio recommendations';
        break;
      case RecommendationMode.auto:
      default:
        subtitle = state.baseIdeaArtist != null
            ? 'Because you listen to ${state.baseIdeaArtist}'
            : (hasLibrary
                ? (hasPersonalizedReason
                    ? 'Based on your library'
                    : 'Fallback picks while we learn your taste')
                : 'Like songs to unlock this section');
        break;
    }

    if (state.isLoading && state.similarSongs.isEmpty && state.trendingSongs.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 48),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CircularProgressIndicator(strokeWidth: 2, color: AetherColors.accentCyan),
              SizedBox(height: 16),
              Text(
                'SEARCHING SIMILAR TRACKS...',
                style: TextStyle(color: Colors.white38, fontSize: 11, letterSpacing: 1.5),
              ),
            ],
          ),
        ),
      );
    }

    if (filteredTrending.isEmpty && filteredSimilar.isEmpty && !hasLibrary) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.explore_outlined, color: Colors.white10, size: 48),
            const SizedBox(height: 16),
            const Text(
              'START YOUR SEARCH',
              style: TextStyle(color: Colors.white12, letterSpacing: 2, fontSize: 10),
            ),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildSectionHeader(
            title: 'FOR YOU',
            subtitle: subtitle,
            isLoading: state.isLoading,
            onRefresh: () => ref.read(recommendationsProvider.notifier).refresh(),
            onTune: () => _showTuningSheet(context, ref),
          ),
          if (state.isLoading && state.similarSongs.isNotEmpty) ...[
            const SizedBox(height: 8),
            const ClipRRect(
              borderRadius: BorderRadius.all(Radius.circular(2)),
              child: LinearProgressIndicator(
                minHeight: 2,
                color: AetherColors.accentCyan,
                backgroundColor: Colors.transparent,
              ),
            ),
          ],
          const SizedBox(height: 16),
          if (filteredSimilar.isNotEmpty)
            _buildList(filteredSimilar)
          else if (!state.isLoading)
            const Padding(
              padding: EdgeInsets.only(bottom: 6),
              child: Text(
                'NO PERSONALIZED PICKS YET',
                style: TextStyle(color: Colors.white24, fontSize: 10, letterSpacing: 1.2),
              ),
            ),
          if (filteredSimilar.isNotEmpty && filteredSimilar.length < 4)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text(
                'LOW CONFIDENCE RECOMMENDATIONS',
                style: TextStyle(color: Colors.amber, fontSize: 10, letterSpacing: 1.2),
              ),
            ),
          const SizedBox(height: 32),
        
        if (filteredTrending.isNotEmpty) ...[
          _buildSectionHeader(
            title: 'TRENDING WORLDWIDE',
            subtitle: 'Top hits right now',
          ),
          const SizedBox(height: 16),
          _buildList(filteredTrending),
        ],
          const SizedBox(height: 64),
        ],
      ),
    );
  }

  Widget _buildSectionHeader({
    required String title,
    required String subtitle,
    bool isLoading = false,
    VoidCallback? onRefresh,
    VoidCallback? onTune,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                  letterSpacing: 2,
                ),
              ),
            ),
            if (onTune != null)
              AetherIconButton(
                tooltip: 'Tune recommendation seed',
                icon: Icons.tune_rounded,
                size: 16,
                buttonSize: 34,
                color: AetherColors.accentCyan,
                onPressed: isLoading ? null : onTune,
              ),
            if (onRefresh != null) ...[
              const SizedBox(width: 4),
              if (isLoading)
                const SizedBox(
                  width: 34,
                  height: 34,
                  child: Center(
                    child: SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: AetherColors.accentCyan,
                      ),
                    ),
                  ),
                )
              else
                AetherIconButton(
                  tooltip: 'Refresh recommendations',
                  icon: Icons.refresh_rounded,
                  size: 16,
                  buttonSize: 34,
                  color: Colors.white70,
                  onPressed: onRefresh,
                ),
            ],
          ],
        ),
        const SizedBox(height: 4),
        Text(
          isLoading ? 'Searching for similar songs...' : subtitle,
          style: TextStyle(
            color: isLoading ? AetherColors.accentCyan : Colors.white38,
            fontSize: 12,
            fontWeight: isLoading ? FontWeight.w500 : FontWeight.normal,
          ),
        ),
      ],
    );
  }

  void _showTuningSheet(BuildContext context, WidgetRef ref) {
    final state = ref.read(recommendationsProvider);
    final activeSong = ref.read(audioProvider).currentSong;

    showModalBottomSheet(
      context: context,
      backgroundColor: AetherColors.ultraDarkGray,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (context) {
        return Container(
          padding: const EdgeInsets.all(24),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.tune_rounded, color: AetherColors.accentCyan, size: 20),
                    const SizedBox(width: 12),
                    const Text(
                      'RECOMMENDATION SEED',
                      style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, letterSpacing: 1.5, fontSize: 13),
                    ),
                    const Spacer(),
                    IconButton(
                      icon: const Icon(Icons.close_rounded, color: Colors.white38, size: 20),
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                _buildModeTile(
                  context,
                  ref,
                  mode: RecommendationMode.auto,
                  title: 'Auto Mix',
                  subtitle: 'Balances favorite artists, library history, and active playback',
                  isSelected: state.mode == RecommendationMode.auto,
                  onTap: () {
                    ref.read(recommendationsProvider.notifier).resetToAuto();
                    Navigator.pop(context);
                  },
                ),
                _buildModeTile(
                  context,
                  ref,
                  mode: RecommendationMode.currentTrack,
                  title: 'Currently Playing Song',
                  subtitle: (activeSong.id.isNotEmpty && activeSong.title.isNotEmpty && activeSong.artist.isNotEmpty)
                      ? '"${activeSong.title}" by ${activeSong.artist}'
                      : 'Play a song to generate recommendations matching its style',
                  isSelected: state.mode == RecommendationMode.currentTrack,
                  onTap: (activeSong.id.isNotEmpty && activeSong.title.isNotEmpty && activeSong.artist.isNotEmpty)
                      ? () {
                          ref.read(recommendationsProvider.notifier).setMode(RecommendationMode.currentTrack);
                          Navigator.pop(context);
                        }
                      : null,
                ),
                _buildModeTile(
                  context,
                  ref,
                  mode: RecommendationMode.currentArtist,
                  title: 'Currently Playing Artist',
                  subtitle: (activeSong.id.isNotEmpty && activeSong.artist.isNotEmpty)
                      ? 'Radio feed for ${activeSong.artist}'
                      : 'Play a song to generate a radio feed for its artist',
                  isSelected: state.mode == RecommendationMode.currentArtist,
                  onTap: (activeSong.id.isNotEmpty && activeSong.artist.isNotEmpty)
                      ? () {
                          ref.read(recommendationsProvider.notifier).setMode(RecommendationMode.currentArtist);
                          Navigator.pop(context);
                        }
                      : null,
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildModeTile(
    BuildContext context,
    WidgetRef ref, {
    required RecommendationMode mode,
    required String title,
    required String subtitle,
    required bool isSelected,
    VoidCallback? onTap,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: isSelected ? AetherColors.accentCyan.withValues(alpha: 0.12) : Colors.white.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: isSelected ? AetherColors.accentCyan.withValues(alpha: 0.5) : Colors.white.withValues(alpha: 0.08),
        ),
      ),
      child: ListTile(
        title: Text(title, style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600)),
        subtitle: Text(subtitle, style: const TextStyle(color: Colors.white38, fontSize: 11)),
        trailing: isSelected ? const Icon(Icons.check_circle_rounded, color: AetherColors.accentCyan, size: 18) : null,
        onTap: onTap,
      ),
    );
  }

  Widget _buildList(List<SongEntity> songs) {
    return ListView.separated(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.zero,
      itemCount: songs.length,
      separatorBuilder: (context, index) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        final song = songs[index];
        return AetherSongTile(
          song: song,
          showDownloadStatus: true,
          onDownload: () => widget.onDownload(song),
          onTap: () {
            if (!_guardTap()) return; // debounce Android double-tap
            // Only the tapped song: a list of recommendations is not a playlist.
            ref.read(audioProvider.notifier).playPlaylist([SongMetadata.fromEntity(song)], 0);
          },
          // Use extraMenuItems so the standard heart + menu is preserved
          // and the recommendation-specific actions are appended below.
          extraMenuItems: [
            const PopupMenuDivider(),
            PopupMenuItem(
              value: 'dislike_song',
              child: Row(
                children: [
                  const Icon(Icons.hide_source_rounded, size: 16, color: Colors.white70),
                  const SizedBox(width: 10),
                  const Text('Not interested in song', style: TextStyle(color: Colors.white70, fontSize: 13)),
                ],
              ),
            ),
            PopupMenuItem(
              value: 'dislike_artist',
              child: Row(
                children: [
                  const Icon(Icons.block_rounded, size: 16, color: Colors.amber),
                  const SizedBox(width: 10),
                  Text("Don't recommend ${song.artist}", style: const TextStyle(color: Colors.amber, fontSize: 13)),
                ],
              ),
            ),
          ],
          onExtraMenuItemSelected: (value) {
            if (value == 'dislike_song') {
              ref.read(recommendationsProvider.notifier).dislikeSong(song);
              ToastService.show(context, 'Removed "${song.title}" from recommendations');
            } else if (value == 'dislike_artist') {
              ref.read(recommendationsProvider.notifier).dislikeArtist(song.artist);
              ToastService.show(context, 'Muted recommendations for ${song.artist}');
            }
          },
        );
      },
    );
  }
}
