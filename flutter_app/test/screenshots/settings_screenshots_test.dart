import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';

import 'shots.dart';

void main() => shots((s) async {
  await s.open(ShotController(s.platform), page: AppPage.settings);
  await s.shoot('settings');
  await s.shootFull('settings-full');
  for (final platform in [
    if (s.phone)
      BridgePlatform.android
    else ...[
      BridgePlatform.windows,
      BridgePlatform.linux,
    ],
  ]) {
    await s.open(ShotController(platform), page: AppPage.settings);
    await s.shootFull('settings-${platform.name}');
  }
});
