import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../../common.dart';

const String kCustomBuildTag = 'v1.5.3-android-trackpad-10';
const String kGithubReleaseApiUrl =
    'https://api.github.com/repos/MgO-yhm/rustdesk/releases/latest';

Future<String?> fetchNewerGithubReleaseTag() async {
  try {
    final resp = await http.get(
      Uri.parse(kGithubReleaseApiUrl),
      headers: const {
        'Accept': 'application/vnd.github+json',
        'User-Agent': 'RustDesk-Android-Updater',
      },
    ).timeout(const Duration(seconds: 12));
    if (resp.statusCode != 200) return null;
    final data = jsonDecode(resp.body) as Map<String, dynamic>;
    final remoteTag = (data['tag_name'] as String?) ?? '';
    if (remoteTag.isNotEmpty && _isRemoteNewer(remoteTag, kCustomBuildTag)) {
      return remoteTag;
    }
  } catch (_) {}
  return null;
}

int? _extractBuildNumber(String tag) {
  final match = RegExp(r'-(\d+)$').firstMatch(tag.trim());
  if (match == null) return null;
  return int.tryParse(match.group(1)!);
}

bool _isRemoteNewer(String remoteTag, String localTag) {
  if (remoteTag.trim() == localTag.trim()) return false;
  final remoteNum = _extractBuildNumber(remoteTag);
  final localNum = _extractBuildNumber(localTag);
  if (remoteNum != null && localNum != null) {
    return remoteNum > localNum;
  }
  return true;
}

String _formatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const mb = 1024 * 1024;
  if (bytes >= mb) {
    return '${(bytes / mb).toStringAsFixed(1)} MB';
  }
  return '${(bytes / 1024).toStringAsFixed(0)} KB';
}

Future<void> checkAndInstallGithubUpdate(BuildContext context) async {
  if (!isAndroid) return;

  bool checkingDialogOpen = true;
  showDialog(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => const AlertDialog(
      content: Row(
        children: [
          CircularProgressIndicator(),
          SizedBox(width: 16),
          Expanded(child: Text('正在检查 GitHub 最新版本...')),
        ],
      ),
    ),
  ).then((_) => checkingDialogOpen = false);

  try {
    final resp = await http.get(
      Uri.parse(kGithubReleaseApiUrl),
      headers: const {
        'Accept': 'application/vnd.github+json',
        'User-Agent': 'RustDesk-Android-Updater',
      },
    ).timeout(const Duration(seconds: 15));

    if (checkingDialogOpen && context.mounted) {
      Navigator.of(context, rootNavigator: true).pop();
    }

    if (resp.statusCode != 200) {
      showToast('检查更新失败 (HTTP ${resp.statusCode})');
      return;
    }

    final data = jsonDecode(resp.body) as Map<String, dynamic>;
    final remoteTag = (data['tag_name'] as String?) ?? '';
    final releaseNotes = (data['body'] as String?)?.trim() ?? '';
    final assets = (data['assets'] as List<dynamic>?) ?? const [];

    Map<String, dynamic>? apkAsset;
    for (final item in assets) {
      if (item is Map<String, dynamic>) {
        final name = (item['name'] as String?) ?? '';
        if (name.toLowerCase().endsWith('.apk')) {
          apkAsset = item;
          break;
        }
      }
    }

    if (remoteTag.isEmpty || apkAsset == null) {
      showToast('未在最新 Release 中找到 APK 安装包');
      return;
    }

    final apkUrl = (apkAsset['browser_download_url'] as String?) ?? '';
    final apkSize = (apkAsset['size'] as int?) ?? 0;
    final apkName = (apkAsset['name'] as String?) ?? 'rustdesk_update.apk';
    final hasUpdate = _isRemoteNewer(remoteTag, kCustomBuildTag);

    if (!context.mounted) return;

    if (!hasUpdate) {
      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('已是最新版本'),
          content: Text('当前版本：$kCustomBuildTag\n最新版本：$remoteTag'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('确定'),
            ),
            TextButton(
              onPressed: () {
                Navigator.of(ctx).pop();
                _downloadAndInstallApk(
                    context, apkUrl, apkName, apkSize, remoteTag);
              },
              child: const Text('重新下载安装'),
            ),
          ],
        ),
      );
      return;
    }

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('发现新版本 $remoteTag'),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('当前版本：$kCustomBuildTag'),
              if (apkSize > 0) Text('安装包大小：${_formatBytes(apkSize)}'),
              if (releaseNotes.isNotEmpty) ...[
                const SizedBox(height: 12),
                const Text('更新说明：',
                    style: TextStyle(fontWeight: FontWeight.bold)),
                const SizedBox(height: 4),
                Text(releaseNotes, style: const TextStyle(fontSize: 13)),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('稍后'),
          ),
          ElevatedButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              _downloadAndInstallApk(
                  context, apkUrl, apkName, apkSize, remoteTag);
            },
            child: const Text('立即下载并安装'),
          ),
        ],
      ),
    );
  } catch (e) {
    if (checkingDialogOpen && context.mounted) {
      Navigator.of(context, rootNavigator: true).pop();
    }
    showToast('检查更新失败：$e');
  }
}

Future<void> _downloadAndInstallApk(
  BuildContext context,
  String apkUrl,
  String apkName,
  int expectedSize,
  String remoteTag,
) async {
  final client = http.Client();
  bool cancelled = false;
  double? progress;
  int receivedBytes = 0;
  int totalBytes = expectedSize;
  String statusText = '正在连接下载服务器...';
  String? downloadedPath;
  bool needPermissionRetry = false;
  void Function(void Function())? dialogSetState;

  void safeSetState(void Function() fn) {
    dialogSetState?.call(fn);
  }

  Future<void> triggerInstall(BuildContext dialogCtx, String filePath) async {
    safeSetState(() {
      statusText = '正在启动系统安装程序...';
    });
    final res = await gFFI.invokeMethod('install_apk', filePath);
    if (res == 'ok') {
      if (dialogCtx.mounted) {
        Navigator.of(dialogCtx).pop();
      }
    } else if (res == 'need_permission') {
      safeSetState(() {
        needPermissionRetry = true;
        statusText = '请在系统设置中允许“安装未知应用”，授权后返回点击下方按钮继续安装。';
      });
    } else {
      safeSetState(() {
        needPermissionRetry = true;
        statusText = '启动安装失败 ($res)，可重试安装。';
      });
    }
  }

  bool started = false;

  if (!context.mounted) {
    client.close();
    return;
  }

  showDialog(
    context: context,
    barrierDismissible: false,
    builder: (dialogCtx) {
      return StatefulBuilder(
        builder: (ctx, setState) {
          dialogSetState = setState;
          if (!started) {
            started = true;
            Future(() async {
              try {
                final req = http.Request('GET', Uri.parse(apkUrl));
                req.headers['User-Agent'] = 'RustDesk-Android-Updater';
                final streamedResp =
                    await client.send(req).timeout(const Duration(seconds: 30));
                if (streamedResp.statusCode != 200) {
                  throw Exception('HTTP ${streamedResp.statusCode}');
                }
                if (streamedResp.contentLength != null &&
                    streamedResp.contentLength! > 0) {
                  totalBytes = streamedResp.contentLength!;
                }

                final tmpDir = await getTemporaryDirectory();
                final safeName =
                    apkName.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
                final outFile = File('${tmpDir.path}/$safeName');
                if (await outFile.exists()) {
                  await outFile.delete();
                }
                final sink = outFile.openWrite();

                int lastUpdateMs = 0;
                await for (final chunk in streamedResp.stream) {
                  if (cancelled) {
                    await sink.close();
                    if (await outFile.exists()) {
                      await outFile.delete();
                    }
                    return;
                  }
                  sink.add(chunk);
                  receivedBytes += chunk.length;
                  final nowMs = DateTime.now().millisecondsSinceEpoch;
                  if (nowMs - lastUpdateMs >= 150) {
                    lastUpdateMs = nowMs;
                    safeSetState(() {
                      if (totalBytes > 0) {
                        progress = (receivedBytes / totalBytes).clamp(0.0, 1.0);
                        final pct = ((progress ?? 0) * 100).toStringAsFixed(0);
                        statusText =
                            '正在下载 $pct% (${_formatBytes(receivedBytes)} / ${_formatBytes(totalBytes)})';
                      } else {
                        statusText = '正在下载 (${_formatBytes(receivedBytes)})';
                      }
                    });
                  }
                }
                await sink.flush();
                await sink.close();

                downloadedPath = outFile.path;
                safeSetState(() {
                  progress = 1.0;
                  statusText = '下载完成 (${_formatBytes(receivedBytes)})';
                });
                await triggerInstall(dialogCtx, outFile.path);
              } catch (e) {
                if (!cancelled) {
                  safeSetState(() {
                    statusText = '下载失败：$e';
                  });
                }
              } finally {
                client.close();
              }
            });
          }

          return AlertDialog(
            title: Text('更新 $remoteTag'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                LinearProgressIndicator(value: progress),
                const SizedBox(height: 12),
                Text(statusText, style: const TextStyle(fontSize: 13)),
              ],
            ),
            actions: [
              if (needPermissionRetry && downloadedPath != null)
                ElevatedButton(
                  onPressed: () => triggerInstall(dialogCtx, downloadedPath!),
                  child: const Text('已授权，重新安装'),
                ),
              TextButton(
                onPressed: () {
                  cancelled = true;
                  client.close();
                  Navigator.of(dialogCtx).pop();
                },
                child: Text(downloadedPath != null ? '关闭' : '取消'),
              ),
            ],
          );
        },
      );
    },
  );
}
