import '../providers/manga_provider.dart';

import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import '../models/manga.dart';

import '../services/drive_sync_service.dart';
import '../services/extension_server_service.dart';

class StatsPage extends StatelessWidget {
  const StatsPage({super.key});

  Future<void> _exportData(BuildContext context, MangaCollectionData collection) async {
    try {
      final String json = await collection.getExportJson();
      final directory = await getTemporaryDirectory();
      final file = File('${directory.path}/manga_backup.json');
      await file.writeAsString(json);
      
      await Share.shareXFiles([XFile(file.path)], text: 'Manga Tracker Backup');
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Export Error: $e')),
        );
      }
    }
  }

  Future<void> _importData(BuildContext context, MangaCollectionData collection) async {
    try {
      FilePickerResult? result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['json'],
      );

      if (result != null && result.files.isNotEmpty) {
        final picked = result.files.single;
        final String content;
        if (picked.path != null && picked.path!.isNotEmpty) {
          content = await File(picked.path!).readAsString();
        } else if (picked.bytes != null) {
          content = utf8.decode(picked.bytes!);
        } else {
          throw Exception('Selected file could not be read.');
        }
        bool success = await collection.importData(content);

        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(success ? 'Import successful!' : 'Invalid backup file.'),
              backgroundColor: success ? Colors.green : Colors.red,
            ),
          );
        }
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Import Error: $e')),
        );
      }
    }
  }

  Future<void> _signInToDrive(BuildContext context, DriveSyncService driveSync) async {
    final success = await driveSync.signIn();
    if (!context.mounted) return;
    if (success) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Connected to Google Drive (${driveSync.currentUserEmail ?? "account"}).'),
          backgroundColor: Colors.green,
        ),
      );
    } else if (driveSync.lastError != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(driveSync.lastError!),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  Future<void> _backupToDrive(
    BuildContext context,
    MangaCollectionData collection,
    DriveSyncService driveSync,
  ) async {
    final json = await collection.getExportJson();
    final success = await driveSync.backupToDrive(json);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(success ? 'Backup uploaded to Google Drive!' : (driveSync.lastError ?? 'Google Drive backup failed.')),
        backgroundColor: success ? Colors.green : Colors.red,
      ),
    );
  }

  Future<void> _restoreFromDrive(
    BuildContext context,
    MangaCollectionData collection,
    DriveSyncService driveSync,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) {
        return AlertDialog(
          title: const Text('Restore from Google Drive?'),
          content: const Text(
            'This will replace your current local manga library with the latest backup stored in Google Drive.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Restore'),
            ),
          ],
        );
      },
    );

    if (confirmed != true || !context.mounted) return;

    final content = await driveSync.restoreFromDrive();
    if (!context.mounted) return;
    if (content == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(driveSync.lastError ?? 'No backup found in Google Drive.'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    final success = await collection.importData(content, notifyAutoBackup: false);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(success ? 'Library restored from Google Drive!' : 'Invalid backup file in Google Drive.'),
        backgroundColor: success ? Colors.green : Colors.red,
      ),
    );
  }

  String _formatBackupTime(DateTime dt) {
    final String y = dt.year.toString().padLeft(4, '0');
    final String m = dt.month.toString().padLeft(2, '0');
    final String d = dt.day.toString().padLeft(2, '0');
    final String hh = dt.hour.toString().padLeft(2, '0');
    final String mm = dt.minute.toString().padLeft(2, '0');
    return '$y-$m-$d $hh:$mm';
  }

  @override
  Widget build(BuildContext context) {
    final MangaCollectionData mangaCollection = context.watch<MangaCollectionData>();
    final ExtensionServerService serverService = context.watch<ExtensionServerService>();
    final DriveSyncService driveSync = context.watch<DriveSyncService>();
    final List<Manga> mangas = mangaCollection.mangas;

    final int totalMangas = mangas.length;
    final int totalChapters = mangas.fold<int>(0, (int sum, Manga item) => sum + item.currentChapter);

    final int readingCount = mangas.where((Manga m) => m.status == MangaStatus.reading).length;
    final int finishedCount = mangas.where((Manga m) => m.status == MangaStatus.finished).length;

    final int mangaCount = mangas.where((Manga manga) => manga.themes.contains("Manga")).length;
    final int manhwaCount = mangas.where((Manga manga) => manga.themes.contains("Manhwa")).length;

    final Map<String, int> tagCounts = <String, int>{};
    for (Manga m in mangas) {
      for (String t in m.themes) {
        if (["Manga", "Manhwa", "Manhua", "MangaDex", "AniList", "Linked", "Adaptation"].contains(t)) {
          continue;
        }
        tagCounts[t] = (tagCounts[t] ?? 0) + 1;
      }
    }
    final List<MapEntry<String, int>> sortedTags = tagCounts.entries.toList()..sort((MapEntry<String, int> a, MapEntry<String, int> b) => b.value.compareTo(a.value));
    final List<MapEntry<String, int>> topTags = sortedTags.take(5).toList();

    return Scaffold(
      appBar: AppBar(
        title: const Text("Settings & Stats"),
        backgroundColor: Theme.of(context).colorScheme.primaryContainer,
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // Extension Sync Section
            const Text("Extension Sync", style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: const Color(0xFF1A1A24),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: serverService.isListening ? Colors.green.withAlpha((255 * 0.3).round()) : Colors.red.withAlpha((255 * 0.3).round()),
                  width: 1,
                ),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(
                    children: [
                      Icon(
                        serverService.isListening ? Icons.sensors : Icons.sensors_off,
                        color: serverService.isListening ? Colors.green : Colors.redAccent,
                      ),
                      const SizedBox(width: 12),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            serverService.isListening ? "Sync Server is Running" : "Sync Server is Stopped",
                            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                          ),
                          Text(
                            serverService.isExtensionConnected
                                ? "Firefox extension is connected"
                                : "Waiting for Firefox extension...",
                            style: TextStyle(
                              fontSize: 12,
                              color: serverService.isListening ? Colors.white70 : Colors.white38,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  Switch(
                    value: serverService.isListening,
                    activeThumbColor: Colors.green,
                    onChanged: (bool value) {
                      if (value) {
                        serverService.startServer(mangaCollection);
                      } else {
                        serverService.stopServer();
                      }
                    },
                  ),
                ],
              ),
            ),
            const SizedBox(height: 28),

            // Backup Section
            const Text("Backup & Restore", style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: const Color(0xFF1A1A24),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: driveSync.isConnected
                      ? const Color(0xFF38BDF8).withAlpha((255 * 0.35).round())
                      : Colors.white12,
                  width: 1,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            Icon(
                              driveSync.isConnected ? Icons.cloud_done : Icons.cloud_off,
                              color: driveSync.isConnected ? const Color(0xFF38BDF8) : Colors.white54,
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    driveSync.isConnected ? "Google Drive Connected" : "Google Drive Sync",
                                    style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                                  ),
                                  Text(
                                    driveSync.isConnected
                                        ? (driveSync.currentUserEmail ?? driveSync.currentUserName ?? "Signed in")
                                        : (driveSync.isSupported
                                            ? "Sync your library privately in Google Drive"
                                            : "Supported on macOS and Android"),
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: driveSync.isConnected ? Colors.white70 : Colors.white54,
                                    ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  if (driveSync.isConnected && driveSync.lastBackupTime != null)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 2),
                                      child: Text(
                                        "Last backup: ${_formatBackupTime(driveSync.lastBackupTime!)}",
                                        style: const TextStyle(fontSize: 11, color: Colors.white38),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (driveSync.isConnected)
                        TextButton(
                          onPressed: driveSync.isSyncing ? null : () => driveSync.signOut(),
                          child: const Text("Sign Out", style: TextStyle(color: Colors.redAccent)),
                        )
                      else
                        ElevatedButton.icon(
                          onPressed: (!driveSync.isSupported || driveSync.isSigningIn)
                              ? null
                              : () => _signInToDrive(context, driveSync),
                          icon: driveSync.isSigningIn
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                )
                              : const Icon(Icons.login, size: 18),
                          label: Text(driveSync.isSigningIn ? "Signing in..." : "Sign In"),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF6366F1).withAlpha((255 * 0.35).round()),
                          ),
                        ),
                    ],
                  ),
                  if (driveSync.isConnected) ...[
                    const SizedBox(height: 12),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                "Auto-Sync with Drive",
                                style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                              ),
                              Text(
                                "Pulls latest backup on launch & backs up 5s after changes",
                                style: TextStyle(fontSize: 11, color: Colors.white54),
                              ),
                            ],
                          ),
                        ),
                        Switch(
                          value: driveSync.autoBackupEnabled,
                          activeThumbColor: const Color(0xFF38BDF8),
                          onChanged: (bool value) => driveSync.setAutoBackupEnabled(value),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: ElevatedButton.icon(
                            onPressed: driveSync.isSyncing
                                ? null
                                : () => _backupToDrive(context, mangaCollection, driveSync),
                            icon: driveSync.isSyncing
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  )
                                : const Icon(Icons.cloud_upload),
                            label: const Text("Backup to Drive"),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF38BDF8).withAlpha((255 * 0.25).round()),
                              padding: const EdgeInsets.symmetric(vertical: 12),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: ElevatedButton.icon(
                            onPressed: driveSync.isSyncing
                                ? null
                                : () => _restoreFromDrive(context, mangaCollection, driveSync),
                            icon: const Icon(Icons.cloud_download),
                            label: const Text("Restore from Drive"),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF10B981).withAlpha((255 * 0.25).round()),
                              padding: const EdgeInsets.symmetric(vertical: 12),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: () => _exportData(context, mangaCollection),
                    icon: const Icon(Icons.upload),
                    label: const Text("Export JSON"),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF6366F1).withAlpha((255 * 0.3).round()),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: () => _importData(context, mangaCollection),
                    icon: const Icon(Icons.download),
                    label: const Text("Import JSON"),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF10B981).withAlpha((255 * 0.3).round()),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 28),
            
            const Text("Global Statistics", style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
            const SizedBox(height: 12),
            Row(
              children: <Widget>[
                Expanded(child: _StatCard(title: "Titles in Library", value: "$totalMangas", icon: Icons.book, color: const Color(0xFF818CF8))),
                const SizedBox(width: 10),
                Expanded(child: _StatCard(title: "Chapters Read", value: "$totalChapters", icon: Icons.library_books, color: const Color(0xFF34D399))),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: <Widget>[
                Expanded(child: _StatCard(title: "Currently Reading", value: "$readingCount", icon: Icons.auto_stories, color: const Color(0xFF38BDF8))),
                const SizedBox(width: 10),
                Expanded(child: _StatCard(title: "Finished Reading", value: "$finishedCount", icon: Icons.check_circle, color: const Color(0xFF10B981))),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: <Widget>[
                Expanded(child: _StatCard(title: "Mangas", value: "$mangaCount", icon: Icons.menu_book, color: const Color(0xFFA78BFA))),
                const SizedBox(width: 10),
                Expanded(child: _StatCard(title: "Manhwas", value: "$manhwaCount", icon: Icons.style, color: const Color(0xFFFB923C))),
              ],
            ),
            const SizedBox(height: 28),
            const Text("Favorite Genres & Themes", style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
            const SizedBox(height: 12),

            if (topTags.isEmpty)
              const Text("Add genres or themes to your mangas to see stats!")
            else
              ...topTags.map<Widget>((MapEntry<String, int> entry) {
                final double percent = entry.value / (topTags.first.value == 0 ? 1 : topTags.first.value);
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8.0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: <Widget>[
                          Text(entry.key, style: const TextStyle(fontWeight: FontWeight.bold)),
                          Text("${entry.value} mangas", style: const TextStyle(color: Colors.white70)),
                        ],
                      ),
                      const SizedBox(height: 6),
                      LinearProgressIndicator(
                        value: percent,
                        backgroundColor: const Color(0xFF1E1E28),
                        color: const Color(0xFF6366F1),
                        minHeight: 8,
                        borderRadius: BorderRadius.circular(4),
                      )
                    ],
                  ),
                );
              }),
          ],
        ),
      ),
    );
  }
}

class _StatCard extends StatelessWidget {
  final String title;
  final String value;
  final IconData icon;
  final Color color;

  const _StatCard({required this.title, required this.value, required this.icon, required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFF1A1A24),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: color.withAlpha((255 * 0.3).round()), width: 1),
      ),
      child: Column(
        children: <Widget>[
          Icon(icon, size: 28, color: color),
          const SizedBox(height: 8),
          Text(value, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
          const SizedBox(height: 2),
          Text(title, style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant, fontSize: 12), textAlign: TextAlign.center),
        ],
      ),
    );
  }
}
