import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

void main() => runApp(const MyApp());

// ───────────────────────── Colors & helpers ─────────────────────────
const kGreen = Color(0xFF527F5E);
const kDark = Color(0xFF263229);
const kBg = Color(0xFFF5F7F1);
const kSoft = Color(0xFFE1ECE0);
const kOrange = Color(0xFFD98A3D);
const kOrangeSoft = Color(0xFFFCE9D9);
const kGrey = Color(0xFF6B7A6F);
const kBorder = Color(0xFFE6EBE3);

TextStyle ts(double size, {FontWeight w = FontWeight.w500, Color c = kDark}) =>
    TextStyle(fontSize: size, fontWeight: w, color: c);

OutlineInputBorder ob(Color c) => OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: BorderSide(color: c),
    );

void go(BuildContext c, Widget p) =>
    Navigator.push(c, MaterialPageRoute(builder: (_) => p));

void toast(BuildContext c, String m) {
  ScaffoldMessenger.of(c).hideCurrentSnackBar();
  ScaffoldMessenger.of(c).showSnackBar(SnackBar(
    content: Text(m),
    behavior: SnackBarBehavior.floating,
    backgroundColor: kDark,
  ));
}

// ───────────────────────── Data ─────────────────────────
class Scan {
  Scan(this.title, this.sub, this.conf, this.time, this.status, this.advice,
      this.color,
      {this.image});
  Uint8List? image;
  String title, sub, time, advice;
  int conf;
  int status; // 0 = needs attention, 1 = healthy, 2 = treated
  Color color;
}

final ValueNotifier<List<Scan>> scans = ValueNotifier<List<Scan>>([
  Scan('Tomato Late Blight', 'Tomato (Solanum lycopersicum)', 94,
      'Today, 09:42 AM', 0, 'Copper fungicide suggested', const Color(0xFF7A8F4A)),
  Scan('Apple Scab', 'Apple Orchard B · Sector 4', 91, 'Yesterday, 04:15 PM', 0,
      'Apply sulfur-based fungicide', const Color(0xFF5E7F52)),
  Scan('Healthy Olive Leaf', 'Olive Grove North · Plot 12', 98, '3 days ago', 1,
      'No action needed', const Color(0xFF6F8F6A)),
  Scan('Potato Early Blight', 'Potato Field 2 · Row 18', 89, 'Oct 12, 2023', 2,
      'Treatment completed', const Color(0xFF5A7048)),
]);

final ValueNotifier<String> userName = ValueNotifier<String>('');
final ValueNotifier<String> userEmail = ValueNotifier<String>('');
final ValueNotifier<String> userFarm = ValueNotifier<String>('');

/// Local accounts stored on the device (demo). Replace with a real server later.
class Auth {
  static const _usersKey = 'plantiva_users';
  static const _currentKey = 'plantiva_current';

  static Future<Map<String, dynamic>> _users() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_usersKey);
    if (raw == null || raw.isEmpty) return <String, dynamic>{};
    return Map<String, dynamic>.from(jsonDecode(raw) as Map);
  }

  static void _setCurrent(String email, Map<String, dynamic> u) {
    userEmail.value = email;
    userName.value = (u['name'] ?? '').toString();
    userFarm.value = (u['farm'] ?? '').toString();
  }

  static Future<String?> register({
    required String name,
    required String farm,
    required String email,
    required String phone,
    required String pass,
  }) async {
    final key = email.trim().toLowerCase();
    final users = await _users();
    if (users.containsKey(key)) {
      return 'This email is already registered. Please log in.';
    }
    final user = <String, dynamic>{
      'name': name.trim(),
      'farm': farm.trim(),
      'phone': phone,
      'pass': pass,
    };
    users[key] = user;
    final p = await SharedPreferences.getInstance();
    await p.setString(_usersKey, jsonEncode(users));
    await p.setString(_currentKey, key);
    _setCurrent(key, user);
    return null;
  }

  static Future<String?> login(String email, String pass, bool remember) async {
    final key = email.trim().toLowerCase();
    final users = await _users();
    if (!users.containsKey(key)) {
      return 'No account found with this email. Please sign up first.';
    }
    final u = Map<String, dynamic>.from(users[key] as Map);
    if (u['pass'] != pass) {
      return 'Incorrect password. Please try again.';
    }
    final p = await SharedPreferences.getInstance();
    if (remember) {
      await p.setString(_currentKey, key);
    } else {
      await p.remove(_currentKey);
    }
    _setCurrent(key, u);
    return null;
  }

  static Future<bool> restore() async {
    final p = await SharedPreferences.getInstance();
    final key = p.getString(_currentKey);
    if (key == null) return false;
    final users = await _users();
    if (!users.containsKey(key)) return false;
    _setCurrent(key, Map<String, dynamic>.from(users[key] as Map));
    return true;
  }

  static Future<void> logout() async {
    final p = await SharedPreferences.getInstance();
    await p.remove(_currentKey);
    userEmail.value = '';
    userName.value = '';
    userFarm.value = '';
  }
}

// ═════════════════════════════════════════════════════════════════
//  AI INTEGRATION POINT  (for the AI team)
//  This is the ONLY place that needs to change to connect the real
//  plant-disease model. See AI_HANDOFF.md for details.
// ═════════════════════════════════════════════════════════════════
class DiagnosisResult {
  DiagnosisResult({
    required this.disease,
    required this.crop,
    required this.confidence,
    required this.treatment,
    required this.isHealthy,
  });
  final String disease; // e.g. "Tomato Late Blight"
  final String crop; // e.g. "Tomato (Solanum lycopersicum)"
  final int confidence; // 0 - 100
  final String treatment; // recommended treatment text
  final bool isHealthy; // true if the leaf is healthy
}

class AiService {
  /// Receives the leaf photo (JPEG/PNG bytes) and must return the diagnosis.
  /// Throw an Exception on failure (the UI shows an error message).
  ///
  /// TODO(AI team): replace the mock below with a real call
  /// (HTTP server or on-device TFLite).
  static Future<DiagnosisResult> diagnose(Uint8List imageBytes) async {
    // ---------- MOCK (remove when the real model is connected) ----------
    await Future.delayed(const Duration(milliseconds: 1500));
    return DiagnosisResult(
      disease: 'Tomato Early Blight',
      crop: 'Tomato (Solanum lycopersicum)',
      confidence: 94,
      treatment: 'Apply copper-based fungicide and remove infected leaves',
      isHealthy: false,
    );
    // --------------------------------------------------------------------
  }
}

// ───────────────────────── App ─────────────────────────
class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Plantiva',
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: kGreen),
        scaffoldBackgroundColor: kBg,
      ),
      builder: (ctx, child) => Container(
        color: const Color(0xFFDDE3DA),
        alignment: Alignment.center,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: child ?? const SizedBox(),
        ),
      ),
      home: const SplashPage(),
    );
  }
}

// ───────────────────────── Shared widgets ─────────────────────────
class AppCard extends StatelessWidget {
  const AppCard({
    super.key,
    required this.child,
    this.onTap,
    this.padding = const EdgeInsets.all(16),
    this.color = Colors.white,
    this.radius = 20,
  });
  final Widget child;
  final VoidCallback? onTap;
  final EdgeInsets padding;
  final Color color;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final r = BorderRadius.circular(radius);
    return Material(
      color: color,
      borderRadius: r,
      child: InkWell(
        borderRadius: r,
        onTap: onTap,
        child: Container(
          padding: padding,
          decoration: BoxDecoration(
            borderRadius: r,
            border: Border.all(color: kBorder),
          ),
          child: child,
        ),
      ),
    );
  }
}

class PrimaryButton extends StatelessWidget {
  const PrimaryButton(this.text,
      {super.key, this.icon, required this.onTap, this.outlined = false});
  final String text;
  final IconData? icon;
  final VoidCallback onTap;
  final bool outlined;

  @override
  Widget build(BuildContext context) {
    final r = BorderRadius.circular(16);
    final fg = outlined ? kGreen : Colors.white;
    return SizedBox(
      width: double.infinity,
      height: 54,
      child: Material(
        color: outlined ? Colors.white : kGreen,
        borderRadius: r,
        child: InkWell(
          borderRadius: r,
          onTap: onTap,
          child: Container(
            alignment: Alignment.center,
            decoration: BoxDecoration(
              borderRadius: r,
              border: outlined ? Border.all(color: kBorder) : null,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null && outlined) ...[
                  Icon(icon, color: fg, size: 20),
                  const SizedBox(width: 8),
                ],
                Text(text, style: ts(16, w: FontWeight.w700, c: fg)),
                if (icon != null && !outlined) ...[
                  const SizedBox(width: 8),
                  Icon(icon, color: fg, size: 20),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class Field extends StatefulWidget {
  const Field({
    super.key,
    required this.label,
    required this.hint,
    required this.icon,
    required this.controller,
    this.obscure = false,
    this.optional = false,
    this.required = false,
    this.keyboard,
    this.validator,
  });
  final String label, hint;
  final IconData icon;
  final TextEditingController controller;
  final bool obscure, optional, required;
  final TextInputType? keyboard;
  final String? Function(String?)? validator;

  @override
  State<Field> createState() => _FieldState();
}

class _FieldState extends State<Field> {
  bool hide = true;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Text(widget.label, style: ts(14, w: FontWeight.w600)),
            if (widget.required) Text(' *', style: ts(14, c: Colors.red)),
            const Spacer(),
            if (widget.optional) Text('Optional', style: ts(12, c: kGrey)),
          ]),
          const SizedBox(height: 8),
          TextFormField(
            controller: widget.controller,
            obscureText: widget.obscure && hide,
            keyboardType: widget.keyboard,
            validator: widget.validator,
            style: ts(15),
            decoration: InputDecoration(
              hintText: widget.hint,
              hintStyle: ts(14, c: const Color(0xFF9AA79D)),
              filled: true,
              fillColor: Colors.white,
              prefixIcon: Icon(widget.icon, color: kGrey, size: 21),
              suffixIcon: widget.obscure
                  ? IconButton(
                      icon: Icon(
                        hide
                            ? Icons.visibility_outlined
                            : Icons.visibility_off_outlined,
                        color: kGrey,
                      ),
                      onPressed: () => setState(() => hide = !hide),
                    )
                  : null,
              contentPadding:
                  const EdgeInsets.symmetric(vertical: 16, horizontal: 12),
              enabledBorder: ob(kBorder),
              focusedBorder: ob(kGreen),
              errorBorder: ob(Colors.red),
              focusedErrorBorder: ob(Colors.red),
            ),
          ),
        ],
      ),
    );
  }
}

class LogoBox extends StatelessWidget {
  const LogoBox({super.key, this.size = 84});
  final double size;
  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: kSoft,
          borderRadius: BorderRadius.circular(size * .28),
        ),
        child: Icon(Icons.eco, color: kGreen, size: size * .52),
      );
}

class LeafThumb extends StatelessWidget {
  const LeafThumb(
      {super.key, required this.color, this.size = 76, this.image});
  final Color color;
  final double size;
  final Uint8List? image;
  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [color, Color.lerp(color, Colors.black, .35)!],
          ),
        ),
        child: Stack(children: [
          if (image != null)
            Positioned.fill(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(16),
                child: Image.memory(image!, fit: BoxFit.cover),
              ),
            )
          else
            Center(
                child: Icon(Icons.eco,
                    color: Colors.white.withValues(alpha: .75),
                    size: size * .5)),
          Positioned(
            left: 6,
            bottom: 6,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: .9),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text('AI SCAN', style: ts(8, w: FontWeight.w800)),
            ),
          ),
        ]),
      );
}

class StatusBadge extends StatelessWidget {
  const StatusBadge(this.status, {super.key});
  final int status;
  @override
  Widget build(BuildContext context) {
    final texts = ['Needs Attention', 'Healthy', 'Treated'];
    final icons = [
      Icons.error_outline,
      Icons.check_circle_outline,
      Icons.healing_outlined
    ];
    final fg = status == 0 ? kOrange : kGreen;
    final bg = status == 0 ? kOrangeSoft : kSoft;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration:
          BoxDecoration(color: bg, borderRadius: BorderRadius.circular(20)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icons[status], size: 14, color: fg),
        const SizedBox(width: 4),
        Text(texts[status], style: ts(12, w: FontWeight.w700, c: fg)),
      ]),
    );
  }
}

// ───────────────────────── Notifications (in-app) ─────────────────────────
class AppNotif {
  AppNotif(this.id, this.kind, this.title, this.body, this.time,
      {this.read = false});
  final String id, kind, title, body;
  final DateTime time;
  bool read;

  Map<String, dynamic> toJson() => {
        'id': id,
        'k': kind,
        't': title,
        'b': body,
        'ts': time.millisecondsSinceEpoch,
        'r': read,
      };

  factory AppNotif.fromJson(Map<String, dynamic> j) => AppNotif(
        j['id'].toString(),
        j['k'].toString(),
        j['t'].toString(),
        j['b'].toString(),
        DateTime.fromMillisecondsSinceEpoch(j['ts'] as int),
        read: j['r'] == true,
      );
}

final ValueNotifier<List<AppNotif>> notifs = ValueNotifier<List<AppNotif>>([]);

/// Notifications are saved on this device, per user.
/// kind: 'scan', 'warn', 'sub', 'ok'
class Notifs {
  static String _key() => 'plantiva_notifs_${userEmail.value}';

  static Future<void> _save() async {
    final p = await SharedPreferences.getInstance();
    await p.setString(
        _key(), jsonEncode(notifs.value.map((n) => n.toJson()).toList()));
  }

  static Future<void> load() async {
    notifs.value = [];
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_key());
    if (raw == null) return;
    try {
      notifs.value = (jsonDecode(raw) as List)
          .map((e) => AppNotif.fromJson(Map<String, dynamic>.from(e)))
          .toList();
    } catch (_) {}
  }

  static Future<void> add(String kind, String title, String body) async {
    final now = DateTime.now();
    final n = AppNotif(now.microsecondsSinceEpoch.toString(), kind, title, body, now);
    notifs.value = [n, ...notifs.value].take(50).toList();
    await _save();
  }

  static Future<void> markRead(AppNotif n) async {
    n.read = true;
    notifs.value = List.of(notifs.value);
    await _save();
  }

  static Future<void> markAllRead() async {
    for (final n in notifs.value) {
      n.read = true;
    }
    notifs.value = List.of(notifs.value);
    await _save();
  }

  static Future<void> remove(AppNotif n) async {
    notifs.value = notifs.value.where((x) => x.id != n.id).toList();
    await _save();
  }

  static Future<void> clear() async {
    notifs.value = [];
    await _save();
  }
}

String timeAgo(DateTime t) {
  final d = DateTime.now().difference(t);
  if (d.inMinutes < 1) return 'Just now';
  if (d.inMinutes < 60) return '${d.inMinutes} min ago';
  if (d.inHours < 24) return '${d.inHours} h ago';
  if (d.inDays < 7) return '${d.inDays} d ago';
  return '${t.day}/${t.month}/${t.year}';
}

class BellButton extends StatelessWidget {
  const BellButton({super.key, this.color = kGreen});
  final Color color;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<AppNotif>>(
      valueListenable: notifs,
      builder: (_, list, __) {
        final unread = list.where((n) => !n.read).length;
        return IconButton(
          onPressed: () => showNotifs(context),
          icon: Stack(clipBehavior: Clip.none, children: [
            Icon(Icons.notifications_none, color: color),
            if (unread > 0)
              Positioned(
                right: -5,
                top: -5,
                child: Container(
                  constraints: const BoxConstraints(minWidth: 16, minHeight: 16),
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  decoration: BoxDecoration(
                      color: Colors.red, borderRadius: BorderRadius.circular(8)),
                  child: Text(unread > 9 ? '9+' : '$unread',
                      textAlign: TextAlign.center,
                      style: ts(10, w: FontWeight.w800, c: Colors.white)),
                ),
              ),
          ]),
        );
      },
    );
  }
}

IconData notifIcon(String kind) {
  switch (kind) {
    case 'scan':
      return Icons.document_scanner_outlined;
    case 'warn':
      return Icons.warning_amber_rounded;
    case 'sub':
      return Icons.workspace_premium_outlined;
    case 'remind':
      return Icons.alarm;
    default:
      return Icons.check_circle_outline;
  }
}

void showNotifs(BuildContext context) {
  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.white,
    shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (ctx) => ConstrainedBox(
      constraints:
          BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * .75),
      child: ValueListenableBuilder<List<AppNotif>>(
        valueListenable: notifs,
        builder: (_, list, __) => Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Row(children: [
              Text('Notifications', style: ts(18, w: FontWeight.w800)),
              const Spacer(),
              IconButton(
                tooltip: 'Notification settings',
                icon: const Icon(Icons.settings_outlined, color: kGrey),
                onPressed: () {
                  Navigator.pop(ctx);
                  go(context, const NotificationSettingsPage());
                },
              ),
              if (list.any((n) => !n.read))
                TextButton(
                  onPressed: Notifs.markAllRead,
                  child: const Text('Mark all read'),
                ),
              if (list.isNotEmpty)
                TextButton(
                  onPressed: Notifs.clear,
                  child: const Text('Clear',
                      style: TextStyle(color: Colors.red)),
                ),
            ]),
            if (list.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 40),
                child: Column(children: [
                  const Icon(Icons.notifications_off_outlined,
                      size: 40, color: kGrey),
                  const SizedBox(height: 10),
                  Text('No notifications yet', style: ts(14, c: kGrey)),
                ]),
              )
            else
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: list.length,
                  itemBuilder: (_, i) {
                    final n = list[i];
                    return Dismissible(
                      key: ValueKey(n.id),
                      direction: DismissDirection.endToStart,
                      background: Container(
                        color: const Color(0xFFFBDADA),
                        alignment: Alignment.centerRight,
                        padding: const EdgeInsets.only(right: 20),
                        child: const Icon(Icons.delete_outline, color: Colors.red),
                      ),
                      onDismissed: (_) => Notifs.remove(n),
                      child: ListTile(
                        contentPadding: EdgeInsets.zero,
                        onTap: () => Notifs.markRead(n),
                        leading: CircleAvatar(
                          backgroundColor: n.kind == 'warn' ? kOrangeSoft : kSoft,
                          child: Icon(notifIcon(n.kind),
                              color: n.kind == 'warn' ? kOrange : kGreen,
                              size: 22),
                        ),
                        title: Text(n.title,
                            style: ts(14,
                                w: n.read ? FontWeight.w600 : FontWeight.w800)),
                        subtitle: Text('${n.body}\n${timeAgo(n.time)}',
                            style: ts(12, c: kGrey)),
                        isThreeLine: true,
                        trailing: n.read
                            ? null
                            : const CircleAvatar(
                                radius: 5, backgroundColor: Colors.red),
                      ),
                    );
                  },
                ),
              ),
          ]),
        ),
      ),
    ),
  );
}

// ───────────────────────── Splash ─────────────────────────
class SplashPage extends StatefulWidget {
  const SplashPage({super.key});
  @override
  State<SplashPage> createState() => _SplashPageState();
}

class _SplashPageState extends State<SplashPage> {
  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    final loggedIn = await Auth.restore();
    await Future.delayed(const Duration(milliseconds: 1800));
    if (!mounted) return;
    Navigator.pushReplacement(
        context,
        MaterialPageRoute(
            builder: (_) => loggedIn ? const MainShell() : const LoginPage()));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Column(children: [
          Align(
            alignment: Alignment.centerLeft,
            child: Container(
              margin: const EdgeInsets.all(24),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(
                  color: Colors.white, borderRadius: BorderRadius.circular(20)),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                const CircleAvatar(radius: 4, backgroundColor: kGreen),
                const SizedBox(width: 8),
                Text('PLANTIVA', style: ts(12, w: FontWeight.w700, c: kGrey)),
              ]),
            ),
          ),
          const Spacer(),
          const LogoBox(size: 120),
          const SizedBox(height: 20),
          Text('Plantiva', style: ts(40, w: FontWeight.w800)),
          const SizedBox(height: 8),
          Text('Healthy plants, diagnosed early', style: ts(16, c: kGrey)),
          const Spacer(),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 70),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: const LinearProgressIndicator(
                  minHeight: 5, color: kGreen, backgroundColor: kSoft),
            ),
          ),
          const SizedBox(height: 50),
        ]),
      ),
    );
  }
}

// ───────────────────────── Login ─────────────────────────
class LoginPage extends StatefulWidget {
  const LoginPage({super.key});
  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final key = GlobalKey<FormState>();
  final email = TextEditingController();
  final pass = TextEditingController();
  bool remember = true;

  @override
  void dispose() {
    email.dispose();
    pass.dispose();
    super.dispose();
  }

  bool loading = false;
  String? error;

  Future<void> submit() async {
    if (loading) return;
    if (!key.currentState!.validate()) return;
    setState(() {
      loading = true;
      error = null;
    });
    final err = await Auth.login(email.text, pass.text, remember);
    if (!mounted) return;
    if (err != null) {
      setState(() {
        loading = false;
        error = err;
      });
      return;
    }
    setState(() => loading = false);
    Navigator.pushReplacement(
        context, MaterialPageRoute(builder: (_) => const MainShell()));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(children: [
              const LogoBox(size: 80),
              const SizedBox(height: 8),
              Text('PLANTIVA',
                  style: ts(12, w: FontWeight.w800, c: kGreen)),
              const SizedBox(height: 8),
              Text('Welcome Back', style: ts(32, w: FontWeight.w800)),
              const SizedBox(height: 6),
              Text('AI-Powered Detection', style: ts(15, c: kGrey)),
              const SizedBox(height: 24),
              AppCard(
                padding: const EdgeInsets.all(22),
                child: Form(
                  key: key,
                  child: Column(children: [
                    Field(
                      label: 'Email Address',
                      hint: 'agronomist@farmguard.com',
                      icon: Icons.mail_outline,
                      controller: email,
                      keyboard: TextInputType.emailAddress,
                      validator: (v) =>
                          (v == null || !v.contains('@') || !v.contains('.'))
                              ? 'Enter a valid email'
                              : null,
                    ),
                    Field(
                      label: 'Password',
                      hint: 'Enter your password',
                      icon: Icons.lock_outline,
                      controller: pass,
                      obscure: true,
                      validator: (v) => (v == null || v.length < 6)
                          ? 'At least 6 characters'
                          : null,
                    ),
                    Row(children: [
                      SizedBox(
                        width: 24,
                        height: 24,
                        child: Checkbox(
                          value: remember,
                          activeColor: kGreen,
                          onChanged: (v) => setState(() => remember = v ?? false),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text('Remember me', style: ts(13, c: kGrey)),
                      const Spacer(),
                      GestureDetector(
                        onTap: () => go(context, const ForgotPage()),
                        child: Text('Forgot password?',
                            style: ts(13, c: kGreen, w: FontWeight.w600)),
                      ),
                    ]),
                    const SizedBox(height: 22),
                    if (error != null)
                      Container(
                        width: double.infinity,
                        margin: const EdgeInsets.only(bottom: 14),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFDEDED),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFF3C6C6)),
                        ),
                        child: Row(children: [
                          const Icon(Icons.error_outline,
                              color: Color(0xFFC0504D), size: 20),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(error!,
                                style: ts(13,
                                    w: FontWeight.w600,
                                    c: const Color(0xFFC0504D))),
                          ),
                        ]),
                      ),
                    PrimaryButton(loading ? 'Please wait...' : 'Login',
                        icon: Icons.arrow_forward, onTap: submit),
                    const SizedBox(height: 18),
                    Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                      Text("Don't have an account? ", style: ts(14, c: kGrey)),
                      GestureDetector(
                        onTap: () => go(context, const SignUpPage()),
                        child: Text('Sign Up',
                            style: ts(14, w: FontWeight.w800, c: kGreen)),
                      ),
                    ]),
                  ]),
                ),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

// ───────────────────────── Forgot password ─────────────────────────
class ForgotPage extends StatefulWidget {
  const ForgotPage({super.key});
  @override
  State<ForgotPage> createState() => _ForgotPageState();
}

class _ForgotPageState extends State<ForgotPage> {
  final key = GlobalKey<FormState>();
  final email = TextEditingController();

  @override
  void dispose() {
    email.dispose();
    super.dispose();
  }

  void send() {
    if (!key.currentState!.validate()) return;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Link sent'),
        content: Text('We sent a reset link to ${email.text.trim()}'),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
              Navigator.pop(context);
            },
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(children: [
            Align(
              alignment: Alignment.centerLeft,
              child: IconButton.filled(
                style: IconButton.styleFrom(
                    backgroundColor: Colors.white, foregroundColor: kGreen),
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.arrow_back),
              ),
            ),
            const SizedBox(height: 10),
            const LogoBox(size: 92),
            const SizedBox(height: 20),
            Text('Forgot Password?', style: ts(28, w: FontWeight.w800)),
            const SizedBox(height: 10),
            Text(
              "Enter your registered email address and we'll send you a secure verification link to reset your password.",
              textAlign: TextAlign.center,
              style: ts(15, c: kGrey),
            ),
            const SizedBox(height: 22),
            AppCard(
              padding: const EdgeInsets.all(22),
              child: Form(
                key: key,
                child: Column(children: [
                  Field(
                    label: 'Account Email',
                    hint: 'agronomist@farmguard.com',
                    icon: Icons.mail_outline,
                    controller: email,
                    keyboard: TextInputType.emailAddress,
                    validator: (v) =>
                        (v == null || !v.contains('@') || !v.contains('.'))
                            ? 'Enter a valid email'
                            : null,
                  ),
                  Row(children: [
                    const Icon(Icons.info_outline, size: 16, color: kGreen),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                          "We'll verify your credentials against registered regional farm networks.",
                          style: ts(12, c: kGrey)),
                    ),
                  ]),
                  const SizedBox(height: 18),
                  PrimaryButton('Send Reset Link',
                      icon: Icons.arrow_forward, onTap: send),
                  const SizedBox(height: 12),
                  PrimaryButton('Back to Login',
                      icon: Icons.arrow_back,
                      outlined: true,
                      onTap: () => Navigator.pop(context)),
                ]),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

// ───────────────────────── Sign up ─────────────────────────
class SignUpPage extends StatefulWidget {
  const SignUpPage({super.key});
  @override
  State<SignUpPage> createState() => _SignUpPageState();
}

class _SignUpPageState extends State<SignUpPage> {
  final key = GlobalKey<FormState>();
  final name = TextEditingController();
  final farm = TextEditingController();
  final email = TextEditingController();
  final phone = TextEditingController();
  final pass = TextEditingController();
  final confirm = TextEditingController();
  bool agree = false;
  String code = '+20 (EG)';

  @override
  void initState() {
    super.initState();
    pass.addListener(() {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    name.dispose();
    farm.dispose();
    email.dispose();
    phone.dispose();
    pass.dispose();
    confirm.dispose();
    super.dispose();
  }

  Future<void> submit() async {
    if (!key.currentState!.validate()) return;
    if (!agree) {
      toast(context, 'Please accept the Terms of Service and Privacy Policy');
      return;
    }
    final err = await Auth.register(
      name: name.text,
      farm: farm.text,
      email: email.text,
      phone: '$code ${phone.text.trim()}',
      pass: pass.text,
    );
    if (!mounted) return;
    if (err != null) {
      toast(context, err);
      return;
    }
    Navigator.pushAndRemoveUntil(context,
        MaterialPageRoute(builder: (_) => const MainShell()), (r) => false);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: kBg,
        surfaceTintColor: kBg,
        title: const Text('Create Account'),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () => Navigator.pop(context),
        ),
        actions: [
          Container(
            margin: const EdgeInsets.only(right: 16),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
                color: kSoft, borderRadius: BorderRadius.circular(20)),
            child: Text('Plantiva', style: ts(13, w: FontWeight.w700, c: kGreen)),
          ),
        ],
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: AppCard(
            padding: const EdgeInsets.all(20),
            child: Form(
              key: key,
              child: Column(children: [
                Field(
                  label: 'Full Name',
                  hint: 'Ahmed Hassan',
                  icon: Icons.person_outline,
                  controller: name,
                  required: true,
                  validator: (v) =>
                      (v == null || v.trim().isEmpty) ? 'Enter your name' : null,
                ),
                Field(
                  label: 'Farm / Organization Name',
                  hint: 'Green Delta Farms',
                  icon: Icons.agriculture,
                  controller: farm,
                  optional: true,
                ),
                Field(
                  label: 'Email Address',
                  hint: 'agronomist@farm.com',
                  icon: Icons.mail_outline,
                  controller: email,
                  required: true,
                  keyboard: TextInputType.emailAddress,
                  validator: (v) =>
                      (v == null || !v.contains('@') || !v.contains('.'))
                          ? 'Enter a valid email'
                          : null,
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Text('Phone Number', style: ts(14, w: FontWeight.w600)),
                      Text(' *', style: ts(14, c: Colors.red)),
                    ]),
                  ),
                ),
                Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Container(
                    height: 54,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                        color: kSoft, borderRadius: BorderRadius.circular(14)),
                    child: DropdownButtonHideUnderline(
                      child: DropdownButton<String>(
                        value: code,
                        style: ts(14),
                        items: ['+20 (EG)', '+966 (SA)', '+971 (AE)', '+1 (US)']
                            .map((e) =>
                                DropdownMenuItem(value: e, child: Text(e)))
                            .toList(),
                        onChanged: (v) => setState(() => code = v ?? code),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TextFormField(
                      controller: phone,
                      keyboardType: TextInputType.phone,
                      style: ts(15),
                      validator: (v) => (v == null || v.trim().length < 7)
                          ? 'Enter a valid phone'
                          : null,
                      decoration: InputDecoration(
                        hintText: '101 234 5678',
                        filled: true,
                        fillColor: Colors.white,
                        prefixIcon:
                            const Icon(Icons.phone_outlined, color: kGrey),
                        contentPadding:
                            const EdgeInsets.symmetric(vertical: 16),
                        enabledBorder: ob(kBorder),
                        focusedBorder: ob(kGreen),
                        errorBorder: ob(Colors.red),
                        focusedErrorBorder: ob(Colors.red),
                      ),
                    ),
                  ),
                ]),
                const SizedBox(height: 14),
                Field(
                  label: 'Password',
                  hint: 'Letters, numbers and @ #',
                  icon: Icons.lock_outline,
                  controller: pass,
                  obscure: true,
                  required: true,
                  validator: passwordError,
                ),
                PasswordRules(pass.text),
                Field(
                  label: 'Confirm Password',
                  hint: 'Re-enter password',
                  icon: Icons.lock_reset,
                  controller: confirm,
                  obscure: true,
                  required: true,
                  validator: (v) =>
                      v != pass.text ? 'Passwords do not match' : null,
                ),
                Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  SizedBox(
                    width: 24,
                    height: 24,
                    child: Checkbox(
                      value: agree,
                      activeColor: kGreen,
                      onChanged: (v) => setState(() => agree = v ?? false),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text.rich(TextSpan(
                      style: ts(13, c: kGrey),
                      children: [
                        const TextSpan(text: 'I agree to the '),
                        TextSpan(
                            text: 'Terms of Service',
                            style: ts(13, w: FontWeight.w700, c: kGreen)),
                        const TextSpan(text: ' and acknowledge the '),
                        TextSpan(
                            text: 'Privacy Policy',
                            style: ts(13, w: FontWeight.w700, c: kGreen)),
                        const TextSpan(text: '.'),
                      ],
                    )),
                  ),
                ]),
                const SizedBox(height: 20),
                PrimaryButton('Create Account',
                    icon: Icons.arrow_forward, onTap: submit),
                const SizedBox(height: 16),
                Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Text('Already have an account? ', style: ts(14, c: kGrey)),
                  GestureDetector(
                    onTap: () => Navigator.pop(context),
                    child: Text('Log In',
                        style: ts(14, w: FontWeight.w800, c: kGreen)),
                  ),
                ]),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

// ───────────────────────── Main shell + bottom nav ─────────────────────────
class MainShell extends StatefulWidget {
  const MainShell({super.key});
  @override
  State<MainShell> createState() => _MainShellState();
}

class _MainShellState extends State<MainShell> {
  int i = 0;
  void goTab(int v) => setState(() => i = v);
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _boot();
    _timer = Timer.periodic(const Duration(seconds: 20), (_) {
      _checkReminders();
      maybeWeatherAlert(weather.value);
      _refreshWeather();
    });
  }

  Future<void> _boot() async {
    await Subscription.load();
    await Notifs.load();
    await NotifSettings.load();
    await Reminders.load();
    await _checkReminders();
    loadWeather();
  }

  void _refreshWeather() {
    final t = weatherLoadedAt;
    if (t != null &&
        DateTime.now().difference(t) > const Duration(hours: 3)) {
      loadWeather();
    }
  }

  Future<void> _checkReminders() async {
    final due = await Reminders.checkDue();
    if (!mounted || due.isEmpty) return;
    toast(context, 'Reminder: ${due.last.title}');
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: IndexedStack(index: i, children: [
          HomePage(onGo: goTab),
          DetectorPage(onGo: goTab, active: i == 1),
          HistoryPage(onGo: goTab),
          const DashboardPage(),
          ProfilePage(onGo: goTab),
        ]),
      ),
      floatingActionButton: i == 1
          ? null
          : FloatingActionButton(
              backgroundColor: kGreen,
              foregroundColor: Colors.white,
              tooltip: 'Plantiva Assistant',
              onPressed: () => go(context, const ChatPage()),
              child: const Icon(Icons.smart_toy_outlined),
            ),
      bottomNavigationBar: NavBar(index: i, onTap: goTab),
    );
  }
}

class NavBar extends StatelessWidget {
  const NavBar({super.key, required this.index, required this.onTap});
  final int index;
  final void Function(int) onTap;

  @override
  Widget build(BuildContext context) {
    const icons = [
      Icons.home_outlined,
      Icons.document_scanner_outlined,
      Icons.history,
      Icons.bar_chart_rounded,
      Icons.account_circle_outlined,
    ];
    const labels = ['Home', 'Detector', 'History', 'Dashboard', 'Profile'];
    return Container(
      decoration: const BoxDecoration(
        color: Colors.white,
        border: Border(top: BorderSide(color: kBorder)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
          child: Row(children: [
            for (int n = 0; n < 5; n++)
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => onTap(n),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    margin: const EdgeInsets.symmetric(horizontal: 3),
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    decoration: BoxDecoration(
                      color: n == index ? kGreen : Colors.transparent,
                      borderRadius: BorderRadius.circular(28),
                    ),
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Icon(icons[n],
                          size: 24, color: n == index ? Colors.white : kGrey),
                      const SizedBox(height: 3),
                      Text(labels[n],
                          style: ts(11,
                              w: FontWeight.w700,
                              c: n == index ? Colors.white : kGrey)),
                    ]),
                  ),
                ),
              ),
          ]),
        ),
      ),
    );
  }
}

// ───────────────────────── Home ─────────────────────────
class HomePage extends StatelessWidget {
  const HomePage({super.key, required this.onGo});
  final void Function(int) onGo;

  Widget quick(IconData i, String t, String s, VoidCallback onTap) => AppCard(
        onTap: onTap,
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
                color: kSoft, borderRadius: BorderRadius.circular(14)),
            child: Icon(i, color: kGreen, size: 24),
          ),
          const SizedBox(height: 12),
          Text(t, style: ts(16, w: FontWeight.w800)),
          const SizedBox(height: 2),
          Text(s, style: ts(12, c: kGrey, w: FontWeight.w600)),
        ]),
      );

  Widget stat(String v, String l) => Expanded(
        child: AppCard(
          padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 8),
          child: Column(children: [
            Text(v, style: ts(22, w: FontWeight.w800)),
            const SizedBox(height: 4),
            Text(l,
                textAlign: TextAlign.center,
                style: ts(12, w: FontWeight.w600, c: kGrey)),
          ]),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return Column(children: [
      Container(
        color: Colors.white,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(children: [
          const LogoBox(size: 34),
          const SizedBox(width: 10),
          Text('Plantiva', style: ts(20, w: FontWeight.w800)),
          const Spacer(),
          IconButton(
            tooltip: 'Nearby supplies',
            icon: const Icon(Icons.map_outlined, color: kGreen),
            onPressed: () => go(context, const MapPage()),
          ),
          const BellButton(),
        ]),
      ),
      Expanded(
        child: ListView(padding: const EdgeInsets.all(16), children: [
          AppCard(
            padding: const EdgeInsets.all(12),
            child: Row(children: [
              const CircleAvatar(
                radius: 24,
                backgroundColor: kSoft,
                child: Icon(Icons.person, color: kGreen),
              ),
              const SizedBox(width: 12),
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Good morning,', style: ts(13, c: kGrey)),
                ValueListenableBuilder<String>(
                  valueListenable: userName,
                  builder: (_, n, __) => Text(n, style: ts(18, w: FontWeight.w800)),
                ),
              ]),
            ]),
          ),
          const SizedBox(height: 16),
          const WeatherCard(),
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
                color: kSoft, borderRadius: BorderRadius.circular(20)),
            child: Stack(children: [
              Positioned(
                right: -10,
                top: -10,
                child: Icon(Icons.eco,
                    size: 110, color: kGreen.withValues(alpha: .18)),
              ),
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Plant Disease Detection', style: ts(22, w: FontWeight.w800)),
                const SizedBox(height: 8),
                Padding(
                  padding: const EdgeInsets.only(right: 40),
                  child: Text(
                      'Detect plant diseases quickly using AI and get treatment recommendations.',
                      style: ts(14, c: kGrey)),
                ),
              ]),
            ]),
          ),
          const SizedBox(height: 16),
          Row(children: [
            stat('95%', 'Accuracy'),
            const SizedBox(width: 10),
            stat('50+', 'Diseases'),
            const SizedBox(width: 10),
            stat('10K+', 'Farmers Helped'),
          ]),
          const SizedBox(height: 22),
          Row(children: [
            Text('Recent Detection', style: ts(20, w: FontWeight.w800)),
            const Spacer(),
            GestureDetector(
              onTap: () => onGo(2),
              child: Row(children: [
                Text('View Log', style: ts(13, w: FontWeight.w700, c: kGreen)),
                const SizedBox(width: 4),
                const Icon(Icons.arrow_forward, size: 16, color: kGreen),
              ]),
            ),
          ]),
          const SizedBox(height: 12),
          ValueListenableBuilder<List<Scan>>(
            valueListenable: scans,
            builder: (_, list, __) {
              if (list.isEmpty) return const SizedBox();
              final s = list.first;
              return AppCard(
                onTap: () => go(context, DetailPage(scan: s)),
                child: Column(children: [
                  Row(children: [
                    LeafThumb(color: s.color, image: s.image),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(children: [
                              StatusBadge(s.status),
                              const Spacer(),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 8, vertical: 4),
                                decoration: BoxDecoration(
                                    color: kSoft,
                                    borderRadius: BorderRadius.circular(12)),
                                child: Text('${s.conf}% Match',
                                    style: ts(11, w: FontWeight.w700, c: kGreen)),
                              ),
                            ]),
                            const SizedBox(height: 6),
                            Text(s.title, style: ts(17, w: FontWeight.w800)),
                            const SizedBox(height: 2),
                            Row(children: [
                              const Icon(Icons.schedule, size: 14, color: kGrey),
                              const SizedBox(width: 4),
                              Text(s.time, style: ts(12, c: kGrey)),
                            ]),
                          ]),
                    ),
                  ]),
                  const Divider(height: 22),
                  Row(children: [
                    const Icon(Icons.medical_services_outlined,
                        size: 16, color: kGreen),
                    const SizedBox(width: 8),
                    Expanded(
                        child: Text(s.advice,
                            style: ts(13, w: FontWeight.w700, c: kGrey))),
                    const Icon(Icons.chevron_right, color: kGrey),
                  ]),
                ]),
              );
            },
          ),
          const SizedBox(height: 22),
          Text('Quick Access', style: ts(20, w: FontWeight.w800)),
          const SizedBox(height: 12),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Expanded(
                child: quick(Icons.document_scanner_outlined, 'Disease Detector',
                    'Instant leaf diagnostics', () => onGo(1))),
            const SizedBox(width: 12),
            Expanded(
                child: quick(Icons.history, 'Diagnosis History',
                    'Past field records', () => onGo(2))),
          ]),
          const SizedBox(height: 12),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Expanded(
                child: quick(Icons.alarm, 'Reminders', 'Sprays & follow-ups',
                    () => go(context, const RemindersPage()))),
            const SizedBox(width: 12),
            Expanded(
                child: quick(Icons.cloud_outlined, 'Weather',
                    'Disease risk forecast',
                    () => go(context, const WeatherPage()))),
          ]),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: quick(Icons.manage_accounts_outlined, 'Account & Profile',
                'Manage settings & profile', () => onGo(4)),
          ),
          const SizedBox(height: 10),
        ]),
      ),
    ]);
  }
}

// ───────────────────────── Detector ─────────────────────────
class DetectorPage extends StatefulWidget {
  const DetectorPage({super.key, required this.onGo, this.active = false});
  final void Function(int) onGo;
  final bool active; // true while the Detector tab is open
  @override
  State<DetectorPage> createState() => _DetectorPageState();
}

class _DetectorPageState extends State<DetectorPage>
    with WidgetsBindingObserver {
  bool flash = false;
  bool front = false;
  bool scanning = false;
  int zoom = 1;

  // ── Live camera ──
  CameraController? cam;
  List<CameraDescription> cams = [];
  int camIndex = 0;
  bool cameraPicked = false;
  bool camReady = false;
  bool initializing = false;
  String? camError;
  double minZoom = 1, maxZoom = 1;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.active) startCamera();
  }

  @override
  void didUpdateWidget(covariant DetectorPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) {
      startCamera();
    } else if (!widget.active && oldWidget.active) {
      stopCamera();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      stopCamera();
    } else if (state == AppLifecycleState.resumed && widget.active) {
      startCamera();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    cam?.dispose();
    super.dispose();
  }

  Future<void> startCamera() async {
    if (initializing || cam != null) return;
    initializing = true;
    if (mounted) setState(() => camError = null);
    try {
      if (cams.isEmpty) cams = await availableCameras();
      if (cams.isEmpty) {
        if (mounted) setState(() => camError = 'No camera found on this device.');
        initializing = false;
        return;
      }
      if (!cameraPicked) {
        final back =
            cams.indexWhere((c) => c.lensDirection == CameraLensDirection.back);
        camIndex = back >= 0 ? back : 0;
        cameraPicked = true;
      }
      final c = CameraController(cams[camIndex], ResolutionPreset.high,
          enableAudio: false, imageFormatGroup: ImageFormatGroup.jpeg);
      await c.initialize();
      if (!mounted || !widget.active) {
        await c.dispose();
        initializing = false;
        return;
      }
      try {
        minZoom = await c.getMinZoomLevel();
        maxZoom = await c.getMaxZoomLevel();
      } catch (_) {
        minZoom = 1;
        maxZoom = 1;
      }
      try {
        await c.setFlashMode(flash ? FlashMode.torch : FlashMode.off);
      } catch (_) {}
      setState(() {
        cam = c;
        camReady = true;
        zoom = 1;
      });
    } on CameraException catch (e) {
      final code = e.code.toLowerCase();
      if (mounted) {
        setState(() => camError = (code.contains('access') ||
                code.contains('permission'))
            ? 'Camera permission denied. Allow camera access, then tap Retry.'
            : 'Could not start the camera (${e.code}).');
      }
    } catch (_) {
      if (mounted) setState(() => camError = 'Could not start the camera.');
    }
    initializing = false;
  }

  Future<void> stopCamera() async {
    final c = cam;
    cam = null;
    camReady = false;
    if (mounted) setState(() {});
    try {
      await c?.dispose();
    } catch (_) {}
  }

  Future<void> flipCamera() async {
    if (cams.length < 2) {
      toast(context, 'Only one camera is available');
      return;
    }
    camIndex = (camIndex + 1) % cams.length;
    await stopCamera();
    await startCamera();
  }

  Future<void> toggleFlash() async {
    final next = !flash;
    try {
      await cam?.setFlashMode(next ? FlashMode.torch : FlashMode.off);
    } catch (_) {
      if (mounted) toast(context, 'Flash is not available on this camera');
      return;
    }
    if (!mounted) return;
    setState(() => flash = next);
    toast(context, next ? 'Flash on' : 'Flash off');
  }

  Future<void> setZoom(int z) async {
    setState(() => zoom = z);
    try {
      await cam?.setZoomLevel(z.toDouble().clamp(minZoom, maxZoom).toDouble());
    } catch (_) {}
  }

  /// Takes a photo with the live camera, then sends it for diagnosis.
  Future<void> capture() async {
    if (scanning) return;
    if (cam == null || !camReady) {
      toast(context, 'The camera is not ready yet');
      return;
    }
    if (!await canScan()) return;
    try {
      final XFile f = await cam!.takePicture();
      final bytes = await f.readAsBytes();
      if (!mounted) return;
      await pick(ImageSource.camera, bytes: bytes);
    } catch (_) {
      if (mounted) toast(context, 'Could not take the photo. Please try again.');
    }
  }

  Widget cameraView() {
    if (camError != null) {
      return Container(
        color: const Color(0xFF16261B),
        padding: const EdgeInsets.all(24),
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          const Icon(Icons.videocam_off_outlined, color: Colors.white70, size: 46),
          const SizedBox(height: 12),
          Text(camError!,
              textAlign: TextAlign.center,
              style: ts(14, c: Colors.white, w: FontWeight.w600)),
          const SizedBox(height: 14),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: kGreen),
            onPressed: startCamera,
            child: const Text('Retry'),
          ),
          const SizedBox(height: 8),
          Text('You can also use the Gallery button below.',
              textAlign: TextAlign.center, style: ts(12, c: Colors.white70)),
        ]),
      );
    }
    if (!camReady || cam == null) {
      return const Center(child: CircularProgressIndicator(color: Colors.white));
    }
    return Center(child: CameraPreview(cam!));
  }

  /// The first diagnosis is free. After that a subscription is required.
  Future<bool> canScan() async {
    if (userPlan.value != 'free') return true;
    if (await FreeScans.used() < kFreeScans) return true;
    if (!mounted) return false;
    if (userPending.value.isNotEmpty) {
      toast(context,
          'Your payment is under review. We will activate your plan soon.');
      return false;
    }
    final paid = await Navigator.push<bool>(
        context,
        MaterialPageRoute(
            builder: (_) => const PaywallPage(limitReached: true)));
    if (!mounted) return false;
    if (paid != true) {
      if (userPending.value.isEmpty) {
        toast(context, 'Subscribe to keep diagnosing your plants');
      }
      return false;
    }
    return true;
  }

  Future<void> pick(ImageSource source, {Uint8List? bytes}) async {
    if (scanning) return;
    if (!await canScan()) return;
    try {
      Uint8List? data = bytes;
      if (data == null) {
        final XFile? file = await ImagePicker()
            .pickImage(source: source, imageQuality: 85, maxWidth: 1600);
        if (file == null) return;
        data = await file.readAsBytes();
      }
      final imgBytes = data;
      if (!mounted) return;
      setState(() => scanning = true);
      final r = await AiService.diagnose(imgBytes);
      if (!mounted) return;
      final s = Scan(
        r.disease,
        r.crop,
        r.confidence,
        'Just now',
        r.isHealthy ? 1 : 0,
        r.treatment,
        r.isHealthy ? const Color(0xFF6F8F6A) : const Color(0xFF7A8F4A),
        image: imgBytes,
      );
      setState(() => scanning = false);
      if (userPlan.value == 'free') await FreeScans.increment();
      scans.value = [s, ...scans.value];
      Notifs.add('scan', 'Diagnosis ready',
          '${s.title} detected with ${s.conf}% confidence.');
      if (s.status == 0) {
        Notifs.add('warn', 'Action needed',
            'Review the treatment plan for ${s.title}.');
      }
      go(context, DetailPage(scan: s));
    } catch (e) {
      if (!mounted) return;
      setState(() => scanning = false);
      toast(context, 'Could not analyze the image. Please try again.');
    }
  }

  Widget zoomBtn(int z) => GestureDetector(
        onTap: () => setZoom(z),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          decoration: BoxDecoration(
            color: zoom == z ? kGreen : Colors.transparent,
            borderRadius: BorderRadius.circular(20),
          ),
          child: Text('${z}x',
              style: ts(13, w: FontWeight.w800, c: zoom == z ? Colors.white : kDark)),
        ),
      );

  Widget chip(Widget child) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: .92),
            borderRadius: BorderRadius.circular(18)),
        child: child,
      );

  Widget tip(IconData i, String t, String s) => Container(
        width: 220,
        margin: const EdgeInsets.only(right: 10),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: kBorder)),
        child: Row(children: [
          Icon(i, color: kGreen),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(t, style: ts(13, w: FontWeight.w700)),
                  Text(s, style: ts(11, c: kGrey)),
                ]),
          ),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    return Column(children: [
      Container(
        color: Colors.white,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(children: [
          IconButton(
              icon: const Icon(Icons.arrow_back),
              onPressed: () => widget.onGo(0)),
          const LogoBox(size: 30),
          const SizedBox(width: 8),
          Text('Plantiva', style: ts(19, w: FontWeight.w800)),
          const Spacer(),
          IconButton(
            icon: Icon(flash ? Icons.flash_on : Icons.flash_off, color: kGrey),
            onPressed: toggleFlash,
          ),
          IconButton(
            icon: const Icon(Icons.help_outline, color: kGrey),
            onPressed: () => showDialog(
              context: context,
              builder: (ctx) => AlertDialog(
                title: const Text('How to scan'),
                content: const Text(
                    '1. Hold the phone steady.\n2. Frame the affected leaf.\n3. Use natural light.\n4. Tap the green button.'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('Got it'))
                ],
              ),
            ),
          ),
        ]),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
          decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: kBorder)),
          child: Text(
            'Steady frame • Target affected foliage • Clear natural light',
            textAlign: TextAlign.center,
            style: ts(12, c: kGrey),
          ),
        ),
      ),
      Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(28),
            child: Container(
              color: Colors.black,
              child: Stack(children: [
                Positioned.fill(child: cameraView()),
                if (camReady)
                  Center(
                    child: IgnorePointer(
                      child: Container(
                        width: 230,
                        height: 230,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(
                              color: Colors.white.withValues(alpha: .75),
                              width: 1.5),
                        ),
                      ),
                    ),
                  ),
                if (camReady)
                  Positioned(
                    top: 14,
                    left: 14,
                    right: 14,
                    child: Center(
                      child: chip(Text('Place the leaf inside the frame',
                          style: ts(11, c: kGrey))),
                    ),
                  ),
                if (camReady && maxZoom >= 2)
                  Positioned(
                    bottom: 16,
                    left: 0,
                    right: 0,
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.all(4),
                        decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: .92),
                            borderRadius: BorderRadius.circular(24)),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          zoomBtn(1),
                          zoomBtn(2),
                        ]),
                      ),
                    ),
                  ),
                if (scanning)
                  Positioned.fill(
                    child: Container(
                      color: Colors.black.withValues(alpha: .6),
                      child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const CircularProgressIndicator(color: Colors.white),
                            const SizedBox(height: 14),
                            Text('Analyzing leaf...',
                                style: ts(15, w: FontWeight.w700, c: Colors.white)),
                          ]),
                    ),
                  ),
              ]),
            ),
          ),
        ),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(24),
              border: Border.all(color: kBorder)),
          child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
            GestureDetector(
              onTap: () => pick(ImageSource.gallery),
              child: Container(
                width: 70,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                    color: kSoft, borderRadius: BorderRadius.circular(16)),
                child: Column(children: [
                  const Icon(Icons.photo_library_outlined, color: kGreen),
                  Text('Gallery', style: ts(11, c: kGrey)),
                ]),
              ),
            ),
            GestureDetector(
              onTap: capture,
              child: Container(
                padding: const EdgeInsets.all(7),
                decoration: const BoxDecoration(
                    color: kSoft, shape: BoxShape.circle),
                child: Container(
                  width: 64,
                  height: 64,
                  decoration: const BoxDecoration(
                      color: kGreen, shape: BoxShape.circle),
                  child: const Icon(Icons.document_scanner_outlined,
                      color: Colors.white, size: 30),
                ),
              ),
            ),
            GestureDetector(
              onTap: flipCamera,
              child: Container(
                width: 70,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                    color: kSoft, borderRadius: BorderRadius.circular(16)),
                child: Column(children: [
                  const Icon(Icons.flip_camera_android_outlined, color: kGreen),
                  Text('Flip', style: ts(11, c: kGrey)),
                ]),
              ),
            ),
          ]),
        ),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const Icon(Icons.lightbulb, size: 16, color: kGreen),
            const SizedBox(width: 6),
            Text('Scouting Diagnostic Tips', style: ts(14, w: FontWeight.w800)),
          ]),
          const SizedBox(height: 8),
          SizedBox(
            height: 60,
            child: ListView(scrollDirection: Axis.horizontal, children: [
              tip(Icons.center_focus_strong_outlined, 'Focus on lesion borders',
                  'Captures pathogen margins'),
              tip(Icons.wb_sunny_outlined, 'Avoid direct lens glare',
                  'Shield harsh sunlight'),
            ]),
          ),
        ]),
      ),
    ]);
  }
}

// ───────────────────────── Scan detail ─────────────────────────
class DetailPage extends StatelessWidget {
  const DetailPage({super.key, required this.scan});
  final Scan scan;

  Widget info(IconData i, String t, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(children: [
          Icon(i, size: 18, color: kGreen),
          const SizedBox(width: 10),
          Text(t, style: ts(13, c: kGrey)),
          const Spacer(),
          Flexible(
              child: Text(v,
                  textAlign: TextAlign.right,
                  style: ts(13, w: FontWeight.w700))),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: kBg,
        surfaceTintColor: kBg,
        title: const Text('Diagnosis Result'),
      ),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Container(
          height: 200,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(24),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [scan.color, Color.lerp(scan.color, Colors.black, .4)!],
            ),
          ),
          child: scan.image != null
              ? ClipRRect(
                  borderRadius: BorderRadius.circular(24),
                  child: Image.memory(scan.image!,
                      fit: BoxFit.cover, width: double.infinity, height: 200),
                )
              : Icon(Icons.eco,
                  size: 110, color: Colors.white.withValues(alpha: .7)),
        ),
        const SizedBox(height: 16),
        Row(children: [
          Expanded(child: Text(scan.title, style: ts(24, w: FontWeight.w800))),
          StatusBadge(scan.status),
        ]),
        const SizedBox(height: 4),
        Text(scan.sub, style: ts(14, c: kGrey)),
        const SizedBox(height: 16),
        AppCard(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Text('AI Confidence', style: ts(14, w: FontWeight.w700)),
              const Spacer(),
              Text('${scan.conf}%',
                  style: ts(16, w: FontWeight.w800, c: kGreen)),
            ]),
            const SizedBox(height: 10),
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: LinearProgressIndicator(
                  value: scan.conf / 100,
                  minHeight: 10,
                  color: kGreen,
                  backgroundColor: kSoft),
            ),
            const SizedBox(height: 10),
            info(Icons.schedule, 'Scanned', scan.time),
            info(Icons.grass, 'Crop', scan.sub),
          ]),
        ),
        const SizedBox(height: 12),
        AppCard(
          color: kOrangeSoft,
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Icon(Icons.medical_services_outlined, color: kOrange),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Recommended treatment',
                        style: ts(13, w: FontWeight.w800, c: kOrange)),
                    const SizedBox(height: 4),
                    Text(scan.advice, style: ts(14, w: FontWeight.w600)),
                  ]),
            ),
          ]),
        ),
        const SizedBox(height: 20),
        PrimaryButton('Find supplies nearby',
            icon: Icons.map_outlined,
            onTap: () => go(context, const MapPage())),
        const SizedBox(height: 14),
        AppCard(
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              const Icon(Icons.alarm, color: kGreen),
              const SizedBox(width: 8),
              Text('Set a reminder', style: ts(16, w: FontWeight.w800)),
            ]),
            const SizedBox(height: 4),
            Text('Pick what to be reminded about, then choose the date and time.',
                style: ts(12, c: kGrey)),
            const SizedBox(height: 10),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final k in ['spray', 'water', 'scan', 'other'])
                ActionChip(
                  backgroundColor: kSoft,
                  side: BorderSide.none,
                  avatar: Icon(kindIcon(k), size: 16, color: kGreen),
                  label: Text(k == 'other' ? 'Custom' : kindLabel(k),
                      style: ts(12, w: FontWeight.w700, c: kGreen)),
                  onPressed: () {
                    final base = DateTime.now()
                        .add(Duration(days: k == 'scan' ? 3 : 1));
                    showAddReminder(context,
                        title: k == 'other'
                            ? ''
                            : '${kindLabel(k)}: ${scan.title}',
                        kind: k,
                        when: DateTime(base.year, base.month, base.day, 8, 0));
                  },
                ),
            ]),
          ]),
        ),
        if (scan.status == 0) ...[
          const SizedBox(height: 12),
          PrimaryButton('Mark as Treated',
              icon: Icons.check_circle_outline,
              outlined: true, onTap: () {
            scan.status = 2;
            scans.value = List.of(scans.value);
            Notifs.add('ok', 'Marked as treated',
                '${scan.title} was marked as treated.');
            toast(context, 'Marked as treated');
            Navigator.pop(context);
          }),
        ],
      ]),
    );
  }
}

// ───────────────────────── History ─────────────────────────
class HistoryPage extends StatefulWidget {
  const HistoryPage({super.key, required this.onGo});
  final void Function(int) onGo;
  @override
  State<HistoryPage> createState() => _HistoryPageState();
}

class _HistoryPageState extends State<HistoryPage> {
  final search = TextEditingController();
  int filter = 0; // 0 all, 1 healthy, 2 attention, 3 treated
  String q = '';

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  Widget statCard(String t, String v, String s, Color c) => Expanded(
        child: AppCard(
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 8),
          child: Column(children: [
            Text(t, style: ts(12, w: FontWeight.w700, c: c)),
            Text(v, style: ts(28, w: FontWeight.w800, c: c)),
            Text(s, style: ts(11, w: FontWeight.w700, c: c)),
          ]),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<Scan>>(
      valueListenable: scans,
      builder: (_, all, __) {
        int count(int st) => all.where((s) => s.status == st).length;
        final healthy = count(1), attention = count(0), treated = count(2);
        String pct(int n) =>
            all.isEmpty ? '0' : (n * 100 / all.length).toStringAsFixed(1);

        final statusFor = [null, 1, 0, 2];
        final list = all.where((s) {
          final okFilter = filter == 0 || s.status == statusFor[filter];
          final okQuery = q.isEmpty ||
              s.title.toLowerCase().contains(q) ||
              s.sub.toLowerCase().contains(q);
          return okFilter && okQuery;
        }).toList();

        final chips = [
          ['All', all.length],
          ['Healthy', healthy],
          ['Attention', attention],
          ['Treated', treated],
        ];

        return Column(children: [
          Container(
            color: kBg,
            padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
            child: Row(children: [
              IconButton(
                  icon: const Icon(Icons.arrow_back),
                  onPressed: () => widget.onGo(0)),
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('PlantGuard AI', style: ts(12, c: kGrey)),
                Text('Detection History', style: ts(20, w: FontWeight.w800)),
              ]),
              const Spacer(),
              const BellButton(color: kGrey),
            ]),
          ),
          Expanded(
            child: ListView(padding: const EdgeInsets.all(16), children: [
              Row(children: [
                statCard('Total Scans', '${all.length}', 'All Fields', kDark),
                const SizedBox(width: 10),
                statCard('Healthy', '$healthy', '${pct(healthy)}%', kGreen),
                const SizedBox(width: 10),
                statCard('Diseased', '$attention', '${pct(attention)}%', kOrange),
              ]),
              const SizedBox(height: 14),
              TextField(
                controller: search,
                onChanged: (v) => setState(() => q = v.trim().toLowerCase()),
                decoration: InputDecoration(
                  hintText: 'Search by crop or disease name...',
                  hintStyle: ts(14, c: kGrey),
                  filled: true,
                  fillColor: Colors.white,
                  prefixIcon: const Icon(Icons.search, color: kGrey),
                  suffixIcon: q.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.cancel_outlined, color: kGrey),
                          onPressed: () {
                            search.clear();
                            setState(() => q = '');
                          },
                        ),
                  enabledBorder: ob(kBorder),
                  focusedBorder: ob(kGreen),
                ),
              ),
              const SizedBox(height: 12),
              SizedBox(
                height: 44,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: chips.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 8),
                  itemBuilder: (_, n) {
                    final sel = filter == n;
                    return GestureDetector(
                      onTap: () => setState(() => filter = n),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: sel ? kGreen : kSoft,
                          borderRadius: BorderRadius.circular(22),
                        ),
                        child: Text('${chips[n][0]}  ${chips[n][1]}',
                            style: ts(14,
                                w: FontWeight.w700,
                                c: sel ? Colors.white : kDark)),
                      ),
                    );
                  },
                ),
              ),
              const SizedBox(height: 16),
              Row(children: [
                Text('LATEST SCOUTING TELEMETRY',
                    style: ts(12, w: FontWeight.w700, c: kGrey)),
                const Spacer(),
                GestureDetector(
                  onTap: () => toast(context, 'Exporting ${list.length} records...'),
                  child: Text('Batch Export',
                      style: ts(12, w: FontWeight.w800, c: kGreen)),
                ),
              ]),
              const SizedBox(height: 10),
              if (list.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(40),
                  child: Center(
                      child: Text('No results found', style: ts(14, c: kGrey))),
                ),
              for (final s in list)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: AppCard(
                    onTap: () => go(context, DetailPage(scan: s)),
                    child: Row(children: [
                      LeafThumb(color: s.color, size: 72, image: s.image),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(s.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: ts(16, w: FontWeight.w800)),
                              const SizedBox(height: 4),
                              StatusBadge(s.status),
                              const SizedBox(height: 4),
                              Text(s.sub,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: ts(12, c: kGrey)),
                              const SizedBox(height: 6),
                              Row(children: [
                                const Icon(Icons.verified_outlined,
                                    size: 14, color: kGreen),
                                const SizedBox(width: 4),
                                Text('${s.conf}%',
                                    style: ts(12, w: FontWeight.w700, c: kGreen)),
                                const SizedBox(width: 10),
                                const Icon(Icons.schedule, size: 14, color: kGrey),
                                const SizedBox(width: 4),
                                Expanded(
                                    child: Text(s.time,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: ts(12, c: kGrey))),
                              ]),
                            ]),
                      ),
                      const Icon(Icons.chevron_right, color: kGrey),
                    ]),
                  ),
                ),
            ]),
          ),
        ]);
      },
    );
  }
}

// ───────────────────────── Dashboard ─────────────────────────
class DashboardPage extends StatefulWidget {
  const DashboardPage({super.key});
  @override
  State<DashboardPage> createState() => _DashboardPageState();
}

class _DashboardPageState extends State<DashboardPage> {
  int farm = 0;
  int bar = 3;
  final farms = ['Olive & Tomato Farm - Sector 4', 'Citrus Orchard - Sector 2'];
  final totals = ['142', '87'];
  final health = ['92%', '85%'];
  final patho = ['3', '5'];
  final cover = ['18.5', '11.2'];
  final vals = [16, 22, 18, 34, 25, 15, 12];
  final days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

  Widget tile(String label, String value, IconData i, Widget bottom,
          {Color iconColor = kGreen, Color iconBg = kSoft}) =>
      Expanded(
        child: AppCard(
          padding: const EdgeInsets.all(14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(child: Text(label, style: ts(13, c: kGrey))),
              Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(
                    color: iconBg, borderRadius: BorderRadius.circular(10)),
                child: Icon(i, size: 18, color: iconColor),
              ),
            ]),
            const SizedBox(height: 8),
            Text(value, style: ts(28, w: FontWeight.w800)),
            bottom,
          ]),
        ),
      );

  Widget legend(Color c, String t, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(children: [
          CircleAvatar(radius: 5, backgroundColor: c),
          const SizedBox(width: 8),
          Expanded(child: Text(t, style: ts(13, c: kGrey))),
          Text(v, style: ts(13, w: FontWeight.w700)),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    final maxV = 34.0;
    return Column(children: [
      Container(
        color: Colors.white,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(children: [
          const LogoBox(size: 34),
          const SizedBox(width: 10),
          Text('Plantiva', style: ts(20, w: FontWeight.w800)),
          const Spacer(),
          const BellButton(),
        ]),
      ),
      Expanded(
        child: ListView(padding: const EdgeInsets.all(16), children: [
          ValueListenableBuilder<String>(
            valueListenable: userName,
            builder: (_, n, __) => Text('Welcome back, ${n.split(' ').first}',
                style: ts(14, c: kGrey)),
          ),
          Text('Farm Analytics', style: ts(30, w: FontWeight.w800)),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: kBorder)),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<int>(
                isExpanded: true,
                value: farm,
                icon: const Icon(Icons.keyboard_arrow_down),
                items: [
                  for (int n = 0; n < farms.length; n++)
                    DropdownMenuItem(
                      value: n,
                      child: Row(children: [
                        const Icon(Icons.agriculture, color: kGreen),
                        const SizedBox(width: 10),
                        Flexible(
                            child: Text(farms[n],
                                overflow: TextOverflow.ellipsis,
                                style: ts(15, w: FontWeight.w700))),
                      ]),
                    ),
                ],
                onChanged: (v) => setState(() => farm = v ?? 0),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Row(children: [
            tile('Total Scans', totals[farm], Icons.document_scanner_outlined,
                Row(children: [
                  const Icon(Icons.trending_up, size: 14, color: kGreen),
                  const SizedBox(width: 4),
                  Text('+12% this month',
                      style: ts(11, w: FontWeight.w700, c: kGreen)),
                ])),
            const SizedBox(width: 12),
            tile('Health Index', health[farm], Icons.eco_outlined,
                Container(
                  margin: const EdgeInsets.only(top: 4),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                      color: kSoft, borderRadius: BorderRadius.circular(10)),
                  child: Text('Optimal status',
                      style: ts(11, w: FontWeight.w700, c: kGreen)),
                )),
          ]),
          const SizedBox(height: 12),
          Row(children: [
            tile('Pathologies', patho[farm], Icons.bug_report_outlined,
                Text('Under treatment',
                    style: ts(12, w: FontWeight.w700, c: kOrange)),
                iconColor: kOrange,
                iconBg: kOrangeSoft),
            const SizedBox(width: 12),
            tile('Coverage', '${cover[farm]} Ha', Icons.grid_view,
                Text('Monitored zone', style: ts(12, w: FontWeight.w600, c: kGrey))),
          ]),
          const SizedBox(height: 14),
          ClipRRect(
            borderRadius: BorderRadius.circular(20),
            child: Container(
              color: kOrangeSoft,
              child: IntrinsicHeight(
                child: Row(children: [
                  Container(width: 5, color: kOrange),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(children: [
                              Text('AGRONOMIST RECOMMENDATION',
                                  style: ts(11, w: FontWeight.w800, c: kOrange)),
                              const Spacer(),
                              Text('Today', style: ts(11, c: kGrey)),
                            ]),
                            const SizedBox(height: 8),
                            Text(
                                'Humidity elevated in Sector B. Preventative copper treatment suggested within 48h.',
                                style: ts(15, w: FontWeight.w600)),
                            const SizedBox(height: 8),
                            GestureDetector(
                              onTap: () => showDialog(
                                context: context,
                                builder: (ctx) => AlertDialog(
                                  title: const Text('Dosage Protocol'),
                                  content: const Text(
                                      'Copper fungicide 50WP: 2.5 g per liter of water.\nSpray in early morning or evening.\nRepeat after 7–10 days if humidity stays high.'),
                                  actions: [
                                    TextButton(
                                        onPressed: () => Navigator.pop(ctx),
                                        child: const Text('Close'))
                                  ],
                                ),
                              ),
                              child: Row(mainAxisSize: MainAxisSize.min, children: [
                                Text('Review Dosage Protocol',
                                    style: ts(13, w: FontWeight.w800, c: kGreen)),
                                const SizedBox(width: 4),
                                const Icon(Icons.arrow_forward,
                                    size: 15, color: kGreen),
                              ]),
                            ),
                          ]),
                    ),
                  ),
                ]),
              ),
            ),
          ),
          const SizedBox(height: 14),
          AppCard(
            padding: const EdgeInsets.all(16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Expanded(
                    child: Text('Weekly Scanning Activity',
                        style: ts(17, w: FontWeight.w800))),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                      color: kSoft, borderRadius: BorderRadius.circular(12)),
                  child: Text('${days[bar]} (${vals[bar]})',
                      style: ts(11, w: FontWeight.w800, c: kGreen)),
                ),
              ]),
              Text('Tap a bar to see details', style: ts(12, c: kGrey)),
              const SizedBox(height: 14),
              SizedBox(
                height: 170,
                child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      for (int n = 0; n < 7; n++)
                        Expanded(
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => setState(() => bar = n),
                            child: Column(
                                mainAxisAlignment: MainAxisAlignment.end,
                                children: [
                                  AnimatedContainer(
                                    duration: const Duration(milliseconds: 250),
                                    margin: const EdgeInsets.symmetric(
                                        horizontal: 6),
                                    height: 110 * vals[n] / maxV,
                                    decoration: BoxDecoration(
                                      color: n == bar ? kGreen : kSoft,
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  Text('${vals[n]}',
                                      style: ts(12,
                                          w: n == bar
                                              ? FontWeight.w800
                                              : FontWeight.w500,
                                          c: n == bar ? kDark : kGrey)),
                                  Text(days[n],
                                      style: ts(12,
                                          w: n == bar
                                              ? FontWeight.w800
                                              : FontWeight.w500,
                                          c: n == bar ? kDark : kGrey)),
                                ]),
                          ),
                        ),
                    ]),
              ),
            ]),
          ),
          const SizedBox(height: 14),
          AppCard(
            padding: const EdgeInsets.all(16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Expanded(
                    child: Text('Pathogen Distribution',
                        style: ts(17, w: FontWeight.w800))),
                Text('Past 30 Days', style: ts(12, c: kGrey)),
              ]),
              const SizedBox(height: 14),
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: SizedBox(
                  height: 10,
                  child: Row(children: [
                    Expanded(flex: 45, child: Container(color: kGreen)),
                    Expanded(flex: 30, child: Container(color: kSoft)),
                    Expanded(flex: 15, child: Container(color: kOrange)),
                    Expanded(
                        flex: 10,
                        child: Container(color: const Color(0xFFDCCBB8))),
                  ]),
                ),
              ),
              const SizedBox(height: 10),
              legend(kGreen, 'Late Blight', '45%'),
              legend(const Color(0xFFB9D3B6), 'Powdery Mildew', '30%'),
              legend(kOrange, 'Leaf Spot', '15%'),
              legend(const Color(0xFFDCCBB8), 'Other', '10%'),
            ]),
          ),
          const SizedBox(height: 14),
          AppCard(
            padding: const EdgeInsets.all(16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Expanded(
                    child: Text('Crop Health Ratio',
                        style: ts(17, w: FontWeight.w800))),
                Text('Sector 4 Overall',
                    style: ts(12, w: FontWeight.w700, c: kGreen)),
              ]),
              const SizedBox(height: 14),
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: SizedBox(
                  height: 12,
                  child: Row(children: [
                    Expanded(flex: 78, child: Container(color: kGreen)),
                    Expanded(
                        flex: 22,
                        child: Container(color: const Color(0xFFFBDADA))),
                  ]),
                ),
              ),
              const SizedBox(height: 12),
              Row(children: [
                const CircleAvatar(radius: 5, backgroundColor: kGreen),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Healthy Canopy',
                            style: ts(13, w: FontWeight.w700)),
                        Text('14.4 Hectares (78%)', style: ts(12, c: kGrey)),
                      ]),
                ),
                Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  Text('Diseased / Warning',
                      style: ts(13, w: FontWeight.w700, c: Colors.red)),
                  Text('4.1 Hectares (22%)', style: ts(12, c: kGrey)),
                ]),
              ]),
            ]),
          ),
          const SizedBox(height: 10),
        ]),
      ),
    ]);
  }
}

// ───────────────────────── Profile ─────────────────────────
class ProfilePage extends StatelessWidget {
  const ProfilePage({super.key, required this.onGo});
  final void Function(int) onGo;

  Widget telemetry(String badge, IconData i, String label, String value,
          String sub) =>
      Expanded(
        child: AppCard(
          padding: const EdgeInsets.all(14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                    color: kSoft, borderRadius: BorderRadius.circular(14)),
                child: Icon(i, color: kGreen),
              ),
              const Spacer(),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                    color: kSoft, borderRadius: BorderRadius.circular(12)),
                child: Text(badge, style: ts(10, w: FontWeight.w800, c: kGreen)),
              ),
            ]),
            const SizedBox(height: 10),
            Text(label, style: ts(13, c: kGrey)),
            Text(value, style: ts(32, w: FontWeight.w800)),
            Text(sub, style: ts(12, c: kGrey)),
          ]),
        ),
      );

  Widget detail(IconData i, String l, String v, String s, {Color? sc}) =>
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(i, size: 15, color: kGrey),
            const SizedBox(width: 4),
            Flexible(child: Text(l, style: ts(12, c: kGrey))),
          ]),
          const SizedBox(height: 4),
          Text(v, style: ts(16, w: FontWeight.w800)),
          Text(s, style: ts(11, c: sc ?? kGrey, w: sc == null ? FontWeight.w500 : FontWeight.w700)),
        ]),
      );

  void editName(BuildContext context) {
    final c = TextEditingController(text: userName.value);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Edit name'),
        content: TextField(controller: c, autofocus: true),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          TextButton(
            onPressed: () {
              if (c.text.trim().isNotEmpty) userName.value = c.text.trim();
              Navigator.pop(ctx);
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  void logout(BuildContext context) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Log out'),
        content: const Text('Are you sure you want to log out?'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
              Auth.logout();
              Navigator.pushAndRemoveUntil(
                  context,
                  MaterialPageRoute(builder: (_) => const LoginPage()),
                  (r) => false);
            },
            child: const Text('Log Out', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
        child: Row(children: [
          IconButton(
              icon: const Icon(Icons.arrow_back), onPressed: () => onGo(0)),
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Account', style: ts(12, c: kGrey)),
            Text('Profile', style: ts(20, w: FontWeight.w800)),
          ]),
          const Spacer(),
          IconButton(
              icon: const Icon(Icons.edit_outlined),
              onPressed: () => editName(context)),
        ]),
      ),
      Expanded(
        child: ListView(padding: const EdgeInsets.all(16), children: [
          AppCard(
            padding: const EdgeInsets.all(20),
            child: Column(children: [
              Container(
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: kGreen, width: 3)),
                child: const CircleAvatar(
                  radius: 50,
                  backgroundColor: kSoft,
                  child: Icon(Icons.person, size: 56, color: kGreen),
                ),
              ),
              const SizedBox(height: 12),
              ValueListenableBuilder<String>(
                valueListenable: userName,
                builder: (_, n, __) => Text(n, style: ts(26, w: FontWeight.w800)),
              ),
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                    color: kSoft, borderRadius: BorderRadius.circular(20)),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.verified_outlined, size: 16, color: kGreen),
                  const SizedBox(width: 6),
                  Text('Lead Agronomist & Farm Owner',
                      style: ts(12, w: FontWeight.w700, c: kGreen)),
                ]),
              ),
              const SizedBox(height: 10),
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                const Icon(Icons.mail_outline, size: 15, color: kGrey),
                const SizedBox(width: 6),
                ValueListenableBuilder<String>(
                  valueListenable: userEmail,
                  builder: (_, e, __) => Text(e, style: ts(13, c: kGrey)),
                ),
              ]),
              const SizedBox(height: 4),
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                const Icon(Icons.location_on_outlined, size: 15, color: kGrey),
                const SizedBox(width: 6),
                Flexible(
                  child: ValueListenableBuilder<String>(
                    valueListenable: userFarm,
                    builder: (_, f, __) => Text(
                        f.isEmpty ? 'Farm not added yet' : f,
                        textAlign: TextAlign.center,
                        style: ts(13, c: kGrey)),
                  ),
                ),
              ]),
            ]),
          ),
          const SizedBox(height: 18),
          Row(children: [
            const Icon(Icons.show_chart, color: kGreen),
            const SizedBox(width: 8),
            Text('Diagnostic Telemetry', style: ts(17, w: FontWeight.w800)),
            const Spacer(),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                  color: kSoft, borderRadius: BorderRadius.circular(12)),
              child: Text('Season 2024', style: ts(11, c: kGrey)),
            ),
          ]),
          const SizedBox(height: 10),
          Row(children: [
            telemetry('+12% mo', Icons.document_scanner_outlined, 'Total Scans',
                '142', 'In-field optical logs'),
            const SizedBox(width: 12),
            telemetry('98.2% Acc.', Icons.biotech_outlined, 'Diagnoses Saved',
                '48', '31 Healthy • 17 Treated'),
          ]),
          const SizedBox(height: 12),
          AppCard(
            padding: const EdgeInsets.all(14),
            child: Row(children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                    color: kSoft, borderRadius: BorderRadius.circular(14)),
                child: const Icon(Icons.shield_outlined, color: kGreen),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Field Pathogen Shield',
                          style: ts(15, w: FontWeight.w800)),
                      Text('Early blight & leaf spot mitigation active',
                          style: ts(12, c: kGrey)),
                    ]),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                    color: kSoft, borderRadius: BorderRadius.circular(14)),
                child: Text('Protected', style: ts(12, w: FontWeight.w800)),
              ),
            ]),
          ),
          const SizedBox(height: 12),
          AppCard(
            padding: const EdgeInsets.all(16),
            child: Column(children: [
              Row(children: [
                const Icon(Icons.agriculture, color: kGreen),
                const SizedBox(width: 8),
                Expanded(
                    child: Text('Farm & Agronomy Profile',
                        style: ts(16, w: FontWeight.w800))),
                GestureDetector(
                  onTap: () => toast(context, 'Farm details coming soon'),
                  child: Text('Details ›',
                      style: ts(13, w: FontWeight.w700, c: kGreen)),
                ),
              ]),
              const Divider(height: 24),
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                detail(Icons.straighten, 'Farm Size', '18.5 Hectares',
                    '4 Active Quadrants'),
                detail(Icons.grass, 'Primary Crops', 'Tomato & Olive',
                    'S. lycopersicum, O. europaea'),
              ]),
              const SizedBox(height: 16),
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                detail(Icons.sensors, 'Diagnostic Node', 'Sensor Pro v2.4',
                    'Sync: 12 min ago',
                    sc: kGreen),
                detail(Icons.calendar_today_outlined, 'Member Since',
                    'March 2023', 'Grower Tier Pro'),
              ]),
            ]),
          ),
          const SizedBox(height: 14),
          const SubscriptionCard(),
          const SizedBox(height: 12),
          AppCard(
            onTap: () => go(context, const NotificationSettingsPage()),
            padding: const EdgeInsets.all(14),
            child: Row(children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                    color: kSoft, borderRadius: BorderRadius.circular(14)),
                child: const Icon(Icons.notifications_active_outlined,
                    color: kGreen),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Notification settings',
                          style: ts(15, w: FontWeight.w800)),
                      Text('Choose when you get alerts and reminders',
                          style: ts(12, c: kGrey)),
                    ]),
              ),
              const Icon(Icons.chevron_right, color: kGrey),
            ]),
          ),
          const SizedBox(height: 14),
          Material(
            color: const Color(0xFFFDEDED),
            borderRadius: BorderRadius.circular(20),
            child: InkWell(
              borderRadius: BorderRadius.circular(20),
              onTap: () => logout(context),
              child: Container(
                height: 56,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: const Color(0xFFF3C6C6)),
                ),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.logout, color: Color(0xFFC0504D)),
                  const SizedBox(width: 8),
                  Text('Log Out',
                      style: ts(17, w: FontWeight.w700, c: const Color(0xFFC0504D))),
                ]),
              ),
            ),
          ),
          const SizedBox(height: 10),
        ]),
      ),
    ]);
  }
}

// ───────────────────────── Map (real map) ─────────────────────────
const String kOsmTiles = 'https://tile.openstreetmap.org/{z}/{x}/{y}.png';
const String kSatTiles =
    'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}';
final LatLng kDefaultCenter = LatLng(30.1915, 31.3070); // Shibin El Qanater

/// Paste your Google Places API key between the quotes to get REAL shops.
/// Leave it empty to use free OpenStreetMap data (few shops in Egypt).
/// Do NOT share this key with anyone or upload it to GitHub.
const String kGooglePlacesKey = '';

class Store {
  Store({
    required this.name,
    required this.type,
    required this.cat,
    required this.pos,
    this.km = 0,
    this.phone,
    this.hours,
    this.website,
    this.address,
    this.rating,
    this.reviews,
    this.openNow,
    this.sample = false,
  });
  final String name, type;
  final int cat; // 0 treatments, 1 fertilizers, 2 seeds & tools
  final LatLng pos;
  double km;
  final String? phone, hours, website, address;
  final double? rating;
  final int? reviews;
  final bool? openNow;
  final bool sample;
}

/// Finds real shops from OpenStreetMap (free, no API key).
/// To use Google Places later, replace `nearby` only.
class PlacesService {
  static const _url = 'https://overpass-api.de/api/interpreter';
  static const _types = ['Plant Treatments', 'Fertilizers', 'Seeds & Tools'];

  static Future<List<Store>> nearby(LatLng c, {int radius = 10000}) async {
    if (kGooglePlacesKey.isNotEmpty) return googleNearby(c, radius: radius);
    return osmNearby(c, radius: radius);
  }

  // One search per category, so we know what each shop sells.
  static const _gQueries = [
    'مبيدات زراعية', // 0 treatments
    'أسمدة زراعية', // 1 fertilizers
    'بذور ومستلزمات زراعية', // 2 seeds & tools
  ];

  static Future<List<Store>> googleNearby(LatLng c,
      {int radius = 10000}) async {
    final byId = <String, Store>{};
    for (int cat = 0; cat < _gQueries.length; cat++) {
      final res = await http
          .post(
            Uri.parse('https://places.googleapis.com/v1/places:searchText'),
            headers: {
              'Content-Type': 'application/json',
              'X-Goog-Api-Key': kGooglePlacesKey,
              'X-Goog-FieldMask':
                  'places.id,places.displayName,places.location,places.formattedAddress,places.nationalPhoneNumber,places.rating,places.userRatingCount,places.currentOpeningHours,places.websiteUri',
            },
            body: jsonEncode({
              'textQuery': _gQueries[cat],
              'languageCode': 'ar',
              'maxResultCount': 20,
              'locationBias': {
                'circle': {
                  'center': {'latitude': c.latitude, 'longitude': c.longitude},
                  'radius': radius.toDouble(),
                }
              },
            }),
          )
          .timeout(const Duration(seconds: 20));
      if (res.statusCode != 200) {
        throw Exception('Google ${res.statusCode}: ${res.body}');
      }
      final data =
          jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      for (final e in (data['places'] as List? ?? [])) {
        final m = e as Map<String, dynamic>;
        final id = (m['id'] ?? '').toString();
        if (id.isEmpty || byId.containsKey(id)) continue;
        final loc = m['location'] as Map<String, dynamic>?;
        final lat = loc?['latitude'] as num?;
        final lng = loc?['longitude'] as num?;
        if (lat == null || lng == null) continue;
        final dn = m['displayName'] as Map<String, dynamic>?;
        final oh = m['currentOpeningHours'] as Map<String, dynamic>?;
        byId[id] = Store(
          name: (dn?['text'] ?? 'Unnamed shop').toString(),
          type: _types[cat],
          cat: cat,
          pos: LatLng(lat.toDouble(), lng.toDouble()),
          phone: m['nationalPhoneNumber']?.toString(),
          website: m['websiteUri']?.toString(),
          address: m['formattedAddress']?.toString(),
          rating: (m['rating'] as num?)?.toDouble(),
          reviews: (m['userRatingCount'] as num?)?.toInt(),
          openNow: oh?['openNow'] as bool?,
        );
      }
    }
    return byId.values.toList();
  }

  static Future<List<Store>> osmNearby(LatLng c, {int radius = 10000}) async {
    final q = '[out:json][timeout:25];'
        'nwr["shop"~"^(agrarian|garden_centre|farm)\$"]'
        '(around:$radius,${c.latitude},${c.longitude});'
        'out center 80;';
    final res = await http
        .post(Uri.parse(_url), body: {'data': q})
        .timeout(const Duration(seconds: 30));
    if (res.statusCode != 200) throw Exception('HTTP ${res.statusCode}');
    final data = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
    final out = <Store>[];
    for (final e in (data['elements'] as List)) {
      final m = e as Map<String, dynamic>;
      final center = m['center'] as Map<String, dynamic>?;
      final lat = (m['lat'] ?? center?['lat']) as num?;
      final lon = (m['lon'] ?? center?['lon']) as num?;
      if (lat == null || lon == null) continue;
      final tags = Map<String, dynamic>.from(m['tags'] ?? {});
      final shop = (tags['shop'] ?? '').toString();
      final cat = shop == 'agrarian' ? 0 : 2;
      final name =
          (tags['name'] ?? tags['name:ar'] ?? tags['name:en'] ?? '').toString();
      out.add(Store(
        name: name.isEmpty ? 'Unnamed shop' : name,
        type: _types[cat],
        cat: cat,
        pos: LatLng(lat.toDouble(), lon.toDouble()),
        phone: (tags['phone'] ?? tags['contact:phone'])?.toString(),
        hours: tags['opening_hours']?.toString(),
        website: (tags['website'] ?? tags['contact:website'])?.toString(),
      ));
    }
    return out;
  }

  /// Shown only when OpenStreetMap has no shops (or no internet).
  static List<Store> sample(LatLng c) {
    Store s(String n, int cat, double dLat, double dLng) => Store(
          name: n,
          type: _types[cat],
          cat: cat,
          pos: LatLng(c.latitude + dLat, c.longitude + dLng),
          hours: '08:00-19:00',
          sample: true,
        );
    return [
      s('GreenCure Bio-Treatments', 0, .006, .004),
      s('Delta Agro Supplies', 0, -.010, .008),
      s('Orchard Garden Center', 1, .012, -.009),
      s('Nile Farm Shop', 2, -.007, -.012),
      s('FarmCare Pharmacy', 0, .002, .015),
    ];
  }
}

class MapPage extends StatefulWidget {
  const MapPage({super.key});
  @override
  State<MapPage> createState() => _MapPageState();
}

class _MapPageState extends State<MapPage> {
  final mapController = MapController();
  bool mapReady = false;
  LatLng? pending;
  LatLng? me;

  List<Store> all = [];
  bool loading = true;
  bool usingSample = false;
  String? note;
  bool satellite = false;

  bool mapView = true;
  int filter = 0;
  Store? selected;
  bool searching = false;
  String q = '';

  final catNames = ['All', 'Treatments', 'Fertilizers', 'Seeds & Tools'];
  final catIcons = [
    Icons.check,
    Icons.medical_services_outlined,
    Icons.science_outlined,
    Icons.spa_outlined,
  ];

  IconData iconFor(int cat) => catIcons[cat + 1];

  @override
  void initState() {
    super.initState();
    init();
  }

  @override
  void dispose() {
    mapController.dispose();
    super.dispose();
  }

  void moveTo(LatLng p, [double? zoom]) {
    if (mapReady) {
      mapController.move(p, zoom ?? mapController.camera.zoom);
    } else {
      pending = p;
    }
  }

  Future<LatLng?> locate() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        note = 'Location is turned off. Turn it on to see shops near you.';
        return null;
      }
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) {
        perm = await Geolocator.requestPermission();
      }
      if (perm == LocationPermission.denied ||
          perm == LocationPermission.deniedForever) {
        note = 'Location permission denied. Allow it to see shops near you.';
        return null;
      }
      final p = await Geolocator.getCurrentPosition();
      return LatLng(p.latitude, p.longitude);
    } catch (_) {
      note = 'Could not get your location.';
      return null;
    }
  }

  Future<void> init() async {
    final p = await locate();
    if (!mounted) return;
    if (p != null) {
      setState(() => me = p);
      moveTo(p, 14);
    }
    await loadAround(p ?? kDefaultCenter);
  }

  Future<void> loadAround(LatLng c) async {
    if (!mounted) return;
    setState(() => loading = true);
    List<Store> list;
    bool sample = false;
    String? err;
    try {
      list = await PlacesService.nearby(c);
      if (list.isEmpty) {
        list = PlacesService.sample(c);
        sample = true;
      }
    } catch (e) {
      debugPrint('Places error: $e');
      list = PlacesService.sample(c);
      sample = true;
      err = kGooglePlacesKey.isNotEmpty
          ? 'Google Places error. Check the API key, billing, and internet.'
          : 'Could not load shops. Check your internet connection.';
    }
    final origin = me ?? c;
    for (final s in list) {
      s.km = Geolocator.distanceBetween(origin.latitude, origin.longitude,
              s.pos.latitude, s.pos.longitude) /
          1000;
    }
    list.sort((a, b) => a.km.compareTo(b.km));
    if (!mounted) return;
    setState(() {
      all = list;
      usingSample = sample;
      loading = false;
      selected = null;
      if (err != null) note = err;
    });
  }

  void select(Store s) {
    setState(() => selected = s);
    moveTo(s.pos);
  }

  Future<void> openUrl(String url) async {
    try {
      final ok = await launchUrl(Uri.parse(url),
          mode: LaunchMode.externalApplication);
      if (!ok && mounted) toast(context, 'Could not open the link');
    } catch (_) {
      if (mounted) toast(context, 'Could not open the link');
    }
  }

  Widget circleBtn(IconData i, VoidCallback onTap) => Material(
        color: kSoft,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(width: 44, height: 44, child: Icon(i, color: kGreen)),
        ),
      );

  Widget mapTool(IconData i, VoidCallback onTap) => Material(
        color: Colors.white,
        elevation: 2,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(width: 44, height: 44, child: Icon(i, color: kGreen)),
        ),
      );

  void showStore(Store s) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.name),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(s.type, style: ts(13, c: kGrey)),
            const SizedBox(height: 10),
            Text('Distance: ${s.km.toStringAsFixed(1)} km'),
            if (s.address != null) Text('Address: ${s.address}'),
            if (s.rating != null)
              Text('Rating: ${s.rating} (${s.reviews ?? 0} reviews)'),
            Text('Hours: ${s.hours ?? 'Not listed'}'),
            Text('Phone: ${s.phone ?? 'Not listed'}'),
            if (s.website != null) Text('Website: ${s.website}'),
            if (s.sample) ...[
              const SizedBox(height: 10),
              Text('Sample data (no real shops were found).',
                  style: ts(12, c: kOrange, w: FontWeight.w700)),
            ],
          ],
        ),
        actions: [
          if (s.website != null)
            TextButton(
              onPressed: () {
                Navigator.pop(ctx);
                final w = s.website!;
                openUrl(w.startsWith('http') ? w : 'https://$w');
              },
              child: const Text('Open website'),
            ),
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
        ],
      ),
    );
  }

  Widget storeCard(Store s) => Container(
        padding: const EdgeInsets.fromLTRB(18, 10, 18, 18),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
          boxShadow: [
            BoxShadow(color: Colors.black.withValues(alpha: .12), blurRadius: 16)
          ],
        ),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(
            width: 44,
            height: 4,
            margin: const EdgeInsets.only(bottom: 12),
            decoration: BoxDecoration(
                color: const Color(0xFFDCCBB8),
                borderRadius: BorderRadius.circular(4)),
          ),
          Row(children: [
            Expanded(
                child: Text(s.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ts(19, w: FontWeight.w800))),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                  color: kSoft, borderRadius: BorderRadius.circular(18)),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.navigation_outlined, size: 15, color: kGreen),
                const SizedBox(width: 4),
                Text('${s.km.toStringAsFixed(1)} km',
                    style: ts(12, w: FontWeight.w800, c: kGreen)),
              ]),
            ),
          ]),
          Align(
              alignment: Alignment.centerLeft,
              child: Text(s.type, style: ts(13, c: kGrey))),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: Wrap(spacing: 8, runSpacing: 6, children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                    color: kSoft, borderRadius: BorderRadius.circular(14)),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.schedule, size: 14, color: kGreen),
                  const SizedBox(width: 6),
                  Text(
                      s.openNow != null
                          ? (s.openNow! ? 'Open now' : 'Closed')
                          : (s.hours ?? 'Hours not listed'),
                      style: ts(12, w: FontWeight.w700)),
                ]),
              ),
              if (s.rating != null)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                      color: kSoft, borderRadius: BorderRadius.circular(14)),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    const Icon(Icons.star, size: 14, color: Color(0xFFE0A93B)),
                    const SizedBox(width: 4),
                    Text('${s.rating} (${s.reviews ?? 0})',
                        style: ts(12, w: FontWeight.w700)),
                  ]),
                ),
              if (s.sample)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                      color: kOrangeSoft,
                      borderRadius: BorderRadius.circular(14)),
                  child: Text('Sample data',
                      style: ts(12, w: FontWeight.w700, c: kOrange)),
                ),
            ]),
          ),
          const SizedBox(height: 12),
          Row(children: [
            SizedBox(
              width: 54,
              height: 50,
              child: Material(
                color: kSoft,
                borderRadius: BorderRadius.circular(14),
                child: InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: () {
                    if (s.phone == null) {
                      toast(context, 'No phone number listed for this shop');
                    } else {
                      openUrl('tel:${s.phone!.replaceAll(' ', '')}');
                    }
                  },
                  child: const Icon(Icons.phone, color: kGreen),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: SizedBox(
                height: 50,
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                      foregroundColor: kDark,
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14))),
                  onPressed: () => showStore(s),
                  child: Text('View Store', style: ts(15, w: FontWeight.w700)),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: SizedBox(
                height: 50,
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                      backgroundColor: kGreen,
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14))),
                  onPressed: () => openUrl(
                      'https://www.google.com/maps/dir/?api=1&destination=${s.pos.latitude},${s.pos.longitude}'),
                  icon: const Icon(Icons.directions, size: 20),
                  label: Text('Directions',
                      style: ts(14, w: FontWeight.w700, c: Colors.white)),
                ),
              ),
            ),
          ]),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    final visible = all.where((s) {
      final okCat = filter == 0 || s.cat == filter - 1;
      final okQ = q.isEmpty ||
          s.name.toLowerCase().contains(q) ||
          s.type.toLowerCase().contains(q);
      return okCat && okQ;
    }).toList();
    final sel = (selected != null && visible.contains(selected))
        ? selected
        : (visible.isEmpty ? null : visible.first);

    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
            child: searching
                ? Row(children: [
                    circleBtn(Icons.arrow_back, () => setState(() {
                          searching = false;
                          q = '';
                        })),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        autofocus: true,
                        onChanged: (v) =>
                            setState(() => q = v.trim().toLowerCase()),
                        decoration: InputDecoration(
                          hintText: 'Search shops...',
                          filled: true,
                          fillColor: kSoft,
                          contentPadding:
                              const EdgeInsets.symmetric(horizontal: 16),
                          border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(24),
                              borderSide: BorderSide.none),
                        ),
                      ),
                    ),
                  ])
                : Row(children: [
                    circleBtn(Icons.arrow_back, () => Navigator.pop(context)),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('Nearby Plant Supplies',
                                style: ts(19, w: FontWeight.w800)),
                            Text('Treatments & agro-fertilizers',
                                style: ts(12, c: kGrey)),
                          ]),
                    ),
                    circleBtn(
                        Icons.search, () => setState(() => searching = true)),
                    const SizedBox(width: 8),
                    circleBtn(Icons.layers_outlined, () {
                      setState(() => satellite = !satellite);
                      toast(context,
                          satellite ? 'Satellite view' : 'Standard view');
                    }),
                  ]),
          ),
          Container(
            margin: const EdgeInsets.symmetric(horizontal: 14),
            padding: const EdgeInsets.all(4),
            decoration: BoxDecoration(
                color: kSoft, borderRadius: BorderRadius.circular(18)),
            child: Row(children: [
              for (final v in [true, false])
                Expanded(
                  child: GestureDetector(
                    onTap: () => setState(() => mapView = v),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 200),
                      padding: const EdgeInsets.symmetric(vertical: 11),
                      decoration: BoxDecoration(
                        color: mapView == v ? Colors.white : Colors.transparent,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(v ? Icons.map_outlined : Icons.list,
                                size: 20, color: kGreen),
                            const SizedBox(width: 6),
                            Text(v ? 'Map View' : 'List View (${visible.length})',
                                style: ts(14, w: FontWeight.w700, c: kGreen)),
                          ]),
                    ),
                  ),
                ),
            ]),
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 42,
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              scrollDirection: Axis.horizontal,
              itemCount: catNames.length,
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (_, n) {
                final on = filter == n;
                final cnt = n == 0
                    ? all.length
                    : all.where((s) => s.cat == n - 1).length;
                return GestureDetector(
                  onTap: () => setState(() => filter = n),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    decoration: BoxDecoration(
                      color: on ? kGreen : kSoft,
                      borderRadius: BorderRadius.circular(22),
                    ),
                    child: Row(children: [
                      Icon(catIcons[n],
                          size: 18, color: on ? Colors.white : kGreen),
                      const SizedBox(width: 6),
                      Text(n == 0 ? 'All ($cnt)' : '${catNames[n]} ($cnt)',
                          style: ts(14,
                              w: FontWeight.w700,
                              c: on ? Colors.white : kGreen)),
                    ]),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 8),
          if (loading) const LinearProgressIndicator(minHeight: 3, color: kGreen),
          Expanded(
            child: mapView
                ? LayoutBuilder(builder: (ctx, cs) {
                    final h = cs.maxHeight;
                    final banner = usingSample
                        ? 'No real shops found nearby, showing sample shops.'
                        : note;
                    return Stack(children: [
                      Positioned.fill(
                        child: FlutterMap(
                          mapController: mapController,
                          options: MapOptions(
                            initialCenter: me ?? kDefaultCenter,
                            initialZoom: 13,
                            minZoom: 3,
                            maxZoom: 18,
                            onMapReady: () {
                              mapReady = true;
                              if (pending != null) {
                                mapController.move(pending!, 14);
                                pending = null;
                              }
                            },
                          ),
                          children: [
                            TileLayer(
                              key: ValueKey(satellite),
                              urlTemplate: satellite ? kSatTiles : kOsmTiles,
                              userAgentPackageName: 'com.example.plantiva',
                            ),
                            MarkerLayer(markers: [
                              if (me != null)
                                Marker(
                                  point: me!,
                                  width: 44,
                                  height: 44,
                                  child: Container(
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF2F80ED)
                                          .withValues(alpha: .25),
                                      shape: BoxShape.circle,
                                    ),
                                    child: Center(
                                      child: Container(
                                        width: 18,
                                        height: 18,
                                        decoration: BoxDecoration(
                                          color: const Color(0xFF2F80ED),
                                          shape: BoxShape.circle,
                                          border: Border.all(
                                              color: Colors.white, width: 3),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              for (final s in visible)
                                Marker(
                                  point: s.pos,
                                  width: s == sel ? 58 : 46,
                                  height: s == sel ? 58 : 46,
                                  child: GestureDetector(
                                    onTap: () => select(s),
                                    child: Container(
                                      decoration: BoxDecoration(
                                        color: kGreen,
                                        shape: BoxShape.circle,
                                        border: Border.all(
                                            color: Colors.white,
                                            width: s == sel ? 3 : 2),
                                        boxShadow: [
                                          BoxShadow(
                                              color: Colors.black
                                                  .withValues(alpha: .25),
                                              blurRadius: 6)
                                        ],
                                      ),
                                      child: Icon(iconFor(s.cat),
                                          color: Colors.white,
                                          size: s == sel ? 26 : 20),
                                    ),
                                  ),
                                ),
                            ]),
                          ],
                        ),
                      ),
                      Positioned(
                        top: 10,
                        left: 0,
                        right: 0,
                        child: Center(
                          child: GestureDetector(
                            onTap: () {
                              if (!mapReady) return;
                              loadAround(mapController.camera.center);
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 16, vertical: 10),
                              decoration: BoxDecoration(
                                  color: Colors.white,
                                  borderRadius: BorderRadius.circular(22),
                                  boxShadow: [
                                    BoxShadow(
                                        color:
                                            Colors.black.withValues(alpha: .12),
                                        blurRadius: 8)
                                  ]),
                              child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(Icons.refresh,
                                        color: kGreen, size: 20),
                                    const SizedBox(width: 8),
                                    Text('Search this area',
                                        style: ts(13, w: FontWeight.w700)),
                                  ]),
                            ),
                          ),
                        ),
                      ),
                      if (banner != null)
                        Positioned(
                          top: 58,
                          left: 12,
                          right: 70,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 8),
                            decoration: BoxDecoration(
                                color: kOrangeSoft,
                                borderRadius: BorderRadius.circular(12)),
                            child: Text(banner,
                                style: ts(12, w: FontWeight.w600, c: kOrange)),
                          ),
                        ),
                      Positioned(
                        left: 8,
                        top: 10,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 3),
                          color: Colors.white.withValues(alpha: .75),
                          child: Text(
                              satellite ? '© Esri' : '© OpenStreetMap',
                              style: ts(9, c: kGrey)),
                        ),
                      ),
                      Positioned(
                        right: 12,
                        top: 60,
                        child: Column(children: [
                          mapTool(Icons.explore_outlined, () {
                            if (mapReady) mapController.rotate(0);
                          }),
                          const SizedBox(height: 10),
                          mapTool(Icons.my_location, () async {
                            final p = await locate();
                            if (!mounted) return;
                            if (p == null) {
                              setState(() {});
                              toast(context, note ?? 'Could not get your location');
                              return;
                            }
                            setState(() {
                              me = p;
                              note = null;
                            });
                            moveTo(p, 15);
                          }),
                          const SizedBox(height: 10),
                          mapTool(Icons.add, () {
                            if (!mapReady) return;
                            mapController.move(mapController.camera.center,
                                mapController.camera.zoom + 1);
                          }),
                          const SizedBox(height: 6),
                          mapTool(Icons.remove, () {
                            if (!mapReady) return;
                            mapController.move(mapController.camera.center,
                                mapController.camera.zoom - 1);
                          }),
                        ]),
                      ),
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: ConstrainedBox(
                          constraints: BoxConstraints(maxHeight: h * .62),
                          child: SingleChildScrollView(
                            child: sel == null
                                ? Container(
                                    padding: const EdgeInsets.all(24),
                                    color: Colors.white,
                                    child: Center(
                                        child: Text(
                                            loading
                                                ? 'Searching for shops...'
                                                : 'No shops found',
                                            style: ts(14, c: kGrey))),
                                  )
                                : storeCard(sel),
                          ),
                        ),
                      ),
                    ]);
                  })
                : ListView(padding: const EdgeInsets.all(14), children: [
                    if (visible.isEmpty)
                      Padding(
                        padding: const EdgeInsets.all(40),
                        child: Center(
                            child: Text(
                                loading ? 'Searching for shops...' : 'No shops found',
                                style: ts(14, c: kGrey))),
                      ),
                    for (final s in visible)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: AppCard(
                          onTap: () {
                            setState(() {
                              selected = s;
                              mapView = true;
                            });
                            moveTo(s.pos);
                          },
                          child: Row(children: [
                            CircleAvatar(
                              radius: 24,
                              backgroundColor: kGreen,
                              child: Icon(iconFor(s.cat), color: Colors.white),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(s.name,
                                        style: ts(15, w: FontWeight.w800)),
                                    Text(s.type, style: ts(12, c: kGrey)),
                                    const SizedBox(height: 4),
                                    Row(children: [
                                      const Icon(Icons.navigation_outlined,
                                          size: 14, color: kGreen),
                                      Text(' ${s.km.toStringAsFixed(1)} km',
                                          style: ts(12,
                                              w: FontWeight.w700, c: kGreen)),
                                      if (s.sample)
                                        Text('  •  Sample',
                                            style: ts(12, c: kOrange)),
                                    ]),
                                  ]),
                            ),
                            const Icon(Icons.chevron_right, color: kGrey),
                          ]),
                        ),
                      ),
                  ]),
          ),
        ]),
      ),
    );
  }
}


// ═════════════════════════ Subscription & payment ═════════════════════════
const double kMonthlyPrice = 99; // EGP – change to your real price
const double kYearlyPrice = 799; // EGP – change to your real price

/// Where customers send money (REPLACE with your real details).
const String kVodafoneCashNumber = '01000000000';
const String kInstaPayAddress = 'plantiva@instapay';

/// true  = demo: the plan is activated as soon as a receipt is uploaded.
/// false = real: the plan stays "under review" until you approve it
///         (needs the Admin Dashboard + server).
const bool kDemoAutoApprove = true;

final ValueNotifier<String> userPlan = ValueNotifier<String>('free');
final ValueNotifier<String> userPending = ValueNotifier<String>('');

/// Stores the plan per user on this device (demo). Move to the server later.
class Subscription {
  static String _key() => 'plantiva_plan_${userEmail.value}';

  static String _pkey() => 'plantiva_pending_${userEmail.value}';

  static Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    userPlan.value = p.getString(_key()) ?? 'free';
    userPending.value = p.getString(_pkey()) ?? '';
  }

  static Future<void> set(String plan) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_key(), plan);
    await p.remove(_pkey());
    userPlan.value = plan;
    userPending.value = '';
  }

  static Future<void> setPending(String plan) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_pkey(), plan);
    userPending.value = plan;
  }
}

// ─────────────────────────────────────────────────────────────────
//  PAYMENT INTEGRATION POINT
//  Right now this is a SIMULATION (no real money is charged).
//  Replace the body with a real payment provider, e.g. Paymob / Stripe /
//  Google Play Billing, and verify the payment on your server.
// ─────────────────────────────────────────────────────────────────
class PaymentService {
  /// method: 'card', 'vodafone' or 'instapay'. Simulation only.
  static Future<bool> pay(String plan, [String method = 'card']) async {
    await Future.delayed(const Duration(milliseconds: 1500));
    return true;
  }

  /// Vodafone Cash / InstaPay: the customer transfers money manually and
  /// uploads a receipt screenshot. In the real app, send [receipt] to your
  /// server, where the admin checks it and approves the subscription.
  static Future<bool> submitReceipt(
      String plan, String method, String sender, Uint8List receipt) async {
    await Future.delayed(const Duration(milliseconds: 1200));
    return true;
  }
}

class PaywallPage extends StatefulWidget {
  const PaywallPage({super.key, this.confidence, this.limitReached = false});
  final int? confidence;
  final bool limitReached;
  @override
  State<PaywallPage> createState() => _PaywallPageState();
}

class _PaywallPageState extends State<PaywallPage> {
  String plan = 'yearly';
  String method = 'card';
  bool paying = false;
  final cardNum = TextEditingController();
  final cardExp = TextEditingController();
  final cardCvv = TextEditingController();
  final walletPhone = TextEditingController();
  final instaId = TextEditingController();
  Uint8List? receipt;
  String? receiptName;

  @override
  void dispose() {
    cardNum.dispose();
    cardExp.dispose();
    cardCvv.dispose();
    walletPhone.dispose();
    instaId.dispose();
    super.dispose();
  }

  String? validateMethod() {
    final phoneRe = RegExp(r'^01[0125]\d{8}$');
    if (method == 'card') {
      final n = cardNum.text.replaceAll(' ', '');
      if (!RegExp(r'^\d{16}$').hasMatch(n)) return 'Enter a valid 16-digit card number';
      if (!RegExp(r'^(0[1-9]|1[0-2])/\d{2}$').hasMatch(cardExp.text.trim())) {
        return 'Enter expiry as MM/YY';
      }
      if (!RegExp(r'^\d{3,4}$').hasMatch(cardCvv.text.trim())) {
        return 'Enter a valid CVV';
      }
    } else if (method == 'vodafone') {
      if (!phoneRe.hasMatch(walletPhone.text.trim())) {
        return 'Enter a valid Vodafone Cash number (01XXXXXXXXX)';
      }
    } else {
      final v = instaId.text.trim();
      if (!(v.contains('@') || phoneRe.hasMatch(v))) {
        return 'Enter your InstaPay address (name@instapay) or phone';
      }
    }
    if (method != 'card' && receipt == null) {
      return 'Please upload the payment receipt';
    }
    return null;
  }

  Future<void> pickReceipt() async {
    try {
      final f = await ImagePicker()
          .pickImage(source: ImageSource.gallery, imageQuality: 80, maxWidth: 1600);
      if (f == null) return;
      final b = await f.readAsBytes();
      if (!mounted) return;
      setState(() {
        receipt = b;
        receiptName = f.name;
      });
    } catch (_) {
      if (mounted) toast(context, 'Could not open the gallery');
    }
  }

  Widget receiptSection() {
    final amount = plan == 'monthly' ? kMonthlyPrice : kYearlyPrice;
    final dest = method == 'vodafone' ? kVodafoneCashNumber : kInstaPayAddress;
    final label =
        method == 'vodafone' ? 'Vodafone Cash number' : 'InstaPay address';
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: kBorder)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Step 1: Transfer the amount', style: ts(14, w: FontWeight.w800)),
        const SizedBox(height: 4),
        Text('Send ${amount.toStringAsFixed(0)} EGP to this $label:',
            style: ts(13, c: kGrey)),
        const SizedBox(height: 6),
        Row(children: [
          Expanded(
              child: Text(dest, style: ts(18, w: FontWeight.w800, c: kGreen))),
          IconButton(
            tooltip: 'Copy',
            icon: const Icon(Icons.copy, color: kGreen, size: 20),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: dest));
              if (mounted) toast(context, 'Copied');
            },
          ),
        ]),
        const Divider(height: 22),
        Text('Step 2: Upload the receipt', style: ts(14, w: FontWeight.w800)),
        const SizedBox(height: 4),
        Text('Add a screenshot or photo that shows the transfer.',
            style: ts(13, c: kGrey)),
        const SizedBox(height: 10),
        if (receipt != null) ...[
          ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: Image.memory(receipt!,
                height: 150, width: double.infinity, fit: BoxFit.cover),
          ),
          const SizedBox(height: 6),
          Text(receiptName ?? 'receipt',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ts(12, c: kGrey)),
          const SizedBox(height: 6),
        ],
        SizedBox(
          width: double.infinity,
          height: 46,
          child: OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
                foregroundColor: kGreen,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14))),
            onPressed: pickReceipt,
            icon: Icon(receipt == null ? Icons.upload_file : Icons.swap_horiz),
            label: Text(receipt == null ? 'Upload receipt' : 'Change receipt'),
          ),
        ),
      ]),
    );
  }

  Widget methodTile(String id, IconData icon, String title, String sub) {
    final on = method == id;
    return GestureDetector(
      onTap: () => setState(() => method = id),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: on ? kSoft : Colors.white,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: on ? kGreen : kBorder, width: on ? 2 : 1),
        ),
        child: Row(children: [
          Icon(on ? Icons.radio_button_checked : Icons.radio_button_off,
              color: on ? kGreen : kGrey),
          const SizedBox(width: 12),
          Icon(icon, color: kGreen),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: ts(15, w: FontWeight.w800)),
              Text(sub, style: ts(12, c: kGrey)),
            ]),
          ),
        ]),
      ),
    );
  }

  Widget payField(TextEditingController c, String hint, IconData i,
      {TextInputType? keyboard, int? maxLen}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: TextField(
        controller: c,
        keyboardType: keyboard,
        maxLength: maxLen,
        style: ts(15),
        decoration: InputDecoration(
          counterText: '',
          hintText: hint,
          hintStyle: ts(14, c: const Color(0xFF9AA79D)),
          filled: true,
          fillColor: Colors.white,
          prefixIcon: Icon(i, color: kGrey, size: 21),
          contentPadding: const EdgeInsets.symmetric(vertical: 16),
          enabledBorder: ob(kBorder),
          focusedBorder: ob(kGreen),
        ),
      ),
    );
  }

  Future<void> subscribe() async {
    if (paying) return;
    final err = validateMethod();
    if (err != null) {
      toast(context, err);
      return;
    }
    setState(() => paying = true);
    bool ok;
    if (method == 'card') {
      ok = await PaymentService.pay(plan, method);
    } else {
      final sender =
          method == 'vodafone' ? walletPhone.text.trim() : instaId.text.trim();
      final sent =
          await PaymentService.submitReceipt(plan, method, sender, receipt!);
      if (!mounted) return;
      if (sent && !kDemoAutoApprove) {
        await Subscription.setPending(plan);
        Notifs.add('sub', 'Payment under review',
            'We received your receipt and will activate your plan after verification.');
        if (!mounted) return;
        toast(context,
            'Receipt sent. Your plan will be activated after verification.');
        Navigator.pop(context, false);
        return;
      }
      ok = sent;
    }
    if (!mounted) return;
    if (ok) {
      await Subscription.set(plan);
      if (!mounted) return;
      toast(context, 'Subscription activated. Thank you!');
      Notifs.add('sub', 'Subscription activated',
          'Your ${plan == 'monthly' ? 'monthly' : 'yearly'} plan is now active.');
      Navigator.pop(context, true);
    } else {
      setState(() => paying = false);
      toast(context, 'Payment failed. Please try again.');
    }
  }

  Widget planCard(String id, String name, String price, String sub,
      {String? badge}) {
    final on = plan == id;
    return GestureDetector(
      onTap: () => setState(() => plan = id),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: on ? kSoft : Colors.white,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: on ? kGreen : kBorder, width: on ? 2 : 1),
        ),
        child: Row(children: [
          Icon(on ? Icons.radio_button_checked : Icons.radio_button_off,
              color: on ? kGreen : kGrey),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Text(name, style: ts(16, w: FontWeight.w800)),
                if (badge != null) ...[
                  const SizedBox(width: 8),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                        color: kOrange, borderRadius: BorderRadius.circular(10)),
                    child: Text(badge,
                        style: ts(10, w: FontWeight.w800, c: Colors.white)),
                  ),
                ],
              ]),
              Text(sub, style: ts(12, c: kGrey)),
            ]),
          ),
          Text(price, style: ts(17, w: FontWeight.w800, c: kGreen)),
        ]),
      ),
    );
  }

  Widget feature(String t) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(children: [
          const Icon(Icons.check_circle, size: 18, color: kGreen),
          const SizedBox(width: 10),
          Expanded(child: Text(t, style: ts(14))),
        ]),
      );

  Widget bar(double w) => Container(
        height: 12,
        width: w,
        margin: const EdgeInsets.only(top: 8),
        decoration: BoxDecoration(
            color: const Color(0xFFE3E8E1),
            borderRadius: BorderRadius.circular(6)),
      );

  @override
  Widget build(BuildContext context) {
    final hasResult = widget.confidence != null;
    return Scaffold(
      appBar: AppBar(
        backgroundColor: kBg,
        surfaceTintColor: kBg,
        leading: IconButton(
            icon: const Icon(Icons.close),
            onPressed: () => Navigator.pop(context, false)),
      ),
      body: SafeArea(
        child: ListView(padding: const EdgeInsets.all(20), children: [
          AppCard(
            color: Colors.white,
            padding: const EdgeInsets.all(18),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                      color: kSoft, borderRadius: BorderRadius.circular(14)),
                  child: Icon((hasResult || widget.limitReached) ? Icons.lock_outline : Icons.workspace_premium_outlined,
                      color: kGreen),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                            widget.limitReached
                                ? 'Your free diagnosis is used'
                                : (hasResult
                                    ? 'Your diagnosis is ready'
                                    : 'Upgrade to Plantiva Pro'),
                            style: ts(18, w: FontWeight.w800)),
                        Text(
                            widget.limitReached
                                ? 'Subscribe to keep diagnosing your plants'
                                : (hasResult
                                    ? 'AI analysis finished with ${widget.confidence}% confidence'
                                    : 'Unlock full AI diagnoses'),
                            style: ts(12, c: kGrey)),
                      ]),
                ),
              ]),
              if (hasResult) ...[bar(220), bar(160), bar(190)],
            ]),
          ),
          const SizedBox(height: 18),
          Text(
              widget.limitReached
                  ? 'Subscribe to keep scanning'
                  : 'Subscribe to see the disease name and treatment plan',
              style: ts(16, w: FontWeight.w800)),
          const SizedBox(height: 10),
          feature('Full diagnosis and treatment recommendations'),
          feature('Unlimited leaf scans'),
          feature('Results saved to your history'),
          const SizedBox(height: 16),
          planCard('monthly', 'Monthly', '${kMonthlyPrice.toStringAsFixed(0)} EGP',
              'Billed every month'),
          planCard('yearly', 'Yearly', '${kYearlyPrice.toStringAsFixed(0)} EGP',
              'About ${(kYearlyPrice / 12).toStringAsFixed(0)} EGP / month',
              badge: 'BEST VALUE'),
          const SizedBox(height: 8),
          Text('Payment method', style: ts(16, w: FontWeight.w800)),
          const SizedBox(height: 10),
          methodTile('card', Icons.credit_card, 'Bank card', 'Visa / Mastercard'),
          methodTile('vodafone', Icons.phone_android, 'Vodafone Cash',
              'Pay from your wallet'),
          methodTile('instapay', Icons.bolt, 'InstaPay', 'Pay with your InstaPay address'),
          const SizedBox(height: 4),
          if (method == 'card') ...[
            payField(cardNum, 'Card number', Icons.credit_card,
                keyboard: TextInputType.number, maxLen: 19),
            Row(children: [
              Expanded(
                  child: payField(cardExp, 'MM/YY', Icons.date_range,
                      keyboard: TextInputType.datetime, maxLen: 5)),
              const SizedBox(width: 10),
              Expanded(
                  child: payField(cardCvv, 'CVV', Icons.lock_outline,
                      keyboard: TextInputType.number, maxLen: 4)),
            ]),
          ],
          if (method == 'vodafone')
            payField(walletPhone, 'Your Vodafone Cash number (sender)',
                Icons.phone_android,
                keyboard: TextInputType.phone, maxLen: 11),
          if (method == 'instapay')
            payField(instaId, 'Your InstaPay address or phone (sender)',
                Icons.bolt),
          if (method != 'card') receiptSection(),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
                color: kOrangeSoft, borderRadius: BorderRadius.circular(12)),
            child: Text(
                'Demo only: do not enter real card details or upload real receipts. Nothing is sent to a server.',
                style: ts(12, w: FontWeight.w600, c: kOrange)),
          ),
          const SizedBox(height: 14),
          PrimaryButton(paying ? 'Processing payment...' : 'Subscribe',
              icon: paying ? null : Icons.lock_outline, onTap: subscribe),
          const SizedBox(height: 10),
          Center(
            child: TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text('Maybe later', style: ts(14, c: kGrey)),
            ),
          ),
          Center(
            child: Text('Demo mode: no real payment is made.',
                style: ts(11, c: kGrey)),
          ),
        ]),
      ),
    );
  }
}

// ═════════════════════════ AI chat assistant ═════════════════════════
class ChatMsg {
  ChatMsg(this.text, this.fromUser);
  final String text;
  final bool fromUser;
}

// ─────────────────────────────────────────────────────────────────
//  CHATBOT INTEGRATION POINT
//  Right now answers come from simple built-in rules (demo).
//  Replace `reply` with a call to YOUR server, which talks to an AI model.
//  Never put an AI API key inside the app itself.
// ─────────────────────────────────────────────────────────────────
class ChatService {
  static Future<String> reply(String msg, List<ChatMsg> history) async {
    await Future.delayed(const Duration(milliseconds: 900));
    final m = msg.toLowerCase();
    final ar = RegExp(r'[\u0600-\u06FF]').hasMatch(msg);
    bool has(List<String> k) => k.any((e) => m.contains(e));

    if (has(['hello', 'hi ', 'hey', 'مرحبا', 'اهلا', 'أهلا', 'السلام'])) {
      return ar
          ? 'أهلاً بيك! أنا مساعد Plantiva. اسألني عن أمراض النباتات أو الري أو التسميد.'
          : 'Hello! I am the Plantiva assistant. Ask me about plant diseases, watering or fertilizing.';
    }
    if (has(['blight', 'لفحة'])) {
      return ar
          ? 'اللفحة المتأخرة والمبكرة أمراض فطرية. شيلي الأوراق المصابة، وقللي رطوبة الأوراق، واستخدمي مبيد فطري نحاسي حسب الجرعة المكتوبة على العبوة.'
          : 'Blight is a fungal disease. Remove infected leaves, keep foliage dry, and use a copper-based fungicide following the label dose.';
    }
    if (has(['mildew', 'بياض'])) {
      return ar
          ? 'البياض الدقيقي بيظهر كمسحوق أبيض على الورق. حسّني التهوية ورشّي كبريت قابل للبلل أو مبيد مناسب.'
          : 'Powdery mildew looks like white powder on leaves. Improve airflow and apply sulfur or a suitable fungicide.';
    }
    if (has(['water', 'irrigat', 'ري', 'رى', 'ماء'])) {
      return ar
          ? 'الأفضل الري الصبح بدري عند جذور النبات، وتجنبي بلل الأوراق عشان الأمراض الفطرية ما تنتشرش.'
          : 'Water early in the morning at the base of the plant and avoid wetting the leaves to reduce fungal disease.';
    }
    if (has(['fertil', 'سماد', 'تسميد'])) {
      return ar
          ? 'التسميد بيختلف حسب المحصول والتربة. الأفضل تعملي تحليل تربة، وتجنبي الإفراط في النيتروجين لأنه بيضعف مقاومة النبات.'
          : 'Fertilizer needs depend on the crop and soil. A soil test is best, and avoid too much nitrogen as it weakens resistance.';
    }
    if (has(['subscri', 'price', 'pay', 'اشتراك', 'سعر', 'دفع'])) {
      return ar
          ? 'عندنا اشتراك شهري وسنوي. تقدري تشوفي التفاصيل من صفحة Profile ثم Upgrade.'
          : 'We offer monthly and yearly plans. See Profile then Upgrade for details.';
    }
    if (has(['scan', 'photo', 'camera', 'صورة', 'تصوير', 'فحص'])) {
      return ar
          ? 'روحي لتاب Detector، صوّري الورقة المصابة في ضوء طبيعي وقريّبي من حدود البقع، وهيطلع لك التشخيص.'
          : 'Open the Detector tab, photograph the affected leaf in natural light, get close to the lesion borders, and you will get a diagnosis.';
    }
    return ar
        ? 'سؤال حلو! حاليا أنا في وضع تجريبي وإجاباتي محدودة. جرّبي تسأليني عن اللفحة أو الري أو التسميد.'
        : 'Good question! I am in demo mode with limited answers. Try asking about blight, watering or fertilizer.';
  }
}

class ChatPage extends StatefulWidget {
  const ChatPage({super.key});
  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final input = TextEditingController();
  final sc = ScrollController();
  final msgs = <ChatMsg>[
    ChatMsg(
        'Hi! I am your Plantiva assistant. Ask me anything about your plants, diseases or treatments.',
        false),
  ];
  bool typing = false;

  @override
  void dispose() {
    input.dispose();
    sc.dispose();
    super.dispose();
  }

  void scrollDown() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (sc.hasClients) {
        sc.animateTo(sc.position.maxScrollExtent,
            duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
      }
    });
  }

  Future<void> send(String text) async {
    final t = text.trim();
    if (t.isEmpty || typing) return;
    input.clear();
    setState(() {
      msgs.add(ChatMsg(t, true));
      typing = true;
    });
    scrollDown();
    String answer;
    try {
      answer = await ChatService.reply(t, msgs);
    } catch (_) {
      answer = 'Sorry, something went wrong. Please try again.';
    }
    if (!mounted) return;
    setState(() {
      msgs.add(ChatMsg(answer, false));
      typing = false;
    });
    scrollDown();
  }

  Widget bubble(ChatMsg m) {
    final maxW = (MediaQuery.of(context).size.width * .75).clamp(0.0, 340.0).toDouble();
    return Align(
      alignment: m.fromUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: BoxConstraints(maxWidth: maxW),
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: m.fromUser ? kGreen : Colors.white,
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(18),
            topRight: const Radius.circular(18),
            bottomLeft: Radius.circular(m.fromUser ? 18 : 4),
            bottomRight: Radius.circular(m.fromUser ? 4 : 18),
          ),
          border: m.fromUser ? null : Border.all(color: kBorder),
        ),
        child: Text(m.text,
            style: ts(14, c: m.fromUser ? Colors.white : kDark)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final suggestions = [
      'How do I treat blight?',
      'When should I water?',
      'Which fertilizer to use?',
    ];
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.white,
        titleSpacing: 0,
        title: Row(children: [
          const CircleAvatar(
              radius: 18,
              backgroundColor: kSoft,
              child: Icon(Icons.smart_toy_outlined, color: kGreen, size: 20)),
          const SizedBox(width: 10),
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Plantiva Assistant', style: ts(16, w: FontWeight.w800)),
            Row(children: [
              const CircleAvatar(radius: 4, backgroundColor: kGreen),
              const SizedBox(width: 5),
              Text('Online', style: ts(11, c: kGrey)),
            ]),
          ]),
        ]),
      ),
      body: Column(children: [
        Expanded(
          child: ListView.builder(
            controller: sc,
            padding: const EdgeInsets.all(16),
            itemCount: msgs.length + (typing ? 1 : 0),
            itemBuilder: (_, n) {
              if (n == msgs.length) {
                return bubble(ChatMsg('Typing...', false));
              }
              return bubble(msgs[n]);
            },
          ),
        ),
        if (msgs.length == 1)
          SizedBox(
            height: 46,
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              scrollDirection: Axis.horizontal,
              itemCount: suggestions.length,
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (_, n) => ActionChip(
                backgroundColor: kSoft,
                side: BorderSide.none,
                label: Text(suggestions[n], style: ts(13, c: kGreen, w: FontWeight.w700)),
                onPressed: () => send(suggestions[n]),
              ),
            ),
          ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
            child: Row(children: [
              Expanded(
                child: TextField(
                  controller: input,
                  textInputAction: TextInputAction.send,
                  onSubmitted: send,
                  decoration: InputDecoration(
                    hintText: 'Ask about your plants...',
                    hintStyle: ts(14, c: kGrey),
                    filled: true,
                    fillColor: Colors.white,
                    contentPadding:
                        const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
                    enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(26),
                        borderSide: const BorderSide(color: kBorder)),
                    focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(26),
                        borderSide: const BorderSide(color: kGreen)),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filled(
                style: IconButton.styleFrom(
                    backgroundColor: kGreen, minimumSize: const Size(50, 50)),
                onPressed: () => send(input.text),
                icon: const Icon(Icons.send, color: Colors.white, size: 20),
              ),
            ]),
          ),
        ),
      ]),
    );
  }
}


// ═════════════════════════ Free diagnosis counter ═════════════════════════
const int kFreeScans = 1; // how many diagnoses are free before payment

/// Counts free diagnoses per user on this device (demo).
/// Later this must be counted on the server, otherwise it can be reset.
class FreeScans {
  static String _key() => 'plantiva_freescans_${userEmail.value}';

  static Future<int> used() async {
    final p = await SharedPreferences.getInstance();
    return p.getInt(_key()) ?? 0;
  }

  static Future<void> increment() async {
    final p = await SharedPreferences.getInstance();
    await p.setInt(_key(), (await used()) + 1);
  }
}


class SubscriptionCard extends StatelessWidget {
  const SubscriptionCard({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([userPlan, userPending]),
      builder: (context, _) {
        final plan = userPlan.value;
        final pending = userPending.value.isNotEmpty;
        final subtitle = plan == 'free'
            ? (pending ? 'Payment under review' : 'Free plan')
            : (plan == 'monthly'
                ? 'Monthly plan • Active'
                : 'Yearly plan • Active');
        return AppCard(
          padding: const EdgeInsets.all(14),
          child: Row(children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                  color: kSoft, borderRadius: BorderRadius.circular(14)),
              child:
                  const Icon(Icons.workspace_premium_outlined, color: kGreen),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Subscription', style: ts(15, w: FontWeight.w800)),
                    Text(subtitle, style: ts(12, c: kGrey)),
                  ]),
            ),
            if (plan != 'free')
              const Icon(Icons.check_circle, color: kGreen)
            else if (pending)
              const Icon(Icons.hourglass_top, color: kOrange)
            else
              FilledButton(
                style: FilledButton.styleFrom(
                    backgroundColor: kGreen,
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12))),
                onPressed: () => go(context, const PaywallPage()),
                child: const Text('Upgrade'),
              ),
          ]),
        );
      },
    );
  }
}

// ═════════════════════════ Location helper ═════════════════════════
class LocationHelper {
  /// Returns null if location is off or permission is denied.
  static Future<LatLng?> current() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) return null;
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) {
        perm = await Geolocator.requestPermission();
      }
      if (perm == LocationPermission.denied ||
          perm == LocationPermission.deniedForever) {
        return null;
      }
      final p = await Geolocator.getCurrentPosition();
      return LatLng(p.latitude, p.longitude);
    } catch (_) {
      return null;
    }
  }
}

// ═════════════════════════ Date helpers ═════════════════════════
const _monthNames = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
];
const _dayNames = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

String fmtDate(DateTime d) => '${d.day} ${_monthNames[d.month - 1]}';

String fmtTime(DateTime d) {
  final h = d.hour % 12 == 0 ? 12 : d.hour % 12;
  final m = d.minute.toString().padLeft(2, '0');
  return '$h:$m ${d.hour >= 12 ? 'PM' : 'AM'}';
}

// ═════════════════════════ Weather ═════════════════════════
class HourPoint {
  HourPoint(this.time, this.temp, this.humidity, this.rain, this.wind);
  final DateTime time;
  final double temp, humidity, rain, wind;
}

class DayForecast {
  DayForecast(this.date, this.max, this.min, this.rain, this.code);
  final DateTime date;
  final double max, min, rain;
  final int code;
}

class WeatherData {
  WeatherData(this.temp, this.humidity, this.wind, this.code, this.days,
      [this.hours = const []]);
  final double temp, humidity, wind;
  final int code;
  final List<DayForecast> days;
  final List<HourPoint> hours;
  bool approximate = false; // true when the real location was not available

  /// 0 = low, 1 = medium, 2 = high. A simple estimate, not a diagnosis.
  int get risk {
    final rain = days.isNotEmpty ? days.first.rain : 0;
    final tempOk = temp >= 10 && temp <= 30;
    if (humidity >= 80 && tempOk) return 2;
    if (rain >= 70 && humidity >= 70) return 2;
    if ((humidity >= 65 && temp >= 10 && temp <= 32) || rain >= 50) return 1;
    return 0;
  }
}

String wxText(int c) {
  if (c == 0) return 'Clear sky';
  if (c <= 2) return 'Partly cloudy';
  if (c == 3) return 'Overcast';
  if (c == 45 || c == 48) return 'Fog';
  if (c >= 51 && c <= 57) return 'Drizzle';
  if (c >= 61 && c <= 67) return 'Rain';
  if (c >= 71 && c <= 77) return 'Snow';
  if (c >= 80 && c <= 82) return 'Rain showers';
  if (c >= 95) return 'Thunderstorm';
  return 'Cloudy';
}

IconData wxIcon(int c) {
  if (c == 0) return Icons.wb_sunny_outlined;
  if (c <= 2) return Icons.wb_cloudy_outlined;
  if (c == 3) return Icons.cloud_outlined;
  if (c == 45 || c == 48) return Icons.blur_on;
  if (c >= 51 && c <= 57) return Icons.grain;
  if (c >= 61 && c <= 67) return Icons.water_drop_outlined;
  if (c >= 71 && c <= 77) return Icons.ac_unit;
  if (c >= 80 && c <= 82) return Icons.water_drop_outlined;
  if (c >= 95) return Icons.thunderstorm_outlined;
  return Icons.cloud_outlined;
}

/// Free weather data from Open-Meteo (no API key, no card needed).
class WeatherService {
  static Future<WeatherData> fetch(LatLng c) async {
    final url = Uri.parse('https://api.open-meteo.com/v1/forecast'
        '?latitude=${c.latitude}&longitude=${c.longitude}'
        '&current=temperature_2m,relative_humidity_2m,wind_speed_10m,weather_code'
        '&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max'
        '&hourly=temperature_2m,relative_humidity_2m,precipitation_probability,wind_speed_10m'
        '&timezone=auto&forecast_days=5');
    final res = await http.get(url).timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) throw Exception('HTTP ${res.statusCode}');
    final j = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
    final cur = j['current'] as Map<String, dynamic>;
    final d = j['daily'] as Map<String, dynamic>;
    final times = (d['time'] as List).cast<String>();
    double num0(dynamic v) => (v as num?)?.toDouble() ?? 0;
    final days = <DayForecast>[
      for (int i = 0; i < times.length; i++)
        DayForecast(
          DateTime.parse(times[i]),
          num0((d['temperature_2m_max'] as List)[i]),
          num0((d['temperature_2m_min'] as List)[i]),
          num0((d['precipitation_probability_max'] as List)[i]),
          ((d['weather_code'] as List)[i] as num?)?.toInt() ?? 0,
        ),
    ];
    final h = j['hourly'] as Map<String, dynamic>?;
    final hours = <HourPoint>[];
    if (h != null) {
      final ht = (h['time'] as List).cast<String>();
      final tt = h['temperature_2m'] as List;
      final hh = h['relative_humidity_2m'] as List;
      final rr = h['precipitation_probability'] as List;
      final ww = h['wind_speed_10m'] as List;
      for (int i = 0; i < ht.length; i++) {
        hours.add(HourPoint(DateTime.parse(ht[i]), num0(tt[i]), num0(hh[i]),
            num0(rr[i]), num0(ww[i])));
      }
    }
    return WeatherData(
      num0(cur['temperature_2m']),
      num0(cur['relative_humidity_2m']),
      num0(cur['wind_speed_10m']),
      (cur['weather_code'] as num?)?.toInt() ?? 0,
      days,
      hours,
    );
  }
}

final ValueNotifier<WeatherData?> weather = ValueNotifier<WeatherData?>(null);
final ValueNotifier<bool> weatherLoading = ValueNotifier<bool>(false);
final ValueNotifier<String?> weatherError = ValueNotifier<String?>(null);

Future<void> loadWeather() async {
  if (weatherLoading.value) return;
  weatherLoading.value = true;
  weatherError.value = null;
  try {
    final pos = await LocationHelper.current();
    final w = await WeatherService.fetch(pos ?? kDefaultCenter);
    w.approximate = pos == null;
    weather.value = w;
    weatherLoadedAt = DateTime.now();
    await maybeWeatherAlert(w);
  } catch (e) {
    debugPrint('Weather error: $e');
    weatherError.value = 'Could not load the weather. Check your internet connection.';
  }
  weatherLoading.value = false;
}

class WxEvent {
  WxEvent(this.kind, this.time, this.title, this.body);
  final String kind, title, body;
  final DateTime time;
  String get key => '$kind-${time.year}-${time.month}-${time.day}-${time.hour}';
}

String whenWord(DateTime t) {
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final d = DateTime(t.year, t.month, t.day).difference(today).inDays;
  final w = d == 0 ? 'today' : (d == 1 ? 'tomorrow' : fmtDate(t));
  return '$w at ${fmtTime(t)}';
}

IconData wxEventIcon(String kind) {
  switch (kind) {
    case 'rain':
      return Icons.water_drop_outlined;
    case 'humidity':
      return Icons.opacity;
    case 'heat':
      return Icons.thermostat;
    case 'frost':
      return Icons.ac_unit;
    default:
      return Icons.air;
  }
}

/// Finds notable weather in the next [hoursAhead] hours (first hour of each kind).
List<WxEvent> weatherEvents(WeatherData w, {int hoursAhead = 24}) {
  final now = DateTime.now();
  final from = DateTime(now.year, now.month, now.day, now.hour);
  final to = from.add(Duration(hours: hoursAhead));
  final out = <WxEvent>[];
  final seen = <String>{};
  for (final h in w.hours) {
    if (h.time.isBefore(from) || h.time.isAfter(to)) continue;
    void add(String kind, String title, String body) {
      if (seen.add(kind)) out.add(WxEvent(kind, h.time, title, body));
    }

    if (h.rain >= 60) {
      add('rain', 'Rain expected',
          'Rain is likely ${whenWord(h.time)} (${h.rain.round()}% chance). Postpone spraying and irrigation.');
    }
    if (h.humidity >= 85 && h.temp >= 10 && h.temp <= 30) {
      add('humidity', 'High humidity expected',
          'Humidity will reach ${h.humidity.round()}% ${whenWord(h.time)}. Fungal diseases like blight can spread, so inspect your plants.');
    }
    if (h.temp >= 35) {
      add('heat', 'Heat warning',
          'Temperature will reach ${h.temp.round()}°C ${whenWord(h.time)}. Water early and protect young plants.');
    }
    if (h.temp <= 3) {
      add('frost', 'Frost warning',
          'Temperature will drop to ${h.temp.round()}°C ${whenWord(h.time)}. Protect sensitive plants.');
    }
    if (h.wind >= 40) {
      add('wind', 'Strong wind expected',
          'Wind up to ${h.wind.round()} km/h ${whenWord(h.time)}. Avoid spraying and secure plant supports.');
    }
  }
  out.sort((a, b) => a.time.compareTo(b.time));
  return out;
}

/// Automatic weather notifications: the app looks at the forecast and tells
/// the user what is coming and when. Each event is sent only once.
Future<void> maybeWeatherAlert(WeatherData? w) async {
  if (w == null || !weatherAlertOn.value) return;
  final events = weatherEvents(w, hoursAhead: 12);
  if (events.isEmpty) return;
  final p = await SharedPreferences.getInstance();
  final key = 'plantiva_wx_fired_${userEmail.value}';
  final fired = p.getStringList(key) ?? <String>[];
  var changed = false;
  for (final e in events) {
    if (fired.contains(e.key)) continue;
    fired.add(e.key);
    changed = true;
    await Notifs.add('warn', e.title, e.body);
  }
  if (changed) {
    await p.setStringList(
        key, fired.length > 60 ? fired.sublist(fired.length - 60) : fired);
  }
}

// ═════════════════════════ Notification settings ═════════════════════════
final ValueNotifier<bool> weatherAlertOn = ValueNotifier<bool>(true);
final ValueNotifier<int> weatherAlertMinutes = ValueNotifier<int>(8 * 60);
DateTime? weatherLoadedAt;

String fmtMinutes(int m) => fmtTime(DateTime(2000, 1, 1, m ~/ 60, m % 60));

class NotifSettings {
  static String _key() => 'plantiva_nset_${userEmail.value}';

  static Future<void> load() async {
    weatherAlertOn.value = true;
    weatherAlertMinutes.value = 8 * 60;
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_key());
    if (raw == null) return;
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      weatherAlertOn.value = j['on'] != false;
      weatherAlertMinutes.value = (j['min'] as num?)?.toInt() ?? 8 * 60;
    } catch (_) {}
  }

  static Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    await p.setString(
        _key(),
        jsonEncode(
            {'on': weatherAlertOn.value, 'min': weatherAlertMinutes.value}));
  }
}

class NotificationSettingsPage extends StatelessWidget {
  const NotificationSettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: kBg,
        surfaceTintColor: kBg,
        title: const Text('Notification settings'),
      ),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        ListenableBuilder(
          listenable: Listenable.merge([weatherAlertOn, weatherAlertMinutes]),
          builder: (context, _) => AppCard(
            padding: const EdgeInsets.all(16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                const Icon(Icons.cloud_outlined, color: kGreen),
                const SizedBox(width: 10),
                Expanded(
                    child: Text('Weather alerts',
                        style: ts(16, w: FontWeight.w800))),
                Switch(
                  value: weatherAlertOn.value,
                  activeColor: kGreen,
                  onChanged: (v) async {
                    weatherAlertOn.value = v;
                    await NotifSettings.save();
                  },
                ),
              ]),
              Text(
                  'The app checks the forecast and tells you what is coming and when: rain, high humidity, heat, frost or strong wind.',
                  style: ts(13, c: kGrey)),
            ]),
          ),
        ),
        const SizedBox(height: 12),
        AppCard(
          onTap: () => go(context, const RemindersPage()),
          padding: const EdgeInsets.all(16),
          child: Row(children: [
            const Icon(Icons.alarm, color: kGreen),
            const SizedBox(width: 10),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Reminders', style: ts(16, w: FontWeight.w800)),
                Text(
                    'Pick the date, time and how early to be notified when you create each reminder.',
                    style: ts(13, c: kGrey)),
              ]),
            ),
            const Icon(Icons.chevron_right, color: kGrey),
          ]),
        ),
        const SizedBox(height: 12),
        Text(
            'These are in-app notifications. They appear when the app is open, or when you open it.',
            style: ts(12, c: kGrey)),
      ]),
    );
  }
}

Widget riskChip(int r) {
  const labels = ['Low risk', 'Medium risk', 'High risk'];
  const fgs = [kGreen, kOrange, Color(0xFFC0504D)];
  const bgs = [kSoft, kOrangeSoft, Color(0xFFFBDADA)];
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
    decoration:
        BoxDecoration(color: bgs[r], borderRadius: BorderRadius.circular(14)),
    child: Text(labels[r], style: ts(12, w: FontWeight.w800, c: fgs[r])),
  );
}

class WeatherCard extends StatelessWidget {
  const WeatherCard({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([weather, weatherLoading, weatherError]),
      builder: (context, _) {
        final w = weather.value;
        return AppCard(
          onTap: () => go(context, const WeatherPage()),
          padding: const EdgeInsets.all(14),
          child: w == null
              ? Row(children: [
                  const Icon(Icons.cloud_outlined, color: kGreen, size: 30),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                        weatherLoading.value
                            ? 'Getting the weather...'
                            : (weatherError.value ?? 'Tap to load the weather'),
                        style: ts(13, c: kGrey)),
                  ),
                  if (weatherLoading.value)
                    const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: kGreen)),
                ])
              : Row(children: [
                  Icon(wxIcon(w.code), size: 34, color: kGreen),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('${w.temp.round()}°C • ${wxText(w.code)}',
                              style: ts(16, w: FontWeight.w800)),
                          Text(
                              'Humidity ${w.humidity.round()}% • Rain ${w.days.first.rain.round()}%',
                              style: ts(12, c: kGrey)),
                        ]),
                  ),
                  riskChip(w.risk),
                ]),
        );
      },
    );
  }
}

class WeatherPage extends StatelessWidget {
  const WeatherPage({super.key});

  Widget stat(IconData i, String label, String value) => Expanded(
        child: Column(children: [
          Icon(i, color: kGreen, size: 22),
          const SizedBox(height: 4),
          Text(value, style: ts(15, w: FontWeight.w800)),
          Text(label, style: ts(11, c: kGrey)),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: kBg,
        surfaceTintColor: kBg,
        title: const Text('Weather & Disease Risk'),
        actions: [
          IconButton(
              icon: const Icon(Icons.refresh), onPressed: () => loadWeather()),
        ],
      ),
      body: ListenableBuilder(
        listenable: Listenable.merge([weather, weatherLoading, weatherError]),
        builder: (context, _) {
          final w = weather.value;
          if (w == null) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(30),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  if (weatherLoading.value)
                    const CircularProgressIndicator(color: kGreen)
                  else ...[
                    const Icon(Icons.cloud_off_outlined, size: 44, color: kGrey),
                    const SizedBox(height: 12),
                    Text(weatherError.value ?? 'No weather data yet.',
                        textAlign: TextAlign.center, style: ts(14, c: kGrey)),
                    const SizedBox(height: 14),
                    FilledButton(
                      style: FilledButton.styleFrom(backgroundColor: kGreen),
                      onPressed: () => loadWeather(),
                      child: const Text('Retry'),
                    ),
                  ],
                ]),
              ),
            );
          }
          const advice = [
            'Conditions are not favorable for most fungal diseases. Keep monitoring your plants.',
            'Humid or wet conditions can encourage fungal diseases. Inspect leaves regularly and avoid watering the leaves.',
            'High humidity and rain create ideal conditions for blight and mildew. Inspect your plants today and ask an agronomist about preventive treatment.',
          ];
          return ListView(padding: const EdgeInsets.all(16), children: [
            if (w.approximate)
              Container(
                margin: const EdgeInsets.only(bottom: 12),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                    color: kOrangeSoft, borderRadius: BorderRadius.circular(12)),
                child: Text(
                    'Using a default location. Allow location access for accurate weather.',
                    style: ts(12, w: FontWeight.w600, c: kOrange)),
              ),
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                  color: kSoft, borderRadius: BorderRadius.circular(24)),
              child: Column(children: [
                Row(children: [
                  Icon(wxIcon(w.code), size: 56, color: kGreen),
                  const SizedBox(width: 16),
                  Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('${w.temp.round()}°C',
                        style: ts(40, w: FontWeight.w800)),
                    Text(wxText(w.code), style: ts(15, c: kGrey)),
                  ]),
                ]),
                const SizedBox(height: 18),
                Row(children: [
                  stat(Icons.water_drop_outlined, 'Humidity',
                      '${w.humidity.round()}%'),
                  stat(Icons.air, 'Wind', '${w.wind.round()} km/h'),
                  stat(Icons.umbrella_outlined, 'Rain today',
                      '${w.days.first.rain.round()}%'),
                ]),
              ]),
            ),
            const SizedBox(height: 14),
            AppCard(
              padding: const EdgeInsets.all(16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Expanded(
                      child: Text('Plant disease risk',
                          style: ts(17, w: FontWeight.w800))),
                  riskChip(w.risk),
                ]),
                const SizedBox(height: 10),
                Text(advice[w.risk], style: ts(14)),
                const SizedBox(height: 8),
                Text(
                    'A simple estimate from humidity, temperature and rain. It is not a diagnosis.',
                    style: ts(11, c: kGrey)),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                        foregroundColor: kGreen,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14))),
                    onPressed: () {
                      final t = DateTime.now().add(const Duration(days: 1));
                      showAddReminder(context,
                          title: 'Inspect plants (weather risk)',
                          kind: 'scan',
                          when: DateTime(t.year, t.month, t.day, 8, 0));
                    },
                    icon: const Icon(Icons.alarm),
                    label: const Text('Remind me to inspect'),
                  ),
                ),
              ]),
            ),
            const SizedBox(height: 14),
            AppCard(
              padding: const EdgeInsets.all(16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('What to expect (next 24 hours)',
                    style: ts(17, w: FontWeight.w800)),
                const SizedBox(height: 8),
                if (weatherEvents(w).isEmpty)
                  Text('No rain, extreme heat or strong wind expected.',
                      style: ts(13, c: kGrey))
                else
                  for (final e in weatherEvents(w))
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            CircleAvatar(
                              radius: 18,
                              backgroundColor: kOrangeSoft,
                              child: Icon(wxEventIcon(e.kind),
                                  color: kOrange, size: 20),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(e.title,
                                        style: ts(14, w: FontWeight.w800)),
                                    Text(e.body, style: ts(12, c: kGrey)),
                                  ]),
                            ),
                          ]),
                    ),
              ]),
            ),
            const SizedBox(height: 14),
            AppCard(
              padding: const EdgeInsets.all(16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('5-day forecast', style: ts(17, w: FontWeight.w800)),
                const SizedBox(height: 8),
                for (final d in w.days)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Row(children: [
                      SizedBox(
                          width: 44,
                          child: Text(_dayNames[d.date.weekday - 1],
                              style: ts(14, w: FontWeight.w700))),
                      Icon(wxIcon(d.code), color: kGreen, size: 22),
                      const SizedBox(width: 10),
                      Expanded(
                          child: Text('${d.rain.round()}% rain',
                              style: ts(12, c: kGrey))),
                      Text('${d.max.round()}° / ${d.min.round()}°',
                          style: ts(14, w: FontWeight.w700)),
                    ]),
                  ),
              ]),
            ),
            const SizedBox(height: 10),
            Center(
                child: Text('Weather data: Open-Meteo.com',
                    style: ts(11, c: kGrey))),
          ]);
        },
      ),
    );
  }
}

// ═════════════════════════ Reminders ═════════════════════════
String leadLabel(int m) {
  switch (m) {
    case 10:
      return '10 min before';
    case 30:
      return '30 min before';
    case 60:
      return '1 hour before';
    case 1440:
      return '1 day before';
    default:
      return 'At the time';
  }
}

String kindLabel(String k) {
  switch (k) {
    case 'spray':
      return 'Spray treatment';
    case 'water':
      return 'Watering';
    case 'fertilize':
      return 'Fertilizing';
    case 'scan':
      return 'Follow-up scan';
    default:
      return 'Other';
  }
}

IconData kindIcon(String k) {
  switch (k) {
    case 'spray':
      return Icons.medical_services_outlined;
    case 'water':
      return Icons.water_drop_outlined;
    case 'fertilize':
      return Icons.science_outlined;
    case 'scan':
      return Icons.document_scanner_outlined;
    default:
      return Icons.alarm;
  }
}

class Reminder {
  Reminder({
    required this.id,
    required this.title,
    required this.kind,
    required this.when,
    this.repeat = 'none',
    this.lead = 0,
    this.done = false,
    this.fired = false,
  });
  final String id;
  String title, kind, repeat; // repeat: none / daily / weekly
  DateTime when;
  int lead; // notify this many minutes BEFORE the reminder time
  bool done, fired;

  Map<String, dynamic> toJson() => {
        'id': id,
        't': title,
        'k': kind,
        'w': when.millisecondsSinceEpoch,
        'rep': repeat,
        'd': done,
        'f': fired,
        'l': lead,
      };

  factory Reminder.fromJson(Map<String, dynamic> j) => Reminder(
        id: j['id'].toString(),
        title: j['t'].toString(),
        kind: j['k'].toString(),
        when: DateTime.fromMillisecondsSinceEpoch(j['w'] as int),
        repeat: (j['rep'] ?? 'none').toString(),
        done: j['d'] == true,
        fired: j['f'] == true,
        lead: (j['l'] as num?)?.toInt() ?? 0,
      );
}

final ValueNotifier<List<Reminder>> reminders =
    ValueNotifier<List<Reminder>>([]);

/// Reminders are saved on this device, per user. They notify the user
/// inside the app (the bell + a message). Phone notifications while the app
/// is closed need an extra package and Android/iOS setup.
class Reminders {
  static String _key() => 'plantiva_reminders_${userEmail.value}';

  static Future<void> _save() async {
    final p = await SharedPreferences.getInstance();
    await p.setString(
        _key(), jsonEncode(reminders.value.map((r) => r.toJson()).toList()));
  }

  static Future<void> load() async {
    reminders.value = [];
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_key());
    if (raw == null) return;
    try {
      reminders.value = (jsonDecode(raw) as List)
          .map((e) => Reminder.fromJson(Map<String, dynamic>.from(e)))
          .toList();
    } catch (_) {}
  }

  static Future<void> add(Reminder r) async {
    reminders.value = [...reminders.value, r];
    await _save();
  }

  static Future<void> toggleDone(Reminder r) async {
    r.done = !r.done;
    reminders.value = List.of(reminders.value);
    await _save();
  }

  static Future<void> remove(Reminder r) async {
    reminders.value = reminders.value.where((x) => x.id != r.id).toList();
    await _save();
  }

  /// Fires every reminder that is due. Returns the ones that just fired.
  static Future<List<Reminder>> checkDue() async {
    final now = DateTime.now();
    final fired = <Reminder>[];
    var changed = false;
    for (final r in reminders.value) {
      final fireAt = r.when.subtract(Duration(minutes: r.lead));
      if (r.done || r.fired || fireAt.isAfter(now)) continue;
      fired.add(r);
      await Notifs.add(
          'remind',
          'Reminder',
          r.lead > 0
              ? '${r.title} (at ${fmtTime(r.when)})'
              : r.title);
      if (r.repeat == 'none') {
        r.fired = true;
      } else {
        final step = r.repeat == 'daily'
            ? const Duration(days: 1)
            : const Duration(days: 7);
        while (!r.when.subtract(Duration(minutes: r.lead)).isAfter(now)) {
          r.when = r.when.add(step);
        }
      }
      changed = true;
    }
    if (changed) {
      reminders.value = List.of(reminders.value);
      await _save();
    }
    return fired;
  }
}

void showAddReminder(BuildContext context,
    {String? title, String? kind, DateTime? when}) {
  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.white,
    shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (ctx) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
      child: AddReminderSheet(title: title, kind: kind, when: when),
    ),
  );
}

class AddReminderSheet extends StatefulWidget {
  const AddReminderSheet({super.key, this.title, this.kind, this.when});
  final String? title, kind;
  final DateTime? when;
  @override
  State<AddReminderSheet> createState() => _AddReminderSheetState();
}

class _AddReminderSheetState extends State<AddReminderSheet> {
  late final TextEditingController title =
      TextEditingController(text: widget.title ?? '');
  late String kind = widget.kind ?? 'spray';
  late DateTime date =
      widget.when ?? DateTime.now().add(const Duration(hours: 1));
  late TimeOfDay time = TimeOfDay.fromDateTime(date);
  String repeat = 'none';
  int lead = 0;

  @override
  void dispose() {
    title.dispose();
    super.dispose();
  }

  Future<void> pickDate() async {
    final d = await showDatePicker(
      context: context,
      initialDate: date,
      firstDate: DateTime.now().subtract(const Duration(days: 1)),
      lastDate: DateTime.now().add(const Duration(days: 730)),
    );
    if (d != null) setState(() => date = d);
  }

  Future<void> pickTime() async {
    final t = await showTimePicker(context: context, initialTime: time);
    if (t != null) setState(() => time = t);
  }

  Future<void> save() async {
    final t = title.text.trim();
    if (t.isEmpty) {
      toast(context, 'Enter a title for the reminder');
      return;
    }
    final when = DateTime(date.year, date.month, date.day, time.hour, time.minute);
    if (!when.isAfter(DateTime.now())) {
      toast(context, 'Choose a time in the future');
      return;
    }
    if (!when.subtract(Duration(minutes: lead)).isAfter(DateTime.now())) {
      toast(context,
          'That notification time has already passed. Choose a shorter "Notify me" option.');
      return;
    }
    await Reminders.add(Reminder(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      title: t,
      kind: kind,
      when: when,
      repeat: repeat,
      lead: lead,
    ));
    if (!mounted) return;
    toast(context, 'Reminder set for ${fmtDate(when)}, ${fmtTime(when)}');
    Navigator.pop(context);
  }

  Widget pickerBox(IconData i, String text, VoidCallback onTap) => Expanded(
        child: GestureDetector(
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
            decoration: BoxDecoration(
                color: kSoft, borderRadius: BorderRadius.circular(14)),
            child: Row(children: [
              Icon(i, color: kGreen, size: 20),
              const SizedBox(width: 8),
              Text(text, style: ts(14, w: FontWeight.w700)),
            ]),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final when = DateTime(date.year, date.month, date.day, time.hour, time.minute);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('New reminder', style: ts(20, w: FontWeight.w800)),
          const SizedBox(height: 14),
          TextField(
            controller: title,
            decoration: InputDecoration(
              hintText: 'e.g. Spray copper fungicide',
              filled: true,
              fillColor: Colors.white,
              enabledBorder: ob(kBorder),
              focusedBorder: ob(kGreen),
            ),
          ),
          const SizedBox(height: 14),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final k in ['spray', 'water', 'fertilize', 'scan', 'other'])
              ChoiceChip(
                selected: kind == k,
                selectedColor: kGreen,
                backgroundColor: kSoft,
                side: BorderSide.none,
                avatar: Icon(kindIcon(k),
                    size: 16, color: kind == k ? Colors.white : kGreen),
                label: Text(kindLabel(k),
                    style: ts(12,
                        w: FontWeight.w700,
                        c: kind == k ? Colors.white : kDark)),
                onSelected: (_) => setState(() => kind = k),
              ),
          ]),
          const SizedBox(height: 14),
          Row(children: [
            pickerBox(Icons.calendar_today_outlined, fmtDate(when), pickDate),
            const SizedBox(width: 10),
            pickerBox(Icons.access_time, fmtTime(when), pickTime),
          ]),
          const SizedBox(height: 14),
          Text('Repeat', style: ts(13, w: FontWeight.w700, c: kGrey)),
          const SizedBox(height: 6),
          Wrap(spacing: 8, children: [
            for (final r in ['none', 'daily', 'weekly'])
              ChoiceChip(
                selected: repeat == r,
                selectedColor: kGreen,
                backgroundColor: kSoft,
                side: BorderSide.none,
                label: Text(
                    r == 'none' ? 'Once' : (r == 'daily' ? 'Daily' : 'Weekly'),
                    style: ts(12,
                        w: FontWeight.w700,
                        c: repeat == r ? Colors.white : kDark)),
                onSelected: (_) => setState(() => repeat = r),
              ),
          ]),
          const SizedBox(height: 14),
          Text('Notify me', style: ts(13, w: FontWeight.w700, c: kGrey)),
          const SizedBox(height: 6),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final m in [0, 10, 30, 60, 1440])
              ChoiceChip(
                selected: lead == m,
                selectedColor: kGreen,
                backgroundColor: kSoft,
                side: BorderSide.none,
                label: Text(leadLabel(m),
                    style: ts(12,
                        w: FontWeight.w700,
                        c: lead == m ? Colors.white : kDark)),
                onSelected: (_) => setState(() => lead = m),
              ),
          ]),
          const SizedBox(height: 18),
          PrimaryButton('Save reminder', icon: Icons.check, onTap: save),
        ],
      ),
    );
  }
}

class RemindersPage extends StatelessWidget {
  const RemindersPage({super.key});

  Widget tile(Reminder r) {
    final now = DateTime.now();
    final overdue = !r.done && (r.fired || !r.when.isAfter(now));
    final status = r.done ? 'Done' : (overdue ? 'Overdue' : 'Upcoming');
    final fg = r.done ? kGreen : (overdue ? kOrange : kGrey);
    return Dismissible(
      key: ValueKey(r.id),
      direction: DismissDirection.endToStart,
      background: Container(
        margin: const EdgeInsets.only(bottom: 10),
        decoration: BoxDecoration(
            color: const Color(0xFFFBDADA),
            borderRadius: BorderRadius.circular(20)),
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 20),
        child: const Icon(Icons.delete_outline, color: Colors.red),
      ),
      onDismissed: (_) => Reminders.remove(r),
      child: Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: AppCard(
          padding: const EdgeInsets.all(12),
          child: Row(children: [
            CircleAvatar(
              backgroundColor: overdue ? kOrangeSoft : kSoft,
              child: Icon(kindIcon(r.kind),
                  color: overdue ? kOrange : kGreen, size: 22),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(r.title,
                    style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                        color: r.done ? kGrey : kDark,
                        decoration:
                            r.done ? TextDecoration.lineThrough : null)),
                const SizedBox(height: 2),
                Text(
                    '${fmtDate(r.when)}, ${fmtTime(r.when)}'
                    '${r.repeat == 'none' ? '' : ' • ${r.repeat == 'daily' ? 'Daily' : 'Weekly'}'}'
                    '${r.lead > 0 ? ' • ${leadLabel(r.lead)}' : ''}',
                    style: ts(12, c: kGrey)),
                const SizedBox(height: 2),
                Text(status, style: ts(11, w: FontWeight.w800, c: fg)),
              ]),
            ),
            Checkbox(
              value: r.done,
              activeColor: kGreen,
              onChanged: (_) => Reminders.toggleDone(r),
            ),
          ]),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: kBg,
        surfaceTintColor: kBg,
        title: const Text('Reminders'),
      ),
      floatingActionButton: FloatingActionButton.extended(
        backgroundColor: kGreen,
        foregroundColor: Colors.white,
        onPressed: () => showAddReminder(context),
        icon: const Icon(Icons.add),
        label: const Text('Add reminder'),
      ),
      body: ValueListenableBuilder<List<Reminder>>(
        valueListenable: reminders,
        builder: (_, list, __) {
          final sorted = List<Reminder>.of(list)
            ..sort((a, b) {
              if (a.done != b.done) return a.done ? 1 : -1;
              return a.when.compareTo(b.when);
            });
          if (sorted.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(30),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.alarm_off_outlined, size: 44, color: kGrey),
                  const SizedBox(height: 12),
                  Text('No reminders yet',
                      style: ts(16, w: FontWeight.w800)),
                  const SizedBox(height: 6),
                  Text(
                      'Add reminders for sprays, watering, fertilizing and follow-up scans.',
                      textAlign: TextAlign.center,
                      style: ts(13, c: kGrey)),
                ]),
              ),
            );
          }
          return ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 90),
              children: [for (final r in sorted) tile(r)]);
        },
      ),
    );
  }
}


// ═════════════════════════ Password rules ═════════════════════════
/// Used when creating an account. Login does not use it, so existing
/// accounts with older passwords can still log in.
String? passwordError(String? v) {
  final p = v ?? '';
  if (p.length < 8) return 'Password must be at least 8 characters';
  if (p.contains(RegExp(r'\s'))) return 'Password cannot contain spaces';
  if (!RegExp(r'[A-Za-z]').hasMatch(p)) return 'Add at least one letter';
  if (!RegExp(r'[0-9]').hasMatch(p)) return 'Add at least one number';
  if (!RegExp(r'[^A-Za-z0-9\s]').hasMatch(p)) {
    return 'Add at least one special character like @ or #';
  }
  return null;
}

class PasswordRules extends StatelessWidget {
  const PasswordRules(this.p, {super.key});
  final String p;

  Widget rule(bool ok, String t) => Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Row(children: [
          Icon(ok ? Icons.check_circle : Icons.radio_button_unchecked,
              size: 16, color: ok ? kGreen : kGrey),
          const SizedBox(width: 6),
          Text(t, style: ts(12, c: ok ? kGreen : kGrey)),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        rule(p.length >= 8, 'At least 8 characters'),
        rule(RegExp(r'[A-Za-z]').hasMatch(p), 'Letters (a-z)'),
        rule(RegExp(r'[0-9]').hasMatch(p), 'Numbers (0-9)'),
        rule(RegExp(r'[^A-Za-z0-9\s]').hasMatch(p),
            'A special character like @ or #'),
      ]),
    );
  }
}