import '../../l10n/app_localizations.dart';
import '../services/download_path_service.dart';
import '../services/subtitle_library_service.dart';
import '../services/subtitle_storage_path_policy.dart';

String subtitleImportMessage(S l10n, ImportResult result) {
  switch (result.status) {
    case SubtitleImportStatus.cancelled:
      return ''; // A cancelled picker is not a failed import.
    case SubtitleImportStatus.invalidSource:
      return l10n.subtitleImportChooseExternal;
    case SubtitleImportStatus.failed:
      return l10n.subtitleImportFailed;
    case SubtitleImportStatus.completed:
      if (result.errorCount > 0) {
        return l10n.subtitleImportPartial(
          result.importedCount,
          result.errorCount,
        );
      }
      return result.importedCount == 0
          ? l10n.subtitleImportNoFiles
          : l10n.subtitleImportComplete(result.importedCount);
  }
}

/// Path/journal details remain in diagnostic logs, not untranslated UI text.
String subtitleStorageErrorText(S l10n, Object error) =>
    error is SubtitleStoragePathException
    ? l10n.subtitleLibraryStorageUnavailable
    : error.toString();

String subtitleRelocationMessage(S l10n, MigrationResult result) {
  final error = result.error;
  if (error == DownloadFolderError.unavailable) {
    return l10n.downloadFolderUnavailable;
  }
  if (error == DownloadFolderError.overlap) return l10n.downloadFolderOverlap;
  if (error != null) {
    return l10n.operationFailedWithError(subtitleStorageErrorText(l10n, error));
  }
  if (result.subtitleLibraryRetained) {
    return l10n.subtitleLibraryRelocated(result.fileCount, result.errorCount);
  }
  return result.message;
}
