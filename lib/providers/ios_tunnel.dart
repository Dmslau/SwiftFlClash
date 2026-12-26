import 'dart:isolate';

import 'package:fl_clash/core/ios/tunnel.dart';
import 'package:fl_clash/core/ios/tunnel_options.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core.dart';
import 'state.dart';

final iosTunnelOptionsProvider = FutureProvider<String>((ref) async {
  final options = await ref.watch(vpnOptionsProvider.future);
  final reflect = await ref.watch(iosReflectProvider.future);
  final (:mtu, :congestionController, :routeAddress) = (
    mtu: options.mtu,
    congestionController: options.congestionController,
    routeAddress: options.routeAddress,
  );
  return Isolate.run(
    () => encodeTunnelOptions(
      mtu: mtu,
      congestionController: congestionController,
      routeAddress: routeAddress,
      reflect: reflect,
    ),
  );
});

final iosTunnelProvider = Provider<IosTunnel?>((_) => iosTunnel);

/// Loon's `[IP Rewrite] 10.7.0.1 = reflect`: apps reach services listening on the phone itself.
final iosReflectProvider = AsyncNotifierProvider<IosReflect, bool>(
  IosReflect.new,
);

class IosReflect extends AsyncNotifier<bool> {
  @override
  Future<bool> build() async =>
      await ref.watch(iosTunnelProvider)?.reflect() ?? true;

  Future<void> set(bool value) async {
    await ref.read(iosTunnelProvider)?.setReflect(value);
    state = AsyncData(value);
  }
}

final iosAlwaysOnProvider = AsyncNotifierProvider<IosAlwaysOn, bool>(
  IosAlwaysOn.new,
);

class IosAlwaysOn extends AsyncNotifier<bool> {
  @override
  Future<bool> build() async =>
      await ref.watch(iosTunnelProvider)?.alwaysOn() ?? false;

  Future<void> set(bool value) async {
    await ref.read(iosTunnelProvider)?.setAlwaysOn(value);
    state = AsyncData(value);
  }
}

/// What the running packet tunnel started with, null while none runs.
final iosTunnelRunningOptionsProvider = Provider<String?>((ref) {
  final running = ref.watch(coreHandlerProvider).iosCore?.tunnelOptions;
  if (running == null) return null;
  running.addListener(ref.invalidateSelf);
  ref.onDispose(() => running.removeListener(ref.invalidateSelf));
  return running.value;
});
