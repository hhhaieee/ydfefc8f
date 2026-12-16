import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app_build.dart';
import '../../app_device.dart';
import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../download_preferences.dart';
import '../../external_player.dart';
import '../../local_store.dart';
import '../../media_controls.dart';
import '../../mini_edge_snap.dart';
import '../../models.dart';
import '../../playback_preferences.dart';
import '../../resource_settings.dart';
import '../../resource_settings_editor.dart';
import '../../window_on_top.dart';
import '../app_scope.dart';
import '../player/danmaku_settings.dart';
import '../player/external_player_page.dart';
import '../update_prompt.dart';
import '../users/users_view.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';
import 'appearance_settings.dart';
import 'backup_actions.dart';
import 'source_diagnosis_view.dart';
import 'boss_key_tile.dart';
import 'diary_view.dart';
import 'settings_rows.dart';
import 'player_bindings_settings.dart';
import 'storage_view.dart';
import 'webdav_card.dart';

/// 校验代理地址是否合规（与 Go 层 validateProxy 对齐并加严 host）：
/// - scheme 必须是 http/https/socks5/socks5h；
/// - host 必须是完整 IPv4（4 段、每段 0-255）或合法域名；
/// - 不能有 query/fragment，path 只能为空或 '/'；
/// - 端口若有必须在 1-65535。
///
/// 供代理地址弹窗、单模块代理弹窗共用，决定「保存」按钮是否可用。
bool isValidProxyAddress(String raw) {
  final value = raw.trim();
  if (value.isEmpty) return false;
  final uri = Uri.tryParse(value);
  if (uri == null) return false;
  const schemes = {'http', 'https', 'socks5', 'socks5h'};
  if (!schemes.contains(uri.scheme.toLowerCase())) return false;
  if (uri.hasQuery || uri.hasFragment) return false;
  final path = uri.path;
  if (path.isNotEmpty && path != '/') return false;
  final host = uri.host.toLowerCase();
  if (host.isEmpty) return false;
  // 纯数字+点的 host 必须是完整 IPv4（4 段、每段 0-255），否则视为残缺 IP 拒绝。
  final looksLikeIp = RegExp(r'^[\d.]+$').hasMatch(host);
  final ipv4 = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(host);
  if (looksLikeIp) {
    if (!ipv4) return false;
    for (final part in host.split('.')) {
      final n = int.tryParse(part);
      if (n == null || n < 0 || n > 255) return false;
    }
  } else {
    // 域名：允许字母/数字/连字符，各标签以字母数字开头结尾，至少一个点或 localhost。
    if (host != 'localhost') {
      final domain = RegExp(
        r'^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$',
      );
      if (!domain.hasMatch(host)) return false;
    }
  }
  if (uri.hasPort && (uri.port < 1 || uri.port > 65535)) return false;
  return true;
}

enum SettingsGroup {
  appearance('外观', Icons.palette_outlined),
  playback('播放', Icons.play_arrow_rounded),
  bindings('控制', Icons.keyboard_outlined),
  danmaku('弹幕', Icons.subtitles_outlined),
  slacking('摸鱼', Icons.set_meal_outlined),
  download('下载', Icons.download_rounded),
  storage('存储', Icons.folder_outlined),
  backup('备份', Icons.cloud_sync_outlined),
  proxy('代理', Icons.language_rounded),
  users('用户', Icons.manage_accounts_outlined),
  about('关于', Icons.info_outline_rounded),
  diagnostics('诊断', Icons.receipt_long_outlined);

  const SettingsGroup(this._label, this.icon);
  final String _label;
  String get label => tr(_label);
  final IconData icon;

  bool visibleFor({required bool television}) => switch (this) {
    bindings => desktopPlatform && !television,
    slacking => Platform.isWindows || Platform.isMacOS,
    _ => true,
  };
}

typedef OpenSubpage = void Function(String title, WidgetBuilder body);

String get adminOnly => tr('需要管理员');
String get _noDownload => tr('当前用户没有下载权限');
Map<String, String> get _proxyModes => {
  'auto': tr('自动'),
  'direct': tr('直连'),
  'manual': tr('手动代理'),
};
Map<String, String> get _sourceProxyModes => {
  'follow': tr('跟随全局'),
  ..._proxyModes,
};
const _counts = {1: '1', 2: '2', 3: '3', 4: '4', 5: '5', 6: '6'};
Map<AndroidPlayerEngine, String> get _androidEngines => {
  AndroidPlayerEngine.exoplayer: tr('ExoPlayer（默认）'),
  AndroidPlayerEngine.mpv: tr('mpv（兼容）'),
};
Map<TelevisionDecoder, String> get _exoDecoders => {
  TelevisionDecoder.optimized: tr('默认（硬解优先）'),
  TelevisionDecoder.software: tr('软解（兼容）'),
};
Map<TelevisionDecoder, String> get _decoders => {
  TelevisionDecoder.optimized: tr('默认'),
  TelevisionDecoder.hardware: tr('硬解（兼容）'),
  TelevisionDecoder.software: tr('软解（兼容）'),
};
Map<TelevisionDecoder, String> get _iosDecoders => {
  ..._decoders,
  TelevisionDecoder.hardwareDirect: tr('硬解（直通）'),
};
Map<TelevisionDecoder, String> get _androidDecoders => {
  ..._decoders,
  TelevisionDecoder.hardwareDirect: tr('硬解（直通）'),
};
const _links = [
  [
    ('Telegram · 交流群组', 'https://t.me/+YSqr4JMPdSg2YWJl'),
    ('Telegram · 更新频道', 'https://t.me/+Wzj_vGsELV04OTc9'),
  ],
];

class SettingsSection extends StatelessWidget {
  const SettingsSection({
    super.key,
    required this.group,
    required this.store,
    required this.editor,
    required this.open,
  });
  final SettingsGroup group;
  final LocalStore store;
  final ResourceSettingsEditor editor;
  final OpenSubpage open;

  Future<void> _saveResource(BuildContext context, ResourceSettings settings) =>
      saveSetting(context, () => editor.save(settings));

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([store, editor]),
    builder: (context, _) => group == SettingsGroup.appearance
        ? AppearanceSettings(store: store)
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12,
            children: switch (group) {
              SettingsGroup.playback => _playback(context),
              SettingsGroup.danmaku => _danmaku(context),
              SettingsGroup.bindings => [PlayerBindingsSettings(store: store)],
              SettingsGroup.slacking => _slacking(context),
              SettingsGroup.download => _download(context),
              SettingsGroup.storage => _storage(),
              SettingsGroup.backup => _backup(),
              SettingsGroup.proxy => _proxy(context),
              SettingsGroup.users => [UsersView(store: store, open: open)],
              SettingsGroup.about => _about(context),
              SettingsGroup.diagnostics => _diagnostics(context),
              _ => const [],
            },
          ),
  );

  Widget? _editorError() => switch (editor.error) {
    final error? => SettingsTile(
      title: tr('无法读取网络与下载设置'),
      subtitle: error,
      trailing: const Icon(Icons.refresh_rounded),
      onTap: editor.load,
    ),
    null => null,
  };

  List<Widget> _danmaku(BuildContext context) {
    final preferences = store.playbackPreferences;
    void savePreferences(PlaybackPreferences next) =>
        saveSetting(context, () => store.setPlaybackPreferences(next));
    return [
      SettingsCard(
        children: [
          SwitchTile(
            title: tr('显示弹幕'),
            subtitle: tr('与播放页的弹幕开关同步'),
            value: preferences.danmaku,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(danmaku: value)),
          ),
        ],
      ),
      SettingsCard(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: DanmakuSettings(
              preferences: preferences,
              save: savePreferences,
            ),
          ),
        ],
      ),
    ];
  }

  List<Widget> _playback(BuildContext context) {
    final preferences = store.playbackPreferences;
    final television = AppScope.of(context).television;
    void savePreferences(PlaybackPreferences next) =>
        saveSetting(context, () => store.setPlaybackPreferences(next));
    return [
      SettingsCard(
        children: [
          if (Platform.isIOS && !television)
            SettingsTile(
              title: tr('默认播放器'),
              subtitle: tr('把播放地址交给其它 App 播放'),
              value: specById(store.defaultPlayerKind).name,
              // 直接用 openPage 打开：ExternalPlayerPage 自带 AppBar，
              // 不能再经 open() 包一层（否则出现两个「播放器」标题栏）。
              onTap: () => unawaited(
                openExternalPlayerPicker(context, store: store),
              ),
            ),
          ValueTile<double>(
            title: tr('默认倍速'),
            subtitle: tr('与播放器内设置同步'),
            options: {for (final speed in playbackSpeeds) speed: '${speed}x'},
            value: preferences.speed,
            onChanged: (speed) =>
                savePreferences(preferences.copyWith(speed: speed)),
          ),
          ValueTile<double>(
            title: tr('长按倍速'),
            subtitle: tr('按住画面或方向键时临时使用的倍速'),
            options: {for (final speed in boostSpeeds) speed: '${speed}x'},
            value: preferences.boostSpeed,
            onChanged: (speed) =>
                savePreferences(preferences.copyWith(boostSpeed: speed)),
          ),
          ValueTile<int>(
            title: tr('默认清晰度'),
            subtitle: tr('指定清晰度不可用时，使用源站可用画质'),
            options: {
              for (final quality in {
                ...DownloadPreferences.qualities,
                preferences.quality,
              }.toList()..sort((a, b) => b - a))
                quality: quality == 0 ? tr('自动（优先高清）') : '${quality}P',
            },
            value: preferences.quality,
            onChanged: (quality) =>
                savePreferences(preferences.copyWith(quality: quality)),
          ),
        ],
      ),
      SettingsCard(
        children: [
          if (Platform.isAndroid)
            ValueTile<AndroidPlayerEngine>(
              title: tr('播放内核'),
              subtitle: tr(
                'ExoPlayer 占用更低、支持单实例无感连播；播放失败会自动改用 mpv，也可手动切换，下次打开视频时生效',
              ),
              options: _androidEngines,
              value: preferences.androidEngine,
              onChanged: (engine) =>
                  savePreferences(preferences.copyWith(androidEngine: engine)),
            ),
          ValueTile<TelevisionDecoder>(
            title: tr('解码方式'),
            subtitle: Platform.isIOS
                ? tr('默认和硬解直通支持画中画，遇到播放问题可切换兼容模式。下次打开视频时生效')
                : Platform.isAndroid &&
                      preferences.androidEngine == AndroidPlayerEngine.exoplayer
                ? tr('硬解失败会自动回退系统软解，画面异常时可手动切换软解。下次打开视频时生效')
                : tr('有声音没画面或卡顿时可换兼容方式，下次打开视频时生效'),
            options: Platform.isAndroid
                ? (preferences.androidEngine == AndroidPlayerEngine.exoplayer
                      ? _exoDecoders
                      : _androidDecoders)
                : Platform.isIOS
                ? _iosDecoders
                : _decoders,
            value:
                Platform.isAndroid &&
                    preferences.androidEngine ==
                        AndroidPlayerEngine.exoplayer &&
                    preferences.televisionDecoder != TelevisionDecoder.software
                ? TelevisionDecoder.optimized
                : preferences.televisionDecoder,
            onChanged: (decoder) => savePreferences(
              preferences.copyWith(televisionDecoder: decoder),
            ),
          ),
          if (Platform.isAndroid) const _RenderingTile(),
          if (!Platform.isAndroid ||
              preferences.androidEngine == AndroidPlayerEngine.mpv)
            SwitchTile(
              title: tr('预开下一集'),
              subtitle: tr('提前打开下一集的播放器，切集无需等待'),
              value: preferences.preopens(television: television),
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(preopen: value)),
            ),
          if (!television)
            SwitchTile(
              title: tr('横屏视频也使用竖屏样式'),
              subtitle: Platform.isAndroid || Platform.isIOS
                  ? tr('竖屏观看横屏视频时画面居中，上下滑动切集，点选集右边的按钮进入全屏')
                  : tr('窗口竖长时横屏视频画面居中，滚轮切集，点选集右边的按钮进入全屏'),
              value: preferences.portraitStyleForWide,
              onChanged: (value) => savePreferences(
                preferences.copyWith(portraitStyleForWide: value),
              ),
            ),
          if (!television)
            SwitchTile(
              title: tr('点开剧集直接播放'),
              subtitle: tr('跳过详情页直接进入播放，返回时回到列表'),
              value: preferences.directPlay,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(directPlay: value)),
            ),
        ],
      ),
      if (!television)
        SettingsCard(
          children: [
            ValueTile<PlayerActionButton>(
              title: tr('控制栏附加按钮'),
              subtitle: tr('选择播放器控制栏显示画中画或投屏按钮；选择不显示则彻底隐藏'),
              options: {
                for (final action in PlayerActionButton.values)
                  action: action.label,
              },
              value: preferences.actionButton,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(actionButton: value)),
            ),
            ValueTile<PrebufferSize>(
              title: tr('长视频预缓冲'),
              subtitle: tr('播放时从当前位置向后预先缓存到本机，弱网拖动与连续观看更流畅；短剧仍预加载后续 3-4 集'),
              options: {
                for (final size in PrebufferSize.values) size: size.label,
              },
              value: preferences.prebufferSize,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(prebufferSize: value)),
            ),
            SwitchTile(
              title: tr('去除片源插播广告'),
              subtitle: tr('自动过滤 HLS 中的插播广告片段（含异域名短段、明文短段与重复片段）'),
              value: preferences.removeAds,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(removeAds: value)),
            ),
          ],
        ),
      if ((Platform.isAndroid || Platform.isIOS) && !television)
        SettingsCard(
          children: [
            SwitchTile(
              title: tr('双击快退/快进'),
              subtitle: tr('左侧双击快退，右侧双击快进，关闭时均为暂停'),
              value: preferences.doubleTapSeek,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(doubleTapSeek: value)),
            ),
            SwitchTile(
              title: tr('滑动调节亮度/音量'),
              subtitle: preferences.swipeEpisodes
                  ? tr('左边缘调亮度，右边缘调音量，中间上下滑切集')
                  : tr('左侧上下滑动调整亮度，右侧上下滑动调整音量'),
              value: preferences.swipeLevels,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(swipeLevels: value)),
            ),
            SwitchTile(
              title: tr('上下滑动切换剧集'),
              subtitle: preferences.swipeLevels
                  ? tr('左边缘调亮度，右边缘调音量，中间上下滑切集')
                  : tr('横屏全屏时上滑播放下一集，下滑播放上一集'),
              value: preferences.swipeEpisodes,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(swipeEpisodes: value)),
            ),
            SwitchTile(
              title: tr('竖屏自动隐藏播控'),
              subtitle: tr('竖屏播放几秒后隐藏标题、进度条和选集，单击暂停时重新显示'),
              value: preferences.autoHideControls,
              onChanged: (value) => savePreferences(
                preferences.copyWith(autoHideControls: value),
              ),
            ),
            SwitchTile(
              title: tr('状态栏跟随播控隐藏'),
              subtitle: preferences.autoHideControls
                  ? tr('播控隐藏时一起收起系统状态栏和导航栏')
                  : tr('需先打开竖屏自动隐藏播控'),
              value: preferences.hideSystemBars,
              onChanged: preferences.autoHideControls
                  ? (value) => savePreferences(
                      preferences.copyWith(hideSystemBars: value),
                    )
                  : null,
            ),
            SwitchTile(
              title: tr('横屏底部进度线'),
              subtitle: tr('横屏全屏播控隐藏后，在画面底边保留一条细进度线'),
              value: preferences.progressLine,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(progressLine: value)),
            ),
          ],
        ),
      SettingsCard(
        children: [
          SwitchTile(
            title: tr('全屏显示时间'),
            subtitle: tr('全屏播放时在画面顶部显示当前时间'),
            value: preferences.showClock,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(showClock: value)),
          ),
          SwitchTile(
            title: tr('全屏显示网速'),
            subtitle: tr('全屏播放时在画面顶部显示当前下载速度'),
            value: preferences.showNetworkSpeed,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(showNetworkSpeed: value)),
          ),
        ],
      ),
      _LeaveBehaviorCard(
        preferences: preferences,
        television: television,
        onChanged: savePreferences,
      ),
      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux)
        SettingsCard(
          children: [
            ValueListenableBuilder(
              valueListenable: windowOnTop,
              builder: (context, enabled, _) => SwitchTile(
                title: tr('窗口置顶'),
                subtitle: tr('窗口始终显示在其他窗口上方，重启应用后仍然生效'),
                value: enabled,
                onChanged: (value) =>
                    saveSetting(context, () => setWindowOnTop(value)),
              ),
            ),
            if (Platform.isWindows)
              ValueListenableBuilder(
                valueListenable: miniWindowOnTop,
                builder: (context, enabled, _) => SwitchTile(
                  title: tr('小窗置顶'),
                  subtitle: tr('进入小窗播放时自动置顶窗口，关闭后小窗不再强制置顶'),
                  value: enabled,
                  onChanged: (value) =>
                      saveSetting(context, () => setMiniWindowOnTop(value)),
                ),
              ),
          ],
        ),
    ];
  }

  List<Widget> _slacking(BuildContext context) => [
    SettingsCard(
      children: [
        const BossKeySwitchTile(),
        if (Platform.isWindows)
          ValueListenableBuilder(
            valueListenable: miniEdgeSnap,
            builder: (context, enabled, _) => SwitchTile(
              title: tr('小窗贴边隐藏'),
              subtitle: tr('小窗拖到屏幕边缘时自动收起，鼠标移到边缘展开'),
              value: enabled,
              onChanged: (value) =>
                  saveSetting(context, () => setMiniEdgeSnap(value)),
            ),
          ),
        if (Platform.isWindows)
          ListenableBuilder(
            listenable: Listenable.merge([miniEdgeSnap, miniEdgePause]),
            builder: (context, _) => SwitchTile(
              title: tr('贴边自动暂停'),
              subtitle: tr('小窗贴边收起时暂停播放，展开后继续'),
              value: miniEdgePause.value,
              onChanged: miniEdgeSnap.value
                  ? (value) =>
                        saveSetting(context, () => setMiniEdgePause(value))
                  : null,
            ),
          ),
      ],
    ),
  ];

  List<Widget> _download(BuildContext context) {
    final canDownload = store.canDownload;
    final admin = store.profile.admin;
    final preferences = store.downloadPreferences;
    final settings = editor.settings;
    final editable = settings != null && !editor.saving;
    void savePreferences(DownloadPreferences next) =>
        saveSetting(context, () => store.setDownloadPreferences(next));
    return [
      SettingsCard(
        children: [
          ValueTile<int>(
            title: tr('默认画质'),
            subtitle: canDownload ? tr('指定画质不可用时，使用源站可用画质') : _noDownload,
            options: {
              for (final quality in DownloadPreferences.qualities)
                quality: quality == 0 ? tr('自动（优先高清）') : '${quality}P',
            },
            value: preferences.quality,
            onChanged: canDownload
                ? (quality) =>
                      savePreferences(preferences.copyWith(quality: quality))
                : null,
          ),
          SwitchTile(
            title: tr('默认包含 VIP 集'),
            subtitle: canDownload
                ? tr('VIP 集可能仅提供试看内容，下载前仍可调整选择')
                : _noDownload,
            value: preferences.includeVip,
            onChanged: canDownload
                ? (value) =>
                      savePreferences(preferences.copyWith(includeVip: value))
                : null,
          ),
          SwitchTile(
            title: tr('下载时同时缓存弹幕'),
            subtitle: canDownload
                ? tr('支持弹幕的站源在视频下载完成后自动缓存弹幕，离线播放时优先使用')
                : _noDownload,
            value: preferences.downloadDanmaku,
            onChanged: canDownload
                ? (value) => savePreferences(
                    preferences.copyWith(downloadDanmaku: value),
                  )
                : null,
          ),
        ],
      ),
      SettingsCard(
        children: [
          ?_editorError(),
          ValueTile<int>(
            title: tr('同时下载数量'),
            subtitle: admin ? null : adminOnly,
            options: _counts,
            value: settings?.downloadConcurrency,
            onChanged: editable
                ? (value) => _saveResource(
                    context,
                    settings.copyWith(downloadConcurrency: value),
                  )
                : null,
          ),
          SwitchTile(
            title: tr('按站源分类保存'),
            subtitle: admin ? tr('新任务放入各站源的子目录，已有下载继续使用原位置') : adminOnly,
            value: settings?.downloadBySource ?? false,
            onChanged: editable
                ? (value) => _saveResource(
                    context,
                    settings.copyWith(downloadBySource: value),
                  )
                : null,
          ),
        ],
      ),
      if (Platform.isAndroid)
        SettingsCard(
          children: [
            SwitchTile(
              title: tr('下载完成后自动导出'),
              subtitle: canDownload
                  ? tr('导出到 Movies/剧名/，相册和文件管理器可见，卸载后保留')
                  : _noDownload,
              value: store.autoExport,
              onChanged: canDownload
                  ? (value) => _setAutoExport(context, value)
                  : null,
            ),
            SwitchTile(
              title: tr('自动导出后删除 App 内副本'),
              subtitle: canDownload ? tr('删除后 App 内不能再离线播放') : _noDownload,
              value: store.deleteAfterAutoExport,
              onChanged: canDownload
                  ? (value) => saveSetting(
                      context,
                      () => store.setDeleteAfterAutoExport(value),
                    )
                  : null,
            ),
            SwitchTile(
              title: tr('手动导出后删除 App 内副本'),
              subtitle: canDownload ? tr('在已下载剧页「编辑」里点「导出」后删除') : _noDownload,
              value: store.deleteAfterManualExport,
              onChanged: canDownload
                  ? (value) => saveSetting(
                      context,
                      () => store.setDeleteAfterManualExport(value),
                    )
                  : null,
            ),
          ],
        ),
      if (Platform.isIOS) _Note(tr('iOS 下载和媒体处理需要保持应用在前台；切到后台会暂停，回到前台后可继续。')),
    ];
  }

  Future<void> _setAutoExport(BuildContext context, bool value) =>
      saveSetting(context, () async {
        if (value && !await AppDevice.requestVideoExport()) {
          throw AppFailure(tr('未获得存储权限，无法自动导出'));
        }
        await store.setAutoExport(value);
      });

  List<Widget> _storage() => [
    if (!store.canDownload) _Note(_noDownload),
    StorageView(store: store),
  ];

  List<Widget> _backup() => [
    WebDavCard(store: store),
    _BackupCard(store: store),
    _Note(tr('WebDAV 仅同步当前用户的追剧、追剧更新状态、观看记录和搜索历史，密码仅保存在本机，不会进入备份文件。')),
  ];

  List<Widget> _proxy(BuildContext context) {
    final admin = store.profile.admin;
    final settings = editor.settings;
    final editable = settings != null && !editor.saving;
    final mode = settings?.proxyMode;
    return [
      if (settings != null && settings.warning.isNotEmpty)
        _Note(settings.warning),
      SettingsCard(
        children: [
          ?_editorError(),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 10,
              children: [
                Text(tr('推荐预热'), style: TextStyle(fontSize: 16)),
                SegmentedButton<String>(
                  segments: [
                    ButtonSegment(value: 'auto', label: Text(tr('自动'))),
                    ButtonSegment(value: 'on', label: Text(tr('开启'))),
                    ButtonSegment(value: 'off', label: Text(tr('关闭'))),
                  ],
                  selected: {store.feedPreheat},
                  onSelectionChanged: (value) =>
                      saveSetting(context, () => store.setFeedPreheat(value.first)),
                ),
                Text(
                  tr('自动：仅当「我的-代理」开关打开时才预热；开启：始终预热；关闭：不预热。仅影响推荐沉浸刷剧的切剧流畅度'),
                  style: TextStyle(fontSize: 12, color: Colors.grey),
                ),
                Text(tr('预热强度'), style: TextStyle(fontSize: 16)),
                SegmentedButton<String>(
                  segments: [
                    ButtonSegment(value: 'light', label: Text(tr('浅'))),
                    ButtonSegment(value: 'medium', label: Text(tr('中'))),
                    ButtonSegment(value: 'deep', label: Text(tr('深'))),
                  ],
                  selected: {store.feedPreheatDepth},
                  onSelectionChanged: (value) =>
                      saveSetting(context, () => store.setFeedPreheatDepth(value.first)),
                ),
                Text(
                  tr('浅：只提前备好详情与选集；中：再多备好首集播放地址；深：连视频一起预加载。越深切剧越快但越耗流量，仅影响推荐沉浸刷剧，与预开下一集、长视频预缓冲无关'),
                  style: TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ],
            ),
          ),
          ValueTile<String>(
            title: tr('连接方式'),
            subtitle: !admin
                ? adminOnly
                : switch (mode) {
                    'auto' when settings!.systemProxyStatus.isNotEmpty =>
                      settings.systemProxyStatus,
                    'auto' => tr('使用系统静态代理；未配置时使用环境变量或直连'),
                    _ => null,
                  },
            options: _proxyModes,
            value: mode,
            onChanged: editable
                ? (value) => value == 'manual'
                      ? _editProxy(context, settings)
                      : _saveResource(
                          context,
                          settings.copyWith(proxyMode: value),
                        )
                : null,
          ),
          if (mode == 'manual') ...[
            SettingsTile(
              title: tr('代理地址'),
              subtitle: tr('支持 HTTP、HTTPS、SOCKS5；仅保存在本机，不进入配置备份'),
              value: settings!.proxyUrl.isEmpty ? tr('未设置') : tr('已设置'),
              enabled: editable,
              onTap: () => _editProxy(context, settings),
            ),
            // 代理连通性检测：填写检测目标并通过当前代理发起请求，展示已连接/延迟。
            // 「添加代理 / 已存代理」统一收进「代理地址」弹窗内，不在卡片里平铺。
            _proxyPingTile(context, settings, editable),
          ],
        ],
      ),
      if (settings != null) ..._sourceProxies(context, settings, editable),
    ];
  }

  /// 代理连通性检测区块：可填写检测目标地址，并展示最近一次 ping 结果。
  /// 选用某个已存代理作为当前手动代理并重新检测。
  Future<void> _selectSavedProxy(
    BuildContext context,
    ResourceSettings settings,
    String address,
  ) async {
    await _saveResource(
      context,
      settings.copyWith(proxyMode: 'manual', proxyUrl: address),
    );
    await _runPing(settings.copyWith(proxyUrl: address));
  }

  /// 已存代理的详情弹窗：展示地址并提供删除入口。
  Future<void> _showSavedProxyInfo(
    BuildContext context,
    ResourceSettings settings,
    String address,
    bool editable,
  ) async {
    final action = await showDialog<String>(
      context: context,
      builder: (_) => AlertDialog(
        title: Text(tr('代理详情')),
        content: Text(address),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(tr('关闭')),
            ),
          ),
          if (editable)
            FocusRing(
              radius: 20,
              child: FilledButton(
                onPressed: () => Navigator.pop(context, 'delete'),
                child: Text(tr('删除')),
              ),
            ),
        ],
      ),
    );
    if (action != 'delete' || !context.mounted) return;
    await store.removeSavedProxy(address);
    if (!context.mounted) return;
    if (settings.proxyUrl == address) {
      await _saveResource(context, settings.copyWith(proxyUrl: ''));
    }
  }

  /// 代理连通性检测区块：可填写检测目标地址，并展示最近一次 ping 结果。
  Widget _proxyPingTile(
    BuildContext context,
    ResourceSettings settings,
    bool editable,
  ) {
    final colors = Theme.of(context).colorScheme;
    final target = store.proxyPingTarget;
    final result = store.proxyPingResult;
    final checking = store.proxyPinging;
    final canPing = settings.proxyUrl.isNotEmpty && target.isNotEmpty;
    final status = switch (result) {
      null => checking ? tr('检测中…') : tr('尚未检测'),
      final r when r.ok => '${tr('已连接')}${r.latencyLabel.isNotEmpty ? '，Ping: ${r.latencyLabel}' : ''}',
      final r => '${tr('未连接')}${r.message.isNotEmpty ? ' · ${r.message}' : ''}',
    };
    final statusColor = switch (result) {
      null => colors.onSurfaceVariant,
      final r when r.ok => colors.primary,
      _ => colors.error,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 注释独占一行放在地址上方，避免用 SettingsTile 左右排布时
        // 长注释被地址挤压成竖排。标题、注释、地址自上而下排列。
        TileFocus(
          builder: (focusNode) => InkWell(
            focusNode: focusNode,
            onTap: editable ? () => _editPingTarget(context, settings) : null,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 12, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(tr('检测地址')),
                  const SizedBox(height: 4),
                  Text(
                    tr('通过当前代理访问该地址以检测连通性与延迟，仅保存在本机'),
                    style: TextStyle(color: colors.onSurfaceVariant, fontSize: 13),
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          target.isEmpty ? tr('未设置') : target,
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(color: colors.onSurfaceVariant),
                        ),
                      ),
                      Icon(Icons.chevron_right_rounded,
                          size: 20, color: colors.onSurfaceVariant),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Row(
            children: [
              Icon(
                result == null
                    ? Icons.help_outline
                    : result.ok
                        ? Icons.check_circle_outline
                        : Icons.error_outline,
                size: 18,
                color: statusColor,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  status,
                  style: TextStyle(color: statusColor, fontSize: 13),
                ),
              ),
              if (canPing && !checking)
                TextButton(
                  onPressed: () => _runPing(settings),
                  child: Text(tr('重新检测')),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _editPingTarget(
    BuildContext context,
    ResourceSettings settings,
  ) async {
    final target = await showDialog<String>(
      context: context,
      builder: (_) => _PingTargetDialog(initial: store.proxyPingTarget),
    );
    if (target == null || !context.mounted) return;
    await store.setProxyPingTarget(target);
    await _runPing(settings);
  }

  Future<void> _runPing(ResourceSettings settings) =>
      store.refreshProxyPing(settings.proxyUrl);

  List<Widget> _sourceProxies(
    BuildContext context,
    ResourceSettings settings,
    bool editable,
  ) {
    final groups = <String, String>{
      for (final site in SourceSite.allValues) site.groupId: site.groupName,
    };
    if (groups.isEmpty) return const [];
    return [
      _Note(tr('站源单独设置后，该站源的请求、播放与下载优先使用这里的方式')),
      SettingsCard(
        children: [
          // 每个站源只占一行：点进去在弹窗内选连接方式，选「手动代理」才展开地址编辑，
          // 不再单独多出「{站源} · 代理地址」一行。
          for (final MapEntry(key: group, value: name) in groups.entries)
            SettingsTile(
              title: name,
              value: _sourceProxyModes[settings.sourceProxies[group]?.mode ??
                  'follow'],
              enabled: editable,
              onTap: () => _editSourceProxy(context, settings, group, name),
            ),
        ],
      ),
    ];
  }

  Future<void> _editSourceProxy(
    BuildContext context,
    ResourceSettings settings,
    String group,
    String name,
  ) async {
    final proxy = settings.sourceProxies[group];
    final current = proxy?.url ?? '';
    // 整合弹窗：顶部选连接方式，仅「手动代理」展开地址区；与全局弹窗共用 _ProxyDialog。
    // 打开即对当前单模块代理 ping；可选全局已存地址；保存成功留在弹窗看速度。
    await showDialog<void>(
      context: context,
      builder: (_) => _ProxyDialog(
        initial: current,
        title: name,
        sourceProxyMode: proxy?.mode ?? 'follow',
        store: store,
        sourceProxy: true,
        savedProxies: store.savedProxies,
        onModeChanged: (mode) => _saveResource(
          context,
          mode == 'follow'
              ? settings.withSourceProxy(group, null)
              : settings.withSourceProxy(group, SourceProxy(mode)),
        ),
        onDeleteSaved: (address) =>
            _showSavedProxyInfo(context, settings, address, true),
        onSave: (address) async {
          await store.addSavedProxy(address);
          if (!context.mounted) return;
          await _saveResource(
            context,
            settings.withSourceProxy(group, SourceProxy('manual', address)),
          );
          if (!context.mounted) return;
          // 单模块地址 ping 写入独立状态，不覆盖「我的」开关显示的全局结果。
          await store.refreshSourceProxyPing(address);
        },
        onEditSaved: (oldAddress, newAddress) async {
          // 编辑已存地址：就地替换该条（不新增），再保存为模块代理并检测。
          await store.replaceSavedProxy(oldAddress, newAddress);
          if (!context.mounted) return;
          await _saveResource(
            context,
            settings.withSourceProxy(group, SourceProxy('manual', newAddress)),
          );
          if (!context.mounted) return;
          await store.refreshSourceProxyPing(newAddress);
        },
      ),
    );
  }

  Future<void> _editProxy(
    BuildContext context,
    ResourceSettings settings,
  ) async {
    // 传 store + onSave：打开即对当前地址 ping；保存成功后留在弹窗看新地址速度，
    // 由「取消/关闭」按钮退出。仅合规地址才会走到 onSave（格式错误无法保存）。
    await showDialog<void>(
      context: context,
      builder: (_) => _ProxyDialog(
        initial: settings.proxyUrl,
        store: store,
        savedProxies: store.savedProxies,
        onDeleteSaved: (address) =>
            _showSavedProxyInfo(context, settings, address, true),
        onSave: (address) async {
          await store.addSavedProxy(address);
          if (!context.mounted) return;
          await _selectSavedProxy(context, settings, address);
        },
        onEditSaved: (oldAddress, newAddress) async {
          // 编辑已存地址：就地替换该条（不新增），再选中并检测新地址。
          await store.replaceSavedProxy(oldAddress, newAddress);
          if (!context.mounted) return;
          await _selectSavedProxy(context, settings, newAddress);
        },
      ),
    );
  }

  List<Widget> _about(BuildContext context) {
    final version = AppScope.of(context).version;
    return [
      SettingsCard(
        children: [
          SettingsTile(
            title: appName,
            value: version.isEmpty ? tr('版本未知') : tr('版本 {0}', [version]),
          ),
          const _UpdateCheckTile(),
          SwitchTile(
            title: '启动时检查更新',
            subtitle: '有新版本时每次启动都会提示，可在提示里忽略此版本',
            value: store.checkUpdates,
            onChanged: (value) =>
                saveSetting(context, () => store.setCheckUpdates(value)),
          ),
        ],
      ),
      for (final links in _links)
        if (links.any((link) => link.$2.isNotEmpty))
          SettingsCard(
            children: [
              for (final (title, url) in links)
                if (url.isNotEmpty)
                  SettingsTile(
                    title: title,
                    subtitle: url.replaceFirst('https://', ''),
                    onTap: () => _openLink(context, url),
                  ),
            ],
          ),
    ];
  }

  Future<void> _openLink(BuildContext context, String url) async {
    final opened = await launchUrl(
      Uri.parse(url),
      mode: LaunchMode.externalApplication,
    ).catchError((_) => false);
    if (opened) return;
    await Clipboard.setData(ClipboardData(text: url));
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('无法打开浏览器，链接已复制'))));
    }
  }

  List<Widget> _diagnostics(BuildContext context) => [
    SettingsCard(
      children: [
        SettingsTile(
          title: '数据源诊断',
          subtitle: '逐源探测可用性，定位卡在哪一步，可一键关闭异常源',
          icon: Icons.monitor_heart_outlined,
          onTap: () => open(
            '数据源诊断',
            (_) => SourceDiagnosisView(store: store, open: open),
          ),
        ),
        SettingsTile(
          title: tr('播放调试日记'),
          subtitle: tr('查看并复制应用运行与播放器的详细事件日志'),
          onTap: () => open(tr('播放调试日记'), (_) => const DiaryView()),
        ),
      ],
    ),
    _BackupCard(store: store),
  ];
}

class _UpdateCheckTile extends StatefulWidget {
  const _UpdateCheckTile();

  @override
  State<_UpdateCheckTile> createState() => _UpdateCheckTileState();
}

class _UpdateCheckTileState extends State<_UpdateCheckTile> {
  var _busy = false;

  Future<void> _check() async {
    setState(() => _busy = true);
    try {
      await checkUpdateManually(context);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => SettingsTile(
    title: tr('检查更新'),
    value: _busy ? tr('检查中') : null,
    enabled: !_busy,
    onTap: _check,
  );
}

class _BackupCard extends StatefulWidget {
  const _BackupCard({required this.store});
  final LocalStore store;

  @override
  State<_BackupCard> createState() => _BackupCardState();
}

class _BackupCardState extends State<_BackupCard> {
  var _busy = false;

  Future<void> _run(Future<String?> Function() task) async {
    setState(() => _busy = true);
    String? message;
    try {
      message = await task();
    } catch (failure) {
      message = '$failure';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (message != null && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final admin = widget.store.profile.admin;
    return SettingsCard(
      children: [
        SettingsTile(
          title: tr('导出备份'),
          subtitle: admin
              ? tr('包含本地用户、追剧、观看记录、设置、站源开关和已安装模块，不含视频文件')
              : adminOnly,
          enabled: admin && !_busy,
          onTap: () => _run(() => exportBackupFile(context, widget.store)),
        ),
        SettingsTile(
          title: tr('恢复备份'),
          subtitle: admin
              ? tr('替换本机的用户、追剧、观看记录、设置和站源开关，已下载视频保留，完成后可安装备份里的模块')
              : adminOnly,
          enabled: admin && !_busy,
          onTap: () => _run(() => restoreBackupFile(context, widget.store)),
        ),
      ],
    );
  }
}

class _RenderingTile extends StatefulWidget {
  const _RenderingTile();

  @override
  State<_RenderingTile> createState() => _RenderingTileState();
}

class _RenderingTileState extends State<_RenderingTile> {
  bool? _compatible;

  @override
  void initState() {
    super.initState();
    AppDevice.compatibleRendering().then((value) {
      if (mounted) setState(() => _compatible = value);
    });
  }

  Future<void> _switch(bool enabled) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(enabled ? tr('开启兼容渲染模式？') : tr('关闭兼容渲染模式？')),
        content: Text(tr('需要重启应用才能生效，正在进行的下载会中断。')),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(tr('立即重启')),
            ),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    if (!await AppDevice.setCompatibleRendering(enabled) && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('兼容渲染模式未能保存，请重试'))));
    }
  }

  @override
  Widget build(BuildContext context) => SwitchTile(
    title: tr('兼容渲染模式'),
    subtitle: tr('改用 Skia 渲染（关闭 Impeller），用于换了解码方式仍没有画面的设备'),
    value: _compatible ?? false,
    onChanged: _compatible == null ? null : _switch,
  );
}

class _Note extends StatelessWidget {
  const _Note(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16),
    child: Text(
      text,
      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    ),
  );
}

class _ProxyDialog extends StatefulWidget {
  const _ProxyDialog({
    required this.initial,
    this.store,
    this.onSave,
    this.onEditSaved,
    this.onDeleteSaved,
    this.savedProxies = const [],
    this.sourceProxy = false,
    this.title,
    this.sourceProxyMode,
    this.onModeChanged,
  });
  final String initial;

  /// 传入后，打开弹窗即对「当前选中的代理地址」ping 一次并展示速度。
  final LocalStore? store;

  /// 传入后，点「保存」校验合规即执行保存 + ping，但弹窗不关闭，便于当场看新地址速度。
  /// 不传则保持原行为：保存即关闭弹窗并返回地址（添加代理 / 单站源代理两处）。
  final Future<void> Function(String address)? onSave;

  /// 编辑「已存代理」某一条时传入（原地址 + 新地址）。用于选中已存地址后改写再保存的场景：
  /// 就地替换该条而不是新增一条。未传或不是编辑态时回退到 [onSave]。
  final Future<void> Function(String oldAddress, String newAddress)? onEditSaved;

  /// 可复用的已存代理地址；点选后填入输入框（供单模块代理弹窗复用全局已存地址）。
  final List<String> savedProxies;

  /// 删除某个已存代理地址（带确认）。传入后「已存代理」列表显示详情/删除入口。
  final Future<void> Function(String address)? onDeleteSaved;

  /// true 表示这是单模块手动代理弹窗：ping 用独立的单模块状态，
  /// 读写 sourceProxyPingResult，不覆盖「我的」开关显示的全局代理 ping 结果。
  final bool sourceProxy;

  /// 弹窗标题。不传则用「代理地址」。
  final String? title;

  /// 传入后弹窗顶部显示「连接方式」选择（跟随全局/直连/自动/手动代理），
  /// 且仅在选择「手动代理」时才显示地址输入与已存代理区。
  /// 不传则保持纯地址弹窗（全局代理入口）。
  final String? sourceProxyMode;

  /// 单模块连接方式切换回调。选择非手动模式时保存对应模式，选择手动代理时
  /// 仅切换 UI 展开地址区（真正写入地址仍由 onSave / onEditSaved 负责）。
  final Future<void> Function(String mode)? onModeChanged;

  @override
  State<_ProxyDialog> createState() => _ProxyDialogState();
}

class _ProxyDialogState extends State<_ProxyDialog> {
  late final _address = TextEditingController(text: widget.initial);
  String? _error;
  String _activeAddress = '';
  /// 当前输入框绑定的是哪条已存地址（点选已存地址时设置；点「+添加代理」时清空）。
  /// 非空表示「编辑该条」，保存时走 onEditSaved 就地替换，而不是新增一条。
  String? _editingSaved;
  bool _saving = false;
  /// 单模块整合弹窗当前选择的连接方式；非单模块弹窗固定为 manual（地址区始终显示）。
  late String _mode;

  @override
  void initState() {
    super.initState();
    _mode = widget.sourceProxyMode ?? 'manual';
    // 打开代理地址弹窗：仅对当前正在使用的代理地址 ping 一次（不是输入框里的新值）。
    _activeAddress = widget.initial;
    final store = widget.store;
    // 若当前地址本就是某条已存地址，打开即视为编辑该条：直接改输入框再保存
    // 应就地替换该条，而不是新增一条。点「+添加代理」会解除此绑定。
    if (widget.initial.isNotEmpty &&
        (store != null ? store.savedProxies : widget.savedProxies)
            .contains(widget.initial)) {
      _editingSaved = widget.initial;
    }
    if (store != null && _activeAddress.isNotEmpty) {
      // 单模块代理 ping 单模块地址并写入独立状态；全局代理写全局状态。
      unawaited(widget.sourceProxy
          ? store.refreshSourceProxyPing(_activeAddress)
          : store.refreshProxyPing(_activeAddress));
    }
  }

  /// 弹窗内实时显示当前代理的连通性与速度（监听 store 变化刷新）。
  Widget _pingStatus(BuildContext context, LocalStore store) {
    final colors = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        // 单模块弹窗显示单模块地址的 ping 速度；全局弹窗显示全局地址的速度。
        final result = widget.sourceProxy
            ? store.sourceProxyPingResult
            : store.proxyPingResult;
        final checking = widget.sourceProxy
            ? store.sourceProxyPinging
            : store.proxyPinging;
        final status = switch (result) {
          null => checking ? tr('检测中…') : tr('尚未检测'),
          final r when r.ok =>
            '${tr('已连接')}${r.latencyLabel.isNotEmpty ? '，Ping: ${r.latencyLabel}' : ''}',
          final r => '${tr('未连接')}${r.message.isNotEmpty ? ' · ${r.message}' : ''}',
        };
        final color = switch (result) {
          null => colors.onSurfaceVariant,
          final r when r.ok => colors.primary,
          _ => colors.error,
        };
        return Row(
          children: [
            Icon(
              result == null
                  ? Icons.help_outline
                  : result.ok
                      ? Icons.check_circle_outline
                      : Icons.error_outline,
              size: 16,
              color: color,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(status, style: TextStyle(color: color, fontSize: 13)),
            ),
          ],
        );
      },
    );
  }

  /// 弹窗内的「已存代理」区块：+添加代理（清空输入框准备新增）+ 逐条已存地址。
  /// 点选地址即填入并选用，详情按钮进入删除确认。整体收进本弹窗，不再外放卡片。
  Widget _savedProxiesSection(BuildContext context) {
    final store = widget.store;
    // 用 store 作为监听源：删除后 _notify 会刷新列表（widget.savedProxies 只是快照）。
    if (store == null) return _savedProxyList(context, widget.savedProxies);
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) => _savedProxyList(context, store.savedProxies),
    );
  }

  Widget _savedProxyList(BuildContext context, List<String> proxies) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 12),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text(
            tr('已存代理'),
            style: TextStyle(color: colors.onSurfaceVariant, fontSize: 13),
          ),
        ),
        const SizedBox(height: 4),
        // +添加代理：清空输入框，让用户直接输入新地址后点「保存」。
        ListTile(
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: 4),
          leading: Icon(Icons.add, color: colors.primary),
          title:
              Text(tr('添加代理'), style: TextStyle(color: colors.primary)),
          onTap: () {
            _address.clear();
            _error = null;
            // 明确新增：解除与任何已存地址的绑定，保存时走 onSave 新增一条。
            _editingSaved = null;
            _onChanged('');
          },
        ),
        for (final address in proxies) _savedProxyDialogRow(context, address),
      ],
    );
  }

  /// 已存代理列表中的一行：选中态、地址、当前地址的 ping 状态，以及详情/删除入口。
  Widget _savedProxyDialogRow(BuildContext context, String address) {
    final colors = Theme.of(context).colorScheme;
    final selected = _activeAddress == address;
    final store = widget.store;
    String status = '';
    Color statusColor = colors.onSurfaceVariant;
    if (selected && store != null) {
      final result = widget.sourceProxy
          ? store.sourceProxyPingResult
          : store.proxyPingResult;
      final checking = widget.sourceProxy
          ? store.sourceProxyPinging
          : store.proxyPinging;
      switch (result) {
        case null:
          status = checking ? tr('检测中…') : tr('尚未检测');
        case final r when r.ok:
          status = '${tr('已连接')}${r.latencyLabel.isNotEmpty ? ', Ping: ${r.latencyLabel}' : ''}';
          statusColor = colors.primary;
        case final r:
          status = '${tr('未连接')}${r.message.isNotEmpty ? ' · ${r.message}' : ''}';
          statusColor = colors.error;
      }
    }
    return ListTile(
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
      leading: Icon(
        selected ? Icons.check : Icons.circle_outlined,
        color: selected ? colors.primary : colors.onSurfaceVariant,
      ),
      title: Text(address),
      subtitle: status.isEmpty
          ? null
          : Text(status, style: TextStyle(color: statusColor, fontSize: 12)),
      trailing: widget.onDeleteSaved == null
          ? null
          : IconButton(
              icon: Icon(Icons.info_outline, color: colors.primary, size: 20),
              tooltip: tr('代理详情'),
              onPressed: () => unawaited(widget.onDeleteSaved!(address)),
            ),
      onTap: () {
        _address.text = address;
        _error = null;
        // 绑定这条已存地址：之后修改输入框再保存 = 编辑该条，而不是新增一条。
        _editingSaved = address;
        _onChanged(address);
        // 全局代理弹窗：点选即保存并检测（与外放列表行为一致）。
        // 此刻输入框值等于原地址，_submit 里新旧相同，不会触发替换。
        // 单模块弹窗：仅填入输入框，由用户点「保存」确认。
        if (widget.onSave != null && !widget.sourceProxy) {
          unawaited(_submit());
        }
      },
    );
  }

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  bool get _isValidInput => isValidProxyAddress(_address.text);

  void _onChanged(String value) {
    // 输入过程中实时刷新错误提示与保存按钮可用状态。
    if (mounted) setState(() {});
  }

  Future<void> _submit() async {
    final address = _address.text.trim();
    if (!isValidProxyAddress(address)) {
      setState(() => _error = tr('请输入合规的代理地址，如 http://127.0.0.1:7890'));
      return;
    }
    final onSave = widget.onSave;
    if (onSave == null) {
      // 未传回调（添加代理 / 单站源代理）：保持原行为，保存即关闭并返回地址。
      Navigator.pop(context, address);
      return;
    }
    // 代理地址弹窗：保存成功后留在弹窗，把状态行切换到新地址，直接显示 ping 速度。
    if (_saving) return;
    setState(() => _saving = true);
    final editing = _editingSaved;
    // 选中已存地址后改写再保存：就地替换该条（old->new），而不是新增一条。
    // 新旧相同（点选即保存那次）时不触发替换，仅走正常保存。
    final onEditSaved = widget.onEditSaved;
    if (editing != null && editing != address && onEditSaved != null) {
      await onEditSaved(editing, address);
    } else {
      await onSave(address);
    }
    if (!mounted) return;
    setState(() {
      _activeAddress = address;
      // 编辑后输入框绑定的就是新地址；下次再改保存仍是编辑这条。
      if (editing != null) _editingSaved = address;
      _saving = false;
    });
  }

  /// 单模块整合弹窗顶部的「连接方式」选择。选手动代理只展开地址区（等保存地址），
  /// 选其余模式则即时保存并关闭弹窗（没有地址可填）。
  Future<void> _selectMode(String value) async {
    if (value == _mode) return;
    if (value == 'manual') {
      setState(() => _mode = value);
      return;
    }
    final onModeChanged = widget.onModeChanged;
    if (onModeChanged != null) await onModeChanged(value);
    if (!mounted) return;
    if (Navigator.canPop(context)) Navigator.pop(context);
  }

  Widget _modeSelector(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          tr('连接方式'),
          style: TextStyle(color: colors.onSurfaceVariant, fontSize: 13),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final entry in _sourceProxyModes.entries)
              ChoiceChip(
                label: Text(entry.value),
                selected: _mode == entry.key,
                showCheckmark: false,
                visualDensity: VisualDensity.compact,
                onSelected: (_) => unawaited(_selectMode(entry.key)),
              ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    // 单模块整合弹窗：顶部显示连接方式；只有「手动代理」才显示地址编辑区。
    // 全局代理弹窗未传 sourceProxyMode，_mode 固定 manual，地址区始终显示。
    final integrated = widget.sourceProxyMode != null;
    final showAddress = _mode == 'manual';
    return AlertDialog(
      title: Text(widget.title ?? tr('代理地址')),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (integrated) ...[
              _modeSelector(context),
              if (showAddress) const SizedBox(height: 16),
            ],
            if (showAddress) ...[
              FormTextField(
                controller: _address,
                autofocus: !integrated,
                url: true,
                onChanged: _onChanged,
                onSubmitted: (_) {
                  if (_isValidInput) unawaited(_submit());
                },
                decoration: InputDecoration(
                  hintText: 'http://127.0.0.1:7890',
                  helperText: tr('支持 HTTP、HTTPS、SOCKS5'),
                  errorText: _error,
                ),
              ),
              // 已存代理与「添加代理」统一收进本弹窗：+添加代理清空输入框准备新增，
              // 点选已存地址即填入并选用、检测；详情按钮进入删除确认。
              _savedProxiesSection(context),
              if (widget.store != null) ...[
                const SizedBox(height: 12),
                _pingStatus(context, widget.store!),
              ],
            ],
          ],
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(tr('取消')),
          ),
        ),
        if (showAddress)
          FocusRing(
            radius: 20,
            child: FilledButton(
              // 地址不合规或保存中时按钮置灰，无法保存。
              onPressed: (_isValidInput && !_saving)
                  ? () => unawaited(_submit())
                  : null,
              child: Text(_saving ? tr('检测中…') : tr('保存')),
            ),
          ),
      ],
    );
  }
}

class _PingTargetDialog extends StatefulWidget {
  const _PingTargetDialog({required this.initial});
  final String initial;

  @override
  State<_PingTargetDialog> createState() => _PingTargetDialogState();
}

class _PingTargetDialogState extends State<_PingTargetDialog> {
  late final _target = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _target.dispose();
    super.dispose();
  }

  void _submit() {
    final value = _target.text.trim();
    if (value.isNotEmpty) Navigator.pop(context, value);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('检测地址')),
    content: SizedBox(
      width: 420,
      child: FormTextField(
        controller: _target,
        autofocus: true,
        url: true,
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(
          hintText: 'https://www.google.com',
          helperText: tr('通过代理访问该地址以检测连通性与延迟'),
        ),
      ),
    ),
    actions: [
      FocusRing(
        radius: 20,
        child: TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('取消')),
        ),
      ),
      FocusRing(
        radius: 20,
        child: FilledButton(onPressed: _submit, child: Text(tr('保存'))),
      ),
    ],
  );
}

/// 离开应用后的播放方式：三选一互斥（离开即暂停 / 后台播放 / 自动画中画）。
/// 后台播放与自动画中画争用同一后台播放角色，故合并为一组单选，
/// 选中任一项即写死两个开关，杜绝同时开启。
enum _LeaveMode { pause, background, pip }

class _LeaveBehaviorCard extends StatelessWidget {
  const _LeaveBehaviorCard({
    required this.preferences,
    required this.television,
    required this.onChanged,
  });
  final PlaybackPreferences preferences;
  final bool television;
  final ValueChanged<PlaybackPreferences> onChanged;

  _LeaveMode get _mode {
    if (preferences.autoPictureInPicture) return _LeaveMode.pip;
    if (preferences.backgroundPlayback) return _LeaveMode.background;
    return _LeaveMode.pause;
  }

  void _select(_LeaveMode mode) {
    onChanged(
      preferences.copyWith(
        backgroundPlayback: mode == _LeaveMode.background,
        autoPictureInPicture: mode == _LeaveMode.pip,
      ),
    );
  }

  Widget _option(
    BuildContext context, {
    required _LeaveMode mode,
    required IconData icon,
    required String title,
    required String subtitle,
  }) {
    final colors = Theme.of(context).colorScheme;
    final selected = _mode == mode;
    return ListTile(
      contentPadding: const EdgeInsets.fromLTRB(16, 4, 12, 4),
      minTileHeight: 72,
      leading: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: selected ? colors.primaryContainer : colors.secondaryContainer,
          shape: BoxShape.circle,
        ),
        child: Icon(
          icon,
          size: 22,
          color: selected
              ? colors.onPrimaryContainer
              : colors.onSecondaryContainer,
        ),
      ),
      title: Text(title),
      subtitle: Text(subtitle),
      trailing: Radio<_LeaveMode>(
        value: mode,
        groupValue: _mode,
        onChanged: (value) {
          if (value != null) _select(value);
        },
      ),
      onTap: () => _select(mode),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final mobile = Platform.isAndroid || Platform.isIOS;
    final options = <Widget>[
      _option(
        context,
        mode: _LeaveMode.pause,
        icon: Icons.pause_circle_outlined,
        title: tr('离开即暂停'),
        subtitle: tr('离开应用或锁屏后停止播放'),
      ),
      if (MediaControls.supported)
        _option(
          context,
          mode: _LeaveMode.background,
          icon: Icons.headphones_rounded,
          title: tr('后台播放'),
          subtitle: mobile
              ? tr('离开应用或锁屏后继续播放，可在通知栏、锁屏和耳机上控制')
              : tr('最小化后继续播放，可用键盘媒体键和系统媒体控件控制'),
        ),
      if (mobile && !television)
        _option(
          context,
          mode: _LeaveMode.pip,
          icon: Icons.picture_in_picture_alt_rounded,
          title: tr('自动画中画'),
          subtitle: tr('播放中回到桌面时自动进入画中画（横竖屏均可）'),
        ),
    ];
    return SettingsCard(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 12,
            children: [
              Icon(Icons.exit_to_app_rounded, size: 20, color: colors.primary),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 2,
                  children: [
                    Text(
                      tr('离开应用后'),
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      tr('以下三种方式互斥，只能选择其中一项'),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        for (final option in options) option,
      ],
    );
  }
}
