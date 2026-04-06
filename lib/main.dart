import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:modbus_client/modbus_client.dart';
import 'package:modbus_client_tcp/modbus_client_tcp.dart';

void main() => runApp(const MyApp());

class MyApp extends StatelessWidget {
  const MyApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'S7-1200 Modbus',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.blueGrey),
        useMaterial3: true,
      ),
      home: const PlcPage(),
    );
  }
}

// ─── Config ───────────────────────────────────────────────────────────────────
const _defaultIp = '192.168.1.7';
const _defaultPort = '502';
const _defaultUnitId = '1';

const _inputCount = 8;
const _outputCount = 8;
const _pollInterval = Duration(milliseconds: 500);

// ─── Page ─────────────────────────────────────────────────────────────────────
class PlcPage extends StatefulWidget {
  const PlcPage({super.key});
  @override
  State<PlcPage> createState() => _PlcPageState();
}

class _PlcPageState extends State<PlcPage> {
  final _ipCtrl = TextEditingController(text: _defaultIp);
  final _portCtrl = TextEditingController(text: _defaultPort);
  final _unitCtrl = TextEditingController(text: _defaultUnitId);

  // Use ModbusCoil for both because S7-1200 typically allows bit-access
  // to DBs mapped to the Holding Register area via Coil functions.
  late List<ModbusCoil> _virtualInputElements;
  late List<ModbusCoil> _physicalOutputElements;

  ModbusClientTcp? _client;
  bool _connecting = false;
  bool get _connected => _client != null;

  List<bool> _inputs = List.filled(_inputCount, false);
  List<bool> _outputs = List.filled(_outputCount, false);

  Timer? _pollTimer;
  String _status = 'Disconnected';
  bool _isError = false;
  DateTime? _lastPoll;

  @override
  void initState() {
    super.initState();
    // Pointing to DB2 bits (mapped via MB_SERVER)
    _virtualInputElements = List.generate(
      _inputCount,
      (i) => ModbusCoil(name: 'M0.$i', address: i),
    );
    // Pointing to physical outputs Q0.0 - Q0.7
    _physicalOutputElements = List.generate(
      _outputCount,
      (i) => ModbusCoil(name: 'Q0.$i', address: i + 8192),
    );
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _client?.disconnect();
    _ipCtrl.dispose();
    _portCtrl.dispose();
    _unitCtrl.dispose();
    super.dispose();
  }

  // ── Connect ──────────────────────────────────────────────────────────────────
  Future<void> _connect() async {
    setState(() {
      _connecting = true;
      _status = 'Connecting…';
      _isError = false;
    });

    final ip = _ipCtrl.text.trim();
    final port = int.tryParse(_portCtrl.text.trim()) ?? 502;
    final unitId = int.tryParse(_unitCtrl.text.trim()) ?? 1;

    try {
      final client = ModbusClientTcp(
        ip,
        serverPort: port,
        unitId: unitId,
        connectionMode: ModbusConnectionMode.autoConnectAndKeepConnected,
      );

      // Verify connection by reading physical output status
      final testReq = _physicalOutputElements[0].getReadRequest();
      final testRes = await client.send(testReq);
      if (testRes != ModbusResponseCode.requestSucceed) {
        throw Exception('PLC Handshake failed: ${testRes.name}');
      }

      _client = client;
      setState(() {
        _connecting = false;
        _status = 'Connected to $ip:$port';
      });
      _startPolling();
    } catch (e) {
      setState(() {
        _connecting = false;
        _status = e.toString().replaceFirst('Exception: ', '');
        _isError = true;
      });
    }
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(_pollInterval, (_) => _poll());
  }

  Future<void> _poll() async {
    final client = _client;
    if (client == null) return;

    try {
      // 1. Read Virtual Buttons status from Memory Bits
      final vInputReq = _virtualInputElements[0].getReadRequest();
      final vInputRes = await client.send(vInputReq);

      // 2. Read Physical Output status from Q area
      final pOutputReq = _physicalOutputElements[0].getReadRequest();
      final pOutputRes = await client.send(pOutputReq);

      if (vInputRes != ModbusResponseCode.requestSucceed ||
          pOutputRes != ModbusResponseCode.requestSucceed) {
        debugPrint(
          "Poll Failed: DB2(${vInputRes.name}) Q0(${pOutputRes.name})",
        );
        return;
      }

      if (!mounted) return;
      setState(() {
        _inputs = _virtualInputElements.map((e) => e.value ?? false).toList();
        _outputs = _physicalOutputElements
            .map((e) => e.value ?? false)
            .toList();
        _lastPoll = DateTime.now();
        _status = 'Live · DB2 & Q0.x';
        _isError = false;
      });
      // --- LOGGING OUTPUTS ---
      // This will show you exactly what the App thinks the PLC state is
      debugPrint("--- PLC Sync [${_lastPoll!.second}s] ---");
      debugPrint("DB2 Bits: ${_inputs.map((b) => b ? '1' : '0').join('')}");
      debugPrint("Q0.x Bits: ${_outputs.map((b) => b ? '1' : '0').join('')}");
    } catch (e) {
      if (!mounted) return;
      debugPrint("Polling Error: $e");
      _handleError(e);
    }
  }

  // ── Write to Data Block bit ─────────────────────────────────────────────────
  Future<void> _toggleVirtualInput(int index) async {
    final client = _client;
    if (client == null) return;

    final newVal = !_inputs[index];
    setState(() => _inputs[index] = newVal);
    debugPrint("Attempting Write: DB2.$index -> $newVal");

    try {
      final req = _virtualInputElements[index].getWriteRequest(newVal);
      final res = await client.send(req);
      if (res != ModbusResponseCode.requestSucceed) {
        throw Exception(res.name);
      } else {
        debugPrint("Write Success: DB2.$index is now $newVal");
      }
    } catch (e) {
      debugPrint("Write FAILED for DB2.$index: $e");
      setState(() {
        _inputs[index] = !newVal; // Revert
        _status = "Write Error: $e";
        _isError = true;
      });
    }
  }

  void _handleError(Object e) {
    setState(() {
      _status = e.toString();
      _isError = true;
    });
    if (e.toString().contains('connection') ||
        e.toString().contains('socket')) {
      _pollTimer?.cancel();
      _client = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('S7-1200 Virtual Panel'),
        centerTitle: true,
      ),
      body: Column(
        children: [
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                _buildConnectionCard(),
                if (_connected) ...[
                  const SizedBox(height: 16),
                  _buildInputsCard(), // This is now your Command Card (DB2)
                  const SizedBox(height: 16),
                  _buildOutputsCard(), // This is your Monitor Card (Q0.x)
                ],
              ],
            ),
          ),
          _buildStatusBar(),
        ],
      ),
    );
  }

  // ─── 1. COMMAND CARD (DB2) - Now uses interactive switches ──────────
  Widget _buildInputsCard() {
    return Card(
      elevation: 4,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.settings_remote, color: Colors.blue),
                const SizedBox(width: 8),
                const Text(
                  'App Commands (DB2.x)',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
                const Spacer(),
                _badge('WRITE ACCESS', Colors.blue),
              ],
            ),
            const Divider(height: 32),
            // Displaying as a list of interactive switches
            ...List.generate(
              _inputCount,
              (i) => SwitchListTile(
                title: Text(
                  'Trigger DB2 Bit $i',
                  style: const TextStyle(fontSize: 14),
                ),
                secondary: Icon(
                  Icons.touch_app,
                  color: _inputs[i] ? Colors.blue : Colors.grey,
                ),
                value: _inputs[i],
                onChanged: (bool value) => _toggleVirtualInput(i),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ─── 2. MONITOR CARD (Q0.x) - Now uses clear status lamps ────────────
  Widget _buildOutputsCard() {
    return Card(
      elevation: 4,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.visibility, color: Colors.orange),
                const SizedBox(width: 8),
                const Text(
                  'Physical Outputs (Q0.x)',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
                const Spacer(),
                _badge('READ ONLY', Colors.orange),
              ],
            ),
            const Divider(height: 32),
            // Grid of "Status Lamps"
            Center(
              child: Wrap(
                spacing: 25,
                runSpacing: 25,
                children: List.generate(
                  _outputCount,
                  (i) => _StatusLamp(
                    label: 'Q0.$i',
                    isOn: _outputs[i],
                    color: Colors.orange,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 10),
          ],
        ),
      ),
    );
  }

  Widget _badge(String text, MaterialColor color) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
    decoration: BoxDecoration(
      color: color.shade50,
      borderRadius: BorderRadius.circular(4),
      border: Border.all(color: color.shade200),
    ),
    child: Text(
      text,
      style: TextStyle(
        fontSize: 10,
        color: color.shade700,
        fontWeight: FontWeight.bold,
      ),
    ),
  );

  Widget _buildStatusBar() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      color: _isError
          ? Colors.red.shade50
          : (_connected ? Colors.green.shade50 : Colors.grey.shade100),
      child: Row(
        children: [
          Icon(
            Icons.circle,
            size: 12,
            color: _isError
                ? Colors.red
                : (_connected ? Colors.green : Colors.grey),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _status,
              style: TextStyle(
                fontSize: 12,
                color: _isError ? Colors.red.shade700 : Colors.green.shade800,
              ),
            ),
          ),
          if (_lastPoll != null)
            Text(
              '${_lastPoll!.hour}:${_lastPoll!.minute}:${_lastPoll!.second}',
              style: const TextStyle(fontSize: 11),
            ),
        ],
      ),
    );
  }

  Future<void> _disconnect() async {
    _pollTimer?.cancel();
    await _client?.disconnect();
    setState(() {
      _client = null;
      _status = 'Disconnected';
    });
  }

  Widget _buildConnectionCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _ipCtrl,
                    enabled: !_connected,
                    decoration: const InputDecoration(labelText: 'PLC IP'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: _portCtrl,
                    enabled: !_connected,
                    decoration: const InputDecoration(labelText: 'Port'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: _connecting
                    ? null
                    : (_connected ? _disconnect : _connect),
                child: _connecting
                    ? const CircularProgressIndicator()
                    : Text(_connected ? 'Disconnect' : 'Connect'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ─── Custom Status Lamp Widget ───────────────────────────────────────────────
class _StatusLamp extends StatelessWidget {
  const _StatusLamp({
    required this.label,
    required this.isOn,
    required this.color,
  });
  final String label;
  final bool isOn;
  final MaterialColor color;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        AnimatedContainer(
          duration: const Duration(milliseconds: 300),
          width: 45,
          height: 45,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: isOn ? color.shade400 : Colors.grey.shade300,
            boxShadow: isOn
                ? [
                    BoxShadow(
                      color: color.withOpacity(0.5),
                      blurRadius: 10,
                      spreadRadius: 2,
                    ),
                  ]
                : [],
            border: Border.all(
              color: isOn ? color.shade700 : Colors.grey.shade400,
              width: 2,
            ),
          ),
          child: Icon(
            isOn ? Icons.lightbulb : Icons.lightbulb_outline,
            color: isOn ? Colors.white : Colors.grey.shade500,
            size: 20,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          label,
          style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
        ),
      ],
    );
  }
}

class _Indicator extends StatelessWidget {
  const _Indicator({
    required this.label,
    required this.isOn,
    required this.color,
  });
  final String label;
  final bool isOn;
  final MaterialColor color;
  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: isOn ? color : Colors.grey.shade300,
            border: Border.all(
              color: isOn ? color.shade700 : Colors.grey.shade400,
              width: 2,
            ),
          ),
        ),
        const SizedBox(height: 4),
        Text(
          label,
          style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold),
        ),
      ],
    );
  }
}

class _OutputRow extends StatelessWidget {
  const _OutputRow({
    required this.label,
    required this.isOn,
    required this.onToggle,
  });
  final String label;
  final bool isOn;
  final VoidCallback? onToggle;
  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8.0),
      child: Row(
        children: [
          Icon(Icons.lightbulb, color: isOn ? Colors.orange : Colors.grey),
          const SizedBox(width: 12),
          Text(label, style: const TextStyle(fontWeight: FontWeight.bold)),
          const Spacer(),
          // Switch is disabled (onChanged: null) to make it a monitor
          Switch(
            value: isOn,
            onChanged: onToggle != null ? (_) => onToggle!() : null,
          ),
        ],
      ),
    );
  }
}
