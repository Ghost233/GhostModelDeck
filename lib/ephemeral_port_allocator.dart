import 'dart:io';

/// Process-wide coordinator for loopback ephemeral port reservations.
///
/// Holding reserved ports in memory until each spawned engine process either
/// binds or exits prevents parallel launches (e.g. `RuntimeAutostart`) from
/// receiving and colliding on the same ephemeral port.
class EphemeralPortAllocator {
  EphemeralPortAllocator();

  static final EphemeralPortAllocator instance = EphemeralPortAllocator();

  final Set<int> _reserved = <int>{};
  Future<void> _queue = Future<void>.value();

  Future<T> _serial<T>(Future<T> Function() action) {
    final next = _queue.then((_) => action());
    _queue = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  /// Reserves an unused port on [address] (defaults to loopback IPv4).
  /// Callers must invoke [PortReservation.release] once the child process
  /// has either bound the port or failed/exited.
  Future<PortReservation> reserve({InternetAddress? address}) =>
      _serial(() async {
        final target = address ?? InternetAddress.loopbackIPv4;
        final collisions = <ServerSocket>[];
        try {
          for (var attempt = 0; attempt < 64; attempt++) {
            final socket = await ServerSocket.bind(target, 0);
            if (!_reserved.contains(socket.port)) {
              final port = socket.port;
              _reserved.add(port);
              await socket.close();
              return PortReservation._(port, () => _reserved.remove(port));
            }
            // Keep colliding sockets bound so the OS hands out a distinct port.
            collisions.add(socket);
          }
          throw const SocketException('无法分配空闲本地回环端口');
        } finally {
          for (final socket in collisions) {
            try {
              await socket.close();
            } catch (_) {
              // Best-effort cleanup of probe sockets.
            }
          }
        }
      });
}

class PortReservation {
  PortReservation._(this.port, this._onRelease);

  final int port;
  final void Function() _onRelease;
  bool _released = false;

  void release() {
    if (_released) return;
    _released = true;
    _onRelease();
  }
}
