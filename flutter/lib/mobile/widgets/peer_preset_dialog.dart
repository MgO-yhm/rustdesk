import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/consts.dart';
import '../../common.dart';
import '../../models/peer_model.dart';
import '../../models/peer_tab_model.dart';
import '../../models/platform_model.dart';

class PeerDisplayPreset {
  bool? virtualDisplayOnly;
  int? resWidth;
  int? resHeight;
  String viewStyle;
  String imageQuality;
  String codec;
  bool? muteAudio;
  bool? showRemoteCursor;
  bool? lockCanvas;
  String inputMode; // '' | 'mouse' | 'touch' | 'pointer'
  bool? desktopTakeover;

  PeerDisplayPreset({
    this.virtualDisplayOnly,
    this.resWidth,
    this.resHeight,
    this.viewStyle = '',
    this.imageQuality = '',
    this.codec = '',
    this.muteAudio,
    this.showRemoteCursor,
    this.lockCanvas,
    this.inputMode = '',
    this.desktopTakeover,
  });

  factory PeerDisplayPreset.fromJson(Map<String, dynamic> json) {
    return PeerDisplayPreset(
      virtualDisplayOnly: json['virtualDisplayOnly'] as bool?,
      resWidth: json['resWidth'] as int?,
      resHeight: json['resHeight'] as int?,
      viewStyle: (json['viewStyle'] as String?) ?? '',
      imageQuality: (json['imageQuality'] as String?) ?? '',
      codec: (json['codec'] as String?) ?? '',
      muteAudio: json['muteAudio'] as bool?,
      showRemoteCursor: json['showRemoteCursor'] as bool?,
      lockCanvas: json['lockCanvas'] as bool?,
      inputMode: (json['inputMode'] as String?) ?? '',
      desktopTakeover: json['desktopTakeover'] as bool?,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      if (virtualDisplayOnly != null) 'virtualDisplayOnly': virtualDisplayOnly,
      if (resWidth != null) 'resWidth': resWidth,
      if (resHeight != null) 'resHeight': resHeight,
      if (viewStyle.isNotEmpty) 'viewStyle': viewStyle,
      if (imageQuality.isNotEmpty) 'imageQuality': imageQuality,
      if (codec.isNotEmpty) 'codec': codec,
      if (muteAudio != null) 'muteAudio': muteAudio,
      if (showRemoteCursor != null) 'showRemoteCursor': showRemoteCursor,
      if (lockCanvas != null) 'lockCanvas': lockCanvas,
      if (inputMode.isNotEmpty) 'inputMode': inputMode,
      if (desktopTakeover != null) 'desktopTakeover': desktopTakeover,
    };
  }
}

class PeerProfileManager {
  static final Map<String, String> _activeProfileByPeerId = {};

  static String profileKeyForPeer(Peer peer, PeerTabIndex tab) {
    final isLan = tab == PeerTabIndex.lan;
    return isLan ? 'lan_${peer.id}' : 'relay_${peer.id}';
  }

  static void setActiveProfileForPeer(String peerId, String profileKey) {
    _activeProfileByPeerId[peerId] = profileKey;
  }

  static String getActiveProfileKey(String peerId) {
    return _activeProfileByPeerId[peerId] ?? 'relay_$peerId';
  }

  static String _storageKey(String profileKey) {
    final safe = profileKey.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    return 'peer-preset-$safe';
  }

  static PeerDisplayPreset load(String profileKey) {
    try {
      final raw = bind.mainGetLocalOption(key: _storageKey(profileKey));
      if (raw.isNotEmpty) {
        final map = jsonDecode(raw);
        if (map is Map<String, dynamic>) {
          return PeerDisplayPreset.fromJson(map);
        }
      }
    } catch (_) {}
    return PeerDisplayPreset();
  }

  static Future<void> save(String profileKey, PeerDisplayPreset preset) async {
    await bind.mainSetLocalOption(
      key: _storageKey(profileKey),
      value: jsonEncode(preset.toJson()),
    );
  }

  static Future<void> updateActive(
      String peerId, void Function(PeerDisplayPreset preset) mutator) async {
    final key = getActiveProfileKey(peerId);
    final preset = load(key);
    mutator(preset);
    await save(key, preset);
  }
}

Future<void> showPeerPresetDialog(
    BuildContext context, String profileKey, String title) async {
  final preset = PeerProfileManager.load(profileKey);
  final isLan = profileKey.startsWith('lan_');

  final view = WidgetsBinding.instance.platformDispatcher.views.first;
  final ds = view.display.size;
  final ws = view.physicalSize;
  double bw = ds.width > 0 ? ds.width : ws.width;
  double bh = ds.height > 0 ? ds.height : ws.height;
  if (bw < bh) {
    final t = bw;
    bw = bh;
    bh = t;
  }
  int even(double v) => ((v / 2.0).round() * 2).clamp(640, 7680);
  final nativeW = even(bw);
  final nativeH = even(bh);
  final w75 = even(bw * 0.75);
  final h75 = even(bh * 0.75);
  final w50 = even(bw * 0.50);
  final h50 = even(bh * 0.50);

  await showDialog(
    context: context,
    builder: (ctx) {
      return StatefulBuilder(
        builder: (ctx, setState) {
          final currentResKey =
              (preset.resWidth != null && preset.resHeight != null)
                  ? '${preset.resWidth}x${preset.resHeight}'
                  : '';

          return AlertDialog(
            title: Text(
              '画面与控制预设 · $title (${isLan ? "局域网版" : "中继版"})',
              style: const TextStyle(fontSize: 16),
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SwitchListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: const Text('仅在虚拟显示器显示'),
                    subtitle: const Text('连接时自动切为虚拟屏并关闭实体屏',
                        style: TextStyle(fontSize: 12)),
                    value: preset.virtualDisplayOnly ?? true,
                    onChanged: (v) =>
                        setState(() => preset.virtualDisplayOnly = v),
                  ),
                  SwitchListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: const Text('静音 (关闭远程声音)'),
                    value: preset.muteAudio ?? false,
                    onChanged: (v) => setState(() => preset.muteAudio = v),
                  ),
                  SwitchListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: const Text('显示远程光标'),
                    value: preset.showRemoteCursor ?? true,
                    onChanged: (v) =>
                        setState(() => preset.showRemoteCursor = v),
                  ),
                  SwitchListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: const Text('锁定画布'),
                    value: preset.lockCanvas ?? false,
                    onChanged: (v) => setState(() => preset.lockCanvas = v),
                  ),
                  SwitchListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: const Text('键鼠/触控板全权接管'),
                    value: preset.desktopTakeover ?? false,
                    onChanged: (v) =>
                        setState(() => preset.desktopTakeover = v),
                  ),
                  const Divider(),
                  DropdownButtonFormField<String>(
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: '预设分辨率',
                      isDense: true,
                    ),
                    value: [
                      '',
                      '${nativeW}x${nativeH}',
                      '${w75}x${h75}',
                      '${w50}x${h50}',
                      '2560x1440',
                      '1920x1080',
                      '1280x720',
                    ].contains(currentResKey)
                        ? currentResKey
                        : '',
                    items: [
                      const DropdownMenuItem(
                          value: '', child: Text('保持被控端当前 / 默认')),
                      DropdownMenuItem(
                          value: '${nativeW}x${nativeH}',
                          child: Text('跟随本机原生 (${nativeW}x${nativeH})')),
                      DropdownMenuItem(
                          value: '${w75}x${h75}',
                          child: Text('跟随本机 75% (${w75}x${h75})')),
                      DropdownMenuItem(
                          value: '${w50}x${h50}',
                          child: Text('跟随本机 50% (${w50}x${h50})')),
                      const DropdownMenuItem(
                          value: '2560x1440', child: Text('2560x1440')),
                      const DropdownMenuItem(
                          value: '1920x1080', child: Text('1920x1080')),
                      const DropdownMenuItem(
                          value: '1280x720', child: Text('1280x720')),
                    ],
                    onChanged: (val) {
                      setState(() {
                        if (val == null || val.isEmpty) {
                          preset.resWidth = null;
                          preset.resHeight = null;
                        } else {
                          final parts = val.split('x');
                          preset.resWidth = int.tryParse(parts[0]);
                          preset.resHeight = int.tryParse(parts[1]);
                        }
                      });
                    },
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String>(
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: '触控交互模式',
                      isDense: true,
                    ),
                    value: preset.inputMode,
                    items: const [
                      DropdownMenuItem(value: '', child: Text('沿用默认')),
                      DropdownMenuItem(value: 'pointer', child: Text('指针模式 (全屏虚拟触控板)')),
                      DropdownMenuItem(value: 'mouse', child: Text('鼠标模式')),
                      DropdownMenuItem(value: 'touch', child: Text('触屏模式')),
                    ],
                    onChanged: (v) =>
                        setState(() => preset.inputMode = v ?? ''),
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String>(
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: '图像质量',
                      isDense: true,
                    ),
                    value: preset.imageQuality,
                    items: const [
                      DropdownMenuItem(value: '', child: Text('沿用默认')),
                      DropdownMenuItem(
                          value: kRemoteImageQualityBest, child: Text('最佳画质')),
                      DropdownMenuItem(
                          value: kRemoteImageQualityBalanced, child: Text('平衡')),
                      DropdownMenuItem(
                          value: kRemoteImageQualityLow, child: Text('流畅优先')),
                    ],
                    onChanged: (v) =>
                        setState(() => preset.imageQuality = v ?? ''),
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String>(
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: '画面显示样式',
                      isDense: true,
                    ),
                    value: preset.viewStyle,
                    items: const [
                      DropdownMenuItem(value: '', child: Text('沿用默认')),
                      DropdownMenuItem(
                          value: kRemoteViewStyleAdaptive,
                          child: Text('自适应屏幕')),
                      DropdownMenuItem(
                          value: kRemoteViewStyleOriginal,
                          child: Text('原始比例')),
                    ],
                    onChanged: (v) =>
                        setState(() => preset.viewStyle = v ?? ''),
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String>(
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: '编码器偏好',
                      isDense: true,
                    ),
                    value: preset.codec,
                    items: const [
                      DropdownMenuItem(value: '', child: Text('沿用默认')),
                      DropdownMenuItem(value: 'auto', child: Text('自动')),
                      DropdownMenuItem(value: 'h265', child: Text('H265 (推荐)')),
                      DropdownMenuItem(value: 'h264', child: Text('H264')),
                      DropdownMenuItem(value: 'vp9', child: Text('VP9')),
                      DropdownMenuItem(value: 'vp8', child: Text('VP8')),
                      DropdownMenuItem(value: 'av1', child: Text('AV1')),
                    ],
                    onChanged: (v) => setState(() => preset.codec = v ?? ''),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () async {
                  await PeerProfileManager.save(
                      profileKey, PeerDisplayPreset());
                  if (ctx.mounted) Navigator.of(ctx).pop();
                  showToast('已重置该设备预设');
                },
                child: const Text('恢复默认'),
              ),
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('取消'),
              ),
              ElevatedButton(
                onPressed: () async {
                  await PeerProfileManager.save(profileKey, preset);
                  if (ctx.mounted) Navigator.of(ctx).pop();
                  showToast('已保存 (${isLan ? "局域网版" : "中继版"}) 预设');
                },
                child: const Text('保存'),
              ),
            ],
          );
        },
      );
    },
  );
}
