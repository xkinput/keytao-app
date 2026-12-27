import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/ui/app_icons.dart';

import '../component_gallery.dart';
import 'shots.dart';

/// The gallery beside the demo page of the prototype.
void main() => shots((s) async {
  Future<ComponentGalleryState> open({
    bool signedIn = false,
    double? height,
  }) async {
    final c = ShotController(s.platform);
    if (signedIn) c.signIn();
    await s.open(
      c,
      height: height,
      home: ComponentGallery(controller: c, signedIn: signedIn),
    );
    return s.tester.state(find.byType(ComponentGallery));
  }

  await open();
  await s.shoot('demo-window');
  await s.shootFull('demo');
  await open(signedIn: true);
  await s.shootFull('demo-signed-in');
  (await open()).reload();
  await s.shoot('demo-loading');

  await open();
  s.scroll.jumpTo(900);
  await s.settle();
  s.scroll.jumpTo(760);
  await s.shoot('demo-scrolled');

  await open();
  await s.tap(find.byIcon(AppIcons.dots).first);
  await s.shoot('demo-menu');
  start((await open()).dialog());
  await s.shoot('demo-dialog');
  start((await open()).ask());
  await s.shoot('demo-confirm');
  (await open()).toast();
  await s.shoot('demo-toast');
  await open();
  s.scroll.jumpTo(s.phone ? 1700 : 700);
  await s.settle();
  await s.tap(find.text('6 个'));
  await s.shoot('demo-select');
  (await open()).changes();
  await s.shootFull('demo-sub');
});
