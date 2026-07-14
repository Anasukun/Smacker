import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

const pinKey = 'lock_pin';
const openCommand = 'OPEN\n';
const closeCommand = 'CLOSE\n';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    SmackerLockApp(
      pinStore: SharedPreferencesPinStore(),
      lockController: MicrobitLockController(),
    ),
  );
}

abstract class PinStore {
  Future<String?> readPin();
  Future<void> savePin(String pin);
  Future<void> clearPin();
}

class SharedPreferencesPinStore implements PinStore {
  SharedPreferencesPinStore({SharedPreferencesAsync? preferences})
    : _preferences = preferences ?? SharedPreferencesAsync();

  final SharedPreferencesAsync _preferences;

  @override
  Future<String?> readPin() => _preferences.getString(pinKey);

  @override
  Future<void> savePin(String pin) => _preferences.setString(pinKey, pin);

  @override
  Future<void> clearPin() => _preferences.remove(pinKey);
}

abstract class LockController extends ChangeNotifier {
  String get adapterStatus;
  String get connectionStatus;
  bool get isBusy;
  bool get isConnected;

  Future<void> connect();
  Future<void> disconnect();
  Future<void> sendCommand(String command);
}

class MicrobitLockController extends LockController {
  static final Guid _uartServiceUuid = Guid(
    '6E400001-B5A3-F393-E0A9-E50E24DCCA9E',
  );
  static final Guid _uartRxUuid = Guid('6E400003-B5A3-F393-E0A9-E50E24DCCA9E');

  BluetoothAdapterState _adapterState = BluetoothAdapterState.unknown;
  BluetoothConnectionState _connectionState =
      BluetoothConnectionState.disconnected;
  BluetoothDevice? _device;
  BluetoothCharacteristic? _rxCharacteristic;
  StreamSubscription<BluetoothAdapterState>? _adapterSubscription;
  StreamSubscription<BluetoothConnectionState>? _connectionSubscription;
  bool _busy = false;
  String _message = 'Not connected';

  MicrobitLockController() {
    _adapterSubscription = FlutterBluePlus.adapterState.listen((state) {
      _adapterState = state;
      notifyListeners();
    });
  }

  @override
  String get adapterStatus => switch (_adapterState) {
    BluetoothAdapterState.on => 'Bluetooth On',
    BluetoothAdapterState.off => 'Bluetooth Off',
    BluetoothAdapterState.unauthorized => 'Bluetooth Permission Needed',
    BluetoothAdapterState.unavailable => 'Bluetooth Unavailable',
    BluetoothAdapterState.turningOn => 'Bluetooth Turning On',
    BluetoothAdapterState.turningOff => 'Bluetooth Turning Off',
    BluetoothAdapterState.unknown => 'Bluetooth Checking...',
  };

  @override
  String get connectionStatus => _message;

  @override
  bool get isBusy => _busy;

  @override
  bool get isConnected =>
      _connectionState == BluetoothConnectionState.connected &&
      _rxCharacteristic != null;

  @override
  Future<void> connect() async {
    if (_busy) return;
    _setBusy(true, 'Preparing Bluetooth...');
    try {
      final permitted = await _requestBluetoothPermissions();
      if (!permitted) {
        throw Exception('Bluetooth permission was not granted.');
      }
      if (!await FlutterBluePlus.isSupported) {
        throw Exception('Bluetooth is not supported on this device.');
      }
      if (Platform.isAndroid) {
        await FlutterBluePlus.turnOn().catchError((_) {});
      }
      await FlutterBluePlus.adapterState
          .where((state) => state == BluetoothAdapterState.on)
          .first
          .timeout(const Duration(seconds: 10));

      final device = await _findMicrobit();
      if (device == null) {
        throw Exception('No micro:bit found. Make sure it is powered on.');
      }
      await _connectToDevice(device);
    } finally {
      _setBusy(false);
    }
  }

  Future<bool> _requestBluetoothPermissions() async {
    if (!Platform.isAndroid) return true;

    final bluetoothResults = await [
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
    ].request();
    final hasModernBluetooth =
        bluetoothResults[Permission.bluetoothScan]?.isGranted == true &&
        bluetoothResults[Permission.bluetoothConnect]?.isGranted == true;
    if (hasModernBluetooth) return true;

    final location = await Permission.locationWhenInUse.request();
    return location.isGranted;
  }

  Future<BluetoothDevice?> _findMicrobit() async {
    for (final device in FlutterBluePlus.connectedDevices) {
      final name = device.platformName.toLowerCase();
      if (name.contains('micro:bit') || name.contains('microbit')) {
        return device;
      }
    }

    await FlutterBluePlus.stopScan().catchError((_) {});
    _setMessage('Scanning for micro:bit...');

    BluetoothDevice? found;
    final completer = Completer<BluetoothDevice?>();
    final subscription = FlutterBluePlus.onScanResults.listen((results) {
      final match = results.where(_isMicrobitResult).firstOrNull;
      if (match != null && !completer.isCompleted) {
        found = match.device;
        completer.complete(found);
      }
    });

    FlutterBluePlus.startScan(timeout: const Duration(seconds: 15)).catchError((_) {});
    found = await completer.future.timeout(
      const Duration(seconds: 15),
      onTimeout: () => null,
    );
    if (FlutterBluePlus.isScanningNow) {
      await FlutterBluePlus.stopScan();
    }
    await FlutterBluePlus.isScanning
        .where((scanning) => !scanning)
        .first
        .timeout(const Duration(seconds: 2), onTimeout: () => false);
    await subscription.cancel();

    return found ??
        FlutterBluePlus.lastScanResults.where(_isMicrobitResult).firstOrNull
            ?.device;
  }

  bool _isMicrobitResult(ScanResult result) {
    final name =
        '${result.advertisementData.advName} ${result.device.platformName}'
            .toLowerCase();
    if (name.contains('micro:bit') || name.contains('microbit')) {
      return true;
    }
    return result.advertisementData.serviceUuids.contains(_uartServiceUuid);
  }

  Future<void> _connectToDevice(BluetoothDevice device) async {
    const maxAttempts = 3;

    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      await _clearDevice();
      _device = device;
      _setMessage('Connecting (attempt $attempt/$maxAttempts)...');

      _connectionSubscription = device.connectionState.listen((state) {
        _connectionState = state;
        if (state == BluetoothConnectionState.disconnected) {
          _rxCharacteristic = null;
          _message = 'Disconnected';
        }
        notifyListeners();
      });

      try {
        if (!device.isConnected) {
          await device.connect(
            license: License.nonprofit,
            timeout: const Duration(seconds: 15),
            mtu: null,
            autoConnect: false,
          );
        }

        // Wait until the stream confirms we are connected.
        await device.connectionState
            .where((state) => state == BluetoothConnectionState.connected)
            .first
            .timeout(const Duration(seconds: 15));

        // Critical: give the micro:bit time to finish its own BLE setup.
        _setMessage('Waiting for micro:bit to be ready...');
        await Future.delayed(const Duration(seconds: 2));

        // Verify the connection survived the delay.
        if (device.isDisconnected) {
          throw Exception('micro:bit disconnected during setup.');
        }

        if (Platform.isAndroid) {
          await device.clearGattCache().catchError((_) {});
          await Future.delayed(const Duration(milliseconds: 500));
        }

        _setMessage('Finding UART service...');
        final services = await device.discoverServices();
        final uartService = services
            .where((service) => service.uuid == _uartServiceUuid)
            .firstOrNull;
        if (uartService == null) {
          throw Exception(
            'UART service was not found. Found services: ${_serviceList(services)}',
          );
        }

        final rxCharacteristic = uartService.characteristics
            .where((characteristic) => characteristic.uuid == _uartRxUuid)
            .firstOrNull;
        if (rxCharacteristic == null) {
          throw Exception('UART RX characteristic was not found.');
        }
        if (!rxCharacteristic.properties.write &&
            !rxCharacteristic.properties.writeWithoutResponse) {
          throw Exception('UART RX characteristic does not accept writes.');
        }

        _rxCharacteristic = rxCharacteristic;
        _connectionState = BluetoothConnectionState.connected;
        _setMessage('Connected to micro:bit');
        return; // Success — exit the retry loop.
      } catch (e) {
        // Disconnect cleanly before retrying.
        try {
          if (device.isConnected) await device.disconnect();
        } catch (_) {}

        if (attempt == maxAttempts) {
          rethrow; // All attempts failed — bubble up.
        }

        _setMessage('Connection failed, retrying in 2s...');
        await Future.delayed(const Duration(seconds: 2));
      }
    }
  }

  String _serviceList(List<BluetoothService> services) {
    if (services.isEmpty) return 'none';
    return services.map((service) => service.uuid.str).join(', ');
  }

  @override
  Future<void> sendCommand(String command) async {
    final characteristic = _rxCharacteristic;
    if (characteristic == null || !isConnected) {
      throw Exception('Connect to the micro:bit first.');
    }

    final canWrite = characteristic.properties.write;
    final canWriteWithoutResponse =
        characteristic.properties.writeWithoutResponse;
    if (!canWrite && !canWriteWithoutResponse) {
      throw Exception('UART RX characteristic does not accept writes.');
    }

    await characteristic.write(
      utf8.encode(command),
      withoutResponse: !canWrite && canWriteWithoutResponse,
    );
  }

  @override
  Future<void> disconnect() async {
    await FlutterBluePlus.stopScan().catchError((_) {});
    await _clearDevice();
    _setMessage('Disconnected');
  }

  Future<void> _clearDevice() async {
    await _connectionSubscription?.cancel();
    _connectionSubscription = null;
    _rxCharacteristic = null;
    _connectionState = BluetoothConnectionState.disconnected;
    final device = _device;
    _device = null;
    if (device != null && device.isConnected) {
      await device.disconnect().catchError((_) {});
    }
  }

  void _setBusy(bool value, [String? message]) {
    _busy = value;
    if (message != null) _message = message;
    notifyListeners();
  }

  void _setMessage(String message) {
    _message = message;
    notifyListeners();
  }

  @override
  void dispose() {
    _adapterSubscription?.cancel();
    _connectionSubscription?.cancel();
    super.dispose();
  }
}

class SmackerLockApp extends StatefulWidget {
  const SmackerLockApp({
    required this.pinStore,
    required this.lockController,
    super.key,
  });

  final PinStore pinStore;
  final LockController lockController;

  @override
  State<SmackerLockApp> createState() => _SmackerLockAppState();
}

class _SmackerLockAppState extends State<SmackerLockApp> {
  bool? _hasPin;

  @override
  void initState() {
    super.initState();
    _loadPin();
  }

  Future<void> _loadPin() async {
    final pin = await widget.pinStore.readPin();
    if (!mounted) return;
    setState(() => _hasPin = pin != null);
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Smacker Lock',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF0F766E)),
        inputDecorationTheme: const InputDecorationTheme(
          border: OutlineInputBorder(),
        ),
      ),
      home: switch (_hasPin) {
        null => const LoadingScreen(),
        false => SetupScreen(
          pinStore: widget.pinStore,
          onPinSaved: () => setState(() => _hasPin = true),
        ),
        true => MainControlScreen(
          pinStore: widget.pinStore,
          lockController: widget.lockController,
          onPinReset: () => setState(() => _hasPin = false),
        ),
      },
    );
  }
}

class LoadingScreen extends StatelessWidget {
  const LoadingScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return const Scaffold(body: Center(child: CircularProgressIndicator()));
  }
}

class SetupScreen extends StatefulWidget {
  const SetupScreen({
    required this.pinStore,
    required this.onPinSaved,
    super.key,
  });

  final PinStore pinStore;
  final VoidCallback onPinSaved;

  @override
  State<SetupScreen> createState() => _SetupScreenState();
}

class _SetupScreenState extends State<SetupScreen> {
  final _pinController = TextEditingController();
  bool _saving = false;

  @override
  void dispose() {
    _pinController.dispose();
    super.dispose();
  }

  Future<void> _savePin() async {
    final pin = _pinController.text;
    if (pin.length < 4 || pin.length > 8) {
      _showSnack('Choose a 4 to 8 digit PIN.');
      return;
    }

    setState(() => _saving = true);
    await widget.pinStore.savePin(pin);
    if (!mounted) return;
    setState(() => _saving = false);
    widget.onPinSaved();
  }

  void _showSnack(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Icon(
                    Icons.lock_outline,
                    size: 72,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  const SizedBox(height: 24),
                  Text(
                    'Create Your PIN',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.headlineMedium,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'This PIN protects the lock controls on this phone.',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 28),
                  PinTextField(
                    controller: _pinController,
                    labelText: 'New PIN',
                    onSubmitted: (_) => _savePin(),
                  ),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: _saving ? null : _savePin,
                    icon: _saving
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.check),
                    label: const Text('Save PIN'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class MainControlScreen extends StatefulWidget {
  const MainControlScreen({
    required this.pinStore,
    required this.lockController,
    required this.onPinReset,
    super.key,
  });

  final PinStore pinStore;
  final LockController lockController;
  final VoidCallback onPinReset;

  @override
  State<MainControlScreen> createState() => _MainControlScreenState();
}

class _MainControlScreenState extends State<MainControlScreen> {
  final _pinController = TextEditingController();
  bool _sending = false;

  @override
  void dispose() {
    _pinController.dispose();
    super.dispose();
  }

  Future<void> _sendLockCommand(
    String command,
    String successMessage, {
    bool requiresPin = true,
  }) async {
    if (_sending) return;
    setState(() => _sending = true);

    if (requiresPin) {
      final savedPin = await widget.pinStore.readPin();
      final enteredPin = _pinController.text;
      if (!mounted) return;

      if (savedPin == null || enteredPin != savedPin) {
        setState(() => _sending = false);
        _pinController.clear();
        await _showMessage('Wrong PIN');
        return;
      }
    }

    try {
      await widget.lockController.sendCommand(command);
      if (!mounted) return;
      _pinController.clear();
      await _showMessage(successMessage);
    } catch (error) {
      if (!mounted) return;
      await _showMessage('Bluetooth Error', error.toString());
    } finally {
      if (mounted) {
        setState(() => _sending = false);
      }
    }
  }

  Future<void> _showMessage(String title, [String? detail]) {
    return showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: detail == null ? null : Text(detail),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Smacker Lock'),
        actions: [
          IconButton(
            tooltip: 'Settings',
            icon: const Icon(Icons.settings),
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => SettingsScreen(
                    lockController: widget.lockController,
                    pinStore: widget.pinStore,
                    onPinReset: widget.onPinReset,
                  ),
                ),
              );
            },
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Icon(
                    Icons.lock_open_outlined,
                    size: 76,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  const SizedBox(height: 18),
                  Text(
                    'Door Control',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.headlineMedium,
                  ),
                  const SizedBox(height: 8),
                  AnimatedBuilder(
                    animation: widget.lockController,
                    builder: (context, _) => Text(
                      widget.lockController.connectionStatus,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: widget.lockController.isConnected
                            ? Theme.of(context).colorScheme.primary
                            : Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(height: 28),
                  PinTextField(
                    controller: _pinController,
                    labelText: 'Enter PIN',
                    onSubmitted: (_) =>
                        _sendLockCommand(openCommand, 'Door Unlocked!'),
                  ),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: _sending
                        ? null
                        : () => _sendLockCommand(
                            openCommand,
                            'Door Unlocked!',
                          ),
                    icon: const Icon(Icons.lock_open),
                    label: const Text('Unlock Door'),
                  ),
                  const SizedBox(height: 10),
                  OutlinedButton.icon(
                    onPressed: _sending
                        ? null
                        : () => _sendLockCommand(
                            closeCommand,
                            'Door Locked!',
                            requiresPin: false,
                          ),
                    icon: const Icon(Icons.lock),
                    label: const Text('Lock Door'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    required this.lockController,
    required this.pinStore,
    required this.onPinReset,
    super.key,
  });

  final LockController lockController;
  final PinStore pinStore;
  final VoidCallback onPinReset;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  Future<void> _connect() async {
    try {
      await widget.lockController.connect();
      if (!mounted) return;
      _showSnack('Connected to micro:bit.');
    } catch (error) {
      if (!mounted) return;
      _showError('Connection Failed', error.toString());
    }
  }

  Future<void> _disconnect() async {
    await widget.lockController.disconnect();
    if (!mounted) return;
    _showSnack('micro:bit disconnected.');
  }

  Future<void> _resetPin() async {
    await widget.pinStore.clearPin();
    await widget.lockController.disconnect();
    if (!mounted) return;
    Navigator.of(context).popUntil((route) => route.isFirst);
    widget.onPinReset();
  }

  void _showSnack(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _showError(String title, String message) {
    return showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(child: Text(message)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            Text(
              'Connectivity',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            AnimatedBuilder(
              animation: widget.lockController,
              builder: (context, _) => Column(
                children: [
                  StatusTile(
                    icon: Icons.bluetooth,
                    label: 'Bluetooth',
                    value: widget.lockController.adapterStatus,
                  ),
                  StatusTile(
                    icon: Icons.memory,
                    label: 'micro:bit',
                    value: widget.lockController.connectionStatus,
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: widget.lockController.isBusy
                              ? null
                              : _connect,
                          icon: widget.lockController.isBusy
                              ? const SizedBox.square(
                                  dimension: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.bluetooth_searching),
                          label: const Text('Connect'),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: widget.lockController.isBusy
                              ? null
                              : _disconnect,
                          icon: const Icon(Icons.link_off),
                          label: const Text('Unpair'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 32),
            Text('Security', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 8),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.restart_alt),
              title: const Text('Reset PIN'),
              subtitle: const Text('Delete the saved PIN and set up a new one.'),
              trailing: FilledButton.tonal(
                onPressed: _resetPin,
                child: const Text('Reset PIN'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class StatusTile extends StatelessWidget {
  const StatusTile({
    required this.icon,
    required this.label,
    required this.value,
    super.key,
  });

  final IconData icon;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(icon),
      title: Text(label),
      subtitle: Text(value),
    );
  }
}

class PinTextField extends StatelessWidget {
  const PinTextField({
    required this.controller,
    required this.labelText,
    this.onSubmitted,
    super.key,
  });

  final TextEditingController controller;
  final String labelText;
  final ValueChanged<String>? onSubmitted;

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      obscureText: true,
      keyboardType: TextInputType.number,
      textInputAction: TextInputAction.done,
      maxLength: 8,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      decoration: InputDecoration(
        labelText: labelText,
        counterText: '',
        prefixIcon: const Icon(Icons.pin),
      ),
      onSubmitted: onSubmitted,
    );
  }
}
