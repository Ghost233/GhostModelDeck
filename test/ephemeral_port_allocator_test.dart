import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/platform/ephemeral_port_allocator.dart';

void main() {
  test(
    'parallel reservations return distinct ports and release cleanly',
    () async {
      final allocator = EphemeralPortAllocator();
      final reservations = await Future.wait(
        List.generate(12, (_) => allocator.reserve()),
      );
      addTearDown(() {
        for (final reservation in reservations) {
          reservation.release();
        }
      });

      final ports = reservations.map((r) => r.port).toList();
      expect(ports.toSet().length, ports.length);
      for (final port in ports) {
        expect(port, greaterThan(0));
      }

      // Releasing is idempotent and frees the port for future reservations.
      for (final reservation in reservations) {
        reservation.release();
        reservation.release();
      }
      final next = await allocator.reserve();
      next.release();
      expect(next.port, greaterThan(0));
    },
  );
}
