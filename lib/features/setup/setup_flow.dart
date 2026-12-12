// First-run setup: connect the CheeseKeeper, create or restore the wallet,
// back up the recovery phrase, choose a password and move the key into the
// device. Afterwards the phone keeps only public data.
//
// With firmware 4.2 and a screen the device can create the wallet itself:
// the phrase is made and shown only on the CheeseKeeper, and this phone
// never sees a word of it (see _DeviceSeedStep).
import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/crypto/ck_crypto.dart';
import '../../core/device/ck_protocol.dart';
import '../../core/device/device_manager.dart';
import '../../core/device/serial_transport.dart';
import '../../core/device/simulated_device.dart';
import '../../core/services/wallet_service.dart';
import '../../core/state/wallet_session.dart';
import '../../core/utils/validators.dart';
import '../../core/qr/eth_qr.dart';
import '../../core/wallet/hd_wallet.dart';
import '../../theme.dart';
import '../settings/settings_page.dart' show coolingDeviceText, coolingText;
import '../../widgets/device_widgets.dart';
import '../../widgets/fun.dart';
import '../../widgets/keeper.dart';

enum _Step { intro, device, source, backup, confirm, password, pairing }

enum _Source { onDevice, create, restore, importKey }

/// The wallet key while setup runs. Wiped when setup ends.
class _Secret {
  _Secret(this.privateKey, {required this.hasMnemonic, this.account});

  factory _Secret.fromMnemonic(String m) => _Secret(HdWallet.privateKeyFromMnemonic(m),
      hasMnemonic: true, account: HdWallet.accountKeyFromMnemonic(m));

  final Uint8List privateKey;
  final bool hasMnemonic;
  final AccountKey? account; // public; lets MetaMask use this wallet
  void dispose() => wipe(privateKey);
}

class SetupFlow extends StatefulWidget {
  const SetupFlow({super.key});

  @override
  State<SetupFlow> createState() => _SetupFlowState();
}

class _SetupFlowState extends State<SetupFlow> {
  _Step _step = _Step.intro;
  _Source _source = _Source.create;
  String? _mnemonic;
  _Secret? _secret;
  String? _password;

  @override
  void dispose() {
    _secret?.dispose();
    super.dispose();
  }

  void _go(_Step s) => setState(() => _step = s);

  void _back() {
    switch (_step) {
      case _Step.intro:
      case _Step.pairing:
        return;
      case _Step.device:
        return _go(_Step.intro);
      case _Step.source:
        return _go(_Step.device);
      case _Step.backup:
        return _go(_Step.source);
      case _Step.confirm:
        return _go(_Step.backup);
      case _Step.password:
        return _go(_source == _Source.create ? _Step.confirm : _Step.source);
    }
  }

  void _onDeviceSeed() {
    _secret?.dispose();
    _secret = null;
    _mnemonic = null;
    _source = _Source.onDevice;
    _go(_Step.password);
  }

  void _onSecrets(_Source source, _Secret secret, String? mnemonic) {
    _secret?.dispose();
    _secret = secret;
    _source = source;
    _mnemonic = mnemonic;
    _go(source == _Source.create ? _Step.backup : _Step.password);
  }

  @override
  Widget build(BuildContext context) {
    final canGoBack = _step != _Step.intro && _step != _Step.pairing;
    final index = _Step.values.indexOf(_step);
    return PopScope(
      canPop: !canGoBack,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Set up CheeseKeeper'),
          automaticallyImplyLeading: false,
          leading: canGoBack ? IconButton(icon: const Icon(Icons.arrow_back), onPressed: _back) : null,
          bottom: PreferredSize(
            preferredSize: const Size.fromHeight(6),
            child: CheeseProgress(value: (index + 1) / _Step.values.length),
          ),
        ),
        body: SafeArea(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 250),
            child: KeyedSubtree(key: ValueKey(_step), child: _buildStep()),
          ),
        ),
      ),
    );
  }

  Widget _buildStep() {
    switch (_step) {
      case _Step.intro:
        return _IntroStep(onNext: () => _go(_Step.device));
      case _Step.device:
        return _DeviceStep(onNext: () => _go(_Step.source));
      case _Step.source:
        return _SourceStep(onDone: _onSecrets, onDevice: _onDeviceSeed);
      case _Step.backup:
        return _BackupStep(mnemonic: _mnemonic!, onNext: () => _go(_Step.confirm));
      case _Step.confirm:
        return _ConfirmStep(mnemonic: _mnemonic!, onNext: () => _go(_Step.password));
      case _Step.password:
        return _PasswordStep(
            onDevice: _source == _Source.onDevice,
            onNext: (p) {
          _password = p;
          _go(_Step.pairing);
        });
      case _Step.pairing:
        if (_source == _Source.onDevice) {
          return _DeviceSeedStep(
            password: _password!,
            onRetry: () => _go(_Step.password),
            onRestart: () => _go(_Step.device),
          );
        }
        return _PairingStep(
          secret: _secret!,
          password: _password!,
          onRetry: () => _go(_Step.password),
          onRestart: () => _go(_Step.device),
        );
    }
  }
}

// ----------------------------------------------------------------- layout --

class _StepScaffold extends StatelessWidget {
  const _StepScaffold(
      {required this.title, required this.children, this.subtitle, this.actions = const [], this.hero});

  final Widget? hero;
  final String title;
  final String? subtitle;
  final List<Widget> children;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Column(children: [
      Expanded(
        child: ListView(padding: const EdgeInsets.all(20), children: [
          if (hero != null) ...[Center(child: hero), const SizedBox(height: 20)],
          Text(title, style: t.displayMedium),
          if (subtitle != null) ...[const SizedBox(height: 8), Text(subtitle!, style: t.bodyMedium)],
          const SizedBox(height: 20),
          ...children,
        ]),
      ),
      if (actions.isNotEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: actions),
        ),
    ]);
  }
}

// ------------------------------------------------------------------ intro --

class _IntroStep extends StatelessWidget {
  const _IntroStep({required this.onNext});
  final VoidCallback onNext;

  @override
  Widget build(BuildContext context) {
    final gold = Theme.of(context).colorScheme.primary;
    Widget point(IconData i, String title, String body) => ListTile(
          leading: Icon(i, color: gold),
          title: Text(title),
          subtitle: Text(body),
          contentPadding: EdgeInsets.zero,
        );
    final loadError = context.watch<WalletSession>().loadError;
    return _StepScaffold(
      hero: const Column(children: [
        Keeper(size: 160, playful: true),
        SizedBox(height: 10),
        SpeechBubble("Hi, I'm the Keeper! Let's lock up your coins.", tailSide: AxisDirection.up),
      ]),
      title: "Keep your cheese where the mice can't reach it",
      subtitle: 'Your private key lives inside a small ESP32 device, the CheeseKeeper. '
          'It signs each payment only after your password and a press of its button. '
          'This phone never stores the key.',
      actions: [ElevatedButton(onPressed: onNext, child: const Text('Get started'))],
      children: [
        if (loadError != null) ...[MessageBanner(loadError), const SizedBox(height: 12)],
        point(Icons.memory, 'Your CheeseKeeper', 'Keeps the key encrypted and signs on the device.'),
        point(Icons.phone_android, 'Your phone', 'Builds payments and talks to the blockchain. Holds no key.'),
        point(Icons.password, 'Your password',
            'Needed for every payment. After 10 wrong tries the device wipes itself; your 12 words bring it all back.'),
        point(Icons.list_alt, 'Recovery phrase', '12 words that restore the wallet if the device is lost.'),
      ],
    );
  }
}

// ----------------------------------------------------------------- device --

class _DeviceStep extends StatefulWidget {
  const _DeviceStep({required this.onNext});
  final VoidCallback onNext;

  @override
  State<_DeviceStep> createState() => _DeviceStepState();
}

class _DeviceStepState extends State<_DeviceStep> {
  bool _busy = false;
  String? _error;

  /// Pairing goes over the USB cable only: nobody in radio range can watch
  /// or meddle with the first key exchange. Bluetooth comes after.
  Future<void> _plugIn() async {
    final dm = context.read<DeviceManager>();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // First: the browser shows its port list only in answer to this tap.
      final port = await SerialTransport.choose();
      if (port != null) await dm.connectUsb(port);
    } catch (e) {
      _error = e.toString();
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _simulate() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await context.read<DeviceManager>().connectSimulator();
    } catch (e) {
      _error = e.toString();
    }
    if (mounted) setState(() => _busy = false);
  }

  /// After a factory reset the device has a new identity key, so the
  /// encrypted session is opened again.
  Future<void> _recheck() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await context.read<DeviceManager>().rehandshake();
    } catch (e) {
      _error = e.toString();
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final dm = context.watch<DeviceManager>();
    final info = dm.info;
    final connected = dm.isConnected && info != null;
    final ready = connected && !info.provisioned;
    final canCable = SerialTransport.supported;
    return _StepScaffold(
      hero: Column(children: [
        Keeper(
          size: 130,
          mood: _busy ? KeeperMood.thinking : (ready ? KeeperMood.happy : KeeperMood.sleepy),
          playful: true,
        ),
        const SizedBox(height: 8),
        SpeechBubble(
          _busy
              ? 'Knock knock…'
              : ready
                  ? 'Hi! I\'m plugged in. Check my ID below.'
                  : (connected ? 'I already belong to someone. See below.' : 'Plug me in, I\'ll do the rest.'),
          tone: ready ? BubbleTone.good : BubbleTone.plain,
          tailSide: AxisDirection.up,
        ),
      ]),
      title: 'Plug in your CheeseKeeper',
      subtitle: kIsWeb
          ? 'Connect it to this computer with a USB cable. Pairing happens over the cable only, '
              'so nobody nearby can listen in. After that it talks to you over Bluetooth.'
          : 'Connect it to this phone with a USB cable (through an OTG adapter if your phone needs '
              'one). Pairing happens over the cable only, so nobody nearby can listen in. After '
              'that it talks to this phone over Bluetooth.',
      actions: [
        if (ready)
          ElevatedButton(onPressed: widget.onNext, child: const Text('Continue'))
        else if (!connected)
          ElevatedButton.icon(
            onPressed: _busy || !canCable ? null : _plugIn,
            icon: _busy
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.usb),
            label: Text(_busy ? 'Connecting…' : 'Connect'),
          ),
        if (!connected && DeviceManager.simulatorAllowed)
          TextButton(onPressed: _busy ? null : _simulate, child: const Text('No device? Try the simulator')),
      ],
      children: [
        if (!canCable)
          const MessageBanner('Setting up needs a USB cable link: use the CheeseKeeper app on an '
              'Android phone, or open this page in Chrome or Edge on a computer.'),
        if (_error != null) MessageBanner(_error!),
        if (connected) ...[
          Card(
            child: ListTile(
              leading: const Icon(Icons.verified_user, color: CkColors.chive),
              title: Text(dm.isSimulator ? 'Simulated CheeseKeeper' : 'CheeseKeeper on the cable'),
              subtitle: Text('Firmware ${info.firmware} · ${info.provisioned ? 'already paired' : 'ready to pair'}'
                  '${dm.hello != null ? '\nID ${dm.hello!.fingerprint}' : ''}'),
              isThreeLine: dm.hello != null,
            ),
          ),
          if (dm.hello != null && !dm.isSimulator && !info.provisioned)
            Padding(
              padding: const EdgeInsets.only(top: 4, bottom: 4),
              child: Text(
                dm.hello!.display
                    ? 'Check that the ID on the CheeseKeeper\'s screen is the same as the one above.'
                    : 'Optional check: the device prints the same ID on its serial console at start-up.',
                style: const TextStyle(fontSize: 12),
              ),
            ),
          if (dm.isSimulator)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: MessageBanner(
                  'Simulator mode: the "device" runs inside this app, so there is no '
                  'hardware protection. Use it for demos and test networks only.'),
            ),
          if (info.provisioned) ...[
            const SizedBox(height: 8),
            const MessageBanner(
                'This CheeseKeeper is already paired with a wallet. To set it up again, '
                'hold its BOOT button for 10 seconds (the LED stays on, then flashes) to '
                'factory-reset it. Restore your old wallet afterwards with its recovery phrase.'),
            const SizedBox(height: 12),
            OutlinedButton(onPressed: _busy ? null : _recheck, child: const Text('I reset it - check again')),
            if (dm.isSimulator)
              TextButton(
                onPressed: _busy
                    ? null
                    : () async {
                        await dm.simulator!.factoryReset();
                        await _recheck();
                      },
                child: const Text('Factory-reset the simulator'),
              ),
          ],
        ],
      ],
    );
  }
}

// ----------------------------------------------------------------- source --

class _SourceStep extends StatefulWidget {
  const _SourceStep({required this.onDone, required this.onDevice});
  final void Function(_Source, _Secret, String?) onDone;
  final VoidCallback onDevice;

  @override
  State<_SourceStep> createState() => _SourceStepState();
}

class _SourceStepState extends State<_SourceStep> {
  late _Source _choice =
      context.read<DeviceManager>().hello?.seedGen == true ? _Source.onDevice : _Source.create;
  final _input = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _continue() {
    setState(() => _error = null);
    try {
      switch (_choice) {
        case _Source.onDevice:
          widget.onDevice();
        case _Source.create:
          final m = HdWallet.generateMnemonic();
          widget.onDone(_choice, _Secret.fromMnemonic(m), m);
        case _Source.restore:
          final m = HdWallet.normalize(_input.text);
          if (!HdWallet.isValidMnemonic(m)) {
            setState(() => _error = 'That is not a valid 12/24-word recovery phrase. Check spelling and order.');
            return;
          }
          widget.onDone(_choice, _Secret.fromMnemonic(m), m);
        case _Source.importKey:
          final pk = HdWallet.privateKeyFromHex(_input.text);
          _input.clear();
          widget.onDone(_choice, _Secret(pk, hasMnemonic: false), null);
      }
    } on ArgumentError catch (e) {
      setState(() => _error = e.message.toString());
    } on FormatException {
      setState(() => _error = 'A private key is 64 hexadecimal characters.');
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget option(_Source s, IconData icon, String title, String sub) => Card(
          color: _choice == s ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.12) : null,
          child: ListTile(
            leading: Icon(icon),
            title: Text(title),
            subtitle: Text(sub),
            trailing: Icon(_choice == s ? Icons.radio_button_checked : Icons.radio_button_off),
            onTap: () => setState(() {
              _choice = s;
              _error = null;
              _input.clear();
            }),
          ),
        );
    final seedGen = context.watch<DeviceManager>().hello?.seedGen == true;
    return _StepScaffold(
      title: 'Your wallet',
      actions: [ElevatedButton(onPressed: _continue, child: const Text('Continue'))],
      children: [
        if (seedGen)
          option(_Source.onDevice, Icons.security, 'Create on your CheeseKeeper (recommended)',
              'The device makes the 12 words and shows them only on its own screen. This phone never sees them.'),
        option(
            _Source.create,
            Icons.auto_awesome,
            seedGen ? 'Create on this phone' : 'Create a new wallet',
            seedGen
                ? 'This phone makes the 12 words and shows them here once, then moves the key into the device'
                : 'Generates a fresh 12-word recovery phrase'),
        option(_Source.restore, Icons.restore, 'Restore from recovery phrase', 'MetaMask/Ledger compatible (m/44\'/60\'/0\'/0/0)'),
        option(_Source.importKey, Icons.key, 'Import a private key', 'For developers, e.g. a Ganache test account'),
        if (_choice == _Source.create && seedGen) ...[
          const SizedBox(height: 12),
          const MessageBanner(
              'The phrase will pass through this phone. If the phone is ever compromised, so is '
              'the wallet. Creating it on the CheeseKeeper avoids that.'),
        ],
        if (_choice == _Source.restore || _choice == _Source.importKey) ...[
          const SizedBox(height: 12),
          TextField(
            controller: _input,
            autocorrect: false,
            enableSuggestions: false,
            minLines: _choice == _Source.restore ? 3 : 1,
            maxLines: _choice == _Source.restore ? 4 : 1,
            obscureText: _choice == _Source.importKey,
            decoration: InputDecoration(
              labelText: _choice == _Source.restore ? 'Recovery phrase' : 'Private key (hex)',
              hintText: _choice == _Source.restore ? 'word1 word2 … word12' : '0x…',
            ),
          ),
        ],
        if (_error != null) ...[const SizedBox(height: 12), MessageBanner(_error!)],
      ],
    );
  }
}

// ----------------------------------------------------------------- backup --

class _BackupStep extends StatefulWidget {
  const _BackupStep({required this.mnemonic, required this.onNext});
  final String mnemonic;
  final VoidCallback onNext;

  @override
  State<_BackupStep> createState() => _BackupStepState();
}

class _BackupStepState extends State<_BackupStep> {
  bool _confirmed = false;

  @override
  Widget build(BuildContext context) {
    final words = widget.mnemonic.split(' ');
    return _StepScaffold(
      title: 'Write down your recovery phrase',
      subtitle: 'On paper, in this order, kept offline. Anyone with these words can take '
          'your funds. Without them, losing or resetting your CheeseKeeper means losing your funds.',
      actions: [
        CheckboxListTile(
          value: _confirmed,
          onChanged: (v) => setState(() => _confirmed = v ?? false),
          title: const Text('I have written all 12 words down'),
          contentPadding: EdgeInsets.zero,
        ),
        ElevatedButton(onPressed: _confirmed ? widget.onNext : null, child: const Text('Continue')),
      ],
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (var i = 0; i < words.length; i++)
                  Chip(label: Text('${i + 1}. ${words[i]}', style: const TextStyle(fontFamily: 'monospace'))),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _ConfirmStep extends StatefulWidget {
  const _ConfirmStep({required this.mnemonic, required this.onNext});
  final String mnemonic;
  final VoidCallback onNext;

  @override
  State<_ConfirmStep> createState() => _ConfirmStepState();
}

class _ConfirmStepState extends State<_ConfirmStep> {
  late final List<int> _positions;
  late final List<TextEditingController> _ctrls;
  String? _error;

  @override
  void initState() {
    super.initState();
    final idx = List<int>.generate(12, (i) => i)..shuffle(Random.secure());
    _positions = idx.take(3).toList()..sort();
    _ctrls = List.generate(3, (_) => TextEditingController());
  }

  @override
  void dispose() {
    for (final c in _ctrls) {
      c.dispose();
    }
    super.dispose();
  }

  void _check() {
    final words = widget.mnemonic.split(' ');
    for (var i = 0; i < 3; i++) {
      if (_ctrls[i].text.trim().toLowerCase() != words[_positions[i]]) {
        setState(() => _error = 'Word #${_positions[i] + 1} is not right. Check your backup.');
        return;
      }
    }
    widget.onNext();
  }

  @override
  Widget build(BuildContext context) => _StepScaffold(
        title: 'Check your backup',
        subtitle: 'Type these words from your written phrase.',
        actions: [ElevatedButton(onPressed: _check, child: const Text('Confirm'))],
        children: [
          for (var i = 0; i < 3; i++) ...[
            TextField(
              controller: _ctrls[i],
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(labelText: 'Word #${_positions[i] + 1}'),
            ),
            const SizedBox(height: 12),
          ],
          if (_error != null) MessageBanner(_error!),
        ],
      );
}

// --------------------------------------------------------------- password --

class _PasswordStep extends StatefulWidget {
  const _PasswordStep({required this.onNext, this.onDevice = false});
  final void Function(String) onNext;
  final bool onDevice; // the device creates the wallet next

  @override
  State<_PasswordStep> createState() => _PasswordStepState();
}

class _PasswordStepState extends State<_PasswordStep> {
  final _pw = TextEditingController();
  final _pw2 = TextEditingController();
  String? _error;
  bool _obscure = true;

  @override
  void initState() {
    super.initState();
    // The Keeper shuts its eyes while you type.
    _pw.addListener(_refresh);
    _pw2.addListener(_refresh);
  }

  void _refresh() => setState(() {});

  @override
  void dispose() {
    _pw.dispose();
    _pw2.dispose();
    super.dispose();
  }

  void _submit() {
    final problem = Validators.passwordProblem(_pw.text);
    if (problem != null) return setState(() => _error = problem);
    if (_pw.text != _pw2.text) return setState(() => _error = 'Passwords do not match.');
    widget.onNext(_pw.text);
  }

  @override
  Widget build(BuildContext context) => _StepScaffold(
        hero: Keeper(
          size: 120,
          mood: _pw.text.isEmpty && _pw2.text.isEmpty ? KeeperMood.watching : KeeperMood.shy,
        ),
        title: 'Choose a password',
        subtitle: 'You type it to unlock the app and to approve each payment. The '
            'CheeseKeeper checks it and needs it to decrypt your key, so a stolen device is '
            'useless without it. It cannot be recovered; your recovery phrase can restore the wallet.',
        actions: [
          ElevatedButton(
              onPressed: _submit,
              child: Text(widget.onDevice ? 'Create wallet on CheeseKeeper' : 'Move key into device')),
        ],
        children: [
          TextField(
            controller: _pw,
            obscureText: _obscure,
            decoration: InputDecoration(
              labelText: 'Password',
              suffixIcon: IconButton(
                icon: Icon(_obscure ? Icons.visibility : Icons.visibility_off),
                onPressed: () => setState(() => _obscure = !_obscure),
              ),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _pw2,
            obscureText: _obscure,
            decoration: const InputDecoration(labelText: 'Confirm password'),
            onSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: 8),
          const Text('At least 8 characters with letters and numbers. A long passphrase is best: '
              'it is what stands between a thief who reads the device\'s memory and your funds.'),
          if (_error != null) ...[const SizedBox(height: 12), MessageBanner(_error!)],
        ],
      );
}

// ---------------------------------------------------------------- pairing --

class _PairingStep extends StatefulWidget {
  const _PairingStep({
    required this.secret,
    required this.password,
    required this.onRetry,
    required this.onRestart,
  });

  final _Secret secret;
  final String password;
  final VoidCallback onRetry;
  final VoidCallback onRestart;

  @override
  State<_PairingStep> createState() => _PairingStepState();
}

class _PairingStepState extends State<_PairingStep> {
  String _progress = 'Starting…';
  String? _error;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _pair());
  }

  Future<void> _pair() async {
    final dm = context.read<DeviceManager>();
    final session = context.read<WalletSession>();
    final prompt = ButtonPrompt(context,
        action: 'store your wallet key',
        check: dm.hello == null ? null : 'ID ${dm.hello!.fingerprint}',
        onCancel: () => dm.client.cancel());
    setState(() => _error = null);
    try {
      final record = await WalletService.createWallet(
        client: dm.client,
        password: widget.password,
        // createWallet wipes what it is given; keep the original for a retry.
        privateKey: Uint8List.fromList(widget.secret.privateKey),
        hasMnemonic: widget.secret.hasMnemonic,
        account: widget.secret.account,
        deviceId: dm.deviceId!,
        deviceName: dm.deviceName,
        onProgress: (p) {
          if (mounted) setState(() => _progress = p);
        },
        onButton: (ms) {
          if (mounted) setState(() => _progress = 'On your CheeseKeeper, ${confirmOnDevice(dm)}…');
          prompt.show(ms);
        },
      );
      prompt.close();
      session.setWallet(record);
      if (mounted) {
        setState(() => _done = true);
        celebrate(context);
        awardHat(context, KeeperHat.graduate);
      }
    } on CkDeviceException catch (e) {
      prompt.close();
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      prompt.close();
      if (mounted) setState(() => _error = e.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_done) return _setupDone(context, seedOnDevice: false, password: widget.password);
    if (_error != null) {
      return _StepScaffold(
        hero: const Keeper(size: 140, mood: KeeperMood.alarmed),
        title: 'Pairing failed',
        actions: [
          ElevatedButton(onPressed: _pair, child: const Text('Try again')),
          TextButton(onPressed: widget.onRetry, child: const Text('Change password')),
          TextButton(onPressed: widget.onRestart, child: const Text('Reconnect device')),
        ],
        children: [MessageBanner(_error!)],
      );
    }
    return _progressView(_progress);
  }
}

Widget _progressView(String text) => Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Keeper(size: 150, mood: KeeperMood.thinking),
          const SizedBox(height: 20),
          const SizedBox(width: 160, child: LinearProgressIndicator()),
          const SizedBox(height: 20),
          Text(text, textAlign: TextAlign.center),
        ]),
      ),
    );

/// The last page of setup, for either way of making the wallet.
Widget _setupDone(BuildContext context, {required bool seedOnDevice, required String password}) {
  final session = context.watch<WalletSession>();
      return _StepScaffold(
        hero: const Keeper(size: 150, mood: KeeperMood.happy),
        title: 'You are all set',
        subtitle: seedOnDevice
            ? 'Your CheeseKeeper made your wallet key and keeps it. Your recovery phrase exists only '
                'on your paper: this phone never saw it.'
            : 'Your key is now inside your CheeseKeeper and was erased from this phone.',
        actions: [
          ElevatedButton(
            onPressed: () async {
              // Paired: from now on the app reaches it over Bluetooth only.
              final dm = context.read<DeviceManager>();
              final nav = Navigator.of(context);
              if (dm.isUsb) await dm.disconnect();
              nav.pushNamedAndRemoveUntil('/main', (_) => false);
            },
            child: const Text('Open wallet'),
          ),
        ],
        children: [
          if (!context.read<DeviceManager>().isSimulator) ...[
            const MessageBanner(
                'Paired! You can unplug the cable now. From here on your CheeseKeeper talks to '
                'this phone over Bluetooth only: power it from a charger or power bank and keep it nearby.',
                isError: false),
            const SizedBox(height: 8),
          ],
          Card(
            child: ListTile(
              leading: const Icon(Icons.account_balance_wallet),
              title: const Text('Your address'),
              subtitle: SelectableText(session.address ?? '', style: const TextStyle(fontFamily: 'monospace')),
            ),
          ),
          if (session.record != null)
            Card(
              child: ListTile(
                leading: const Icon(Icons.fingerprint),
                title: const Text('Device fingerprint'),
                subtitle: Text(session.record!.deviceFingerprint, style: const TextStyle(fontFamily: 'monospace')),
              ),
            ),
          const SizedBox(height: 8),
          const MessageBanner(
              'From now on every payment needs your password, this phone and a press of the '
              'button on your CheeseKeeper. The app will only talk to this device (it checks the '
              'fingerprint on every connection).',
              isError: false),
          const SizedBox(height: 8),
          MessageBanner(
              session.record?.share == 'hardware'
                  ? 'A key share in this phone\'s secure hardware is part of your password keys: '
                      'a thief who learns your password still cannot use the device without this '
                      'phone. If you lose the phone, restore from your recovery phrase.'
                  : 'A key share kept by this app is part of your password keys (this phone has '
                      'no secure keystore the app can use). If you lose the phone, restore from '
                      'your recovery phrase.',
              isError: false),
          const SizedBox(height: 8),
          const MessageBanner(
              'The device remembers whom you paid. A first payment to a new address is marked '
              'NEW PAYEE on its screen, and an address that only looks like one you paid before '
              'needs a long button hold.',
              isError: false),
          const SizedBox(height: 8),
          _CoolingOffer(password: password),
          if (seedOnDevice) ...[
            const SizedBox(height: 8),
            const MessageBanner(
                'Keep the paper with your 12 words somewhere safe and offline. Never type them '
                'into a phone or computer: with them anyone can take your funds, and they are the '
                'only way to restore the wallet if the CheeseKeeper is lost.',
                isError: false),
          ],
        ],
      );
}

/// Offered once, right after setup: make first payments to new addresses
/// wait (cooling-off). Scams rely on urgency; an hour's wait defeats most of
/// them and costs nothing for payees already paid. Off unless the user
/// turns it on here or in Settings (password + button, like any rule).
class _CoolingOffer extends StatefulWidget {
  const _CoolingOffer({required this.password});
  final String password;

  @override
  State<_CoolingOffer> createState() => _CoolingOfferState();
}

class _CoolingOfferState extends State<_CoolingOffer> {
  static const _minutes = 60;
  bool _busy = false;
  bool _dismissed = false;
  int? _set;
  String? _error;

  Future<void> _turnOn() async {
    final dm = context.read<DeviceManager>();
    final record = context.read<WalletSession>().record;
    if (record == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final prompt = ButtonPrompt(context,
        action: 'turn on cooling-off',
        check: 'CHANGE RULE?\n${coolingDeviceText(0)} → ${coolingDeviceText(_minutes)}',
        onCancel: () => dm.client.cancel());
    try {
      final now = await WalletService.setCoolingOff(
        client: dm.client,
        record: record,
        password: widget.password,
        minutes: _minutes,
        onButton: prompt.show,
      ).whenComplete(prompt.close);
      try {
        await dm.refreshInfo();
      } catch (_) {}
      if (mounted) setState(() => _set = now);
    } on CkDeviceException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (_dismissed) {
      return const MessageBanner('You can turn on cooling-off later in Settings → Protections.',
          isError: false);
    }
    if (_set != null) {
      return MessageBanner(
          'Cooling-off is on: a first payment to a new address waits ${coolingText(_set!)}. '
          'Change it in Settings → Protections.',
          isError: false);
    }
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(Icons.hourglass_bottom, color: theme.colorScheme.primary),
            const SizedBox(width: 8),
            const Expanded(
                child: Text('Make new payees wait? (recommended)', style: TextStyle(fontWeight: FontWeight.w700))),
          ]),
          const SizedBox(height: 6),
          Text(
            'Scammers rush you. With cooling-off, the CheeseKeeper holds back a first payment to an '
            'address it has never paid for ${coolingText(_minutes)}; send it again after that to '
            'sign it. Addresses you paid before are never delayed. Turning it off later also waits '
            'out the delay, so nobody can talk you out of it in a hurry.',
            style: theme.textTheme.bodySmall,
          ),
          if (_error != null) ...[
            const SizedBox(height: 6),
            Text(_error!, style: TextStyle(color: theme.colorScheme.error, fontSize: 12)),
          ],
          const SizedBox(height: 10),
          Row(children: [
            Expanded(
              child: ElevatedButton(
                onPressed: _busy ? null : _turnOn,
                child: Text(_busy ? 'Confirm on the device…' : 'Turn on (${coolingText(_minutes)})'),
              ),
            ),
            const SizedBox(width: 8),
            TextButton(
                onPressed: _busy ? null : () => setState(() => _dismissed = true), child: const Text('Not now')),
          ]),
        ]),
      ),
    );
  }
}

// ------------------------------------------------- wallet made on device --

/// The CheeseKeeper creates the wallet: it makes the phrase, shows it on its
/// screen three words at a time (BOOT turns the pages), then asks for two of
/// the words with three candidates each. The user taps the letter here: only
/// the letter travels, never a word. Then the usual pairing press stores it.
class _DeviceSeedStep extends StatefulWidget {
  const _DeviceSeedStep({required this.password, required this.onRetry, required this.onRestart});

  final String password;
  final VoidCallback onRetry;
  final VoidCallback onRestart;

  @override
  State<_DeviceSeedStep> createState() => _DeviceSeedStepState();
}

class _DeviceSeedStepState extends State<_DeviceSeedStep> {
  DeviceSeedSetup? _setup;
  String? _progress = 'Starting…';
  String? _error; // ends this attempt
  String? _hint; // a wrong letter etc.: the attempt goes on
  bool _hintOk = false; // the hint is good news
  bool _busy = false;
  bool _done = false;
  Timer? _follow; // touch screen: following the quiz on the device
  bool _asking = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _start());
  }

  @override
  void dispose() {
    _follow?.cancel();
    if (!_done) _setup?.cancel();
    super.dispose();
  }

  /// With a touch screen the user answers on the device: the app only asks
  /// it, once a second, whether the backup is checked.
  void _followDevice() {
    _follow?.cancel();
    _follow = Timer.periodic(const Duration(seconds: 1), (_) async {
      final s = _setup;
      if (s == null || s.checked || _asking || _busy || !mounted) return;
      _asking = true;
      try {
        if (await s.syncFromDevice()) {
          _follow?.cancel();
          if (mounted) setState(() => _hint = null);
        }
      } on CkDeviceException catch (e) {
        _follow?.cancel();
        if (mounted) {
          setState(() => _error = e.code == 'no_setup'
              ? 'Your CheeseKeeper threw those words away (three wrong answers, or it waited too '
                  'long). Nothing was stored. Start again for new words.'
              : e.message);
        }
      } catch (_) {
        // a dropped poll: try again next second
      } finally {
        _asking = false;
      }
    });
  }

  Future<void> _start() async {
    final dm = context.read<DeviceManager>();
    await _setup?.cancel();
    _setup = null;
    setState(() {
      _error = null;
      _hint = null;
      _progress = 'Starting…';
    });
    try {
      final s = await WalletService.startDeviceWallet(
        client: dm.client,
        password: widget.password,
        onProgress: (p) {
          if (mounted) setState(() => _progress = p);
        },
      );
      if (!mounted) {
        await s.cancel();
        return;
      }
      setState(() {
        _setup = s;
        _progress = null;
      });
      if (deviceHasTouch(dm) && !dm.isSimulator) _followDevice();
    } on CkDeviceException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Future<void> _answer(int pick) async {
    final s = _setup;
    if (s == null || _busy) return;
    setState(() {
      _busy = true;
      _hint = null;
      _hintOk = false;
    });
    try {
      final done = await s.answer(pick);
      if (done) {
        await _finish();
        return;
      }
      if (mounted) {
        setState(() {
          _hint = 'Right. Now the CheeseKeeper asks for another word: tap its letter.';
          _hintOk = true;
        });
      }
    } on CkDeviceException catch (e) {
      if (!mounted) return;
      if (e.code == 'no_setup' || e.code == 'backup_failed') {
        setState(() => _error = e.message);
      } else {
        setState(() => _hint = e.message);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _finish() async {
    final s = _setup!;
    final dm = context.read<DeviceManager>();
    final session = context.read<WalletSession>();
    final prompt = ButtonPrompt(context,
        action: 'store the wallet it created',
        check: dm.hello == null ? null : 'ID ${dm.hello!.fingerprint}',
        onCancel: () => dm.client.cancel());
    setState(() => _progress = 'Storing your wallet in the CheeseKeeper…');
    try {
      final record = await s.finish(
        deviceId: dm.deviceId!,
        deviceName: dm.deviceName,
        onProgress: (p) {
          if (mounted) setState(() => _progress = p);
        },
        onButton: (ms) {
          if (mounted) setState(() => _progress = 'On your CheeseKeeper, ${confirmOnDevice(dm)}…');
          prompt.show(ms);
        },
      );
      prompt.close();
      _done = true;
      session.setWallet(record);
      if (mounted) {
        setState(() => _progress = null);
        celebrate(context);
        awardHat(context, KeeperHat.graduate);
      }
    } on CkDeviceException catch (e) {
      prompt.close();
      if (!mounted) return;
      // A missed press can be retried: the device still holds the wallet.
      setState(() {
        _progress = null;
        if (e.code == 'button_timeout' || e.code == 'cancelled') {
          _hint = '${e.message} Tap "Store wallet" to try again.';
        } else {
          _error = e.message;
        }
      });
    } catch (e) {
      prompt.close();
      if (mounted) {
        setState(() {
          _progress = null;
          _error = e.toString();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_done) return _setupDone(context, seedOnDevice: true, password: widget.password);
    final dm = context.watch<DeviceManager>();
    if (_error != null) {
      return _StepScaffold(
        hero: const Keeper(size: 140, mood: KeeperMood.alarmed),
        title: 'Wallet not created',
        subtitle: _setup?.stored == true
            ? 'Your CheeseKeeper stored the wallet but this phone could not finish. '
                'Hold its BOOT button for 10 seconds to reset it, then start again: '
                'that gives new words, so throw away the ones you wrote down.'
            : 'Nothing was stored. Starting again gives new words: throw away any you wrote down.',
        actions: [
          ElevatedButton(onPressed: _start, child: const Text('Start again')),
          TextButton(onPressed: widget.onRetry, child: const Text('Change password')),
          TextButton(onPressed: widget.onRestart, child: const Text('Reconnect device')),
        ],
        children: [MessageBanner(_error!)],
      );
    }
    final s = _setup;
    if (s == null || _progress != null) return _progressView(_progress ?? 'Starting…');
    final sim = dm.simulator;
    return _StepScaffold(
      hero: const Keeper(size: 110, mood: KeeperMood.shy),
      title: s.checked ? 'Backup checked' : 'Write down your words',
      subtitle: s.checked
          ? 'Store the wallet: the CheeseKeeper asks you to ${confirmOnDevice(dm).replaceFirst('its screen', 'the screen')}.'
          : 'Your CheeseKeeper shows your recovery phrase on its screen, three words at a time. '
              'Write each word on paper, in order (1 to 12). '
              '${deviceHasTouch(dm) ? 'Tap NEXT (or press BOOT)' : 'Press BOOT'} for the next three. '
              'Do not photograph them or type them anywhere.',
      actions: [
        if (s.checked)
          ElevatedButton(onPressed: _busy ? null : _finish, child: const Text('Store wallet'))
        else
          TextButton(
            onPressed: _busy
                ? null
                : () async {
                    await s.cancel();
                    widget.onRetry();
                  },
            child: const Text('Cancel'),
          ),
      ],
      children: [
        if (sim != null) ...[
          _SimulatedScreen(sim: sim),
          const SizedBox(height: 16),
        ],
        if (!s.checked && deviceHasTouch(dm) && !dm.isSimulator) ...[
          Text('Check your backup', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 6),
          Text('After word 12 the CheeseKeeper asks "WORD #… ?" and shows three words. Tap the one '
              'on your paper, right on its screen. It asks ${s.start.checks} times; a wrong answer '
              'starts the questions over, and three wrong answers throw the words away.'),
          const SizedBox(height: 12),
          const Row(children: [
            SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
            SizedBox(width: 12),
            Expanded(child: Text('Waiting for your answers on the CheeseKeeper…')),
          ]),
        ],
        if (!s.checked && !(deviceHasTouch(dm) && !dm.isSimulator)) ...[
          Text('Check your backup', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 6),
          Text('After word 12 the CheeseKeeper asks "WORD #… ?" and shows three words, A, B and C. '
              'Tap the letter of the one on your paper. (Question ${s.question} of ${s.start.checks}; '
              'a wrong answer starts the questions over.)'),
          const SizedBox(height: 12),
          Row(children: [
            for (var i = 0; i < s.start.choices; i++) ...[
              if (i > 0) const SizedBox(width: 12),
              Expanded(
                child: OutlinedButton(
                  onPressed: _busy ? null : () => _answer(i),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    child: Text(String.fromCharCode(65 + i),
                        style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
                  ),
                ),
              ),
            ],
          ]),
        ],
        if (_hint != null) ...[const SizedBox(height: 12), MessageBanner(_hint!, isError: !_hintOk)],
        const SizedBox(height: 12),
        MessageBanner(
            deviceHasTouch(dm) && !dm.isSimulator
                ? 'You answer on the device: the words and your answers never reach this phone.'
                : 'Only the letter you tap goes to the device. The words never leave it.',
            isError: false),
      ],
    );
  }
}

/// The in-app simulator's "screen" (a real device shows this on its own).
class _SimulatedScreen extends StatefulWidget {
  const _SimulatedScreen({required this.sim});
  final SimulatedDevice sim;

  @override
  State<_SimulatedScreen> createState() => _SimulatedScreenState();
}

class _SimulatedScreenState extends State<_SimulatedScreen> {
  StreamSubscription<void>? _sub;
  Timer? _tick; // notices expire on their own

  @override
  void initState() {
    super.initState();
    _sub = widget.sim.screenChanges.listen((_) {
      if (mounted) setState(() {});
    });
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // The firmware draws the number beside its word; join them here too.
    final raw = widget.sim.screenLines;
    final lines = <String>[];
    for (var i = 0; i < raw.length; i++) {
      if (RegExp(r'^\s*\d+$').hasMatch(raw[i]) && i + 1 < raw.length) {
        lines.add('${raw[i]}  ${raw[++i]}');
      } else {
        lines.add(raw[i]);
      }
    }
    return Card(
      color: Colors.black,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('SIMULATED CHEESEKEEPER SCREEN',
              style: TextStyle(color: Colors.white54, fontSize: 10, letterSpacing: 1)),
          const SizedBox(height: 8),
          for (final l in lines.isEmpty ? const ['…'] : lines)
            Text(l, style: const TextStyle(color: Colors.white, fontFamily: 'monospace', fontSize: 16)),
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.tonal(
              onPressed: widget.sim.pressButton,
              child: const Text('BOOT'),
            ),
          ),
        ]),
      ),
    );
  }
}
