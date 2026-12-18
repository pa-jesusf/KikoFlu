import 'dart:io';
import 'package:flutter/material.dart';
import 'package:cached_network_image/cached_network_image.dart';

import '../../models/audio_track.dart';
import '../../services/jasmr_api_service.dart';
import '../../utils/local_file_url.dart';
import '../privacy_blur_cover.dart';

/// 播放器封面组件
class PlayerCoverWidget extends StatelessWidget {
  final AudioTrack track;
  final String? workCoverUrl;
  final bool isLandscape;
  final VoidCallback? onTap;

  const PlayerCoverWidget({
    super.key,
    required this.track,
    this.workCoverUrl,
    this.isLandscape = false,
    this.onTap,
  });

  // 判断是否为本地文件路径
  bool _isLocalFile(String? url) {
    return LocalFileUrl.isLocalFileUrl(url);
  }

  // 从 file:// URL 获取本地文件路径
  String _getLocalPath(String fileUrl) {
    return LocalFileUrl.pathFromUrl(fileUrl) ?? fileUrl;
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Center(
        child: Hero(
          tag: 'audio_player_artwork_${track.id}',
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: isLandscape
                  ? MediaQuery.of(context).size.width * 0.35
                  : MediaQuery.of(context).size.width - 48,
              maxHeight: isLandscape
                  ? MediaQuery.of(context).size.height * 0.6
                  : MediaQuery.of(context).size.height * 0.4,
            ),
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.1),
                    blurRadius: 20,
                    offset: const Offset(0, 10),
                  ),
                ],
              ),
              child: (workCoverUrl ?? track.artworkUrl) != null
                  ? PrivacyBlurCover(
                      borderRadius: BorderRadius.circular(16),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(16),
                        child: _isLocalFile(workCoverUrl ?? track.artworkUrl)
                            ? Image.file(
                                File(
                                  _getLocalPath(
                                    (workCoverUrl ?? track.artworkUrl)!,
                                  ),
                                ),
                                fit: BoxFit.contain,
                                errorBuilder: (context, error, stackTrace) {
                                  return Padding(
                                    padding: const EdgeInsets.all(40),
                                    child: Icon(
                                      Icons.album,
                                      size: isLandscape ? 80 : 120,
                                    ),
                                  );
                                },
                              )
                            : CachedNetworkImage(
                                imageUrl: (workCoverUrl ?? track.artworkUrl)!,
                                httpHeaders:
                                    JasmrApiService.needsMediaHeaders(
                                      workCoverUrl ?? track.artworkUrl,
                                    )
                                    ? JasmrApiService.headersForUrl(workCoverUrl ?? track.artworkUrl)
                                    : null,
                                // 使用workId作为cacheKey，与作品详情页保持一致，避免token变化导致重新下载
                                cacheKey: track.workId != null
                                    ? 'work_cover_${track.workId}'
                                    : null,
                                fit: BoxFit.contain,
                                errorWidget: (context, url, error) {
                                  return Padding(
                                    padding: const EdgeInsets.all(40),
                                    child: Icon(
                                      Icons.album,
                                      size: isLandscape ? 80 : 120,
                                    ),
                                  );
                                },
                                placeholder: (context, url) {
                                  return Padding(
                                    padding: const EdgeInsets.all(40),
                                    child: Icon(
                                      Icons.album,
                                      size: isLandscape ? 80 : 120,
                                    ),
                                  );
                                },
                              ),
                      ),
                    )
                  : Padding(
                      padding: const EdgeInsets.all(40),
                      child: Icon(Icons.album, size: isLandscape ? 80 : 120),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}
