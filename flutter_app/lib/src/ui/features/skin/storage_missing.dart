import 'package:flutter/widgets.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';

/// Android keeps the themes in shared files, which need a permission.
class StorageMissing extends StatelessWidget {
  const StorageMissing({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) => AppCard(
    children: [
      EmptyState(
        icon: AppIcons.lock,
        title: '需要文件访问权限',
        actions: [
          AppButton(
            AppStrings.grantStorage,
            rank: ButtonRank.primary,
            onPress: controller.openStoragePermissionSettings,
          ),
        ],
      ),
    ],
  );
}
