import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../domain/entities/song_entity.dart';
import '../../state/audio_provider.dart';
import '../../state/audio_state.dart';
import '../../common/aether_song_tile.dart';

class DiscoveryResultsList extends ConsumerWidget {
  final List<SongEntity> results;
  final void Function(SongEntity) onDownload;
  final void Function(BuildContext, WidgetRef, SongEntity) onAddToPlaylist;

  const DiscoveryResultsList({
    super.key,
    required this.results,
    required this.onDownload,
    required this.onAddToPlaylist,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      sliver: SliverList(
        delegate: SliverChildBuilderDelegate(
          (context, index) {
            final song = results[index];
            return AetherSongTile(
              song: song,
              onDownload: () => onDownload(song),
              onTap: () {
                // Only the tapped song: the rest of a search result list is not a playlist,
                // so it must not be put into the queue.
                ref.read(audioProvider.notifier).playPlaylist([SongMetadata.fromEntity(song)], 0);
              },
            );
          },
          childCount: results.length,
        ),
      ),
    );
  }
}

