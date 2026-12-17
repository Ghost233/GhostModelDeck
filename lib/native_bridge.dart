import 'package:flutter/services.dart';

/// Shared host-platform bridge wrapping `com.ghost233.ghostmodeldeck/native`.
class NativeBridge {
  const NativeBridge({
    this.channel = const MethodChannel('com.ghost233.ghostmodeldeck/native'),
  });

  final MethodChannel channel;

  Future<void> revealInFinder(String path) =>
      channel.invokeMethod<void>('revealInFinder', {'path': path});

  Future<String?> pickLibraryDirectory() =>
      channel.invokeMethod<String>('pickLibraryDirectory');

  Future<String?> pickEngineDirectory() =>
      channel.invokeMethod<String>('pickEngineDirectory');

  Future<String?> pickParameterPath({
    required bool isFile,
    List<String>? extensions,
  }) => channel.invokeMethod<String>(
    isFile ? 'pickParameterFile' : 'pickLibraryDirectory',
    extensions == null ? null : {'extensions': extensions},
  );

  Future<void> activateMainWindow() =>
      channel.invokeMethod<void>('activateMainWindow');

  Future<bool> setEntryManaged(bool managed) async =>
      await channel.invokeMethod<bool>('setEntryManaged', managed) ?? false;

  void setPrepareToQuitHandler(
    Future<List<String>> Function() onPrepareToQuit,
  ) {
    channel.setMethodCallHandler((call) async {
      if (call.method != 'prepareToQuit') {
        throw MissingPluginException();
      }
      final failures = await onPrepareToQuit();
      if (failures.isNotEmpty) {
        throw PlatformException(
          code: 'shutdown_failed',
          message: failures.join('; '),
        );
      }
      return true;
    });
  }

  void clearHandler() {
    channel.setMethodCallHandler(null);
  }
}
