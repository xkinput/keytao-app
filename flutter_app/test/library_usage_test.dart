import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';

import 'controller_parity_test.dart'
    show FakeCore, addonUpdate, deployedLocal, missingAddon, settle;

class _OfflineCatalogue extends FakeCore {
  @override
  Future<List<SchemeUpdateDto>> crateApiCoreCheckSchemeUpdates({
    String? schemeKey,
  }) async {
    throw StateError('offline catalogue');
  }
}

class _RefreshProbe extends AppController {
  _RefreshProbe({required super.info});
  int localChecks = 0;

  @override
  Future<bool> refreshState() async {
    localChecks++;
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory data;
  late BridgeInfo info;
  late _OfflineCatalogue api;

  setUp(() async {
    data = await Directory.systemTemp.createTemp('keytao-library-test-');
    info = BridgeInfo(
      platform: BridgePlatform.macOs,
      appVersion: 'test',
      userRoot: data.path,
    );
    api = _OfflineCatalogue();
    RustLib.initMock(api: api);
  });
  tearDown(() async {
    await api.events.close();
    RustLib.dispose();
    await data.delete(recursive: true);
  });

  test(
    'usage survives controller restarts without counting a refresh',
    () async {
      final file = File('${data.path}/.keytao-library-usage.json');
      await file.writeAsString(
        '{"schemes":{"keytao":8,"txjx":0},"models":{"metasequoia-4m":3,"other":0}}',
      );
      api.local = deployedLocal;
      for (var restart = 0; restart < 2; restart++) {
        final controller = AppController(info: info);
        final loaded = Completer<void>();
        controller.addListener(() {
          if (!loaded.isCompleted && controller.schemeUsageCount('keytao') > 0) {
            loaded.complete();
          }
        });
        await controller.refreshSchemas();
        await loaded.future.timeout(const Duration(seconds: 5));
        expect(controller.schemeUsageCount('keytao'), 8);
        expect(controller.hasSchemeUsage('keytao'), isTrue);
        expect(controller.schemeUsageCount('txjx'), 0);
        expect(controller.hasSchemeUsage('txjx'), isTrue);
        expect(controller.hasSchemeUsage('keydo'), isFalse);
        expect(controller.modelUsageCount(AppController.rerankerModelId), 3);
        expect(controller.modelUsageCount('other'), 0);
        controller.dispose();
      }
    },
  );

  test(
    'remote failures and delayed add-ons finish before one local refresh',
    () async {
      final controller = _RefreshProbe(info: info)..addon = missingAddon;
      addTearDown(controller.dispose);
      api.delayAddonUpdates = true;
      final first = controller.refreshSchemeLibrary();
      await settle();
      expect(controller.schemeUpdatesLoading, isTrue);
      expect(controller.localChecks, 0);
      expect(await controller.refreshSchemeLibrary(), isFalse);
      api.addonUpdateRequests['easy_en']!.complete(addonUpdate);
      expect(await first, isTrue);
      expect(controller.localChecks, 1);

      api.delayAddonUpdates = false;
      expect(await controller.refreshSchemeLibrary(), isTrue);
      expect(
        api.calls.where((call) => call == 'addonUpdate:easy_en'),
        hasLength(2),
      );
      expect(controller.localChecks, 2);
    },
  );
}
