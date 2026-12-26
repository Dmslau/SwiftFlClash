import 'dart:async';

import 'package:fl_clash/common/ios_localizations.dart';
import 'package:fl_clash/providers/ios_tunnel.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class IosReflectItem extends ConsumerWidget {
  const IosReflectItem({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ConfigToggleItem(
      title: (l) => iosReflect(l).title,
      selector: iosReflectProvider.select((state) => state.value ?? true),
      onChanged: (ref, value) => unawaited(
        globalState.safeRun(
          () => ref.read(iosReflectProvider.notifier).set(value),
        ),
      ),
    );
  }
}
