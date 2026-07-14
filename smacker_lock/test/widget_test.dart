import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smacker_lock/main.dart';

void main() {
  testWidgets('first launch goes to setup when no PIN exists', (tester) async {
    await tester.pumpWidget(_testApp(pin: null));
    await tester.pump();

    expect(find.text('Create Your PIN'), findsOneWidget);
    expect(find.text('Door Control'), findsNothing);
  });

  testWidgets('saved PIN routes to main control', (tester) async {
    await tester.pumpWidget(_testApp(pin: '1234'));
    await tester.pump();

    expect(find.text('Door Control'), findsOneWidget);
    expect(find.text('Create Your PIN'), findsNothing);
  });

  testWidgets('wrong PIN blocks BLE writes', (tester) async {
    final lock = FakeLockController();
    await tester.pumpWidget(_testApp(pin: '1234', lock: lock));
    await tester.pump();

    await tester.enterText(find.byType(TextField), '0000');
    await tester.tap(find.widgetWithText(FilledButton, 'Unlock Door'));
    await tester.pumpAndSettle();

    expect(find.text('Wrong PIN'), findsOneWidget);
    expect(lock.commands, isEmpty);
  });

  testWidgets('correct PIN sends OPEN command with newline', (tester) async {
    final lock = FakeLockController();
    await tester.pumpWidget(_testApp(pin: '1234', lock: lock));
    await tester.pump();

    await tester.enterText(find.byType(TextField), '1234');
    await tester.tap(find.widgetWithText(FilledButton, 'Unlock Door'));
    await tester.pumpAndSettle();

    expect(lock.commands, [openCommand]);
    expect(find.text('Door Unlocked!'), findsOneWidget);
  });

  testWidgets('lock sends CLOSE command without PIN', (tester) async {
    final lock = FakeLockController();
    await tester.pumpWidget(_testApp(pin: '1234', lock: lock));
    await tester.pump();

    await tester.tap(find.widgetWithText(OutlinedButton, 'Lock Door'));
    await tester.pumpAndSettle();

    expect(lock.commands, [closeCommand]);
    expect(find.text('Door Locked!'), findsOneWidget);
  });

  testWidgets('reset PIN clears storage and returns to setup', (tester) async {
    final store = InMemoryPinStore('1234');
    await tester.pumpWidget(_testApp(store: store));
    await tester.pump();

    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Reset PIN'));
    await tester.pumpAndSettle();

    expect(await store.readPin(), isNull);
    expect(find.text('Create Your PIN'), findsOneWidget);
  });
}

Widget _testApp({
  String? pin,
  InMemoryPinStore? store,
  FakeLockController? lock,
}) {
  return SmackerLockApp(
    pinStore: store ?? InMemoryPinStore(pin),
    lockController: lock ?? FakeLockController(),
  );
}

class InMemoryPinStore implements PinStore {
  InMemoryPinStore(this._pin);

  String? _pin;

  @override
  Future<String?> readPin() async => _pin;

  @override
  Future<void> savePin(String pin) async {
    _pin = pin;
  }

  @override
  Future<void> clearPin() async {
    _pin = null;
  }
}

class FakeLockController extends LockController {
  final List<String> commands = [];
  bool _busy = false;
  bool _connected = true;

  @override
  String get adapterStatus => 'Bluetooth On';

  @override
  String get connectionStatus =>
      _connected ? 'Connected to micro:bit' : 'Disconnected';

  @override
  bool get isBusy => _busy;

  @override
  bool get isConnected => _connected;

  @override
  Future<void> connect() async {
    _busy = true;
    notifyListeners();
    _connected = true;
    _busy = false;
    notifyListeners();
  }

  @override
  Future<void> disconnect() async {
    _connected = false;
    notifyListeners();
  }

  @override
  Future<void> sendCommand(String command) async {
    commands.add(command);
  }
}
