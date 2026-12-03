import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'playback_spinner.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../domain/entities/song_entity.dart';
import '../state/library_provider.dart';
import '../state/playlist_provider.dart';
import '../theme/aether_colors.dart';
import 'aether_glass.dart';
import 'vercel_hover_button.dart';
import 'aether_network_image.dart';
import '../state/download_state_provider.dart';
import '../state/track_download_provider.dart';
import '../state/audio_state.dart';
import '../state/audio_provider.dart';
import 'source_badge.dart';
import 'fix_track_match_dialog.dart';
import '../../core/services/toast_service.dart';
import '../state/cloud_sync_provider.dart';

class AetherSongTile extends ConsumerWidget {
  final SongEntity song;
  final VoidCallback? onTap;
  final VoidCallback? onRemove;
  final VoidCallback? onDownload;
  final Widget? trailing;
  final bool showAlbum;
  final bool showDownloadStatus;

  /// Swipe right = Play next, swipe left = Add to queue. Turn off where the row is dragged for
  /// something else (for example a list that can be re-ordered).
  final bool enableSwipeActions;
  /// Extra items appended to the bottom of the standard "…" more-menu.
  /// Use this instead of [trailing] when you only need to add contextual
  /// actions (e.g. "Not interested") without losing the heart icon / standard items.
  final List<PopupMenuEntry<String>>? extraMenuItems;
  /// Called when one of [extraMenuItems] is selected.
  final void Function(String value)? onExtraMenuItemSelected;

  const AetherSongTile({
    super.key,
    required this.song,
    this.onTap,
    this.onRemove,
    this.onDownload,
    this.trailing,
    this.showAlbum = false,
    this.showDownloadStatus = true,
    this.enableSwipeActions = true,
    this.extraMenuItems,
    this.onExtraMenuItemSelected,
  });


  /// True when [song] is the playing track. The same id is always a match. Another id (for
  /// example the same song from Deezer and from YouTube) only matches when title AND artist
  /// are equal: matching on the title alone lit up every different song with the same title.
  static bool isSameTrack({
    required String currentId,
    required String currentTitle,
    required String currentArtist,
    required SongEntity song,
  }) {
    if (currentId.isEmpty) return false;
    if (currentId == song.id) return true;
    final title = currentTitle.trim().toLowerCase();
    final artist = currentArtist.trim().toLowerCase();
    if (title.isEmpty || artist.isEmpty) return false;
    return title == song.title.trim().toLowerCase() && artist == song.artist.trim().toLowerCase();
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Every watch below uses select(): a tile rebuilds only when something IT shows changes.
    // (Before, each tile watched the whole audio state and rebuilt on every position tick,
    // and `watch(libraryProvider.notifier)` never rebuilt when the favorites changed.)
    final isFav = ref.watch(libraryProvider.select((s) => s.favoriteSongIds.contains(song.id)));

    // Get fresh song state from library if available
    final hasLocalPath = ref.watch(libraryProvider.select((s) {
      final inLib = s.allSongs.where((x) => x.id == song.id).firstOrNull;
      return inLib != null ? inLib.localPath != null : song.localPath != null;
    }));

    final download = ref.watch(downloadStateProvider.select((s) => (
          downloading: s.downloadingTrackIds.contains(song.id),
          progress: s.downloadProgress[song.id] ?? 0.0,
          done: s.alreadyDownloadedIds.contains(song.id),
        )));
    final isDownloading = download.downloading;
    final downloadProgress = download.progress;

    // Check if downloaded: either by localPath or download state
    final isDownloaded = hasLocalPath || download.done;

    final playback = ref.watch(audioProvider.select((s) => (
          id: s.currentSong.id,
          title: s.currentSong.title,
          artist: s.currentSong.artist,
          playing: s.status == PlaybackStatus.playing,
          loading: s.isLoadingTrack,
        )));
    final isCurrentSong = isSameTrack(
      currentId: playback.id,
      currentTitle: playback.title,
      currentArtist: playback.artist,
      song: song,
    );
    // Spinner and equalizer only on the row with the very same id. A look-alike row (same
    // title and artist from another source) is only highlighted, so one tap never shows
    // several spinners.
    final isExactCurrent = playback.id.isNotEmpty && playback.id == song.id;
    final isPlayingCurrent = isExactCurrent && playback.playing;
    final isLoadingCurrent = isExactCurrent && playback.loading;
    final isSongPending = ref.watch(cloudSyncProvider.select((s) => s.isSongPending(song.id)));

    final tile = Padding(
      padding: const EdgeInsets.only(bottom: 8.0),
      child: VercelHoverButton(
        onTap: onTap,
        borderRadius: 16,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        isHighlighted: isCurrentSong,
        accentColor: AetherColors.accentCyan,
        child: Row(
          children: [
            Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
              ),
              child: Stack(
                alignment: Alignment.bottomRight,
                children: [
                  AetherNetworkImage(
                    url: song.albumArtUrl ?? 'https://picsum.photos/seed/placeholder/200/200',
                    width: 44,
                    height: 44,
                    borderRadius: 10,
                    fit: BoxFit.cover,
                  ),
                  Padding(
                    padding: const EdgeInsets.all(2),
                    child: SourceBadge(source: song.sourceType),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          song.title,
                          style: Theme.of(context).textTheme.titleLarge?.copyWith(
                                fontSize: 15,
                                fontWeight: FontWeight.bold,
                                color: isCurrentSong ? AetherColors.accentCyan : Colors.white,
                              ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (isExactCurrent) ...[
                        const SizedBox(width: 6),
                        if (isLoadingCurrent)
                          const PlaybackSpinner(size: 14)
                        else
                          Icon(
                            isPlayingCurrent ? Icons.graphic_eq_rounded : Icons.pause_circle_filled_rounded,
                            color: AetherColors.accentCyan,
                            size: 16,
                          ),
                      ],
                      if (isSongPending) ...[
                        const SizedBox(width: 6),
                        const Tooltip(
                          message: 'Changes pending cloud sync',
                          child: Icon(
                            Icons.sync_rounded,
                            color: Colors.amberAccent,
                            size: 14,
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    showAlbum ? '${song.artist} • ${song.album}' : song.artist,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(fontSize: 12, color: AetherColors.textSecondary),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            trailing ?? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Download Indicator / Button
                if (showDownloadStatus) ...[
                  if (isDownloaded)
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 6),
                      child: Icon(Icons.check_circle_outline_rounded, color: AetherColors.success, size: 16),
                    )
                  else if (isDownloading)
                    Tooltip(
                      message: downloadProgress > 0
                          ? 'Downloading ${(downloadProgress * 100).toInt()}%'
                          : 'Downloading...',
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: SizedBox(
                          width: 32,
                          height: 32,
                          child: Stack(
                            alignment: Alignment.center,
                            children: [
                              SizedBox(
                                width: 22,
                                height: 22,
                                child: CircularProgressIndicator(
                                  value: downloadProgress > 0 ? downloadProgress : null,
                                  strokeWidth: 2.2,
                                  valueColor: const AlwaysStoppedAnimation<Color>(AetherColors.primaryAccent),
                                  backgroundColor: Colors.white.withValues(alpha: 0.1),
                                ),
                              ),
                              Text(
                                downloadProgress > 0 ? '${(downloadProgress * 100).toInt()}' : '..',
                                style: const TextStyle(
                                  color: AetherColors.primaryAccent,
                                  fontSize: 8,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    )
                  else if (onDownload != null)
                    AetherIconButton(
                      tooltip: 'Download song',
                      icon: Icons.download_rounded,
                      color: Colors.white70,
                      size: 18,
                      buttonSize: 42,
                      onPressed: onDownload,
                    ),
                  const SizedBox(width: 4),
                ],

                // Heart/Favorite Toggle (Tier 1: Crimson Red)
                AetherIconButton(
                  tooltip: isFav ? 'Remove from favorites' : 'Add to favorites',
                  icon: isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                  color: isFav ? AetherColors.error : Colors.white70,
                  size: 18,
                  buttonSize: 42,
                  onPressed: () => ref.read(libraryProvider.notifier).toggleFavorite(song),
                ),
                const SizedBox(width: 4),

                // More Options
                _buildMoreMenu(context, ref, isDownloaded),
              ],
            ),
          ],
        ),
      ),
    );

    if (!enableSwipeActions) return tile;

    // Swipe right: Play next. Swipe left: Add to queue (end). The row never really goes away:
    // confirmDismiss does the action and answers false, so the row just springs back.
    return Dismissible(
      key: ValueKey('swipe_${song.id}'),
      dismissThresholds: const {
        DismissDirection.startToEnd: 0.25,
        DismissDirection.endToStart: 0.25,
      },
      background: _swipeBackground(Icons.playlist_play_rounded, 'Play next', Alignment.centerLeft),
      secondaryBackground: _swipeBackground(Icons.queue_music_rounded, 'Add to queue', Alignment.centerRight),
      confirmDismiss: (direction) async {
        final metadata = SongMetadata.fromEntity(song);
        if (direction == DismissDirection.startToEnd) {
          ref.read(audioProvider.notifier).addNext(metadata);
          ToastService.show(context, 'Will play next: ${song.title}');
        } else {
          ref.read(audioProvider.notifier).addLast(metadata);
          ToastService.show(context, 'Added to queue: ${song.title}');
        }
        HapticFeedback.lightImpact();
        return false;
      },
      child: tile,
    );
  }

  Widget _swipeBackground(IconData icon, String label, Alignment alignment) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8.0),
      child: Container(
        alignment: alignment,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        decoration: BoxDecoration(
          color: AetherColors.accentCyan.withValues(alpha: 0.18),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: AetherColors.accentCyan, size: 20),
            const SizedBox(width: 8),
            Text(label, style: const TextStyle(color: AetherColors.accentCyan, fontSize: 12, fontWeight: FontWeight.bold)),
          ],
        ),
      ),
    );
  }

  Widget _buildMoreMenu(BuildContext context, WidgetRef ref, bool isDownloaded) {
    return Builder(
      builder: (btnContext) {
        return AetherIconButton(
          tooltip: 'Show menu',
          icon: Icons.more_vert_rounded,
          size: 18,
          buttonSize: 42,
          color: Colors.white70,
          onPressed: () async {
            final renderBox = btnContext.findRenderObject() as RenderBox?;
            final offset = renderBox?.localToGlobal(Offset.zero) ?? Offset.zero;
            final size = renderBox?.size ?? Size.zero;

            final value = await showMenu<String>(
              context: context,
              position: RelativeRect.fromLTRB(
                offset.dx,
                offset.dy + size.height,
                offset.dx + size.width,
                offset.dy + size.height + 200,
              ),
              color: AetherColors.ultraDarkGray,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              items: [
                const PopupMenuItem(
                  value: 'play_next',
                  child: Row(
                    children: [
                      Icon(Icons.playlist_play_rounded, color: Colors.white70, size: 18),
                      SizedBox(width: 10),
                      Text('Play Next', style: TextStyle(color: Colors.white, fontSize: 13)),
                    ],
                  ),
                ),
                const PopupMenuItem(
                  value: 'add_to_queue',
                  child: Row(
                    children: [
                      Icon(Icons.queue_music_rounded, color: Colors.white70, size: 18),
                      SizedBox(width: 10),
                      Text('Add to Queue', style: TextStyle(color: Colors.white, fontSize: 13)),
                    ],
                  ),
                ),
                const PopupMenuItem(
                  value: 'add_to_playlist',
                  child: Row(
                    children: [
                      Icon(Icons.playlist_add_rounded, color: Colors.white70, size: 18),
                      SizedBox(width: 10),
                      Text('Add to Playlist', style: TextStyle(color: Colors.white, fontSize: 13)),
                    ],
                  ),
                ),
                const PopupMenuItem(
                  value: 'loop_song',
                  child: Row(
                    children: [
                      Icon(Icons.repeat_one_rounded, color: Colors.cyanAccent, size: 18),
                      SizedBox(width: 10),
                      Text('Play Again / Loop Song', style: TextStyle(color: Colors.white, fontSize: 13)),
                    ],
                  ),
                ),
                if (isDownloaded)
                  const PopupMenuItem(
                    value: 'uninstall',
                    child: Row(
                      children: [
                        Icon(Icons.delete_outline_rounded, color: AetherColors.error, size: 18),
                        SizedBox(width: 10),
                        Text('Delete Download', style: TextStyle(color: AetherColors.error, fontSize: 13)),
                      ],
                    ),
                  ),
                if (onRemove != null)
                  const PopupMenuItem(
                    value: 'remove',
                    child: Row(
                      children: [
                        Icon(Icons.remove_circle_outline_rounded, color: AetherColors.error, size: 18),
                        SizedBox(width: 10),
                        Text('Remove from Playlist', style: TextStyle(color: AetherColors.error, fontSize: 13)),
                      ],
                    ),
                  ),
                // Extra items injected by the caller (e.g. "Not interested")
                if (extraMenuItems != null) ...extraMenuItems!,
              ],
            );

            if (value != null) {
              if (value == 'add_to_playlist') {
                _showAddToPlaylistDialog(context, ref);
              } else if (value == 'fix_match') {
                _showFixTrackMatchDialog(context);
              } else if (value == 'uninstall') {
                _showUninstallDialog(context, ref);
              } else if (value == 'remove') {
                onRemove?.call();
              } else if (value == 'loop_song') {
                final metadata = SongMetadata.fromEntity(song);
                ref.read(audioProvider.notifier).playSong(metadata);
                ref.read(audioProvider.notifier).setRepeatMode(PlaybackRepeatMode.one);
                ToastService.show(context, 'Playing & looping "${song.title}"');
              } else if (value == 'play_next' || value == 'add_to_queue') {
                final metadata = SongMetadata.fromEntity(song);
                if (value == 'play_next') {
                  ref.read(audioProvider.notifier).addNext(metadata);
                  ToastService.show(context, 'Will play next: ${song.title}');
                } else {
                  ref.read(audioProvider.notifier).addLast(metadata);
                  ToastService.show(context, 'Added to queue: ${song.title}');
                }
              } else {
                // Delegate to caller for extra items
                onExtraMenuItemSelected?.call(value);
              }
            }
          },
        );
      },
    );
  }


  void _showFixTrackMatchDialog(BuildContext context) {
    showDialog(
      context: context,
      builder: (context) => FixTrackMatchDialog(song: song),
    );
  }

  void _showUninstallDialog(BuildContext context, WidgetRef ref) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AetherColors.ultraDarkGray,
        title: const Text('Uninstall', style: TextStyle(color: Colors.white)),
        content: Text('Delete ${song.title} from device?', style: const TextStyle(color: Colors.white70)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('CANCEL', style: TextStyle(color: Colors.white38))),
          TextButton(
            onPressed: () {
              ref.read(trackDownloadServiceProvider).deleteDownloadedTrack(song);
              Navigator.pop(ctx);
            }, 
            child: const Text('UNINSTALL', style: TextStyle(color: Colors.redAccent))
          ),
        ],
      )
    );
  }

  void _showAddToPlaylistDialog(BuildContext context, WidgetRef ref) {
    final playlists = ref.read(playlistProvider).playlists;
    
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AetherColors.ultraDarkGray,
        title: const Text('SELECT PLAYLIST', style: TextStyle(color: Colors.white, fontSize: 14, letterSpacing: 2)),
        content: playlists.isEmpty
            ? const Text('No playlists found. Create one first!', style: TextStyle(color: Colors.white38))
            : SizedBox(
                width: 300,
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: playlists.length,
                  itemBuilder: (context, index) {
                    final p = playlists[index];
                    final isAlreadyAdded = p.songIds.contains(song.id);
                    return ListTile(
                      title: Text(p.name, style: const TextStyle(color: Colors.white, fontSize: 14)),
                      trailing: isAlreadyAdded 
                        ? const Icon(Icons.check_circle_rounded, color: AetherColors.primaryAccent, size: 18)
                        : const Icon(Icons.add_circle_outline_rounded, color: Colors.white24, size: 18),
                      onTap: () {
                        if (isAlreadyAdded) return;
                        ref.read(playlistProvider.notifier).addSongToPlaylist(p.id!, song);
                        Navigator.pop(context);
                        ToastService.show(context, 'Added to ${p.name}');
                      },
                    );
                  },
                ),
              ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('CANCEL', style: TextStyle(color: Colors.white38)),
          ),
        ],
      ),
    );
  }
}
