import 'package:flutter/widgets.dart';

import '../../app/options.dart';

/// The logo of KeyTao, a picture without a background.
class AppLogo extends StatelessWidget {
  const AppLogo({super.key, required this.size});
  final double size;

  @override
  Widget build(BuildContext context) => Image.asset(
    logoAsset,
    width: size,
    height: size,
    filterQuality: FilterQuality.medium,
    excludeFromSemantics: true,
  );
}
