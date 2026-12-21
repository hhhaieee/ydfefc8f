import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../core_bridge.dart';
import '../webdav_sync.dart';

enum FormFactor { phone, pad, window, television }

const televisionInset = 58.0;

/// 手机 / 平板竖屏底部悬浮停靠栏（胶囊栏 + 搜索圆钮）在页面之上占用的高度：
/// 停靠栏上内边距 4 + 本体高 62 + 下内边距 4，不含系统底部安全区。
/// 停靠栏浮在页面内容之上，列表底部要预留出这个高度，最后一条才能滚到栏上方。
const shellDockHeight = 70.0;

/// 当前页面被底部停靠栏盖住的高度（含系统底部安全区）；没有停靠栏时返回 0。
double shellDockInset(BuildContext context) {
  final form = AppScope.formFactorOf(context);
  final docked =
      form == FormFactor.phone ||
      (form == FormFactor.pad &&
          MediaQuery.orientationOf(context) == Orientation.portrait);
  if (!docked) return 0;
  return MediaQuery.paddingOf(context).bottom + shellDockHeight;
}

/// 推荐刷剧流是否进入了标准全屏播放器。
/// 为 true 时隐藏 AppShell 底部 dock 与推荐页顶栏，让全屏播放器独占屏幕。
final ValueNotifier<bool> recommendFullscreen = ValueNotifier<bool>(false);

/// 请求切换推荐刷剧模块源：播放设置面板里的「推荐换源」按钮触发（值 +1 表示一次请求），
/// RecommendPage 监听后退出全屏并弹出选源面板。放在这里避免与播放页互相导入。
final ValueNotifier<int> recommendSwitchSource = ValueNotifier<int>(0);

/// 推荐刷剧播放器让位信号：从推荐流进入详情页、再换源播放新片时触发（值 +1 表示一次让位）。
/// 进详情本身故意不停推荐播放器（为返回续播），但一旦在详情里换源播了新片，
/// 必须让推荐流当前播放器停播，否则新片与推荐原片会同时出声（双播放）。
/// 由换源页发信号、推荐流 cell 监听并停播。放这里避免与详情页互相导入。
/// 全局信号，与设备/iPad 无关，iPhone/iPad 一致生效。
final ValueNotifier<int> recommendYield = ValueNotifier<int>(0);

/// 推荐刷剧「本剧只有一集、播完换下一部剧」请求信号（值 +1 表示一次请求）。
/// 只作用于推荐沉浸刷剧：单集剧进度条走完时不进全屏，由播放页发此信号，
/// RecommendPage 监听后上滑换下一部剧。多集剧的播完进全屏/切集仍走原链路。
/// 放这里避免播放页与推荐页互相导入；全局信号，与设备/iPad 无关。
final ValueNotifier<int> recommendAdvanceDrama = ValueNotifier<int>(0);

/// 详情页标签点击：请求「在当前站源内按该类别找剧」。
/// 值 +1 表示一次请求，payload 由 [dramaTagPayload] 承载（source + 标签文本），
/// 由 AppShell 监听后切首页 → 切源 → 优先选同名分类频道，选不到再站内搜索。
/// 用两个顶层对象而非自定义类，避免 app_scope 依赖 models.dart 造成循环导入。
final ValueNotifier<int> dramaTagJump = ValueNotifier<int>(0);

final class DramaTagPayload {
  String source = '';
  String tag = '';
}

final DramaTagPayload dramaTagPayload = DramaTagPayload();

/// 详情页发"按标签找剧"信号。AppShell 监听 [dramaTagJump] 后读取 payload。
void requestDramaTag(String source, String tag) {
  dramaTagPayload
    ..source = source
    ..tag = tag;
  dramaTagJump.value++;
}

bool get desktopPlatform => switch (defaultTargetPlatform) {
  TargetPlatform.windows ||
  TargetPlatform.macOS ||
  TargetPlatform.linux => true,
  _ => false,
};

class AppScope extends InheritedWidget {
  const AppScope({
    super.key,
    required this.repository,
    this.webDavSync,
    this.formFactor,
    this.systemColorAvailable = false,
    this.version = '',
    required super.child,
  });
  final AppRepository repository;
  final WebDavSyncController? webDavSync;
  final FormFactor? formFactor;
  final bool systemColorAvailable;
  final String version;

  bool get television => formFactor == FormFactor.television;

  static AppScope of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppScope>()!;

  static FormFactor formFactorOf(BuildContext context) {
    if (of(context).formFactor case final form?) return form;
    final size = MediaQuery.sizeOf(context);
    if (desktopPlatform) {
      return size.width >= 600 ? FormFactor.window : FormFactor.phone;
    }
    return size.shortestSide >= 600 ? FormFactor.pad : FormFactor.phone;
  }

  @override
  bool updateShouldNotify(AppScope oldWidget) =>
      repository != oldWidget.repository ||
      webDavSync != oldWidget.webDavSync ||
      formFactor != oldWidget.formFactor ||
      systemColorAvailable != oldWidget.systemColorAvailable ||
      version != oldWidget.version;
}
