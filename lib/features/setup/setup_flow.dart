// First-run setup: connect the CheeseKeeper, create or restore the wallet,
// back up the recovery phrase, choose a password and move the key into the
// device. Afterwards the phone keeps only public data.
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/crypto/ck_crypto.dart';
import '../../core/device/ck_protocol.dart';
import '../../core/device/device_manager.dart';
import '../../core/services/wallet_service.dart';
import '../../core/state/wallet_session.dart';
import '../../core/utils/validators.dart';
import '../../core/qr/eth_qr.dart';
import '../../core/wallet/hd_wallet.dart';
import '../../theme.dart';
import '../../widgets/device_widgets.dart';
import '../../widgets/keeper.dart';

enum _Step { intro, device, source, backup, confirm, password, pairing }

enum _Source { create, restore, importKey }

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
            preferredSize: const Size.fromHeight(4),
            child: LinearProgressIndicator(value: (index + 1) / _Step.values.length),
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
        return _SourceStep(onDone: _onSecrets);
      case _Step.backup:
        return _BackupStep(mnemonic: _mnemonic!, onNext: () => _go(_Step.confirm));
      case _Step.confirm:
        return _ConfirmStep(mnemonic: _mnemonic!, onNext: () => _go(_Step.password));
      case _Step.password:
        return _PasswordStep(onNext: (p) {
          _password = p;
          _go(_Step.pairing);
        });
      case _Step.pairing:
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
      hero: const Keeper(size: 176),
      title: "Keep your cheese where the mice can't reach it",
      subtitle: 'Your private key lives inside a small ESP32 device, the CheeseKeeper. '
          'It signs each payment only after your password and a press of its button. '
          'This phone never stores the key.',
      actions: [ElevatedButton(onPressed: onNext, child: const Text('Get started'))],
      children: [
        if (loadError != null) ...[MessageBanner(loadError), const SizedBox(height: 12)],
        point(Icons.memory, 'Your CheeseKeeper', 'Keeps the key encrypted and signs on the device.'),
        point(Icons.phone_android, 'Your phone', 'Builds payments and talks to the blockchain. Holds no key.'),
        point(Icons.password, 'Your password', 'Needed for every payment. 10 wrong tries erase the device.'),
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

  Future<void> _pick() async {
    final dm = context.read<DeviceManager>();
    final picked = await showDevicePicker(context);
    if (picked == null || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      switch (picked) {
        case PickedBle(:final device):
          await dm.connectBle(device);
        case PickedSimulator():
          await dm.connectSimulator();
      }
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
    final ready = dm.isConnected && info != null && !info.provisioned;
    return _StepScaffold(
      hero: Keeper(
        size: 140,
        mood: _busy ? KeeperMood.thinking : (ready ? KeeperMood.happy : KeeperMood.sleepy),
      ),
      title: 'Connect your CheeseKeeper',
      subtitle: 'Power the ESP32 (USB or battery). Its LED blinks briefly every 2 seconds '
          'while it waits for the phone. The connection is end-to-end encrypted.',
      actions: [
        if (ready)
          ElevatedButton(onPressed: widget.onNext, child: const Text('Continue'))
        else
          ElevatedButton.icon(
            onPressed: _busy ? null : _pick,
            icon: _busy
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.bluetooth_searching),
            label: Text(_busy ? 'Connecting…' : 'Find device'),
          ),
      ],
      children: [
        if (_error != null) MessageBanner(_error!),
        if (dm.isConnected && info != null) ...[
          Card(
            child: ListTile(
              leading: const Icon(Icons.verified_user, color: CkColors.chive),
              title: Text(dm.deviceName ?? 'CheeseKeeper'),
              subtitle: Text('Firmware ${info.firmware} · ${info.provisioned ? 'already paired' : 'ready to pair'}'
                  '${dm.hello != null ? '\nDevice fingerprint ${dm.hello!.fingerprint}' : ''}'),
              isThreeLine: dm.hello != null,
            ),
          ),
          if (dm.hello != null && !dm.isSimulator && !info.provisioned)
            Padding(
              padding: const EdgeInsets.only(top: 4, bottom: 4),
              child: Text(
                dm.hello!.display
                    ? 'Check: the CheeseKeeper\'s screen shows its ID. It must be the same as the '
                        'fingerprint above. A match proves you are talking to your own device and '
                        'not to an impostor in radio range.'
                    : 'Optional check: with the device on USB, its serial console (115200 baud) prints '
                        'the same fingerprint at start-up. A match proves you are talking to your own device.',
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
          const SizedBox(height: 8),
          TextButton(onPressed: _busy ? null : _pick, child: const Text('Use a different device')),
        ],
      ],
    );
  }
}

// ----------------------------------------------------------------- source --

class _SourceStep extends StatefulWidget {
  const _SourceStep({required this.onDone});
  final void Function(_Source, _Secret, String?) onDone;

  @override
  State<_SourceStep> createState() => _SourceStepState();
}

class _SourceStepState extends State<_SourceStep> {
  _Source _choice = _Source.create;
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
    return _StepScaffold(
      title: 'Your wallet',
      actions: [ElevatedButton(onPressed: _continue, child: const Text('Continue'))],
      children: [
        option(_Source.create, Icons.auto_awesome, 'Create a new wallet', 'Generates a fresh 12-word recovery phrase'),
        option(_Source.restore, Icons.restore, 'Restore from recovery phrase', 'MetaMask/Ledger compatible (m/44\'/60\'/0\'/0/0)'),
        option(_Source.importKey, Icons.key, 'Import a private key', 'For developers, e.g. a Ganache test account'),
        if (_choice != _Source.create) ...[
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
  const _PasswordStep({required this.onNext});
  final void Function(String) onNext;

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
        actions: [ElevatedButton(onPressed: _submit, child: const Text('Move key into device'))],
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
          if (mounted) setState(() => _progress = 'Press the BOOT button on your CheeseKeeper…');
          prompt.show(ms);
        },
      );
      prompt.close();
      session.setWallet(record);
      if (mounted) setState(() => _done = true);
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
    final session = context.watch<WalletSession>();
    if (_done) {
      return _StepScaffold(
        hero: const Keeper(size: 150, mood: KeeperMood.happy),
        title: 'You are all set',
        subtitle: 'Your key is now inside your CheeseKeeper and was erased from this phone.',
        actions: [
          ElevatedButton(
            onPressed: () => Navigator.of(context).pushNamedAndRemoveUntil('/main', (_) => false),
            child: const Text('Open wallet'),
          ),
        ],
        children: [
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
              'needs a long button hold. In Settings you can also make new payees wait '
              '(cooling-off).',
              isError: false),
        ],
      );
    }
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
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Keeper(size: 150, mood: KeeperMood.thinking),
          const SizedBox(height: 20),
          const SizedBox(width: 160, child: LinearProgressIndicator()),
          const SizedBox(height: 20),
          Text(_progress, textAlign: TextAlign.center),
        ]),
      ),
    );
  }
}
