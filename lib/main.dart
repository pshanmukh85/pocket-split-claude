import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_notification_listener/flutter_notification_listener.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import 'animations.dart';
import 'themes.dart';

const String kPaymentPortName = 'pocketsplit_payment_port';

const String kSupabaseSetupSql = '''-- PocketSplit v4.0 Supabase Setup SQL
create table if not exists public.expenses (
  id text primary key,
  merchant text not null,
  amount double precision not null,
  category text not null default 'Other',
  date timestamptz not null default now(),
  split_with jsonb not null default '[]'::jsonb,
  settled jsonb not null default '[]'::jsonb
);

alter table public.expenses enable row level security;

drop policy if exists "Allow app sync on expenses" on public.expenses;
create policy "Allow app sync on expenses"
  on public.expenses
  for all
  to anon, authenticated
  using (true)
  with check (true);
''';

const List<String> kCategories = [
  'Food',
  'Hostel & Bills',
  'Travel',
  'Shopping',
  'Investments & SIP',
  'Other',
];

const List<String> kPaymentModes = ['Cash', 'UPI', 'Card'];

const List<String> kMonthNames = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

const List<String> kPaymentPackageHints = [
  'com.naviapp', // Navi UPI
  'paisa',       // Google Pay
  'phonepe',
  'paytm',
  'amazon',
  'upi',
  'bhim',
  'cred',
  'dreamplug',
  'supermoney',
  'fampay',
  'slice',
  'mobikwik',
  'freecharge',
  'messaging',   // Google / Samsung / OEM Messages
  'mms',
  'sms',
  'sbi',
  'hdfc',
  'icici',
  'axis',
  'kotak',
  'yono',
  'bank',
  'groww',
];

const List<FloatingNavItem> kNavItems = [
  FloatingNavItem(
    icon: Icons.account_balance_wallet_outlined,
    activeIcon: Icons.account_balance_wallet,
    label: 'Expenses',
  ),
  FloatingNavItem(
    icon: Icons.pie_chart_outline,
    activeIcon: Icons.pie_chart,
    label: 'Charts',
  ),
  FloatingNavItem(
    icon: Icons.group_outlined,
    activeIcon: Icons.group,
    label: 'Splits',
  ),
  FloatingNavItem(
    icon: Icons.settings_outlined,
    activeIcon: Icons.settings,
    label: 'Settings',
  ),
];

class QuickTemplate {
  final String id;
  final String label;
  final String merchant;
  final double amount;
  final String category;
  final String paymentMode;
  final bool isFixed;

  const QuickTemplate({
    required this.id,
    required this.label,
    required this.merchant,
    required this.amount,
    required this.category,
    required this.paymentMode,
    this.isFixed = false,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'label': label,
        'merchant': merchant,
        'amount': amount,
        'category': category,
        'payment_mode': paymentMode,
        'is_fixed': isFixed,
      };

  factory QuickTemplate.fromJson(Map<String, dynamic> map) {
    final amt = (map['amount'] as num?)?.toDouble() ?? 0.0;
    final merch = map['merchant']?.toString() ?? 'Quick Spend';
    final rawLabel = map['label']?.toString().trim() ?? '';
    final amtText = amt % 1 == 0 ? amt.toStringAsFixed(0) : amt.toStringAsFixed(2);
    return QuickTemplate(
      id: map['id']?.toString() ?? DateTime.now().millisecondsSinceEpoch.toString(),
      label: rawLabel.isEmpty ? '$merch ₹$amtText' : rawLabel,
      merchant: merch,
      amount: amt,
      category: kCategories.contains(map['category'])
          ? map['category'].toString()
          : 'Other',
      paymentMode: kPaymentModes.contains(map['payment_mode'])
          ? map['payment_mode'].toString()
          : 'Cash',
      isFixed: map['is_fixed'] == true,
    );
  }
}

const List<QuickTemplate> kQuickTemplates = [
  QuickTemplate(
    id: 'tpl_chai',
    label: 'Chai ₹15',
    merchant: 'Chai',
    amount: 15,
    category: 'Food',
    paymentMode: 'Cash',
  ),
  QuickTemplate(
    id: 'tpl_auto',
    label: 'Auto ₹30',
    merchant: 'Auto Fare',
    amount: 30,
    category: 'Travel',
    paymentMode: 'Cash',
  ),
  QuickTemplate(
    id: 'tpl_snacks',
    label: 'Snacks ₹50',
    merchant: 'Snacks',
    amount: 50,
    category: 'Food',
    paymentMode: 'Cash',
  ),
  QuickTemplate(
    id: 'tpl_mess',
    label: 'Mess ₹80',
    merchant: 'Mess Meal',
    amount: 80,
    category: 'Food',
    paymentMode: 'UPI',
  ),
  QuickTemplate(
    id: 'tpl_print',
    label: 'Print ₹20',
    merchant: 'Xerox & Print',
    amount: 20,
    category: 'Other',
    paymentMode: 'Cash',
  ),
];

Map<String, String> buildSupabaseHeaders(String key) {
  final clean = key.trim();
  return {
    'apikey': clean,
    if (!clean.startsWith('sb_publishable_'))
      'Authorization': 'Bearer $clean',
    'Content-Type': 'application/json',
    'Prefer': 'resolution=merge-duplicates',
  };
}

/// Indian digit grouping: 1234567 -> 12,34,567
String inr(num value, [int decimals = 0]) {
  final parts = value.abs().toStringAsFixed(decimals).split('.');
  var head = parts[0];
  if (head.length > 3) {
    final front = head.substring(0, head.length - 3);
    head = '${front.replaceAll(RegExp(r'\B(?=(\d\d)+(?!\d))'), ',')},'
        '${head.substring(head.length - 3)}';
  }
  final sign = value < 0 ? '-' : '';
  return decimals > 0 ? '$sign$head.${parts[1]}' : '$sign$head';
}

/// Forgiving INR number parser (handles ₹ symbol, commas, and spaces)
double? parseAmount(String raw) {
  final cleaned = raw.replaceAll(RegExp(r'[₹,\s]'), '').trim();
  return double.tryParse(cleaned);
}

IconData categoryIcon(String cat) {
  switch (cat) {
    case 'Food':
      return Icons.restaurant;
    case 'Hostel & Bills':
      return Icons.home_work;
    case 'Travel':
      return Icons.directions_bus;
    case 'Shopping':
      return Icons.shopping_bag;
    case 'Investments & SIP':
      return Icons.trending_up;
    default:
      return Icons.receipt_long;
  }
}

Color categoryColor(String cat) {
  switch (cat) {
    case 'Food':
      return const Color(0xFFFF7043);
    case 'Hostel & Bills':
      return const Color(0xFF42A5F5);
    case 'Travel':
      return const Color(0xFFAB47BC);
    case 'Shopping':
      return const Color(0xFFFFCA28);
    case 'Investments & SIP':
      return const Color(0xFF00E676);
    default:
      return const Color(0xFF26A69A);
  }
}

IconData paymentModeIcon(String mode) {
  switch (mode) {
    case 'Cash':
      return Icons.payments_outlined;
    case 'Card':
      return Icons.credit_card;
    default:
      return Icons.qr_code_2;
  }
}

Color paymentModeColor(String mode) {
  switch (mode) {
    case 'Cash':
      return const Color(0xFF66BB6A);
    case 'Card':
      return const Color(0xFF42A5F5);
    default:
      return const Color(0xFF26C6DA);
  }
}

bool isFixedPaymentText(String text) {
  final t = text.toLowerCase();
  return RegExp(
    r'autopay|auto-pay|auto pay|auto[- ]?debit|standing instruction|recurring|e-mandate|emandate|mandate|\bnach\b|\becs\b|'
    r'\bsip\b|mutual fund|\bmf\b|groww|iccl|bse star|kuvera|zerodha|coin |'
    r'jiofiber|jio fiber|jio postpaid|postpaid|broadband|fibernet|xstream|internet bill|'
    r'hostel fee|mess fee|water bill|gas bill|\bdth\b|\brent\b|electricity bill|\bemi\b|'
    r'netflix|spotify|youtube premium|amazon prime|icloud|google one|subscription',
  ).hasMatch(t);
}

String guessCategory(String text) {
  final t = text.toLowerCase();
  if (RegExp(
    r'\b(?:\bsip\b|mutual fund|\bmf\b|groww|iccl|bse star|zerodha|kuvera|nifty|etf|stock|nse|bse)s?\b',
  ).hasMatch(t)) {
    return 'Investments & SIP';
  }
  if (RegExp(
    r'\b(?:hostel|rent|jio|jiofiber|fibernet|airtel|vi|bsnl|wifi|broadband|fiber|postpaid|recharge|bill|laundry|electricity|netflix|spotify|subscription|emi)s?\b',
  ).hasMatch(t)) {
    return 'Hostel & Bills';
  }
  if (RegExp(
    r'\b(?:zomato|swiggy|mess|canteen|cafe|tea|chai|coffee|pizza|biryani|food|bakery|hotel|juice|snacks)s?\b',
  ).hasMatch(t)) {
    return 'Food';
  }
  if (RegExp(
    r'\b(?:uber|ola|rapido|auto(?![ -]?pay)|bus|irctc|train|petrol|fuel|metro|redbus)s?\b',
  ).hasMatch(t)) {
    return 'Travel';
  }
  if (RegExp(
    r'\b(?:amazon|flipkart|myntra|blinkit|zepto|instamart|dmart|mart|store|bazaar)s?\b',
  ).hasMatch(t)) {
    return 'Shopping';
  }
  return 'Other';
}

Uri buildUpiUri({
  required String upiId,
  required String payeeName,
  required double amount,
  required String note,
}) {
  final cleanId = upiId.replaceAll(RegExp(r'\s+'), '');
  final cleanName =
      payeeName.trim().isEmpty ? 'PocketSplit' : payeeName.trim();
  final rawNote = note.trim().isEmpty ? 'PocketSplit settle' : note.trim();
  final shortNote = rawNote.length > 50 ? rawNote.substring(0, 50) : rawNote;

  return Uri.parse(
    'upi://pay?pa=$cleanId'
    '&pn=${Uri.encodeComponent(cleanName)}'
    '&am=${amount.toStringAsFixed(2)}'
    '&cu=INR'
    '&tn=${Uri.encodeComponent(shortNote)}',
  );
}

class ParsedPayment {
  final double amount;
  final String merchant;
  final String category;
  final bool isFixed;
  final bool isCredit;

  ParsedPayment({
    required this.amount,
    required this.merchant,
    required this.category,
    this.isFixed = false,
    this.isCredit = false,
  });
}

ParsedPayment? parsePaymentNotification(String rawText) {
  final text = rawText.replaceAll('\n', ' ').trim();
  final lower = text.toLowerCase();

  bool has(String pattern) => RegExp(pattern).hasMatch(lower);

  // 1. Never money that has actually moved
  if (has(r'\botp\b|failed|declined|insufficient|not (?:been )?(?:debited|credited)|'
      r'requested|requesting|collect request|payment request|'
      r'will be (?:debited|credited)|to be (?:debited|credited)|'
      r'upcoming|scheduled|reminder|is due|due on|bill generated|'
      r'mandate (?:created|registered|approved|paused|revoked|cancelled)')) {
    return null;
  }

  // Promo words only block messages that don't confirm a real transaction
  final confirmed = has(r'\bdebited\b|(?:is|has been) (?:credited|paid)|'
      r'\ba/?c\b.*\bcredited\b|payment (?:is |was )?successful|'
      r'successfully paid|paid successfully|you(?:.ve| have)? (?:paid|received)|'
      r'(?:^|\s)(?:paid|sent)\s+(?:rs\.?|inr|₹|[0-9])|\bupi lite\b');
  if (!confirmed &&
      has(r'\b(?:offer|claim|scratch|unlock|refer|referral|won|coins|reward|'
          r'cashback|loan|insurance)s?\b|starting at|up ?to\b')) {
    return null;
  }

  // 2. Money out or money in?
  // A biller saying "we received your payment" means you paid a bill
  final debitAt = lower.indexOf(RegExp(
      r'\b(?:debited|paid|sent|spent|deducted|transferred|withdrawn|'
      r'payment of|payment successful|upi lite|trf to|auto-?pay|mandate executed)\b'));
  final creditAt = lower.indexOf(RegExp(
      r'\b(?:received|credited|deposited|refunded|refund|reversed)\b'));
  final billAck = has(r'received your payment|'
      r'payment (?:of [^.]*?)?(?:has been |is )?received (?:for|towards)');
  final serviceAck = (debitAt >= 0 || creditAt >= 0) &&
      has(r'\b(?:recharge|bill|sip|units|folio)\b') &&
      !has(r'\ba/?c\b|refund|reversed|cashback');

  final bool isCredit;
  if (billAck || serviceAck) {
    isCredit = false;
  } else if (has(r'credited (?:to|in) (?:your|ur)\b|(?:your|ur) a/?c[^.]*?\bcredited|'
      r'received from|paid you|sent you|sent [^.]*? to you\b')) {
    isCredit = true;
  } else if (has(r'\bdebited\b')) {
    isCredit = false;
  } else if (creditAt >= 0 && (debitAt < 0 || creditAt < debitAt)) {
    isCredit = true;
  } else if (debitAt >= 0) {
    isCredit = false;
  } else {
    return null;
  }

  // 3. Extract INR amount
  final currencyMatch = RegExp(
    r'(?:rs\.?|inr|₹)\s*([0-9,]+(?:\.[0-9]{1,2})?)',
    caseSensitive: false,
  ).firstMatch(text);
  final debitByMatch = RegExp(
    r'(?:debited by|credited by|received|paid|sent|spent|deducted|payment of|autopay of)\s*(?:rs\.?|inr|₹)?\s*([0-9,]+(?:\.[0-9]{1,2})?)',
    caseSensitive: false,
  ).firstMatch(text);

  final amtStr = (currencyMatch?.group(1) ?? debitByMatch?.group(1))
      ?.replaceAll(',', '');
  final amount = double.tryParse(amtStr ?? '');
  if (amount == null || amount <= 0 || amount > 500000) return null;

  // 4. Extract and clean merchant name (word boundaries avoid matching "auto pay" or "for Rs 50")
  final merchMatch = RegExp(
    r'\b(?:paid to|trf to|transferred to|sent to|to|at|vpa|for)\s+(?!(?:rs\.?|inr|₹)\b)([A-Za-z0-9 &._@-]{2,28})',
    caseSensitive: false,
  ).firstMatch(text);

  String merchant = merchMatch?.group(1)?.trim() ?? 'UPI Payment';
  merchant = merchant
      .replaceAll(
        RegExp(
          r'\s+(?:successful|successfully|completed|done|on|via|using|through|with|ref|refno|upi|from|date|if|avl|bal)\b.*$',
          caseSensitive: false,
        ),
        '',
      )
      .replaceAll(RegExp(r'[.,;:\-]+$'), '')
      .trim();
  if (merchant.length < 2) merchant = 'UPI Payment';

  if (isCredit) {
    final from = RegExp(
      r'\b(?:from|by)\s+(?!(?:rs\.?|inr|₹|a/?c)\b)([A-Za-z][A-Za-z0-9 &._@-]{1,27})',
      caseSensitive: false,
    ).firstMatch(text)?.group(1);
    final name = from
        ?.replaceAll(RegExp(r'\s+(?:on|via|using|ref|upi|avl|bal)\b.*$',
            caseSensitive: false), '')
        .replaceAll(RegExp(r'[.,;:\-]+$'), '')
        .trim();
    return ParsedPayment(
      amount: amount,
      merchant: (name == null || name.isEmpty) ? 'Money received' : 'From $name',
      category: 'Other',
      isCredit: true,
    );
  }

  final combined = '$merchant $text';
  final category = guessCategory(combined);
  final isFixed =
      isFixedPaymentText(combined) || category == 'Investments & SIP';

  return ParsedPayment(
    amount: amount,
    merchant: merchant,
    category: category,
    isFixed: isFixed,
  );
}

/// Runs in a background isolate even when PocketSplit is closed
@pragma('vm:entry-point')
void paymentNotificationCallback(NotificationEvent evt) async {
  WidgetsFlutterBinding.ensureInitialized();

  final pkg = (evt.packageName ?? '').toLowerCase();
  if (pkg.contains('pocket_split')) return;

  final isTargetApp = kPaymentPackageHints.any((hint) => pkg.contains(hint));
  if (!isTargetApp) return;

  final combined = '${evt.title ?? ''} ${evt.text ?? ''}'.trim();
  if (combined.isEmpty) return;

  final parsed = parsePaymentNotification(combined);
  if (parsed == null) return;

  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();

  if (parsed.isCredit) {
    final List<ExtraFund> funds = [];
    try {
      final decoded =
          jsonDecode(prefs.getString('extra_funds_v1') ?? '[]') as List<dynamic>;
      for (final x in decoded) {
        funds.add(ExtraFund.fromJson(x as Map<String, dynamic>));
      }
    } catch (_) {}
    final now = DateTime.now();
    if (funds.any((f) =>
        now.difference(f.date).inSeconds.abs() <= 120 &&
        (f.amount - parsed.amount).abs() < 0.01)) {
      return;
    }
    funds.insert(
      0,
      ExtraFund(
        id: now.microsecondsSinceEpoch.toString(),
        source: parsed.merchant,
        amount: parsed.amount,
        date: now,
      ),
    );
    await prefs.setString(
      'extra_funds_v1',
      jsonEncode(funds.map((f) => f.toJson()).toList()),
    );
    IsolateNameServer.lookupPortByName(kPaymentPortName)?.send('credit');
    return;
  }

  final raw = prefs.getString('expenses_v1');
  final List<Expense> expenses = [];
  if (raw != null && raw.isNotEmpty) {
    try {
      final decoded = jsonDecode(raw) as List<dynamic>;
      for (final item in decoded) {
        expenses.add(Expense.fromJson(item as Map<String, dynamic>));
      }
    } catch (_) {}
  }

  // Deduplicate same amount within 2 minutes (Navi push + bank SMS)
  final now = DateTime.now();
  final isDuplicate = expenses.any((e) {
    final diff = now.difference(e.date).inSeconds.abs();
    return diff <= 120 && (e.amount - parsed.amount).abs() < 0.01;
  });
  if (isDuplicate) return;

  final expense = Expense(
    id: now.microsecondsSinceEpoch.toString(),
    merchant: parsed.merchant,
    amount: parsed.amount,
    category: parsed.category,
    date: now,
    paymentMode: 'UPI',
    autoDetected: true,
    isFixed: parsed.isFixed,
  );

  expenses.insert(0, expense);
  await prefs.setString(
    'expenses_v1',
    jsonEncode(expenses.map((e) => e.toJson()).toList()),
  );

  final supaUrl = (prefs.getString('supabase_url') ?? '').trim();
  final supaKey = (prefs.getString('supabase_key') ?? '').trim();
  if (supaUrl.isNotEmpty && supaKey.isNotEmpty) {
    try {
      await http
          .post(
            Uri.parse('$supaUrl/rest/v1/expenses'),
            headers: buildSupabaseHeaders(supaKey),
            body: jsonEncode(expense.toSupabaseJson()),
          )
          .timeout(const Duration(seconds: 12));
    } catch (_) {}
  }

  final sendPort = IsolateNameServer.lookupPortByName(kPaymentPortName);
  sendPort?.send(expense.id);
}

void main() => runApp(const PocketSplitApp());

class PocketSplitApp extends StatefulWidget {
  const PocketSplitApp({super.key});

  @override
  State<PocketSplitApp> createState() => _PocketSplitAppState();
}

class _PocketSplitAppState extends State<PocketSplitApp> {
  final ThemeController _themeController = ThemeController();

  @override
  void initState() {
    super.initState();
    _themeController.load();
  }

  @override
  void dispose() {
    _themeController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _themeController,
      builder: (context, _) {
        return MaterialApp(
          title: 'PocketSplit',
          debugShowCheckedModeBanner: false,
          theme: _themeController.buildThemeData(),
          themeAnimationDuration: const Duration(milliseconds: 380),
          themeAnimationCurve: Curves.easeOutCubic,
          home: AnimatedSplashOverlay(
            child: HomeScreen(themeController: _themeController),
          ),
        );
      },
    );
  }
}

class Expense {
  final String id;
  final String merchant;
  final double amount;
  final String category;
  final DateTime date;
  final String paymentMode;
  final List<String> splitWith;
  final List<String> settled;
  final bool autoDetected;
  final bool isFixed;

  Expense({
    required this.id,
    required this.merchant,
    required this.amount,
    required this.category,
    required this.date,
    this.paymentMode = 'UPI',
    this.splitWith = const [],
    this.settled = const [],
    this.autoDetected = false,
    this.isFixed = false,
  });

  double get perPersonShare =>
      splitWith.isEmpty ? amount : amount / (splitWith.length + 1);

  Map<String, dynamic> toJson() => {
        'id': id,
        'merchant': merchant,
        'amount': amount,
        'category': category,
        'date': date.toIso8601String(),
        'payment_mode': paymentMode,
        'split_with': splitWith,
        'settled': settled,
        'auto_detected': autoDetected,
        'is_fixed': isFixed,
      };

  // Keeps compatibility with the v1 Supabase table schema
  Map<String, dynamic> toSupabaseJson() => {
        'id': id,
        'merchant': merchant,
        'amount': amount,
        'category': category,
        'date': date.toIso8601String(),
        'split_with': splitWith,
        'settled': settled,
      };

  factory Expense.fromJson(Map<String, dynamic> map) => Expense(
        id: map['id'].toString(),
        merchant: map['merchant']?.toString() ?? 'Expense',
        amount: (map['amount'] as num?)?.toDouble() ?? 0.0,
        category: kCategories.contains(map['category'])
            ? map['category'].toString()
            : 'Other',
        date: DateTime.tryParse(map['date']?.toString() ?? '') ?? DateTime.now(),
        paymentMode: kPaymentModes.contains(map['payment_mode'])
            ? map['payment_mode'].toString()
            : 'UPI',
        splitWith: List<String>.from(map['split_with'] ?? const []),
        settled: List<String>.from(map['settled'] ?? const []),
        autoDetected: map['auto_detected'] == true,
        isFixed: map['is_fixed'] == true,
      );

  Expense copyWith({
    String? merchant,
    double? amount,
    String? category,
    DateTime? date,
    String? paymentMode,
    List<String>? splitWith,
    List<String>? settled,
    bool? autoDetected,
    bool? isFixed,
  }) =>
      Expense(
        id: id,
        merchant: merchant ?? this.merchant,
        amount: amount ?? this.amount,
        category: category ?? this.category,
        date: date ?? this.date,
        paymentMode: paymentMode ?? this.paymentMode,
        splitWith: splitWith ?? this.splitWith,
        settled: settled ?? this.settled,
        autoDetected: autoDetected ?? this.autoDetected,
        isFixed: isFixed ?? this.isFixed,
      );
}

class SavingsGoal {
  final String id;
  final String title;
  final double target;
  final double saved;

  SavingsGoal({
    required this.id,
    required this.title,
    required this.target,
    this.saved = 0,
  });

  double get progress => target > 0 ? (saved / target).clamp(0.0, 1.0) : 0.0;

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'target': target,
        'saved': saved,
      };

  factory SavingsGoal.fromJson(Map<String, dynamic> map) => SavingsGoal(
        id: map['id'].toString(),
        title: map['title']?.toString() ?? 'Goal',
        target: (map['target'] as num?)?.toDouble() ?? 1000,
        saved: (map['saved'] as num?)?.toDouble() ?? 0,
      );

  SavingsGoal copyWith({double? saved}) => SavingsGoal(
        id: id,
        title: title,
        target: target,
        saved: saved ?? this.saved,
      );
}

class ExtraFund {
  final String id;
  final String source;
  final double amount;
  final DateTime date;
  final String paymentMode;

  ExtraFund({
    required this.id,
    required this.source,
    required this.amount,
    required this.date,
    this.paymentMode = 'UPI',
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'source': source,
        'amount': amount,
        'date': date.toIso8601String(),
        'payment_mode': paymentMode,
      };

  factory ExtraFund.fromJson(Map<String, dynamic> map) => ExtraFund(
        id: map['id'].toString(),
        source: map['source']?.toString() ?? 'Extra Money',
        amount: (map['amount'] as num?)?.toDouble() ?? 0.0,
        date: DateTime.tryParse(map['date']?.toString() ?? '') ?? DateTime.now(),
        paymentMode: kPaymentModes.contains(map['payment_mode'])
            ? map['payment_mode'].toString()
            : 'UPI',
      );
}

class FriendLoan {
  final String id;
  final String friend;
  final double amount;
  final String note;
  final DateTime date;
  final String paymentMode;
  final bool isLent; // true = I lent to friend, false = I borrowed from friend
  final bool settled;

  const FriendLoan({
    required this.id,
    required this.friend,
    required this.amount,
    this.note = '',
    required this.date,
    this.paymentMode = 'UPI',
    required this.isLent,
    this.settled = false,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'friend': friend,
        'amount': amount,
        'note': note,
        'date': date.toIso8601String(),
        'payment_mode': paymentMode,
        'is_lent': isLent,
        'settled': settled,
      };

  factory FriendLoan.fromJson(Map<String, dynamic> map) => FriendLoan(
        id: map['id'].toString(),
        friend: map['friend']?.toString().trim().isNotEmpty == true
            ? map['friend'].toString().trim()
            : 'Friend',
        amount: (map['amount'] as num?)?.toDouble() ?? 0.0,
        note: map['note']?.toString() ?? '',
        date: DateTime.tryParse(map['date']?.toString() ?? '') ?? DateTime.now(),
        paymentMode: kPaymentModes.contains(map['payment_mode'])
            ? map['payment_mode'].toString()
            : 'UPI',
        isLent: map['is_lent'] != false,
        settled: map['settled'] == true,
      );

  FriendLoan copyWith({
    String? friend,
    double? amount,
    String? note,
    DateTime? date,
    String? paymentMode,
    bool? isLent,
    bool? settled,
  }) =>
      FriendLoan(
        id: id,
        friend: friend ?? this.friend,
        amount: amount ?? this.amount,
        note: note ?? this.note,
        date: date ?? this.date,
        paymentMode: paymentMode ?? this.paymentMode,
        isLent: isLent ?? this.isLent,
        settled: settled ?? this.settled,
      );
}


class DonutChartPainter extends CustomPainter {
  final Map<String, double> totals;
  final Color trackColor;
  final double progress;
  final double strokeWidth;

  DonutChartPainter({
    required this.totals,
    required this.trackColor,
    this.progress = 1.0,
    this.strokeWidth = 26,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = (math.min(size.width, size.height) - strokeWidth) / 2;
    final rect = Rect.fromCircle(center: center, radius: radius);

    final trackPaint = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    canvas.drawCircle(center, radius, trackPaint);

    final sum = totals.values.fold(0.0, (a, b) => a + b);
    if (sum <= 0 || progress <= 0) return;

    final entries = totals.entries.where((e) => e.value > 0).toList()
      ..sort((a, b) => b.value.compareTo(a.value));

    double startAngle = -math.pi / 2;
    final gap = entries.length > 1 ? 0.04 : 0.0;
    final maxSweep = 2 * math.pi * progress.clamp(0.0, 1.0);
    double drawn = 0;

    for (final entry in entries) {
      if (drawn >= maxSweep) break;
      final rawSweep = (entry.value / sum) * 2 * math.pi;
      final allowedSweep = math.min(rawSweep, maxSweep - drawn);
      final sweep = math.max(0.02, allowedSweep - gap);
      final paint = Paint()
        ..color = categoryColor(entry.key)
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.butt;

      canvas.drawArc(rect, startAngle + gap / 2, sweep, false, paint);
      startAngle += rawSweep;
      drawn += rawSweep;
    }
  }

  @override
  bool shouldRepaint(covariant DonutChartPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.totals != totals ||
      oldDelegate.trackColor != trackColor;
}

class HomeScreen extends StatefulWidget {
  final ThemeController themeController;

  const HomeScreen({super.key, required this.themeController});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  int _tabIndex = 0;
  bool _goingRight = true;
  DateTime _chartMonth = DateTime(DateTime.now().year, DateTime.now().month);
  String _chartScope = 'Daily'; // 'Daily', 'Fixed', 'All'
  List<Expense> _expenses = [];
  List<SavingsGoal> _goals = [];
  List<ExtraFund> _extraFunds = [];
  List<FriendLoan> _loans = [];
  String _splitsFilter = 'All'; // 'All', 'Splits', 'Lent', 'Borrowed'
  List<QuickTemplate> _quickTemplates = List<QuickTemplate>.from(kQuickTemplates);
  double _monthlyBudget = 5000;
  String _userUpiId = '';
  String _userUpiName = '';
  String _geminiKey = '';
  String _supabaseUrl = '';
  String _supabaseKey = '';
  Map<String, String> _friendUpiIds = {};

  String _searchQuery = '';
  String _modeFilter = 'All'; // 'All', 'Daily', 'Fixed', 'Cash', 'UPI', 'Card', 'Auto'
  String? _aiCoachInsight;
  bool _loadingCoach = false;
  bool _syncing = false;
  BurstEvent? _burstEvent;
  int _burstSeq = 0;

  bool _listenerHasPermission = false;
  bool _listenerRunning = false;
  Timer? _undoSnackBarTimer;
  final ReceivePort _uiPort = ReceivePort();

  int _idSeq = 0;
  final Map<String, int> _syncGen = {};

  final _dashboardScrollCtrl = ScrollController();
  final _chartsScrollCtrl = ScrollController();
  final _splitsScrollCtrl = ScrollController();
  final _settingsScrollCtrl = ScrollController();
  final _searchCtrl = TextEditingController();
  final _budgetCtrl = TextEditingController();
  final _upiIdCtrl = TextEditingController();
  final _upiNameCtrl = TextEditingController();
  final _geminiCtrl = TextEditingController();
  final _supaUrlCtrl = TextEditingController();
  final _supaKeyCtrl = TextEditingController();

  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  bool get _hasSupabase =>
      _supabaseUrl.trim().isNotEmpty && _supabaseKey.trim().isNotEmpty;

  bool get _isDark => Theme.of(context).brightness == Brightness.dark;
  Color get _positiveColor =>
      _isDark ? Colors.greenAccent : const Color(0xFF15803D);
  Color get _warningColor =>
      _isDark ? Colors.amberAccent : const Color(0xFFB45309);
  Color get _autoColor =>
      _isDark ? Colors.tealAccent : const Color(0xFF0F766E);
  Color get _fixedColor =>
      _isDark ? const Color(0xFFB388FF) : const Color(0xFF6D28D9);

  String _nextId() => '${DateTime.now().millisecondsSinceEpoch}_${++_idSeq}';

  void _showToast(
    String message, {
    Duration duration = const Duration(seconds: 3),
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    _undoSnackBarTimer?.cancel();
    messenger.clearSnackBars();
    final controller = messenger.showSnackBar(
      SnackBar(
        persist: false,
        duration: duration,
        behavior: SnackBarBehavior.floating,
        dismissDirection: DismissDirection.horizontal,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        content: Text(message),
        action: actionLabel != null && onAction != null
            ? SnackBarAction(
                label: actionLabel,
                onPressed: () {
                  _undoSnackBarTimer?.cancel();
                  onAction();
                },
              )
            : null,
      ),
    );
    _undoSnackBarTimer = Timer(duration, () {
      if (mounted) controller.close();
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadData();
    _initAutoDetect();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    IsolateNameServer.removePortNameMapping(kPaymentPortName);
    _undoSnackBarTimer?.cancel();
    _uiPort.close();
    _dashboardScrollCtrl.dispose();
    _chartsScrollCtrl.dispose();
    _splitsScrollCtrl.dispose();
    _settingsScrollCtrl.dispose();
    _searchCtrl.dispose();
    _budgetCtrl.dispose();
    _upiIdCtrl.dispose();
    _upiNameCtrl.dispose();
    _geminiCtrl.dispose();
    _supaUrlCtrl.dispose();
    _supaKeyCtrl.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _reloadLocalExpenses();
      _refreshListenerStatus();
    }
  }

  void _triggerBurst({
    required String label,
    required Color color,
    required IconData icon,
  }) {
    if (!mounted) return;
    setState(() {
      _burstSeq++;
      _burstEvent = BurstEvent(
        id: _burstSeq,
        label: label,
        color: color,
        icon: icon,
      );
    });
  }

  Future<void> _initAutoDetect() async {
    if (!_isAndroid) return;

    IsolateNameServer.removePortNameMapping(kPaymentPortName);
    IsolateNameServer.registerPortWithName(_uiPort.sendPort, kPaymentPortName);
    _uiPort.listen((_) async {
      await _reloadLocalExpenses();
      if (mounted) {
        HapticFeedback.mediumImpact();
        _triggerBurst(
          label: 'Auto-detected transaction',
          color: Colors.tealAccent,
          icon: Icons.sensors,
        );
      }
    });

    await NotificationsListener.initialize(
      callbackHandle: paymentNotificationCallback,
    );
    await _refreshListenerStatus();
  }

  Future<void> _refreshListenerStatus() async {
    if (!_isAndroid) return;
    final hasPerm = await NotificationsListener.hasPermission ?? false;
    final running = await NotificationsListener.isRunning ?? false;
    if (!mounted) return;
    setState(() {
      _listenerHasPermission = hasPerm;
      _listenerRunning = running;
    });
  }

  Future<void> _toggleAutoDetect() async {
    HapticFeedback.selectionClick();
    if (!_isAndroid) {
      _showToast('Auto-detection is available on Android devices.');
      return;
    }

    if (_listenerRunning) {
      await NotificationsListener.stopService();
      await _refreshListenerStatus();
      return;
    }

    await Permission.notification.request();

    final hasPerm = await NotificationsListener.hasPermission ?? false;
    if (!hasPerm) {
      _showToast(
        'Enable Notification Access for PocketSplit, then come back.',
        duration: const Duration(seconds: 4),
      );
      await NotificationsListener.openPermissionSettings();
      return;
    }

    await NotificationsListener.startService(
      foreground: true,
      title: 'PocketSplit Auto-Detect',
      description: 'Watching for Navi, UPI & bank payment alerts',
    );
    await _refreshListenerStatus();
  }

  Future<void> _reloadLocalExpenses() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();

    final List<Expense> loaded = [];
    final raw = prefs.getString('expenses_v1');
    if (raw != null && raw.isNotEmpty) {
      try {
        final list = jsonDecode(raw) as List<dynamic>;
        for (final item in list) {
          loaded.add(Expense.fromJson(item as Map<String, dynamic>));
        }
      } catch (_) {}
    }
    loaded.sort((a, b) => b.date.compareTo(a.date));

    final List<ExtraFund> funds = [];
    final rawExtra = prefs.getString('extra_funds_v1');
    if (rawExtra != null && rawExtra.isNotEmpty) {
      try {
        final list = jsonDecode(rawExtra) as List<dynamic>;
        for (final x in list) {
          funds.add(ExtraFund.fromJson(x as Map<String, dynamic>));
        }
      } catch (_) {}
    }
    funds.sort((a, b) => b.date.compareTo(a.date));

    final List<FriendLoan> loans = [];
    final rawLoans = prefs.getString('friend_loans_v1');
    if (rawLoans != null && rawLoans.isNotEmpty) {
      try {
        final list = jsonDecode(rawLoans) as List<dynamic>;
        for (final l in list) {
          loans.add(FriendLoan.fromJson(l as Map<String, dynamic>));
        }
      } catch (_) {}
    }
    loans.sort((a, b) => b.date.compareTo(a.date));

    if (mounted) {
      setState(() {
        _expenses = loaded;
        _extraFunds = funds;
        _loans = loans;
      });
    }
  }

  Future<void> _loadData() async {
    final prefs = await SharedPreferences.getInstance();
    await _reloadLocalExpenses();

    final Map<String, String> parsedFriendUpis = {};
    final rawFriendUpis = prefs.getString('friend_upi_ids');
    if (rawFriendUpis != null && rawFriendUpis.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawFriendUpis) as Map<String, dynamic>;
        decoded.forEach((k, v) => parsedFriendUpis[k] = v.toString());
      } catch (_) {}
    }

    final List<SavingsGoal> parsedGoals = [];
    final rawGoals = prefs.getString('savings_goals_v1');
    if (rawGoals != null && rawGoals.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawGoals) as List<dynamic>;
        for (final item in decoded) {
          parsedGoals.add(SavingsGoal.fromJson(item as Map<String, dynamic>));
        }
      } catch (_) {}
    }

    List<QuickTemplate> parsedTemplates =
        List<QuickTemplate>.from(kQuickTemplates);
    final rawTemplates = prefs.getString('quick_templates_v1');
    if (rawTemplates != null) {
      try {
        final decoded = jsonDecode(rawTemplates) as List<dynamic>;
        parsedTemplates = decoded
            .map((item) => QuickTemplate.fromJson(item as Map<String, dynamic>))
            .toList();
      } catch (_) {}
    }

    if (!mounted) return;
    setState(() {
      _monthlyBudget = prefs.getDouble('monthly_budget') ?? 5000;
      _userUpiId = prefs.getString('user_upi_id') ?? '';
      _userUpiName = prefs.getString('user_upi_name') ?? '';
      _geminiKey = prefs.getString('gemini_key') ?? '';
      _supabaseUrl = prefs.getString('supabase_url') ?? '';
      _supabaseKey = prefs.getString('supabase_key') ?? '';
      _friendUpiIds = parsedFriendUpis;
      _goals = parsedGoals;
      _quickTemplates = parsedTemplates;

      _budgetCtrl.text = _monthlyBudget.toStringAsFixed(0);
      _upiIdCtrl.text = _userUpiId;
      _upiNameCtrl.text = _userUpiName;
      _geminiCtrl.text = _geminiKey;
      _supaUrlCtrl.text = _supabaseUrl;
      _supaKeyCtrl.text = _supabaseKey;
    });

    if (_hasSupabase) {
      await _pullFromSupabase(silent: true);
    }
  }

  Future<void> _saveLocal() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'expenses_v1',
      jsonEncode(_expenses.map((e) => e.toJson()).toList()),
    );
  }

  Future<void> _saveGoals() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'savings_goals_v1',
      jsonEncode(_goals.map((g) => g.toJson()).toList()),
    );
  }

  Future<void> _saveExtraFunds() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'extra_funds_v1',
      jsonEncode(_extraFunds.map((x) => x.toJson()).toList()),
    );
  }

  Future<void> _saveLoans() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'friend_loans_v1',
      jsonEncode(_loans.map((l) => l.toJson()).toList()),
    );
  }

  Future<void> _upsertLoan(FriendLoan loan, {bool celebrate = true}) async {
    HapticFeedback.mediumImpact();
    final isUpdate = _loans.any((x) => x.id == loan.id);
    setState(() {
      final idx = _loans.indexWhere((x) => x.id == loan.id);
      if (idx != -1) {
        _loans[idx] = loan;
      } else {
        _loans.insert(0, loan);
      }
      _loans.sort((a, b) => b.date.compareTo(a.date));
    });
    await _saveLoans();

    if (celebrate && mounted) {
      _triggerBurst(
        label: isUpdate
            ? 'Updated ${loan.friend}'
            : (loan.isLent
                ? 'Lent ₹${inr(loan.amount)} to ${loan.friend}'
                : 'Borrowed ₹${inr(loan.amount)} from ${loan.friend}'),
        color: loan.isLent ? Colors.greenAccent : Colors.amberAccent,
        icon: loan.isLent ? Icons.call_made : Icons.call_received,
      );
    }
  }

  Future<void> _deleteLoanWithUndo(FriendLoan removed) async {
    HapticFeedback.mediumImpact();
    setState(() => _loans.removeWhere((l) => l.id == removed.id));
    await _saveLoans();

    final kind = removed.isLent ? 'lent to' : 'borrowed from';
    _showToast(
      'Deleted ₹${inr(removed.amount)} $kind ${removed.friend}',
      duration: const Duration(seconds: 10),
      actionLabel: 'UNDO',
      onAction: () => _upsertLoan(removed, celebrate: false),
    );
  }

  Future<void> _toggleLoanSettled(FriendLoan loan) async {
    HapticFeedback.selectionClick();
    final nowSettled = !loan.settled;
    await _upsertLoan(loan.copyWith(settled: nowSettled), celebrate: false);
    if (!nowSettled || !mounted) return;

    _triggerBurst(
      label: loan.isLent
          ? '${loan.friend} Paid Back!'
          : 'Repaid ${loan.friend}!',
      color: Colors.greenAccent,
      icon: Icons.verified,
    );

    if (loan.isLent && loan.amount > 0) {
      _showToast(
        '${loan.friend} returned ₹${inr(loan.amount)} — boost this month?',
        duration: const Duration(seconds: 6),
        actionLabel: '+ EXTRA',
        onAction: () => _addExtraFund(
          ExtraFund(
            id: _nextId(),
            source: '${loan.friend} repaid loan',
            amount: loan.amount,
            date: DateTime.now(),
            paymentMode: loan.paymentMode,
          ),
        ),
      );
    }
  }

  void _openLoanSheet({
    FriendLoan? initial,
    bool initialIsLent = true,
  }) {
    HapticFeedback.lightImpact();
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _FriendLoanSheet(
        initial: initial,
        initialIsLent: initial?.isLent ?? initialIsLent,
        knownFriends: _knownFriends,
        onSave: (loan) => _upsertLoan(loan, celebrate: true),
        onDelete: initial == null ? null : () => _deleteLoanWithUndo(initial),
      ),
    );
  }

  Future<void> _openUpiAppForFriend({
    required String friend,
    required double amount,
    required String note,
    bool forceEditId = false,
  }) async {
    String? upiId = forceEditId ? null : _friendUpiIds[friend];
    if (upiId == null || upiId.trim().isEmpty) {
      final entered = await showDialog<String>(
        context: context,
        builder: (_) => _TextPromptDialog(
          title: "$friend's UPI ID",
          labelText: 'Enter UPI ID (saved for 1-tap next time)',
          hintText: 'ravi@naviaxis or ravi@okaxis',
          confirmLabel: 'Open UPI',
        ),
      );
      if (entered == null || entered.isEmpty) return;
      upiId = entered;
      setState(() => _friendUpiIds[friend] = upiId!);
      await _saveFriendUpiIds();
    }

    final uri = buildUpiUri(
      upiId: upiId,
      payeeName: friend,
      amount: amount,
      note: note,
    );

    final launched = await launchUrl(
      uri,
      mode: LaunchMode.externalApplication,
    );
    if (!launched) {
      _showToast('No UPI app found on this device.');
    }
  }

  Future<void> _saveQuickTemplates() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'quick_templates_v1',
      jsonEncode(_quickTemplates.map((t) => t.toJson()).toList()),
    );
  }

  Future<void> _upsertQuickTemplate(QuickTemplate tpl) async {
    HapticFeedback.mediumImpact();
    setState(() {
      final idx = _quickTemplates.indexWhere((t) => t.id == tpl.id);
      if (idx != -1) {
        _quickTemplates[idx] = tpl;
      } else {
        _quickTemplates.add(tpl);
      }
    });
    await _saveQuickTemplates();
    if (mounted) {
      _triggerBurst(
        label: 'Saved "${tpl.label}"',
        color: Theme.of(context).colorScheme.primary,
        icon: Icons.bolt,
      );
    }
  }

  Future<void> _deleteQuickTemplate(String id) async {
    HapticFeedback.selectionClick();
    setState(() => _quickTemplates.removeWhere((t) => t.id == id));
    await _saveQuickTemplates();
  }

  Future<void> _moveQuickTemplate(int index, int delta) async {
    final target = index + delta;
    if (target < 0 || target >= _quickTemplates.length) return;
    HapticFeedback.selectionClick();
    setState(() {
      final item = _quickTemplates.removeAt(index);
      _quickTemplates.insert(target, item);
    });
    await _saveQuickTemplates();
  }

  Future<void> _resetQuickTemplates() async {
    HapticFeedback.mediumImpact();
    setState(() {
      _quickTemplates = List<QuickTemplate>.from(kQuickTemplates);
    });
    await _saveQuickTemplates();
    if (mounted) {
      _triggerBurst(
        label: 'Defaults Restored',
        color: Theme.of(context).colorScheme.primary,
        icon: Icons.restart_alt,
      );
    }
  }

  void _openQuickTemplatesManager() {
    HapticFeedback.selectionClick();
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _QuickTemplatesManagerSheet(
        getTemplates: () => _quickTemplates,
        onUpsert: _upsertQuickTemplate,
        onDelete: _deleteQuickTemplate,
        onMove: _moveQuickTemplate,
        onReset: _resetQuickTemplates,
      ),
    );
  }

  Future<void> _addExtraFund(ExtraFund fund) async {
    HapticFeedback.mediumImpact();
    setState(() {
      _extraFunds.insert(0, fund);
      _extraFunds.sort((a, b) => b.date.compareTo(a.date));
    });
    await _saveExtraFunds();
    if (mounted) {
      _triggerBurst(
        label: '+₹${fund.amount.toStringAsFixed(0)} Added to Month!',
        color: Colors.greenAccent,
        icon: Icons.savings,
      );
    }
  }

  Future<void> _deleteExtraFund(String id) async {
    final idx = _extraFunds.indexWhere((x) => x.id == id);
    if (idx == -1) return;
    final removed = _extraFunds[idx];
    HapticFeedback.selectionClick();
    setState(() => _extraFunds.removeAt(idx));
    await _saveExtraFunds();
    _showToast(
      'Removed +₹${inr(removed.amount)} (${removed.source})',
      duration: const Duration(seconds: 8),
      actionLabel: 'UNDO',
      onAction: () => _addExtraFund(removed),
    );
  }

  void _openExtraFundsSheet() {
    HapticFeedback.lightImpact();
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _ExtraFundsSheet(
        getMonthFunds: () => _thisMonthExtraFunds,
        getMonthExtraTotal: () => _thisMonthExtraTotal,
        baseBudget: _monthlyBudget,
        fmtDate: _fmtDate,
        onAdd: _addExtraFund,
        onDelete: _deleteExtraFund,
      ),
    );
  }

  Future<void> _saveFriendUpiIds() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('friend_upi_ids', jsonEncode(_friendUpiIds));
  }

  Future<void> _saveSettings() async {
    HapticFeedback.mediumImpact();
    final prefs = await SharedPreferences.getInstance();
    final typed = parseAmount(_budgetCtrl.text);
    final newBudget = typed != null && typed > 0 ? typed : _monthlyBudget;
    _budgetCtrl.text = newBudget.toStringAsFixed(0);
    final cleanSupaUrl = _supaUrlCtrl.text.trim().replaceAll(RegExp(r'/$'), '');

    await prefs.setDouble('monthly_budget', newBudget);
    await prefs.setString('user_upi_id', _upiIdCtrl.text.trim());
    await prefs.setString('user_upi_name', _upiNameCtrl.text.trim());
    await prefs.setString('gemini_key', _geminiCtrl.text.trim());
    await prefs.setString('supabase_url', cleanSupaUrl);
    await prefs.setString('supabase_key', _supaKeyCtrl.text.trim());

    setState(() {
      _monthlyBudget = newBudget;
      _userUpiId = _upiIdCtrl.text.trim();
      _userUpiName = _upiNameCtrl.text.trim();
      _geminiKey = _geminiCtrl.text.trim();
      _supabaseUrl = cleanSupaUrl;
      _supabaseKey = _supaKeyCtrl.text.trim();
    });

    if (!mounted) return;
    _triggerBurst(
      label: 'Settings Saved',
      color: Theme.of(context).colorScheme.primary,
      icon: Icons.check_circle,
    );
  }

  Map<String, String> get _supaHeaders => buildSupabaseHeaders(_supabaseKey);

  Future<void> _syncUpsert(Expense e) async {
    if (!_hasSupabase) return;
    final gen = (_syncGen[e.id] ?? 0) + 1;
    _syncGen[e.id] = gen;
    await _setTombstone(e.id, false);
    try {
      await http
          .post(
            Uri.parse('$_supabaseUrl/rest/v1/expenses'),
            headers: _supaHeaders,
            body: jsonEncode(e.toSupabaseJson()),
          )
          .timeout(const Duration(seconds: 15));
    } catch (_) {}
  }

  Future<void> _setTombstone(String id, bool deleted) async {
    final prefs = await SharedPreferences.getInstance();
    final ids = (prefs.getStringList('deleted_ids') ?? <String>[]).toSet();
    deleted ? ids.add(id) : ids.remove(id);
    await prefs.setStringList('deleted_ids', ids.toList());
  }

  Future<void> _syncDelete(String id) async {
    if (!_hasSupabase) return;
    final gen = (_syncGen[id] ?? 0) + 1;
    _syncGen[id] = gen;
    await _setTombstone(id, true);
    try {
      if (_syncGen[id] != gen) return;
      final res = await http
          .delete(
            Uri.parse('$_supabaseUrl/rest/v1/expenses?id=eq.$id'),
            headers: _supaHeaders,
          )
          .timeout(const Duration(seconds: 15));
      if (res.statusCode < 300 && _syncGen[id] == gen) {
        await _setTombstone(id, false);
      }
    } catch (_) {}
  }

  Future<void> _pullFromSupabase({bool silent = false}) async {
    if (!_hasSupabase) {
      if (!silent) _showToast('Add Supabase URL & Publishable Key first');
      return;
    }

    setState(() => _syncing = true);
    try {
      final res = await http
          .get(
            Uri.parse('$_supabaseUrl/rest/v1/expenses?select=*&order=date.desc'),
            headers: _supaHeaders,
          )
          .timeout(const Duration(seconds: 15));
      if (res.statusCode == 200) {
        final localById = {for (final e in _expenses) e.id: e};
        final list = jsonDecode(res.body) as List<dynamic>;
        final Map<String, Expense> merged = {};

        final prefs = await SharedPreferences.getInstance();
        final deleted = (prefs.getStringList('deleted_ids') ?? <String>[]).toSet();
        for (final raw in list) {
          final e = Expense.fromJson(raw as Map<String, dynamic>);
          if (deleted.contains(e.id)) {
            unawaited(_syncDelete(e.id));
            continue;
          }
          final local = localById[e.id];
          merged[e.id] = e.copyWith(
            paymentMode: local?.paymentMode ?? e.paymentMode,
            autoDetected: local?.autoDetected ?? e.autoDetected,
            isFixed: local?.isFixed ?? e.isFixed,
          );
        }

        // Preserve any local offline expenses not yet in Supabase and push them up
        final List<Expense> toPush = [];
        for (final local in _expenses) {
          if (!merged.containsKey(local.id)) {
            merged[local.id] = local;
            toPush.add(local);
          }
        }

        final combined = merged.values.toList()
          ..sort((a, b) => b.date.compareTo(a.date));
        if (mounted) {
          setState(() => _expenses = combined);
        }
        await _saveLocal();

        for (final pending in toPush) {
          await _syncUpsert(pending);
        }

        if (!silent && mounted) {
          _triggerBurst(
            label: toPush.isEmpty
                ? 'Synced ${combined.length} items'
                : 'Synced ${combined.length} (+${toPush.length} pushed)',
            color: Colors.tealAccent,
            icon: Icons.cloud_done,
          );
        }
      } else if (!silent) {
        _showToast('Supabase error: ${res.statusCode}');
      }
    } catch (e) {
      if (!silent) {
        _showToast('Sync failed — check your connection');
      }
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  Future<void> _copySupabaseSql() async {
    await Clipboard.setData(const ClipboardData(text: kSupabaseSetupSql));
    _showToast(
      'Copied Supabase SQL — paste & Run in Supabase SQL Editor',
      duration: const Duration(seconds: 4),
    );
  }

  Future<void> _upsertExpense(Expense e, {bool celebrate = true}) async {
    HapticFeedback.mediumImpact();
    final isUpdate = _expenses.any((x) => x.id == e.id);
    setState(() {
      final idx = _expenses.indexWhere((x) => x.id == e.id);
      if (idx != -1) {
        _expenses[idx] = e;
      } else {
        _expenses.insert(0, e);
      }
      _expenses.sort((a, b) => b.date.compareTo(a.date));
    });
    await _saveLocal();
    unawaited(_syncUpsert(e));

    if (celebrate && mounted) {
      _triggerBurst(
        label: isUpdate
            ? 'Updated ${e.merchant}'
            : '-₹${inr(e.amount)} • ${e.merchant}',
        color: e.isFixed
            ? const Color(0xFFB388FF)
            : categoryColor(e.category),
        icon: e.isFixed ? Icons.autorenew : categoryIcon(e.category),
      );
    }
  }

  Future<void> _deleteExpenseWithUndo(Expense removed) async {
    HapticFeedback.mediumImpact();
    setState(() => _expenses.removeWhere((e) => e.id == removed.id));
    await _saveLocal();
    unawaited(_syncDelete(removed.id));

    _showToast(
      'Deleted "${removed.merchant}" (₹${inr(removed.amount)})',
      duration: const Duration(seconds: 10),
      actionLabel: 'UNDO',
      onAction: () => _upsertExpense(removed, celebrate: false),
    );
  }

  Future<void> _quickLogTemplate(QuickTemplate tpl) async {
    final expense = Expense(
      id: _nextId(),
      merchant: tpl.merchant,
      amount: tpl.amount,
      category: tpl.category,
      date: DateTime.now(),
      paymentMode: tpl.paymentMode,
      autoDetected: false,
      isFixed: tpl.isFixed,
    );
    await _upsertExpense(expense, celebrate: true);
    _showToast(
      'Logged ${tpl.merchant} • ₹${inr(tpl.amount)} (${tpl.paymentMode})',
      duration: const Duration(seconds: 4),
      actionLabel: 'UNDO',
      onAction: () => _deleteExpenseWithUndo(expense),
    );
  }

  Future<void> _toggleSettled(Expense e, String friend) async {
    HapticFeedback.selectionClick();
    final updatedSettled = List<String>.from(e.settled);
    final markingPaid = !updatedSettled.contains(friend);
    if (markingPaid) {
      updatedSettled.add(friend);
    } else {
      updatedSettled.remove(friend);
    }
    await _upsertExpense(e.copyWith(settled: updatedSettled), celebrate: false);
    if (markingPaid && mounted) {
      _triggerBurst(
        label: '$friend Settled!',
        color: Colors.greenAccent,
        icon: Icons.verified,
      );
    }
  }

  Future<void> _markAllPaidForFriend(String friend) async {
    HapticFeedback.heavyImpact();
    final targetKey = friend.trim().toLowerCase();
    final List<Expense> modifiedExpenses = [];
    double settledTotal = 0;

    final nextExpenses = _expenses.map((e) {
      final matchingNames = e.splitWith
          .where((f) =>
              f.trim().toLowerCase() == targetKey && !e.settled.contains(f))
          .toList();
      if (matchingNames.isNotEmpty) {
        settledTotal += e.perPersonShare * matchingNames.length;
        final updated = e.copyWith(settled: [...e.settled, ...matchingNames]);
        modifiedExpenses.add(updated);
        return updated;
      }
      return e;
    }).toList();

    bool loansChanged = false;
    final nextLoans = _loans.map((l) {
      if (l.isLent &&
          !l.settled &&
          l.friend.trim().toLowerCase() == targetKey) {
        settledTotal += l.amount;
        loansChanged = true;
        return l.copyWith(settled: true);
      }
      return l;
    }).toList();

    if (modifiedExpenses.isEmpty && !loansChanged) return;
    setState(() {
      _expenses = nextExpenses;
      if (loansChanged) _loans = nextLoans;
    });
    if (modifiedExpenses.isNotEmpty) {
      await _saveLocal();
      for (final e in modifiedExpenses) {
        unawaited(_syncUpsert(e));
      }
    }
    if (loansChanged) {
      await _saveLoans();
    }
    if (mounted) {
      _triggerBurst(
        label: 'All Settled with $friend!',
        color: Colors.greenAccent,
        icon: Icons.celebration,
      );
      if (settledTotal > 0) {
        _showToast(
          '$friend paid ₹${inr(settledTotal)} — boost this month?',
          duration: const Duration(seconds: 6),
          actionLabel: '+ EXTRA',
          onAction: () => _addExtraFund(
            ExtraFund(
              id: _nextId(),
              source: '$friend settled up',
              amount: settledTotal,
              date: DateTime.now(),
              paymentMode: 'UPI',
            ),
          ),
        );
      }
    }
  }

  String _buildRequestMessage({
    required String friend,
    required double amount,
    required String note,
    bool isLoan = false,
  }) {
    final amtText = inr(amount);
    final lead = isLoan
        ? (note.trim().isEmpty
            ? 'Hey $friend, friendly reminder for the ₹$amtText I lent you.'
            : 'Hey $friend, friendly reminder for the ₹$amtText I lent you ($note).')
        : 'Hey $friend, your share for $note is ₹$amtText.';
    if (_userUpiId.trim().isEmpty) {
      return lead;
    }
    final upiLink = buildUpiUri(
      upiId: _userUpiId,
      payeeName: _userUpiName.isEmpty ? 'PocketSplit' : _userUpiName,
      amount: amount,
      note: note.trim().isEmpty ? 'PocketSplit repay' : note,
    );
    return '$lead\n'
        'UPI ID: $_userUpiId\n'
        'Pay directly: $upiLink';
  }

  Future<void> _sendWhatsAppRemind({
    required String friend,
    required double amount,
    required String note,
    bool isLoan = false,
  }) async {
    final msg = _buildRequestMessage(
      friend: friend,
      amount: amount,
      note: note,
      isLoan: isLoan,
    );
    final waUri = Uri.parse(
      'https://wa.me/?text=${Uri.encodeComponent(msg)}',
    );
    final launched = await launchUrl(
      waUri,
      mode: LaunchMode.externalApplication,
    );
    if (!launched) {
      await Clipboard.setData(ClipboardData(text: msg));
      _showToast('WhatsApp unavailable — settle link copied instead');
    }
  }

  Future<void> _copySettleMessage({
    required String friend,
    required double amount,
    required String note,
    bool isLoan = false,
  }) async {
    final msg = _buildRequestMessage(
      friend: friend,
      amount: amount,
      note: note,
      isLoan: isLoan,
    );
    await Clipboard.setData(ClipboardData(text: msg));
    _showToast(
      _userUpiId.isEmpty
          ? 'Reminder copied (add your UPI ID in Settings for 1-tap link)'
          : 'UPI settle link copied for $friend',
    );
  }

  Future<void> _showUpiQrDialog({
    required String friend,
    required double amount,
    required String note,
    VoidCallback? onMarkPaid,
    String confirmLabel = 'Mark Paid',
  }) async {
    HapticFeedback.lightImpact();
    String upiId = _userUpiId.trim();

    if (upiId.isEmpty) {
      final entered = await showDialog<String>(
        context: context,
        builder: (_) => const _TextPromptDialog(
          title: 'Set Your UPI ID',
          labelText: 'Your UPI ID (for receiving money)',
          hintText: 'yourname@naviaxis',
          confirmLabel: 'Save & Show QR',
        ),
      );
      if (entered == null || entered.isEmpty) return;

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('user_upi_id', entered);
      setState(() {
        _userUpiId = entered;
        _upiIdCtrl.text = entered;
      });
      upiId = entered;
    }

    final upiUri = buildUpiUri(
      upiId: upiId,
      payeeName: _userUpiName.isEmpty ? 'PocketSplit' : _userUpiName,
      amount: amount,
      note: note,
    );

    if (!mounted) return;
    await showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'UPI QR',
      transitionDuration: const Duration(milliseconds: 280),
      transitionBuilder: (_, anim, __, child) {
        final curved = Curves.easeOutBack.transform(anim.value);
        return FadeTransition(
          opacity: anim,
          child: Transform.scale(scale: 0.85 + (0.15 * curved), child: child),
        );
      },
      pageBuilder: (ctx, _, __) {
        final muted = Theme.of(ctx).colorScheme.onSurface.withAlpha(155);
        return AlertDialog(
          title: Column(
            children: [
              Text(
                'Scan to Pay ₹${amount.toStringAsFixed(0)}',
                textAlign: TextAlign.center,
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 4),
              Text(
                '$friend • $note',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: muted),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: QrImageView(
                  data: upiUri.toString(),
                  version: QrVersions.auto,
                  size: 220,
                  backgroundColor: Colors.white,
                ),
              ),
              const SizedBox(height: 12),
              SelectableText(
                upiId,
                style: TextStyle(
                  fontSize: 13,
                  color: Theme.of(ctx).colorScheme.primary,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'Works with Navi, GPay, PhonePe & Paytm',
                style: TextStyle(fontSize: 11, color: muted),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Close'),
            ),
            FilledButton.icon(
              onPressed: () {
                Navigator.pop(ctx);
                if (onMarkPaid != null) {
                  onMarkPaid();
                } else {
                  _markAllPaidForFriend(friend);
                }
              },
              icon: const Icon(Icons.check, size: 18),
              label: Text(confirmLabel),
            ),
          ],
        );
      },
    );
  }

  Future<void> _runAiSpendingCoach(List<Expense> monthExpenses) async {
    if (_geminiKey.trim().isEmpty) {
      _showToast('Add your Gemini API key in Settings to unlock AI Coach');
      return;
    }

    HapticFeedback.lightImpact();
    setState(() => _loadingCoach = true);
    try {
      final dailyList = monthExpenses.where((e) => !e.isFixed).toList();
      final fixedList = monthExpenses.where((e) => e.isFixed).toList();
      final double dailyTotal =
          dailyList.fold(0.0, (sum, e) => sum + e.amount);
      final double fixedTotal =
          fixedList.fold(0.0, (sum, e) => sum + e.amount);

      final Map<String, double> dailyCats = {};
      final Map<String, double> dailyModes = {};
      for (final e in dailyList) {
        dailyCats[e.category] = (dailyCats[e.category] ?? 0) + e.amount;
        dailyModes[e.paymentMode] = (dailyModes[e.paymentMode] ?? 0) + e.amount;
      }

      final extraForMonth = _extraFunds
          .where((x) =>
              x.date.year == _chartMonth.year &&
              x.date.month == _chartMonth.month)
          .fold(0.0, (s, x) => s + x.amount);
      final effectiveMonthBudget = _monthlyBudget + extraForMonth;

      final prompt =
          'You are a witty, practical student finance coach in India. '
          'Monthly budget (covers daily spending, fixed bills & SIPs): ₹${effectiveMonthBudget.toStringAsFixed(0)}'
          '${extraForMonth > 0 ? " (base ₹${_monthlyBudget.toStringAsFixed(0)} + ₹${extraForMonth.toStringAsFixed(0)} extra/repayments)" : ""}. '
          'Daily variable spend: ₹${dailyTotal.toStringAsFixed(0)} across ${dailyList.length} expenses. '
          'Fixed Auto-Pay / Bills / SIPs (paid from the same budget, do not criticize investments): ₹${fixedTotal.toStringAsFixed(0)}. '
          'Daily categories (INR): $dailyCats. Daily payment modes (INR): $dailyModes. '
          'Give exactly 3 short, punchy bullet points (under 90 words total): '
          '1) Biggest daily spending leak, 2) Cash vs Online habit note, 3) One concrete tip to keep daily spend steady under budget.';

      final uri = Uri.parse(
        'https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:generateContent?key=$_geminiKey',
      );
      final res = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'contents': [
                {
                  'parts': [
                    {'text': prompt}
                  ]
                }
              ],
            }),
          )
          .timeout(const Duration(seconds: 20));

      if (res.statusCode == 200) {
        final decoded = jsonDecode(res.body) as Map<String, dynamic>;
        final candidates = decoded['candidates'] as List<dynamic>?;
        final parts = (candidates != null && candidates.isNotEmpty)
            ? (candidates.first['content']?['parts'] as List<dynamic>?)
            : null;
        final text = (parts != null && parts.isNotEmpty)
            ? parts.first['text']?.toString().trim()
            : null;
        if (text != null && text.isNotEmpty && mounted) {
          setState(() => _aiCoachInsight = text);
        } else {
          _showToast('AI Coach returned an empty response — try again');
        }
      } else {
        _showToast('AI Coach error (${res.statusCode})');
      }
    } catch (_) {
      _showToast('AI Coach request timed out or failed');
    } finally {
      if (mounted) setState(() => _loadingCoach = false);
    }
  }

  Future<void> _addSavingsGoalDialog() async {
    final created = await showDialog<SavingsGoal>(
      context: context,
      builder: (_) => const _AddSavingsGoalDialog(),
    );
    if (created != null) {
      HapticFeedback.mediumImpact();
      setState(() => _goals.add(created));
      await _saveGoals();
      if (mounted) {
        _triggerBurst(
          label: 'Goal "${created.title}" Added!',
          color: Theme.of(context).colorScheme.primary,
          icon: Icons.flag,
        );
      }
    }
  }

  Future<void> _stashToGoal(SavingsGoal goal, double delta) async {
    HapticFeedback.mediumImpact();
    final idx = _goals.indexWhere((g) => g.id == goal.id);
    if (idx == -1) return;
    final nextSaved = math.max(0.0, goal.saved + delta);
    setState(() => _goals[idx] = goal.copyWith(saved: nextSaved));
    await _saveGoals();
    _triggerBurst(
      label: nextSaved >= goal.target
          ? '${goal.title} Reached!'
          : '+₹${delta.toStringAsFixed(0)} Stashed!',
      color: Colors.greenAccent,
      icon: nextSaved >= goal.target ? Icons.emoji_events : Icons.savings,
    );
  }

  Future<void> _deleteGoal(String id) async {
    final idx = _goals.indexWhere((g) => g.id == id);
    if (idx == -1) return;
    final removed = _goals[idx];
    setState(() => _goals.removeAt(idx));
    await _saveGoals();
    _showToast(
      'Deleted goal "${removed.title}"',
      duration: const Duration(seconds: 8),
      actionLabel: 'UNDO',
      onAction: () async {
        setState(() => _goals.insert(math.min(idx, _goals.length), removed));
        await _saveGoals();
      },
    );
  }

  Future<void> _copyMonthCsv() async {
    final now = DateTime.now();
    final list = _expenses
        .where((e) => e.date.year == now.year && e.date.month == now.month)
        .toList();
    final buf = StringBuffer(
      'Date,Merchant,Category,PaymentMode,Type,AmountINR,AutoDetected,SplitWith\n',
    );
    for (final e in list) {
      final safeMerch = e.merchant.replaceAll(RegExp(r'[\r\n,]+'), ' ');
      final safeSplit = e.splitWith.join(' | ');
      final type = e.isFixed ? 'Fixed/AutoPay' : 'Daily';
      buf.writeln(
        '${_fmtDate(e.date)},$safeMerch,${e.category},${e.paymentMode},$type,${e.amount.toStringAsFixed(2)},${e.autoDetected},$safeSplit',
      );
    }
    await Clipboard.setData(ClipboardData(text: buf.toString()));
    _showToast('Copied ${list.length} expenses as CSV — paste in Sheets/Excel');
  }

  Future<void> _copyJsonBackup() async {
    final payload = jsonEncode({
      'version': 2,
      'exported_at': DateTime.now().toIso8601String(),
      'monthly_budget': _monthlyBudget,
      'expenses': _expenses.map((e) => e.toJson()).toList(),
      'goals': _goals.map((g) => g.toJson()).toList(),
      'extra_funds': _extraFunds.map((x) => x.toJson()).toList(),
      'quick_templates': _quickTemplates.map((t) => t.toJson()).toList(),
      'friend_loans': _loans.map((l) => l.toJson()).toList(),
    });
    await Clipboard.setData(ClipboardData(text: payload));
    _showToast(
      'Copied full backup (${_expenses.length} expenses, ${_loans.length} loans, ${_goals.length} goals, ${_extraFunds.length} extra)',
    );
  }

  Future<void> _restoreJsonBackupDialog() async {
    final raw = await showDialog<String>(
      context: context,
      builder: (_) => const _TextPromptDialog(
        title: 'Restore JSON Backup',
        subtitle:
            'Paste a PocketSplit JSON backup below to restore expenses, lent/borrowed loans, goals, extra money & quick chips.',
        labelText: 'Backup JSON',
        hintText: 'Paste JSON here...',
        confirmLabel: 'Restore',
        maxLines: 5,
      ),
    );
    if (raw == null || raw.isEmpty) return;

    try {
      final decoded = jsonDecode(raw);
      List<Expense> restoredExpenses = [];
      List<SavingsGoal>? restoredGoals;
      List<ExtraFund>? restoredExtra;
      List<QuickTemplate>? restoredTemplates;
      List<FriendLoan>? restoredLoans;
      double? restoredBudget;

      if (decoded is List) {
        restoredExpenses = decoded
            .map((e) => Expense.fromJson(e as Map<String, dynamic>))
            .toList();
      } else if (decoded is Map<String, dynamic> && decoded['expenses'] is List) {
        if (decoded['expenses'] is List) {
          restoredExpenses = (decoded['expenses'] as List)
              .map((e) => Expense.fromJson(e as Map<String, dynamic>))
              .toList();
        }
        if (decoded['goals'] is List) {
          restoredGoals = (decoded['goals'] as List)
              .map((g) => SavingsGoal.fromJson(g as Map<String, dynamic>))
              .toList();
        }
        if (decoded['extra_funds'] is List) {
          restoredExtra = (decoded['extra_funds'] as List)
              .map((x) => ExtraFund.fromJson(x as Map<String, dynamic>))
              .toList()
            ..sort((a, b) => b.date.compareTo(a.date));
        }
        if (decoded['quick_templates'] is List) {
          restoredTemplates = (decoded['quick_templates'] as List)
              .map((t) => QuickTemplate.fromJson(t as Map<String, dynamic>))
              .toList();
        }
        if (decoded['friend_loans'] is List) {
          restoredLoans = (decoded['friend_loans'] as List)
              .map((l) => FriendLoan.fromJson(l as Map<String, dynamic>))
              .toList()
            ..sort((a, b) => b.date.compareTo(a.date));
        }
        if (decoded['monthly_budget'] is num) {
          restoredBudget = (decoded['monthly_budget'] as num).toDouble();
        }
      } else {
        throw const FormatException('Unsupported JSON structure');
      }

      restoredExpenses.sort((a, b) => b.date.compareTo(a.date));
      final prefs = await SharedPreferences.getInstance();
      setState(() {
        _expenses = restoredExpenses;
        if (restoredGoals != null) _goals = restoredGoals;
        if (restoredExtra != null) _extraFunds = restoredExtra;
        if (restoredTemplates != null) _quickTemplates = restoredTemplates;
        if (restoredLoans != null) _loans = restoredLoans;
        if (restoredBudget != null && restoredBudget > 0) {
          _monthlyBudget = restoredBudget;
          _budgetCtrl.text = restoredBudget.toStringAsFixed(0);
        }
      });
      await _saveLocal();
      if (restoredGoals != null) await _saveGoals();
      if (restoredExtra != null) await _saveExtraFunds();
      if (restoredTemplates != null) await _saveQuickTemplates();
      if (restoredLoans != null) await _saveLoans();
      if (restoredBudget != null && restoredBudget > 0) {
        await prefs.setDouble('monthly_budget', restoredBudget);
      }

      if (mounted) {
        _triggerBurst(
          label: 'Restored ${restoredExpenses.length} items!',
          color: Colors.tealAccent,
          icon: Icons.restore,
        );
      }
    } catch (e) {
      _showToast('Invalid backup JSON — check the pasted text');
    }
  }

  void _openThemeStudio() {
    HapticFeedback.selectionClick();
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => ThemeStudioSheet(controller: widget.themeController),
    );
  }

  List<String> get _knownFriends {
    final Set<String> names = {};
    for (final e in _expenses) {
      for (final f in e.splitWith) {
        final clean = f.trim();
        if (clean.isNotEmpty) names.add(clean);
      }
    }
    for (final f in _friendUpiIds.keys) {
      final clean = f.trim();
      if (clean.isNotEmpty) names.add(clean);
    }
    for (final l in _loans) {
      final clean = l.friend.trim();
      if (clean.isNotEmpty) names.add(clean);
    }
    final list = names.toList()..sort();
    return list;
  }

  void _openExpenseSheet({
    Expense? initial,
    String initialMode = 'Cash',
    bool initialFixed = false,
  }) {
    HapticFeedback.lightImpact();
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _AddExpenseSheet(
        geminiKey: _geminiKey,
        initial: initial,
        initialMode: initial?.paymentMode ?? initialMode,
        initialFixed: initial?.isFixed ?? initialFixed,
        knownFriends: _knownFriends,
        onSave: (e) => _upsertExpense(e, celebrate: true),
        onDuplicateToday: initial == null
            ? null
            : () {
                final copy = Expense(
                  id: DateTime.now().millisecondsSinceEpoch.toString(),
                  merchant: initial.merchant,
                  amount: initial.amount,
                  category: initial.category,
                  date: DateTime.now(),
                  paymentMode: initial.paymentMode,
                  splitWith: List<String>.from(initial.splitWith),
                  settled: const [],
                  autoDetected: false,
                  isFixed: initial.isFixed,
                );
                _upsertExpense(copy, celebrate: true);
              },
        onDelete: initial == null ? null : () => _deleteExpenseWithUndo(initial),
      ),
    );
  }

  void _selectTab(int nextIndex) {
    if (nextIndex == _tabIndex) {
      final ctrl = [
        _dashboardScrollCtrl,
        _chartsScrollCtrl,
        _splitsScrollCtrl,
        _settingsScrollCtrl,
      ][nextIndex];
      if (ctrl.hasClients) {
        ctrl.animateTo(
          0,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOutCubic,
        );
      }
      return;
    }
    HapticFeedback.selectionClick();
    setState(() {
      _goingRight = nextIndex > _tabIndex;
      _tabIndex = nextIndex;
    });
  }

  Future<void> _handlePullRefresh() async {
    HapticFeedback.lightImpact();
    await _reloadLocalExpenses();
    await _refreshListenerStatus();
    if (_hasSupabase) {
      await _pullFromSupabase(silent: false);
    }
  }

  List<Expense> get _thisMonthExpenses {
    final now = DateTime.now();
    return _expenses
        .where((e) => e.date.year == now.year && e.date.month == now.month)
        .toList();
  }

  List<Expense> get _thisMonthDailyExpenses =>
      _thisMonthExpenses.where((e) => !e.isFixed).toList();

  double get _thisMonthDailyTotal =>
      _thisMonthDailyExpenses.fold(0.0, (sum, e) => sum + e.amount);

  double get _todayDailyTotal {
    final now = DateTime.now();
    return _thisMonthDailyExpenses
        .where((e) => e.date.day == now.day)
        .fold(0.0, (sum, e) => sum + e.amount);
  }

  String _dayKey(DateTime d) => '${d.year}-${d.month}-${d.day}';

  String _fmtDateGroup(DateTime d) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final target = DateTime(d.year, d.month, d.day);
    final diff = today.difference(target).inDays;
    if (diff == 0) return 'TODAY';
    if (diff == 1) return 'YESTERDAY';
    final yr = d.year == now.year ? '' : ' ${d.year}';
    return '${d.day} ${kMonthNames[d.month - 1].toUpperCase()}$yr';
  }

  double get _thisMonthFixedTotal => _thisMonthExpenses
      .where((e) => e.isFixed)
      .fold(0.0, (sum, e) => sum + e.amount);

  List<ExtraFund> get _thisMonthExtraFunds {
    final now = DateTime.now();
    return _extraFunds
        .where((x) => x.date.year == now.year && x.date.month == now.month)
        .toList();
  }

  double get _thisMonthExtraTotal =>
      _thisMonthExtraFunds.fold(0.0, (sum, x) => sum + x.amount);

  /// Everything paid from the budget this month, bills and SIPs included
  double get _thisMonthSpentTotal => _thisMonthDailyTotal + _thisMonthFixedTotal;

  double get _effectiveMonthlyBudget => _monthlyBudget + _thisMonthExtraTotal;

  double get _safePerDay {
    final now = DateTime.now();
    final daysInMonth = DateTime(now.year, now.month + 1, 0).day;
    final daysLeft = math.max(1, daysInMonth - now.day + 1);
    return math.max(
      0.0,
      (_effectiveMonthlyBudget - _thisMonthSpentTotal) / daysLeft,
    );
  }

  void _shiftChartMonth(int delta) {
    HapticFeedback.selectionClick();
    setState(() {
      _chartMonth = DateTime(_chartMonth.year, _chartMonth.month + delta);
      _aiCoachInsight = null;
    });
  }

  String _fmtDate(DateTime d) => '${d.day}/${d.month}/${d.year}';

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).extension<PocketThemeStyle>()!;
    final scheme = Theme.of(context).colorScheme;
    Widget activePage;
    switch (_tabIndex) {
      case 1:
        activePage = _buildChartsTab(style);
        break;
      case 2:
        activePage = _buildSplitsTab(style);
        break;
      case 3:
        activePage = _buildSettingsTab(style);
        break;
      default:
        activePage = _buildDashboard(style);
    }

    return Stack(
      children: [
        AmbientGlowBackground(
          primary: scheme.primary,
          accent: scheme.secondary,
          child: Scaffold(
            backgroundColor: Colors.transparent,
            extendBody: true,
            appBar: AppBar(
              backgroundColor: Colors.transparent,
              title: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'PocketSplit',
                    style: TextStyle(fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(width: 8),
                  PulseBadge(
                    child: BouncyTap(
                      child: GestureDetector(
                        onTap: _openThemeStudio,
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 300),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: scheme.primary.withAlpha(36),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: scheme.primary.withAlpha(110),
                            ),
                          ),
                          child: Text(
                            style.themeTitle,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              color: scheme.primary,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              actions: [
                BouncyTap(
                  child: IconButton(
                    icon: const Icon(Icons.palette_outlined),
                    tooltip: 'Theme Studio',
                    onPressed: _openThemeStudio,
                  ),
                ),
                if (_hasSupabase)
                  BouncyTap(
                    child: IconButton(
                      icon: _syncing
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.cloud_sync),
                      tooltip: 'Sync with Supabase',
                      onPressed: _syncing ? null : () => _pullFromSupabase(),
                    ),
                  ),
              ],
            ),
            body: DirectionalTabTransition(
              index: _tabIndex,
              goingRight: _goingRight,
              child: activePage,
            ),
            floatingActionButton: _tabIndex == 3
                ? null
                : PulsingFabWrapper(
                    glowColor: scheme.primary,
                    radius: style.cardRadius,
                    child: FloatingActionButton.extended(
                      elevation: 0,
                      onPressed: () => _openExpenseSheet(initialMode: 'Cash'),
                      icon: const Icon(Icons.add),
                      label: const Text(
                        'Log Spend',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ),
            bottomNavigationBar: FloatingGlassNavBar(
              currentIndex: _tabIndex,
              onTap: _selectTab,
              items: kNavItems,
              borderColor: style.cardBorderColor,
              radius: style.cardRadius,
            ),
          ),
        ),
        CelebrationBurstLayer(event: _burstEvent),
      ],
    );
  }

  Widget _buildAutoDetectBanner() {
    final active = _listenerRunning && _listenerHasPermission;
    return BouncyTap(
      scaleFactor: 0.98,
      child: Card(
        child: ListTile(
          dense: true,
          leading: LiveRadarDot(active: active),
          title: Text(
            active ? 'Auto-Detect Payments: ON' : 'Auto-Detect Payments: OFF',
            style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
          ),
          subtitle: Text(
            active
                ? 'Live watching Navi, UPI & auto-separating SIP/Bills'
                : 'Tap switch for automatic UPI alerts (Cash is manual)',
            style: const TextStyle(fontSize: 11),
          ),
          trailing: Switch(
            value: active,
            onChanged: (_) => _toggleAutoDetect(),
          ),
        ),
      ),
    );
  }

  Widget _buildHeroCard(PocketThemeStyle style) {
    final totalSpent = _thisMonthSpentTotal;
    final fixedSpent = _thisMonthFixedTotal;
    final extraAdded = _thisMonthExtraTotal;
    final effectiveBudget = _effectiveMonthlyBudget;
    final ratio = effectiveBudget > 0 ? (totalSpent / effectiveBudget) : 0.0;
    final cashSpent = _thisMonthExpenses
        .where((e) => e.paymentMode == 'Cash')
        .fold(0.0, (s, e) => s + e.amount);
    final onlineSpent = totalSpent - cashSpent;
    final isLightPrimary =
        Theme.of(context).colorScheme.primary.computeLuminance() > 0.62;
    final onHero = isLightPrimary ? Colors.black87 : Colors.white;
    final cardBorderRadius = BorderRadius.circular(style.cardRadius);

    return BouncyTap(
      scaleFactor: 0.98,
      child: ShimmerSweepOverlay(
        borderRadius: cardBorderRadius,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 380),
          curve: Curves.easeOutCubic,
          decoration: BoxDecoration(
            gradient: style.heroGradient,
            borderRadius: cardBorderRadius,
            boxShadow: [
              BoxShadow(
                color: style.glowColor,
                blurRadius: 22,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'Spent this month',
                    style: TextStyle(
                      fontSize: 11,
                      letterSpacing: 1.1,
                      fontWeight: FontWeight.w700,
                      color: onHero.withAlpha(200),
                    ),
                  ),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: Colors.black.withAlpha(isLightPrimary ? 24 : 75),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: TweenAnimationBuilder<double>(
                      tween: Tween<double>(end: _safePerDay),
                      duration: const Duration(milliseconds: 550),
                      curve: Curves.easeOutCubic,
                      builder: (_, safeVal, __) => Text(
                        ratio >= 1.0
                            ? 'Over by ₹${inr(totalSpent - effectiveBudget)}'
                            : 'Safe: ₹${inr(safeVal)}/day',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: ratio >= 1.0 ? Colors.red.shade200 : (ratio >= 0.85 ? Colors.amber.shade200 : onHero),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  TweenAnimationBuilder<double>(
                    tween: Tween<double>(end: totalSpent),
                    duration: const Duration(milliseconds: 520),
                    curve: Curves.easeOutCubic,
                    builder: (_, val, __) => Text(
                      '₹${inr(val, 2)}',
                      style: TextStyle(
                        fontSize: 32,
                        fontWeight: FontWeight.w800,
                        color: onHero,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      'Today ₹${inr(_todayDailyTotal)}',
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: onHero.withAlpha(215),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              TweenAnimationBuilder<double>(
                tween: Tween<double>(end: ratio.clamp(0.0, 1.0)),
                duration: const Duration(milliseconds: 600),
                curve: Curves.easeOutCubic,
                builder: (_, val, __) => ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: LinearProgressIndicator(
                    value: val,
                    minHeight: 8,
                    backgroundColor: onHero.withAlpha(55),
                    color: ratio >= 1.0 ? Colors.red.shade300 : (ratio >= 0.85 ? Colors.amber.shade300 : onHero),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Flexible(child: Text(
                    'Cash ₹${inr(cashSpent)}   Online ₹${inr(onlineSpent)}',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: onHero.withAlpha(220),
                    ),
                  )),
                  GestureDetector(
                    onTap: _openExtraFundsSheet,
                    child: Text(
                      extraAdded > 0
                          ? 'Budget ₹${inr(_monthlyBudget)} + ₹${inr(extraAdded)}'
                          : 'Budget ₹${inr(_monthlyBudget)}',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: extraAdded > 0 ? FontWeight.w700 : FontWeight.normal,
                        color: onHero.withAlpha(220),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              GestureDetector(
                onTap: () {
                  HapticFeedback.selectionClick();
                  setState(() {
                    _modeFilter = _modeFilter == 'Fixed' ? 'All' : 'Fixed';
                  });
                },
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: Colors.black.withAlpha(isLightPrimary ? 18 : 55),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            Icon(
                              Icons.autorenew,
                              size: 14,
                              color: onHero.withAlpha(215),
                            ),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                'Includes bills & SIPs (tap to view)',
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: onHero.withAlpha(215),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      TweenAnimationBuilder<double>(
                        tween: Tween<double>(end: fixedSpent),
                        duration: const Duration(milliseconds: 550),
                        curve: Curves.easeOutCubic,
                        builder: (_, fVal, __) => Text(
                          '₹${inr(fVal)}',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w800,
                            color: onHero,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildWeekCard() {
    final scheme = Theme.of(context).colorScheme;
    final now = DateTime.now();
    final days =
        List.generate(7, (i) => DateTime(now.year, now.month, now.day - 6 + i));
    final totals = days
        .map((d) => _expenses
            .where((e) => !e.isFixed && _dayKey(e.date) == _dayKey(d))
            .fold(0.0, (s, e) => s + e.amount))
        .toList();
    final peak = totals.fold(0.0, math.max);
    final pace =
        _thisMonthDailyTotal / now.day * DateTime(now.year, now.month + 1, 0).day +
            _thisMonthFixedTotal;
    final over = pace > _effectiveMonthlyBudget;
    const letters = ['M', 'T', 'W', 'T', 'F', 'S', 'S'];

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Last 7 days',
                style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 2),
            Text(
              'At this pace: ₹${inr(pace)} this month'
              '${over ? ', over budget' : ''}',
              style: TextStyle(
                fontSize: 12,
                color: over ? scheme.error : scheme.onSurface.withAlpha(160),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                for (var i = 0; i < 7; i++)
                  Expanded(
                    child: Tooltip(
                      triggerMode: TooltipTriggerMode.tap,
                      message: '₹${inr(totals[i])}',
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          AnimatedContainer(
                            duration: const Duration(milliseconds: 450),
                            curve: Curves.easeOutCubic,
                            width: 18,
                            height: peak > 0 ? 4 + 52 * totals[i] / peak : 4,
                            decoration: BoxDecoration(
                              color: scheme.primary.withAlpha(i == 6 ? 255 : 110),
                              borderRadius: BorderRadius.circular(6),
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(letters[days[i].weekday - 1],
                              style: const TextStyle(fontSize: 11)),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSubtleActionPill({
    required IconData icon,
    required String label,
    required Color iconColor,
    required PocketThemeStyle style,
    required VoidCallback onTap,
  }) {
    final onSurface = Theme.of(context).colorScheme.onSurface;
    final pillRadius = math.min(style.cardRadius, 12.0);
    return BouncyTap(
      scaleFactor: 0.94,
      child: Material(
        color: onSurface.withAlpha(10),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(pillRadius),
          side: BorderSide(color: style.cardBorderColor, width: 1),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(pillRadius),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 14, color: iconColor.withAlpha(215)),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w500,
                      color: onSurface.withAlpha(205),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDashboard(PocketThemeStyle style) {
    final muted = Theme.of(context).colorScheme.onSurface.withAlpha(155);
    final query = _searchQuery.trim().toLowerCase();
    final filtered = _expenses.where((e) {
      final matchesMode = _modeFilter == 'All' ||
          (_modeFilter == 'Daily'
              ? !e.isFixed
              : _modeFilter == 'Fixed'
                  ? e.isFixed
                  : _modeFilter == 'Auto'
                      ? e.autoDetected
                      : e.paymentMode == _modeFilter);
      final matchesText = query.isEmpty ||
          e.merchant.toLowerCase().contains(query) ||
          e.category.toLowerCase().contains(query) ||
          e.paymentMode.toLowerCase().contains(query) ||
          (e.isFixed && 'fixed sip autopay'.contains(query));
      return matchesMode && matchesText;
    }).toList();

    // Pre-compute daily totals for sleek date-group headers
    final Map<String, double> dayTotals = {};
    for (final e in filtered) {
      final k = _dayKey(e.date);
      // Auto-pays don't count as that day's spend (except in the Fixed view)
      if (e.isFixed && _modeFilter != 'Fixed') continue;
      dayTotals[k] = (dayTotals[k] ?? 0) + e.amount;
    }

    final headerBlock = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        StaggeredEntrance(child: _buildHeroCard(style)),
        const SizedBox(height: 10),
        _buildWeekCard(),
        const SizedBox(height: 10),
        StaggeredEntrance(
          delay: const Duration(milliseconds: 50),
          child: _buildAutoDetectBanner(),
        ),
        const SizedBox(height: 10),
        Padding(
          padding: const EdgeInsets.only(left: 2, right: 2, bottom: 6),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                '1-Tap Quick Log',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: muted,
                  letterSpacing: 0.3,
                ),
              ),
              GestureDetector(
                onTap: _openQuickTemplatesManager,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.tune, size: 13, color: muted),
                    const SizedBox(width: 4),
                    Text(
                      'Edit',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: muted,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: _quickTemplates.isEmpty
                ? [
                    BouncyTap(
                      scaleFactor: 0.92,
                      child: ActionChip(
                        visualDensity: VisualDensity.compact,
                        avatar: const Icon(Icons.add, size: 15),
                        label: const Text(
                          'Add Quick Chip',
                          style: TextStyle(fontSize: 12),
                        ),
                        onPressed: _openQuickTemplatesManager,
                      ),
                    ),
                  ]
                : _quickTemplates.map((tpl) {
                    return Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: BouncyTap(
                        scaleFactor: 0.90,
                        child: ActionChip(
                          visualDensity: VisualDensity.compact,
                          avatar: Icon(
                            paymentModeIcon(tpl.paymentMode),
                            size: 15,
                            color: paymentModeColor(tpl.paymentMode),
                          ),
                          label: Text(
                            tpl.label,
                            style: const TextStyle(fontSize: 12),
                          ),
                          onPressed: () => _quickLogTemplate(tpl),
                        ),
                      ),
                    );
                  }).toList(),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: _buildSubtleActionPill(
                icon: Icons.add_card,
                label: 'Extra Money',
                iconColor: _positiveColor,
                style: style,
                onTap: _openExtraFundsSheet,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: _buildSubtleActionPill(
                icon: Icons.autorenew,
                label: 'Fixed / SIP',
                iconColor: _fixedColor,
                style: style,
                onTap: () => _openExpenseSheet(
                  initialMode: 'UPI',
                  initialFixed: true,
                ),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: _buildSubtleActionPill(
                icon: Icons.add_circle_outline,
                label: 'Online',
                iconColor: const Color(0xFF26C6DA),
                style: style,
                onTap: () => _openExpenseSheet(initialMode: 'UPI'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _searchCtrl,
          onChanged: (v) => setState(() => _searchQuery = v),
          decoration: InputDecoration(
            hintText: 'Search merchant, SIP, cash, category...',
            prefixIcon: const Icon(Icons.search, size: 20),
            suffixIcon: _searchQuery.isEmpty
                ? null
                : IconButton(
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () {
                      _searchCtrl.clear();
                      setState(() => _searchQuery = '');
                    },
                  ),
            isDense: true,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(style.cardRadius),
            ),
          ),
        ),
        const SizedBox(height: 8),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: ['All', 'Daily', 'Fixed', 'Cash', 'UPI', 'Card', 'Auto']
                .map((mode) {
              return Padding(
                padding: const EdgeInsets.only(right: 8),
                child: BouncyTap(
                  scaleFactor: 0.92,
                  child: ChoiceChip(
                    visualDensity: VisualDensity.compact,
                    label: Text(mode),
                    selected: _modeFilter == mode,
                    onSelected: (_) {
                      HapticFeedback.selectionClick();
                      setState(() => _modeFilter = mode);
                    },
                  ),
                ),
              );
            }).toList(),
          ),
        ),
        const SizedBox(height: 12),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              'Transactions (${filtered.length})',
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            ),
            Text(
              'Tap to edit / split',
              style: TextStyle(fontSize: 12, color: muted),
            ),
          ],
        ),
        const SizedBox(height: 6),
      ],
    );

    return RefreshIndicator(
      onRefresh: _handlePullRefresh,
      child: CustomScrollView(
        controller: _dashboardScrollCtrl,
        physics: const AlwaysScrollableScrollPhysics(
          parent: BouncingScrollPhysics(),
        ),
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
            sliver: SliverToBoxAdapter(child: headerBlock),
          ),
          if (filtered.isEmpty)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 28, 16, 112),
              sliver: SliverToBoxAdapter(
                child: Column(
                  children: [
                    Text(
                      _expenses.isEmpty
                          ? 'No expenses yet.\nTap a quick chip above or "Log Spend" for Cash & missed UPI.'
                          : 'No transactions match your current filter.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: muted),
                    ),
                    if (_expenses.isNotEmpty &&
                        (_modeFilter != 'All' || _searchQuery.isNotEmpty)) ...[
                      const SizedBox(height: 10),
                      TextButton.icon(
                        onPressed: () {
                          _searchCtrl.clear();
                          setState(() {
                            _searchQuery = '';
                            _modeFilter = 'All';
                          });
                        },
                        icon: const Icon(Icons.filter_alt_off, size: 16),
                        label: const Text('Clear Filters'),
                      ),
                    ],
                  ],
                ),
              ),
            )
          else
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 112),
              sliver: SliverList.builder(
                itemCount: filtered.length,
                itemBuilder: (context, idx) {
                  final e = filtered[idx];
                  final currKey = _dayKey(e.date);
                  final showHeader =
                      idx == 0 || _dayKey(filtered[idx - 1].date) != currKey;
                  final dayTotal = dayTotals[currKey] ?? 0;

                  return Column(
                    key: ValueKey('row_${e.id}'),
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (showHeader)
                        Padding(
                          padding: EdgeInsets.fromLTRB(
                            4,
                            idx == 0 ? 4 : 10,
                            4,
                            6,
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                _fmtDateGroup(e.date),
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: 0.7,
                                  color: muted,
                                ),
                              ),
                              Text(
                                '₹${inr(dayTotal)}',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: muted,
                                ),
                              ),
                            ],
                          ),
                        ),
                      Dismissible(
                        key: ValueKey(e.id),
                        direction: DismissDirection.endToStart,
                        background: Container(
                          margin: const EdgeInsets.only(bottom: 8),
                          decoration: BoxDecoration(
                            color: Colors.redAccent,
                            borderRadius:
                                BorderRadius.circular(style.cardRadius),
                          ),
                          alignment: Alignment.centerRight,
                          padding: const EdgeInsets.only(right: 20),
                          child: const Icon(Icons.delete, color: Colors.white),
                        ),
                        onDismissed: (_) => _deleteExpenseWithUndo(e),
                        child: BouncyTap(
                          scaleFactor: 0.97,
                          child: Card(
                            margin: const EdgeInsets.only(bottom: 8),
                            child: ListTile(
                              onTap: () => _openExpenseSheet(initial: e),
                              leading: CircleAvatar(
                                backgroundColor:
                                    categoryColor(e.category).withAlpha(42),
                                child: Icon(
                                  categoryIcon(e.category),
                                  color: categoryColor(e.category),
                                ),
                              ),
                              title: Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      e.merchant,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  _ModeBadge(
                                    label:
                                        e.autoDetected ? 'Auto' : e.paymentMode,
                                    color: e.autoDetected
                                        ? _autoColor
                                        : paymentModeColor(e.paymentMode),
                                  ),
                                  if (e.isFixed) ...[
                                    const SizedBox(width: 4),
                                    _ModeBadge(
                                      label: 'Fixed',
                                      color: _fixedColor,
                                    ),
                                  ],
                                ],
                              ),
                              subtitle: Text(
                                e.splitWith.isEmpty
                                    ? '${e.category} • ${_fmtDate(e.date)}'
                                    : '${e.category} • Split ${e.splitWith.length + 1} ways (₹${inr(e.perPersonShare)} each)',
                                style: const TextStyle(fontSize: 12),
                              ),
                              trailing: Text(
                                '₹${inr(e.amount)}',
                                style: const TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildChartsTab(PocketThemeStyle style) {
    final onSurface = Theme.of(context).colorScheme.onSurface;
    final muted = onSurface.withAlpha(155);
    final trackColor = onSurface.withAlpha(24);
    final primary = Theme.of(context).colorScheme.primary;

    final allMonthExpenses = _expenses
        .where(
          (e) =>
              e.date.year == _chartMonth.year &&
              e.date.month == _chartMonth.month,
        )
        .toList();

    final dailyMonthTotal = allMonthExpenses
        .where((e) => !e.isFixed)
        .fold(0.0, (s, e) => s + e.amount);
    final fixedMonthTotal = allMonthExpenses
        .where((e) => e.isFixed)
        .fold(0.0, (s, e) => s + e.amount);

    final scopedExpenses = _chartScope == 'Daily'
        ? allMonthExpenses.where((e) => !e.isFixed).toList()
        : (_chartScope == 'Fixed'
            ? allMonthExpenses.where((e) => e.isFixed).toList()
            : allMonthExpenses);

    final double scopedTotal =
        scopedExpenses.fold(0.0, (sum, e) => sum + e.amount);

    final Map<String, double> byCategory = {};
    final Map<String, double> byMode = {'Cash': 0, 'UPI': 0, 'Card': 0};
    final List<double> weeklyTotals = [0, 0, 0, 0];

    for (final e in scopedExpenses) {
      byCategory[e.category] = (byCategory[e.category] ?? 0) + e.amount;
      byMode[e.paymentMode] = (byMode[e.paymentMode] ?? 0) + e.amount;
      final weekIdx = ((e.date.day - 1) ~/ 7).clamp(0, 3);
      weeklyTotals[weekIdx] += e.amount;
    }

    final sortedCategories = byCategory.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final maxWeek = weeklyTotals.reduce(math.max);
    final prevMonth = DateTime(_chartMonth.year, _chartMonth.month - 1);
    final prevMonthExpenses = _expenses
        .where((e) =>
            e.date.year == prevMonth.year && e.date.month == prevMonth.month)
        .where((e) => _chartScope == 'Daily'
            ? !e.isFixed
            : (_chartScope == 'Fixed' ? e.isFixed : true))
        .fold(0.0, (s, e) => s + e.amount);
    final double? momDeltaPct = prevMonthExpenses > 0
        ? ((scopedTotal - prevMonthExpenses) / prevMonthExpenses) * 100
        : null;
    final prevMonthName = kMonthNames[prevMonth.month - 1];

    final monthLabel =
        '${kMonthNames[_chartMonth.month - 1]} ${_chartMonth.year}';

    final now = DateTime.now();
    final isCurrentChartMonth =
        _chartMonth.year == now.year && _chartMonth.month == now.month;
    final daysElapsed = isCurrentChartMonth
        ? math.max(1, now.day)
        : DateTime(_chartMonth.year, _chartMonth.month + 1, 0).day;
    final double avgPerDay = scopedTotal / daysElapsed;
    Expense? biggestExpense;
    final Map<String, double> byMerchant = {};
    for (final e in scopedExpenses) {
      if (biggestExpense == null || e.amount > biggestExpense.amount) {
        biggestExpense = e;
      }
      byMerchant[e.merchant] = (byMerchant[e.merchant] ?? 0) + e.amount;
    }
    String topMerchant = '-';
    if (byMerchant.isNotEmpty) {
      final sortedMerch = byMerchant.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      topMerchant = sortedMerch.first.key;
    }
    final currentWeekIdx = isCurrentChartMonth ? ((now.day - 1) ~/ 7).clamp(0, 3) : -1;

    return ListView(
      controller: _chartsScrollCtrl,
      physics: const BouncingScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 112),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                BouncyTap(
                  child: IconButton(
                    onPressed: () => _shiftChartMonth(-1),
                    icon: const Icon(Icons.chevron_left),
                  ),
                ),
                AnimatedSwitcher(
                  duration: const Duration(milliseconds: 240),
                  child: Column(
                    key: ValueKey(monthLabel),
                    children: [
                      Text(
                        monthLabel,
                        style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Text(
                        'Daily ₹${dailyMonthTotal.toStringAsFixed(0)}  •  Fixed ₹${fixedMonthTotal.toStringAsFixed(0)}',
                        style: TextStyle(fontSize: 12, color: muted),
                      ),
                      if (momDeltaPct != null) ...[
                        const SizedBox(height: 3),
                        Text(
                          momDeltaPct <= 0
                              ? '↓ ${momDeltaPct.abs().toStringAsFixed(0)}% less than $prevMonthName'
                              : '↑ ${momDeltaPct.toStringAsFixed(0)}% more than $prevMonthName',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: momDeltaPct <= 0
                                ? _positiveColor
                                : _warningColor,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                BouncyTap(
                  child: IconButton(
                    onPressed: () => _shiftChartMonth(1),
                    icon: const Icon(Icons.chevron_right),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: BouncyTap(
                scaleFactor: 0.93,
                child: ChoiceChip(
                  label: const Center(child: Text('Daily Spend')),
                  selected: _chartScope == 'Daily',
                  onSelected: (_) {
                    HapticFeedback.selectionClick();
                    setState(() => _chartScope = 'Daily');
                  },
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: BouncyTap(
                scaleFactor: 0.93,
                child: ChoiceChip(
                  label: const Center(child: Text('Fixed & SIP')),
                  selected: _chartScope == 'Fixed',
                  onSelected: (_) {
                    HapticFeedback.selectionClick();
                    setState(() => _chartScope = 'Fixed');
                  },
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: BouncyTap(
                scaleFactor: 0.93,
                child: ChoiceChip(
                  label: const Center(child: Text('All')),
                  selected: _chartScope == 'All',
                  onSelected: (_) {
                    HapticFeedback.selectionClick();
                    setState(() => _chartScope = 'All');
                  },
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        if (scopedExpenses.isEmpty)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(28),
              child: Center(
                child: Text(
                  'No $_chartScope expenses logged for $monthLabel.',
                  style: TextStyle(color: muted),
                ),
              ),
            ),
          )
        else ...[
          Row(
            children: [
              Expanded(
                child: _StatMiniCard(
                  label: 'Daily Avg',
                  value: '₹${inr(avgPerDay)}',
                  icon: Icons.speed,
                  color: primary,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _StatMiniCard(
                  label: 'Biggest',
                  value: biggestExpense == null
                      ? '-'
                      : '₹${inr(biggestExpense.amount)}',
                  icon: Icons.trending_up,
                  color: const Color(0xFFFF7043),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _StatMiniCard(
                  label: 'Top Spot',
                  value: topMerchant,
                  icon: Icons.storefront,
                  color: const Color(0xFF42A5F5),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                children: [
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      '$_chartScope Breakdown',
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  TweenAnimationBuilder<double>(
                    key: ValueKey('donut_${monthLabel}_$_chartScope'),
                    tween: Tween(begin: 0.0, end: 1.0),
                    duration: const Duration(milliseconds: 750),
                    curve: Curves.easeOutCubic,
                    builder: (_, progress, __) => SizedBox(
                      height: 190,
                      width: 190,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          RepaintBoundary(
                            child: CustomPaint(
                              size: const Size(190, 190),
                              painter: DonutChartPainter(
                                totals: byCategory,
                                trackColor: trackColor,
                                progress: progress,
                              ),
                            ),
                          ),
                          Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                '₹${inr(scopedTotal * progress)}',
                                style: const TextStyle(
                                  fontSize: 24,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              Text(
                                _chartScope == 'Fixed'
                                    ? 'Fixed & SIPs'
                                    : (_chartScope == 'Daily'
                                        ? 'Daily Spend'
                                        : 'Total Spent'),
                                style: TextStyle(fontSize: 12, color: muted),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 20),
                  ...sortedCategories.map((entry) {
                    final share =
                        scopedTotal > 0 ? (entry.value / scopedTotal) : 0.0;
                    final color = categoryColor(entry.key);
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Column(
                        children: [
                          Row(
                            children: [
                              Icon(
                                categoryIcon(entry.key),
                                size: 16,
                                color: color,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  entry.key,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                              Text(
                                '₹${entry.value.toStringAsFixed(0)}  (${(share * 100).toStringAsFixed(0)}%)',
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          TweenAnimationBuilder<double>(
                            tween: Tween(begin: 0.0, end: share.clamp(0.0, 1.0)),
                            duration: const Duration(milliseconds: 650),
                            curve: Curves.easeOutCubic,
                            builder: (_, val, __) => LinearProgressIndicator(
                              value: val,
                              color: color,
                              backgroundColor: trackColor,
                              minHeight: 7,
                              borderRadius: BorderRadius.circular(6),
                            ),
                          ),
                        ],
                      ),
                    );
                  }),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Cash vs Online Split',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 12),
                  ...kPaymentModes.map((mode) {
                    final val = byMode[mode] ?? 0;
                    final pct = scopedTotal > 0 ? (val / scopedTotal) : 0.0;
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Row(
                        children: [
                          Icon(
                            paymentModeIcon(mode),
                            size: 16,
                            color: paymentModeColor(mode),
                          ),
                          const SizedBox(width: 8),
                          SizedBox(width: 48, child: Text(mode)),
                          Expanded(
                            child: TweenAnimationBuilder<double>(
                              tween: Tween(begin: 0.0, end: pct.clamp(0.0, 1.0)),
                              duration: const Duration(milliseconds: 600),
                              curve: Curves.easeOutCubic,
                              builder: (_, v, __) => LinearProgressIndicator(
                                value: v,
                                color: paymentModeColor(mode),
                                backgroundColor: trackColor,
                                minHeight: 8,
                                borderRadius: BorderRadius.circular(6),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Text(
                            '₹${val.toStringAsFixed(0)}',
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                        ],
                      ),
                    );
                  }),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Weekly Pace ($_chartScope)',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 16),
                  TweenAnimationBuilder<double>(
                    key: ValueKey('bars_${monthLabel}_$_chartScope'),
                    tween: Tween(begin: 0.0, end: 1.0),
                    duration: const Duration(milliseconds: 700),
                    curve: Curves.easeOutBack,
                    builder: (_, t, __) => SizedBox(
                      height: 140,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        mainAxisAlignment: MainAxisAlignment.spaceAround,
                        children: List.generate(4, (i) {
                          final val = weeklyTotals[i];
                          final barHeight = maxWeek > 0
                              ? (val / maxWeek) * 86 * t.clamp(0.0, 1.08)
                              : 0.0;
                          return Column(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              Text(
                                val > 0 ? '₹${val.toStringAsFixed(0)}' : '',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: onSurface.withAlpha(200),
                                ),
                              ),
                              const SizedBox(height: 4),
                              Container(
                                width: 36,
                                height: math.max(6, barHeight),
                                decoration: BoxDecoration(
                                  color: val > 0
                                      ? (i == currentWeekIdx
                                          ? primary
                                          : primary.withAlpha(175))
                                      : trackColor,
                                  borderRadius: BorderRadius.circular(
                                    math.min(style.cardRadius, 10),
                                  ),
                                  border: i == currentWeekIdx
                                      ? Border.all(
                                          color: Colors.white.withAlpha(140),
                                          width: 1.2,
                                        )
                                      : null,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                i == currentWeekIdx
                                    ? 'Wk ${i + 1} •'
                                    : 'Wk ${i + 1}',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: i == currentWeekIdx
                                      ? FontWeight.w700
                                      : FontWeight.normal,
                                  color: i == currentWeekIdx ? primary : muted,
                                ),
                              ),
                            ],
                          );
                        }),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
        if (allMonthExpenses.isNotEmpty) ...[
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Row(
                        children: [
                          Icon(Icons.auto_awesome, size: 18),
                          SizedBox(width: 8),
                          Text(
                            'AI Spending Coach',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                      BouncyTap(
                        child: FilledButton.tonal(
                          onPressed: _loadingCoach
                              ? null
                              : () => _runAiSpendingCoach(allMonthExpenses),
                          child:
                              Text(_loadingCoach ? 'Analyzing...' : 'Analyze'),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  AnimatedSize(
                    duration: const Duration(milliseconds: 300),
                    curve: Curves.easeOutCubic,
                    child: _loadingCoach
                        ? const LinearProgressIndicator()
                        : (_aiCoachInsight != null
                            ? Text(
                                _aiCoachInsight!,
                                style: const TextStyle(height: 1.45),
                              )
                            : Text(
                                'Tap Analyze for a 3-point Gemini breakdown focused on your daily spending leaks (SIPs & bills come out of the same budget).',
                                style: TextStyle(fontSize: 12, color: muted),
                              )),
                  ),
                ],
              ),
            ),
          ),
        ],
        const SizedBox(height: 12),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'Savings Goals',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    BouncyTap(
                      child: TextButton.icon(
                        onPressed: _addSavingsGoalDialog,
                        icon: const Icon(Icons.add, size: 18),
                        label: const Text('Add Goal'),
                      ),
                    ),
                  ],
                ),
                if (_goals.isEmpty)
                  Text(
                    'Track personal targets (headphones, trips, exam fees) and stash ₹100/₹500 at a time.',
                    style: TextStyle(fontSize: 12, color: muted),
                  )
                else
                  ..._goals.map((g) {
                    return Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  g.title,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              Text(
                                '₹${g.saved.toStringAsFixed(0)} / ₹${g.target.toStringAsFixed(0)}',
                                style: TextStyle(
                                  color: primary,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              IconButton(
                                icon: const Icon(Icons.close, size: 16),
                                onPressed: () => _deleteGoal(g.id),
                              ),
                            ],
                          ),
                          TweenAnimationBuilder<double>(
                            tween: Tween(end: g.progress),
                            duration: const Duration(milliseconds: 500),
                            curve: Curves.easeOutCubic,
                            builder: (_, v, __) => LinearProgressIndicator(
                              value: v,
                              minHeight: 8,
                              backgroundColor: trackColor,
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Row(
                            children: [
                              BouncyTap(
                                scaleFactor: 0.90,
                                child: ActionChip(
                                  label: const Text('+₹100'),
                                  onPressed: () => _stashToGoal(g, 100),
                                ),
                              ),
                              const SizedBox(width: 8),
                              BouncyTap(
                                scaleFactor: 0.90,
                                child: ActionChip(
                                  label: const Text('+₹500'),
                                  onPressed: () => _stashToGoal(g, 500),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    );
                  }),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildSplitsTab(PocketThemeStyle style) {
    final scheme = Theme.of(context).colorScheme;
    final onSurface = scheme.onSurface;
    final muted = onSurface.withAlpha(155);
    final primary = scheme.primary;
    final lentAccent = _positiveColor;
    final borrowedAccent = _warningColor;

    final splits = _expenses.where((e) => e.splitWith.isNotEmpty).toList();
    final lentList = _loans.where((l) => l.isLent).toList()
      ..sort((a, b) {
        if (a.settled != b.settled) return a.settled ? 1 : -1;
        return b.date.compareTo(a.date);
      });
    final borrowedList = _loans.where((l) => !l.isLent).toList()
      ..sort((a, b) {
        if (a.settled != b.settled) return a.settled ? 1 : -1;
        return b.date.compareTo(a.date);
      });

    double totalSplitsOwed = 0;
    double totalLentOwed = 0;
    double totalBorrowedOwe = 0;

    final Map<String, String> friendDisplay = {};
    final Map<String, double> owedByFriend = {};
    final Map<String, List<String>> notesByFriend = {};

    void addOwed(String rawName, double amt, String itemNote) {
      final clean = rawName.trim();
      if (clean.isEmpty) return;
      final key = clean.toLowerCase();
      friendDisplay.putIfAbsent(key, () => clean);
      owedByFriend[key] = (owedByFriend[key] ?? 0) + amt;
      notesByFriend.putIfAbsent(key, () => []).add(itemNote);
    }

    for (final e in splits) {
      for (final f in e.splitWith) {
        if (!e.settled.contains(f)) {
          totalSplitsOwed += e.perPersonShare;
          addOwed(f, e.perPersonShare, e.merchant);
        }
      }
    }

    for (final l in lentList) {
      if (!l.settled) {
        totalLentOwed += l.amount;
        addOwed(
          l.friend,
          l.amount,
          l.note.trim().isEmpty ? 'Lent' : 'Lent: ${l.note.trim()}',
        );
      }
    }

    for (final l in borrowedList) {
      if (!l.settled) {
        totalBorrowedOwe += l.amount;
      }
    }

    final totalOwedToYou = totalSplitsOwed + totalLentOwed;
    final netBalance = totalOwedToYou - totalBorrowedOwe;
    final activeLentCount = lentList.where((l) => !l.settled).length;
    final activeBorrowedCount = borrowedList.where((l) => !l.settled).length;
    final activeSplitsCount =
        splits.where((e) => e.splitWith.any((f) => !e.settled.contains(f))).length;

    final showSettle = _splitsFilter == 'All' && owedByFriend.isNotEmpty;
    final showSplits = _splitsFilter == 'All' || _splitsFilter == 'Splits';
    final showLent = _splitsFilter == 'All' || _splitsFilter == 'Lent';
    final showBorrowed = _splitsFilter == 'All' || _splitsFilter == 'Borrowed';

    return ListView(
      controller: _splitsScrollCtrl,
      physics: const BouncingScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 112),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Owed to You',
                            style: TextStyle(fontSize: 12, color: muted),
                          ),
                          const SizedBox(height: 2),
                          TweenAnimationBuilder<double>(
                            tween: Tween(end: totalOwedToYou),
                            duration: const Duration(milliseconds: 520),
                            curve: Curves.easeOutCubic,
                            builder: (_, val, __) => Text(
                              '₹${inr(val)}',
                              style: TextStyle(
                                fontSize: 23,
                                fontWeight: FontWeight.w800,
                                color: primary,
                              ),
                            ),
                          ),
                          if (totalSplitsOwed > 0 || totalLentOwed > 0)
                            Text(
                              'Bills ₹${inr(totalSplitsOwed)} • Lent ₹${inr(totalLentOwed)}',
                              style: TextStyle(fontSize: 11, color: muted),
                            ),
                        ],
                      ),
                    ),
                    Container(
                      width: 1,
                      height: 46,
                      margin: const EdgeInsets.symmetric(horizontal: 12),
                      color: onSurface.withAlpha(28),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'You Owe',
                            style: TextStyle(fontSize: 12, color: muted),
                          ),
                          const SizedBox(height: 2),
                          TweenAnimationBuilder<double>(
                            tween: Tween(end: totalBorrowedOwe),
                            duration: const Duration(milliseconds: 520),
                            curve: Curves.easeOutCubic,
                            builder: (_, val, __) => Text(
                              '₹${inr(val)}',
                              style: TextStyle(
                                fontSize: 23,
                                fontWeight: FontWeight.w800,
                                color: totalBorrowedOwe > 0
                                    ? borrowedAccent
                                    : onSurface.withAlpha(180),
                              ),
                            ),
                          ),
                          Text(
                            activeBorrowedCount == 0
                                ? 'No pending loans'
                                : '$activeBorrowedCount pending',
                            style: TextStyle(fontSize: 11, color: muted),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: onSurface.withAlpha(12),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'Net Balance',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: muted,
                        ),
                      ),
                      Text(
                        netBalance.abs() < 0.5
                            ? 'All squared up'
                            : (netBalance > 0
                                ? '+₹${inr(netBalance)} to receive'
                                : '-₹${inr(netBalance.abs())} to pay'),
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                          color: netBalance.abs() < 0.5
                              ? muted
                              : (netBalance > 0 ? lentAccent : borrowedAccent),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  _userUpiId.isEmpty
                      ? 'Tip: Add your UPI ID in Settings for instant QR & 1-tap settle links.'
                      : 'UPI Settle ID: $_userUpiId',
                  style: TextStyle(color: muted, fontSize: 11.5),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: BouncyTap(
                scaleFactor: 0.95,
                child: FilledButton.tonalIcon(
                  onPressed: () => _openLoanSheet(initialIsLent: true),
                  icon: Icon(
                    Icons.call_made,
                    size: 18,
                    color: lentAccent,
                  ),
                  label: const Text(
                    'Money I Lent',
                    style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: BouncyTap(
                scaleFactor: 0.95,
                child: OutlinedButton.icon(
                  onPressed: () => _openLoanSheet(initialIsLent: false),
                  icon: Icon(
                    Icons.call_received,
                    size: 18,
                    color: borrowedAccent,
                  ),
                  label: const Text(
                    'Money Borrowed',
                    style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              ('All', 'All'),
              (
                'Splits',
                activeSplitsCount > 0 ? 'Splits ($activeSplitsCount)' : 'Splits'
              ),
              (
                'Lent',
                activeLentCount > 0 ? 'Lent ($activeLentCount)' : 'Lent'
              ),
              (
                'Borrowed',
                activeBorrowedCount > 0
                    ? 'Borrowed ($activeBorrowedCount)'
                    : 'Borrowed'
              ),
            ].map((item) {
              return Padding(
                padding: const EdgeInsets.only(right: 8),
                child: BouncyTap(
                  scaleFactor: 0.92,
                  child: ChoiceChip(
                    visualDensity: VisualDensity.compact,
                    label: Text(item.$2),
                    selected: _splitsFilter == item.$1,
                    onSelected: (_) {
                      HapticFeedback.selectionClick();
                      setState(() => _splitsFilter = item.$1);
                    },
                  ),
                ),
              );
            }).toList(),
          ),
        ),
        if (showSettle) ...[
          const SizedBox(height: 14),
          const Text(
            '1-Tap Settle by Friend',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 8),
          ...owedByFriend.entries.map((entry) {
            final friend = friendDisplay[entry.key] ?? entry.key;
            final amt = entry.value;
            final items = notesByFriend[entry.key] ?? const [];
            final note = items.take(2).join(', ') +
                (items.length > 2 ? ' +${items.length - 2} more' : '');

            return Card(
              margin: const EdgeInsets.only(bottom: 10),
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(
                          child: Text(
                            friend,
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        Text(
                          'Owes ₹${inr(amt)}',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                            color: primary,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      note,
                      style: TextStyle(fontSize: 12, color: muted),
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        BouncyTap(
                          child: FilledButton.icon(
                            onPressed: () => _showUpiQrDialog(
                              friend: friend,
                              amount: amt,
                              note: note,
                            ),
                            icon: const Icon(Icons.qr_code_2, size: 18),
                            label: const Text('Show QR'),
                          ),
                        ),
                        BouncyTap(
                          child: FilledButton.tonalIcon(
                            onPressed: () => _sendWhatsAppRemind(
                              friend: friend,
                              amount: amt,
                              note: note,
                            ),
                            icon: const Icon(Icons.send, size: 16),
                            label: const Text('WhatsApp'),
                          ),
                        ),
                        BouncyTap(
                          child: IconButton.outlined(
                            tooltip: 'Copy UPI settle link',
                            onPressed: () => _copySettleMessage(
                              friend: friend,
                              amount: amt,
                              note: note,
                            ),
                            icon: const Icon(Icons.copy, size: 18),
                          ),
                        ),
                        BouncyTap(
                          child: TextButton(
                            onPressed: () => _markAllPaidForFriend(friend),
                            child: const Text('Mark Paid'),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          }),
        ],
        if (showLent) ...[
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'Money I Lent (${lentList.length})',
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
              TextButton.icon(
                onPressed: () => _openLoanSheet(initialIsLent: true),
                icon: const Icon(Icons.add, size: 16),
                label: const Text('Add'),
              ),
            ],
          ),
          if (lentList.isEmpty)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  'No lent money logged yet. Tap "Money I Lent" above when a friend takes cash/UPI from you.',
                  style: TextStyle(fontSize: 12.5, color: muted),
                ),
              ),
            )
          else
            ...lentList.map(
              (loan) => _buildLoanCard(
                loan: loan,
                style: style,
                accent: lentAccent,
                muted: muted,
              ),
            ),
        ],
        if (showBorrowed) ...[
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'Money I Borrowed (${borrowedList.length})',
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
              TextButton.icon(
                onPressed: () => _openLoanSheet(initialIsLent: false),
                icon: const Icon(Icons.add, size: 16),
                label: const Text('Add'),
              ),
            ],
          ),
          if (borrowedList.isEmpty)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  'Nothing borrowed yet. Tap "Money Borrowed" above when you take money from a friend.',
                  style: TextStyle(fontSize: 12.5, color: muted),
                ),
              ),
            )
          else
            ...borrowedList.map(
              (loan) => _buildLoanCard(
                loan: loan,
                style: style,
                accent: borrowedAccent,
                muted: muted,
              ),
            ),
        ],
        if (showSplits) ...[
          const SizedBox(height: 16),
          Text(
            'Shared Bills (${splits.length})',
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 8),
          if (splits.isEmpty)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  'No shared expenses yet. Tap any expense on the first tab to split it with friends.',
                  style: TextStyle(fontSize: 12.5, color: muted),
                ),
              ),
            )
          else
            ...splits.map((e) {
              return Card(
                margin: const EdgeInsets.only(bottom: 10),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(
                            child: Text(
                              e.merchant,
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          Text(
                            '₹${inr(e.perPersonShare)} / person',
                            style: TextStyle(color: primary),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: e.splitWith.map((friend) {
                          final isPaid = e.settled.contains(friend);
                          return BouncyTap(
                            scaleFactor: 0.92,
                            child: FilterChip(
                              selected: isPaid,
                              label: Text(isPaid ? '$friend (Paid)' : friend),
                              onSelected: (_) => _toggleSettled(e, friend),
                            ),
                          );
                        }).toList(),
                      ),
                    ],
                  ),
                ),
              );
            }),
        ],
      ],
    );
  }

  Widget _buildLoanCard({
    required FriendLoan loan,
    required PocketThemeStyle style,
    required Color accent,
    required Color muted,
  }) {
    final badgeColor = loan.settled ? Colors.grey : accent;
    final subParts = <String>[
      if (loan.note.trim().isNotEmpty) loan.note.trim(),
      loan.paymentMode,
      _fmtDate(loan.date),
    ];
    final reminderNote =
        loan.note.trim().isEmpty ? 'Money lent' : loan.note.trim();

    return Dismissible(
      key: ValueKey('loan_${loan.id}'),
      direction: DismissDirection.endToStart,
      background: Container(
        margin: const EdgeInsets.only(bottom: 10),
        decoration: BoxDecoration(
          color: Colors.redAccent,
          borderRadius: BorderRadius.circular(style.cardRadius),
        ),
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 20),
        child: const Icon(Icons.delete, color: Colors.white),
      ),
      onDismissed: (_) => _deleteLoanWithUndo(loan),
      child: BouncyTap(
        scaleFactor: 0.98,
        child: Card(
          margin: const EdgeInsets.only(bottom: 10),
          child: InkWell(
            borderRadius: BorderRadius.circular(style.cardRadius),
            onTap: () => _openLoanSheet(initial: loan),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      CircleAvatar(
                        radius: 18,
                        backgroundColor: badgeColor.withAlpha(36),
                        child: Icon(
                          loan.settled
                              ? Icons.check
                              : (loan.isLent
                                  ? Icons.call_made
                                  : Icons.call_received),
                          size: 18,
                          color: badgeColor,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    loan.friend,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 15.5,
                                      fontWeight: FontWeight.w700,
                                      decoration: loan.settled
                                          ? TextDecoration.lineThrough
                                          : null,
                                      color: loan.settled ? muted : null,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                _ModeBadge(
                                  label: loan.settled
                                      ? (loan.isLent ? 'Received' : 'Repaid')
                                      : (loan.isLent ? 'Lent' : 'Borrowed'),
                                  color: badgeColor,
                                ),
                              ],
                            ),
                            const SizedBox(height: 2),
                            Text(
                              subParts.join(' • '),
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11.5, color: muted),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '₹${inr(loan.amount)}',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w800,
                          color: loan.settled ? muted : badgeColor,
                          decoration:
                              loan.settled ? TextDecoration.lineThrough : null,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      if (!loan.settled && loan.isLent) ...[
                        BouncyTap(
                          child: FilledButton.tonalIcon(
                            onPressed: () => _showUpiQrDialog(
                              friend: loan.friend,
                              amount: loan.amount,
                              note: reminderNote,
                              confirmLabel: 'Mark Received',
                              onMarkPaid: () => _toggleLoanSettled(loan),
                            ),
                            icon: const Icon(Icons.qr_code_2, size: 16),
                            label: const Text('Show QR'),
                          ),
                        ),
                        BouncyTap(
                          child: OutlinedButton.icon(
                            onPressed: () => _sendWhatsAppRemind(
                              friend: loan.friend,
                              amount: loan.amount,
                              note: loan.note,
                              isLoan: true,
                            ),
                            icon: const Icon(Icons.send, size: 15),
                            label: const Text('WhatsApp'),
                          ),
                        ),
                      ],
                      if (!loan.settled && !loan.isLent) ...[
                        BouncyTap(
                          child: FilledButton.tonalIcon(
                            onPressed: () => _openUpiAppForFriend(
                              friend: loan.friend,
                              amount: loan.amount,
                              note: loan.note.trim().isEmpty
                                  ? 'Repaying loan'
                                  : loan.note.trim(),
                            ),
                            icon: const Icon(Icons.currency_rupee, size: 16),
                            label: const Text('Pay UPI'),
                          ),
                        ),
                        if (_friendUpiIds.containsKey(loan.friend))
                          BouncyTap(
                            child: IconButton.outlined(
                              tooltip: "Edit ${loan.friend}'s UPI ID",
                              onPressed: () => _openUpiAppForFriend(
                                friend: loan.friend,
                                amount: loan.amount,
                                note: loan.note.trim().isEmpty
                                    ? 'Repaying loan'
                                    : loan.note.trim(),
                                forceEditId: true,
                              ),
                              icon: const Icon(Icons.edit_outlined, size: 17),
                            ),
                          ),
                      ],
                      BouncyTap(
                        child: TextButton.icon(
                          onPressed: () => _toggleLoanSettled(loan),
                          icon: Icon(
                            loan.settled
                                ? Icons.undo
                                : Icons.check_circle_outline,
                            size: 16,
                          ),
                          label: Text(
                            loan.settled
                                ? 'Reopen'
                                : (loan.isLent
                                    ? 'Mark Received'
                                    : 'Mark Repaid'),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSettingsTab(PocketThemeStyle style) {
    return ListView(
      controller: _settingsScrollCtrl,
      physics: const BouncingScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 112),
      children: [
        BouncyTap(
          scaleFactor: 0.97,
          child: Card(
            child: ListTile(
              leading: Icon(
                Icons.palette,
                color: Theme.of(context).colorScheme.primary,
              ),
              title: const Text(
                'Theme Studio',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
              subtitle: Text(
                'Active: ${style.themeTitle} (7 presets + Custom DIY Maker)',
                style: const TextStyle(fontSize: 12),
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: _openThemeStudio,
            ),
          ),
        ),
        const SizedBox(height: 10),
        BouncyTap(
          scaleFactor: 0.97,
          child: Card(
            child: ListTile(
              leading: Icon(
                Icons.bolt,
                color: Theme.of(context).colorScheme.primary,
              ),
              title: const Text(
                '1-Tap Quick Log Templates',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
              subtitle: Text(
                '${_quickTemplates.length} custom chips — add, edit, reorder or reset',
                style: const TextStyle(fontSize: 12),
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: _openQuickTemplatesManager,
            ),
          ),
        ),
        const SizedBox(height: 18),
        const Text(
          'Budget & UPI Settle Profile',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _budgetCtrl,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(
            labelText: 'Monthly Budget (₹, includes bills & SIPs)',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _upiIdCtrl,
          decoration: const InputDecoration(
            labelText: 'Your UPI ID (for QR & 1-tap settle links)',
            hintText: 'e.g. yourname@naviaxis',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _upiNameCtrl,
          decoration: const InputDecoration(
            labelText: 'Your Display Name (shown in UPI app)',
            border: OutlineInputBorder(),
          ),
        ),
        const Divider(height: 30),
        const Text(
          'AI & Cloud Sync',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _geminiCtrl,
          obscureText: true,
          decoration: const InputDecoration(
            labelText: 'Gemini API Key (AI receipts, SMS & Coach)',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _supaUrlCtrl,
          decoration: const InputDecoration(
            labelText: 'Supabase Project URL (optional cloud sync)',
            hintText: 'https://xxxx.supabase.co',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _supaKeyCtrl,
          obscureText: true,
          decoration: const InputDecoration(
            labelText: 'Supabase Anon / Publishable Key (optional)',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 16),
        BouncyTap(
          child: FilledButton.icon(
            onPressed: _saveSettings,
            icon: const Icon(Icons.save),
            label: const Text('Save Settings'),
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              flex: 3,
              child: BouncyTap(
                child: OutlinedButton.icon(
                  onPressed: _syncing ? null : () => _pullFromSupabase(),
                  icon: const Icon(Icons.cloud_sync, size: 18),
                  label: const Text('Sync Supabase'),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              flex: 2,
              child: BouncyTap(
                child: OutlinedButton.icon(
                  onPressed: _copySupabaseSql,
                  icon: const Icon(Icons.code, size: 18),
                  label: const Text('Copy SQL'),
                ),
              ),
            ),
          ],
        ),
        const Divider(height: 30),
        const Text(
          'Data & Export',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: BouncyTap(
                child: OutlinedButton.icon(
                  onPressed: _copyMonthCsv,
                  icon: const Icon(Icons.table_chart_outlined, size: 18),
                  label: const Text('Copy CSV'),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: BouncyTap(
                child: OutlinedButton.icon(
                  onPressed: _copyJsonBackup,
                  icon: const Icon(Icons.backup_outlined, size: 18),
                  label: const Text('Copy JSON'),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        BouncyTap(
          child: OutlinedButton.icon(
            onPressed: _restoreJsonBackupDialog,
            icon: const Icon(Icons.restore, size: 18),
            label: const Text('Restore from JSON Backup'),
          ),
        ),
        const SizedBox(height: 22),
        Center(
          child: Text(
            'PocketSplit v4.5.0 • Pull down on Expenses to refresh',
            style: TextStyle(
              fontSize: 11,
              color: Theme.of(context).colorScheme.onSurface.withAlpha(110),
            ),
          ),
        ),
      ],
    );
  }
}

class _ModeBadge extends StatelessWidget {
  final String label;
  final Color color;

  const _ModeBadge({required this.label, required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withAlpha(38),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}

class _AddExpenseSheet extends StatefulWidget {
  final String geminiKey;
  final Expense? initial;
  final String initialMode;
  final bool initialFixed;
  final List<String> knownFriends;
  final Future<void> Function(Expense) onSave;
  final VoidCallback? onDuplicateToday;
  final VoidCallback? onDelete;

  const _AddExpenseSheet({
    required this.geminiKey,
    required this.onSave,
    this.initial,
    this.initialMode = 'Cash',
    this.initialFixed = false,
    this.knownFriends = const [],
    this.onDuplicateToday,
    this.onDelete,
  });

  @override
  State<_AddExpenseSheet> createState() => _AddExpenseSheetState();
}

class _AddExpenseSheetState extends State<_AddExpenseSheet> {
  final _smsCtrl = TextEditingController();
  late final TextEditingController _merchantCtrl;
  late final TextEditingController _amountCtrl;
  late final TextEditingController _friendsCtrl;
  late String _category;
  late String _paymentMode;
  late DateTime _selectedDate;
  late bool _isFixed;
  double _liveAmount = 0;
  bool _loadingAi = false;
  String? _sheetNotice;
  bool _sheetNoticeIsError = false;

  @override
  void initState() {
    super.initState();
    final e = widget.initial;
    _merchantCtrl = TextEditingController(text: e?.merchant ?? '');
    _amountCtrl = TextEditingController(
      text: e == null
          ? ''
          : (e.amount % 1 == 0
              ? e.amount.toStringAsFixed(0)
              : e.amount.toStringAsFixed(2)),
    );
    _liveAmount = e?.amount ?? 0;
    _amountCtrl.addListener(_onAmountChanged);
    _friendsCtrl = TextEditingController(
      text: e == null ? '' : e.splitWith.join(', '),
    );
    _isFixed = e?.isFixed ?? widget.initialFixed;
    _category = e?.category ?? (_isFixed ? 'Hostel & Bills' : 'Food');
    _paymentMode = e?.paymentMode ?? widget.initialMode;
    _selectedDate = e?.date ?? DateTime.now();
  }

  void _onAmountChanged() {
    final parsed = parseAmount(_amountCtrl.text) ?? 0;
    if (parsed != _liveAmount || _sheetNotice != null) {
      setState(() {
        _liveAmount = parsed;
        if (_sheetNoticeIsError && parsed > 0) _sheetNotice = null;
      });
    }
  }

  void _setNotice(String msg, {bool isError = false}) {
    if (!mounted) return;
    setState(() {
      _sheetNotice = msg;
      _sheetNoticeIsError = isError;
    });
  }

  @override
  void dispose() {
    _amountCtrl.removeListener(_onAmountChanged);
    _smsCtrl.dispose();
    _merchantCtrl.dispose();
    _amountCtrl.dispose();
    _friendsCtrl.dispose();
    super.dispose();
  }

  void _parseOfflineSms(String text) {
    final parsed = parsePaymentNotification(text);
    if (parsed != null && parsed.isCredit) {
      _setNotice('That looks like money received — add it under Extra Money instead.');
      return;
    }
    setState(() {
      if (parsed != null) {
        _amountCtrl.text = parsed.amount.toString();
        _merchantCtrl.text = parsed.merchant;
        _category = parsed.category;
        _isFixed = parsed.isFixed;
      } else {
        final amtMatch = RegExp(
          r'(?:rs\.?|inr|₹)\s*([0-9,]+(?:\.[0-9]{1,2})?)',
          caseSensitive: false,
        ).firstMatch(text);
        if (amtMatch != null) {
          _amountCtrl.text = amtMatch.group(1)!.replaceAll(',', '');
        }
        _category = guessCategory(text);
        _isFixed = isFixedPaymentText(text) || _category == 'Investments & SIP';
      }
      if (_paymentMode == 'Cash') _paymentMode = 'UPI';
    });
  }

  Future<void> _parseWithGemini({String? sms, Uint8List? imageBytes}) async {
    if (imageBytes == null && (sms == null || sms.trim().isEmpty)) {
      _setNotice('Paste an SMS or alert text first.', isError: true);
      return;
    }
    if (widget.geminiKey.isEmpty) {
      if (sms != null) {
        _parseOfflineSms(sms);
        _setNotice('Extracted offline (add Gemini API key in Settings for AI mode).');
      } else {
        _setNotice(
          'Add a Gemini API key in Settings to scan receipts.',
          isError: true,
        );
      }
      return;
    }

    setState(() {
      _loadingAi = true;
      _sheetNotice = null;
    });
    try {
      final List<dynamic> parts = [
        {
          'text':
              'Extract expense details from this ${imageBytes != null ? "receipt image" : "UPI/bank SMS"}. '
                  'Return ONLY valid JSON with keys: '
                  '"amount" (number in INR), "merchant" (short string), '
                  '"category" (must be one of: Food, Hostel & Bills, Travel, Shopping, Investments & SIP, Other), '
                  '"is_fixed" (boolean: true if recurring monthly bill, internet/fiber, postpaid, hostel/rent, EMI, subscription, or mutual fund/SIP).'
                  '${sms != null ? "\nSMS: $sms" : ""}',
        }
      ];
      if (imageBytes != null) {
        parts.add({
          'inline_data': {
            'mime_type': 'image/jpeg',
            'data': base64Encode(imageBytes),
          }
        });
      }

      final uri = Uri.parse(
        'https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:generateContent?key=${widget.geminiKey}',
      );
      final res = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'contents': [
                {'parts': parts}
              ],
              'generationConfig': {'responseMimeType': 'application/json'},
            }),
          )
          .timeout(const Duration(seconds: 25));

      if (!mounted) return;
      if (res.statusCode == 200) {
        final decoded = jsonDecode(res.body) as Map<String, dynamic>;
        final candidates = decoded['candidates'] as List<dynamic>?;
        final respParts = (candidates != null && candidates.isNotEmpty)
            ? (candidates.first['content']?['parts'] as List<dynamic>?)
            : null;
        String raw = (respParts != null && respParts.isNotEmpty)
            ? (respParts.first['text']?.toString().trim() ?? '')
            : '';
        raw = raw.replaceAll(RegExp(r'^```json\s*|\s*```$'), '').trim();
        final parsed = jsonDecode(raw) as Map<String, dynamic>;

        setState(() {
          if (parsed['amount'] != null) {
            _amountCtrl.text = parsed['amount'].toString();
          }
          if (parsed['merchant'] != null) {
            _merchantCtrl.text = parsed['merchant'].toString();
          }
          if (kCategories.contains(parsed['category'])) {
            _category = parsed['category'].toString();
          }
          if (parsed['is_fixed'] is bool) {
            _isFixed = parsed['is_fixed'] as bool;
          } else if (_category == 'Investments & SIP') {
            _isFixed = true;
          }
          _sheetNotice = 'Details extracted — review & save!';
          _sheetNoticeIsError = false;
        });
      } else {
        if (sms != null) _parseOfflineSms(sms);
        _setNotice(
          'AI parse failed (${res.statusCode})${sms != null ? ", used offline fallback" : ""}',
          isError: sms == null,
        );
      }
    } catch (_) {
      if (sms != null) _parseOfflineSms(sms);
      _setNotice(
        sms != null
            ? 'AI unavailable — extracted offline instead.'
            : 'Could not read receipt — try a clearer photo.',
        isError: sms == null,
      );
    } finally {
      if (mounted) setState(() => _loadingAi = false);
    }
  }

  Future<void> _pickReceipt(ImageSource source) async {
    final picker = ImagePicker();
    final file = await picker.pickImage(
      source: source,
      imageQuality: 70,
      maxWidth: 1200,
    );
    if (file == null) return;
    final bytes = await file.readAsBytes();
    await _parseWithGemini(imageBytes: bytes);
  }

  Future<void> _pickCustomDate() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _selectedDate,
      firstDate: DateTime(now.year - 2),
      lastDate: now,
    );
    if (picked != null) {
      setState(() {
        _selectedDate = DateTime(
          picked.year,
          picked.month,
          picked.day,
          _selectedDate.hour,
          _selectedDate.minute,
        );
      });
    }
  }

  bool _isSameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;

  List<String> get _selectedFriends => _friendsCtrl.text
      .split(',')
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList();

  void _toggleKnownFriend(String name) {
    HapticFeedback.selectionClick();
    final current = _selectedFriends;
    final idx = current.indexWhere((f) => f.toLowerCase() == name.toLowerCase());
    if (idx != -1) {
      current.removeAt(idx);
    } else {
      current.add(name);
    }
    setState(() {
      _friendsCtrl.text = current.join(', ');
    });
  }

  Future<void> _submit() async {
    final amount = parseAmount(_amountCtrl.text);
    if (amount == null || amount <= 0) {
      HapticFeedback.heavyImpact();
      _setNotice('Please enter a valid amount greater than ₹0.', isError: true);
      return;
    }

    final friends = _friendsCtrl.text
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toSet()
        .toList();

    final existing = widget.initial;
    final keptSettled = existing == null
        ? <String>[]
        : existing.settled.where((f) => friends.contains(f)).toList();

    final expense = Expense(
      id: existing?.id ?? DateTime.now().millisecondsSinceEpoch.toString(),
      merchant: _merchantCtrl.text.trim().isEmpty
          ? _category
          : _merchantCtrl.text.trim(),
      amount: amount,
      category: _category,
      date: _selectedDate,
      paymentMode: _paymentMode,
      splitWith: friends,
      settled: keptSettled,
      autoDetected: existing?.autoDetected ?? false,
      isFixed: _isFixed,
    );

    await widget.onSave(expense);
    if (!mounted) return;
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final yesterday = now.subtract(const Duration(days: 1));
    final isEdit = widget.initial != null;
    final accent =
        _isFixed ? const Color(0xFFB388FF) : categoryColor(_category);
    final onSurface = Theme.of(context).colorScheme.onSurface;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        16,
        14,
        16,
        MediaQuery.of(context).viewInsets.bottom + 20,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                margin: const EdgeInsets.only(bottom: 12),
                decoration: BoxDecoration(
                  color: onSurface.withAlpha(70),
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  isEdit
                      ? 'Edit Expense'
                      : (_isFixed ? 'Log Fixed / Auto-Pay' : 'Log Manual Payment'),
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                if (isEdit)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (widget.onDuplicateToday != null)
                        IconButton(
                          tooltip: 'Log again for today',
                          icon: const Icon(Icons.copy_all_outlined),
                          onPressed: () {
                            Navigator.pop(context);
                            widget.onDuplicateToday!();
                          },
                        ),
                      if (widget.onDelete != null)
                        IconButton(
                          tooltip: 'Delete expense',
                          icon: const Icon(
                            Icons.delete_outline,
                            color: Colors.redAccent,
                          ),
                          onPressed: () {
                            Navigator.pop(context);
                            widget.onDelete!();
                          },
                        ),
                    ],
                  ),
              ],
            ),
            const SizedBox(height: 10),
            AnimatedContainer(
              duration: const Duration(milliseconds: 280),
              curve: Curves.easeOutCubic,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: accent.withAlpha(28),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: accent.withAlpha(115), width: 1.2),
              ),
              child: Row(
                children: [
                  AnimatedSwitcher(
                    duration: const Duration(milliseconds: 240),
                    transitionBuilder: (child, anim) =>
                        ScaleTransition(scale: anim, child: child),
                    child: CircleAvatar(
                      key: ValueKey('$_category$_isFixed'),
                      backgroundColor: accent.withAlpha(48),
                      child: Icon(
                        _isFixed ? Icons.autorenew : categoryIcon(_category),
                        color: accent,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _isFixed
                              ? 'Fixed / SIP • Excluded from daily pace'
                              : '$_category • $_paymentMode',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: accent,
                          ),
                        ),
                        TweenAnimationBuilder<double>(
                          tween: Tween<double>(end: _liveAmount),
                          duration: const Duration(milliseconds: 220),
                          builder: (_, val, __) => Text(
                            '₹${val.toStringAsFixed(val % 1 == 0 ? 0 : 2)}',
                            style: const TextStyle(
                              fontSize: 22,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  _ModeBadge(
                    label: _paymentMode,
                    color: paymentModeColor(_paymentMode),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            AnimatedContainer(
              duration: const Duration(milliseconds: 260),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: _isFixed
                      ? const Color(0xFFB388FF).withAlpha(140)
                      : onSurface.withAlpha(32),
                ),
                color: _isFixed
                    ? const Color(0xFFB388FF).withAlpha(22)
                    : Colors.transparent,
              ),
              child: SwitchListTile(
                dense: true,
                secondary: Icon(
                  Icons.autorenew,
                  color: _isFixed ? const Color(0xFFB388FF) : Colors.grey,
                ),
                title: const Text(
                  'Fixed / Auto-Pay / SIP',
                  style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                ),
                subtitle: const Text(
                  'Exclude from daily safe-to-spend budget',
                  style: TextStyle(fontSize: 11),
                ),
                value: _isFixed,
                onChanged: (v) {
                  HapticFeedback.selectionClick();
                  setState(() {
                    _isFixed = v;
                    if (v && _paymentMode == 'Cash') _paymentMode = 'UPI';
                  });
                },
              ),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              children: kPaymentModes.map((mode) {
                return BouncyTap(
                  scaleFactor: 0.92,
                  child: ChoiceChip(
                    avatar: Icon(
                      paymentModeIcon(mode),
                      size: 16,
                      color: paymentModeColor(mode),
                    ),
                    label: Text(mode == 'UPI' ? 'UPI / Online' : mode),
                    selected: _paymentMode == mode,
                    onSelected: (_) {
                      HapticFeedback.selectionClick();
                      setState(() => _paymentMode = mode);
                    },
                  ),
                );
              }).toList(),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _amountCtrl,
                    keyboardType:
                        const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(
                      labelText: 'Amount (₹)',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    key: ValueKey('exp_cat_$_category'),
                    initialValue: _category,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Category',
                      border: OutlineInputBorder(),
                    ),
                    items: kCategories
                        .map((c) => DropdownMenuItem(
                              value: c,
                              child: Text(c, overflow: TextOverflow.ellipsis),
                            ))
                        .toList(),
                    onChanged: (v) {
                      if (v != null) {
                        HapticFeedback.selectionClick();
                        setState(() {
                          _category = v;
                          if (v == 'Investments & SIP') _isFixed = true;
                        });
                      }
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _merchantCtrl,
              decoration: InputDecoration(
                labelText: 'Merchant / Note',
                hintText: _isFixed
                    ? 'e.g. Jio Fiber, Mutual Fund SIP, Hostel Fee'
                    : (_paymentMode == 'Cash'
                        ? 'e.g. Auto fare, Chai, Canteen, Laundry'
                        : 'e.g. Missed Navi UPI, Mess Bill, Zomato'),
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              children: [
                BouncyTap(
                  scaleFactor: 0.92,
                  child: ChoiceChip(
                    label: const Text('Today'),
                    selected: _isSameDay(_selectedDate, now),
                    onSelected: (_) => setState(() => _selectedDate = now),
                  ),
                ),
                BouncyTap(
                  scaleFactor: 0.92,
                  child: ChoiceChip(
                    label: const Text('Yesterday'),
                    selected: _isSameDay(_selectedDate, yesterday),
                    onSelected: (_) =>
                        setState(() => _selectedDate = yesterday),
                  ),
                ),
                BouncyTap(
                  scaleFactor: 0.92,
                  child: ActionChip(
                    avatar: const Icon(Icons.calendar_today, size: 15),
                    label: Text(
                      '${_selectedDate.day}/${_selectedDate.month}/${_selectedDate.year}',
                    ),
                    onPressed: _pickCustomDate,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _friendsCtrl,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                labelText: 'Split with Friends (optional)',
                hintText: 'Comma-separated: Ravi, Kiran',
                border: OutlineInputBorder(),
              ),
            ),
            if (widget.knownFriends.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: widget.knownFriends.take(10).map((name) {
                  final active = _selectedFriends
                      .any((f) => f.toLowerCase() == name.toLowerCase());
                  return BouncyTap(
                    scaleFactor: 0.92,
                    child: FilterChip(
                      visualDensity: VisualDensity.compact,
                      label: Text(name, style: const TextStyle(fontSize: 12)),
                      selected: active,
                      onSelected: (_) => _toggleKnownFriend(name),
                    ),
                  );
                }).toList(),
              ),
            ],
            const Divider(height: 24),
            AnimatedSize(
              duration: const Duration(milliseconds: 240),
              curve: Curves.easeOutCubic,
              child: _paymentMode != 'Cash'
                  ? Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: TextField(
                        controller: _smsCtrl,
                        maxLines: 2,
                        decoration: InputDecoration(
                          labelText: 'Paste Missed UPI / Bank SMS (optional)',
                          hintText: 'Auto-fills amount, merchant & category',
                          border: const OutlineInputBorder(),
                          suffixIcon: IconButton(
                            icon: const Icon(Icons.auto_awesome),
                            tooltip: 'Auto-extract',
                            onPressed: _loadingAi
                                ? null
                                : () => _parseWithGemini(sms: _smsCtrl.text),
                          ),
                        ),
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
            Row(
              children: [
                Expanded(
                  child: BouncyTap(
                    child: OutlinedButton.icon(
                      onPressed: _loadingAi
                          ? null
                          : () => _pickReceipt(ImageSource.camera),
                      icon: const Icon(Icons.camera_alt, size: 18),
                      label: const Text('Scan Bill'),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: BouncyTap(
                    child: OutlinedButton.icon(
                      onPressed: _loadingAi
                          ? null
                          : () => _pickReceipt(ImageSource.gallery),
                      icon: const Icon(Icons.photo_library, size: 18),
                      label: const Text('Upload Bill'),
                    ),
                  ),
                ),
              ],
            ),
            if (_loadingAi) ...[
              const SizedBox(height: 10),
              const LinearProgressIndicator(),
            ],
            if (_sheetNotice != null) ...[
              const SizedBox(height: 10),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                decoration: BoxDecoration(
                  color: (_sheetNoticeIsError
                          ? Colors.redAccent
                          : Theme.of(context).colorScheme.primary)
                      .withAlpha(32),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: (_sheetNoticeIsError
                            ? Colors.redAccent
                            : Theme.of(context).colorScheme.primary)
                        .withAlpha(130),
                  ),
                ),
                child: Text(
                  _sheetNotice!,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: _sheetNoticeIsError
                        ? Colors.redAccent
                        : Theme.of(context).colorScheme.onSurface,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 14),
            BouncyTap(
              child: FilledButton(
                onPressed: _submit,
                child: Text(isEdit ? 'Save Changes' : 'Save Expense'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _QuickTemplatesManagerSheet extends StatefulWidget {
  final List<QuickTemplate> Function() getTemplates;
  final Future<void> Function(QuickTemplate) onUpsert;
  final Future<void> Function(String) onDelete;
  final Future<void> Function(int, int) onMove;
  final Future<void> Function() onReset;

  const _QuickTemplatesManagerSheet({
    required this.getTemplates,
    required this.onUpsert,
    required this.onDelete,
    required this.onMove,
    required this.onReset,
  });

  @override
  State<_QuickTemplatesManagerSheet> createState() =>
      _QuickTemplatesManagerSheetState();
}

class _QuickTemplatesManagerSheetState
    extends State<_QuickTemplatesManagerSheet> {
  Future<void> _openEditor({QuickTemplate? initial}) async {
    final result = await showDialog<QuickTemplate>(
      context: context,
      builder: (_) => _QuickTemplateEditorDialog(initial: initial),
    );
    if (result != null) {
      await widget.onUpsert(result);
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final templates = widget.getTemplates();
    final onSurface = Theme.of(context).colorScheme.onSurface;
    final muted = onSurface.withAlpha(155);
    final primary = Theme.of(context).colorScheme.primary;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        16,
        12,
        16,
        MediaQuery.of(context).viewInsets.bottom + 20,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 40,
              height: 4,
              margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(
                color: onSurface.withAlpha(70),
                borderRadius: BorderRadius.circular(4),
              ),
            ),
          ),
          Row(
            children: [
              Icon(Icons.bolt, color: primary, size: 22),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  '1-Tap Quick Log Templates',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
              ),
              TextButton(
                onPressed: () async {
                  await widget.onReset();
                  if (mounted) setState(() {});
                },
                child: const Text('Reset'),
              ),
            ],
          ),
          Text(
            'Tap any chip to edit it, reorder with arrows, or add your own daily shortcuts.',
            style: TextStyle(fontSize: 12, color: muted),
          ),
          const SizedBox(height: 12),
          Flexible(
            child: templates.isEmpty
                ? Padding(
                    padding: const EdgeInsets.symmetric(vertical: 28),
                    child: Center(
                      child: Text(
                        'No quick templates yet.\nTap "Add Template" below to create one.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: muted),
                      ),
                    ),
                  )
                : ListView.builder(
                    shrinkWrap: true,
                    itemCount: templates.length,
                    itemBuilder: (_, idx) {
                      final tpl = templates[idx];
                      final modeColor = paymentModeColor(tpl.paymentMode);
                      return Card(
                        margin: const EdgeInsets.only(bottom: 8),
                        child: ListTile(
                          dense: true,
                          onTap: () => _openEditor(initial: tpl),
                          leading: CircleAvatar(
                            radius: 18,
                            backgroundColor: modeColor.withAlpha(38),
                            child: Icon(
                              paymentModeIcon(tpl.paymentMode),
                              size: 18,
                              color: modeColor,
                            ),
                          ),
                          title: Row(
                            children: [
                              Flexible(
                                child: Text(
                                  tpl.label,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w700,
                                    fontSize: 14,
                                  ),
                                ),
                              ),
                              if (tpl.isFixed) ...[
                                const SizedBox(width: 6),
                                const _ModeBadge(
                                  label: 'Fixed',
                                  color: Color(0xFFB388FF),
                                ),
                              ],
                            ],
                          ),
                          subtitle: Text(
                            '${tpl.merchant} • ${tpl.category} • ${tpl.paymentMode}',
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11.5, color: muted),
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (idx > 0)
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  tooltip: 'Move up',
                                  icon: const Icon(Icons.arrow_upward, size: 17),
                                  onPressed: () async {
                                    await widget.onMove(idx, -1);
                                    if (mounted) setState(() {});
                                  },
                                ),
                              if (idx < templates.length - 1)
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  tooltip: 'Move down',
                                  icon:
                                      const Icon(Icons.arrow_downward, size: 17),
                                  onPressed: () async {
                                    await widget.onMove(idx, 1);
                                    if (mounted) setState(() {});
                                  },
                                ),
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                tooltip: 'Delete template',
                                icon: const Icon(
                                  Icons.delete_outline,
                                  size: 18,
                                  color: Colors.redAccent,
                                ),
                                onPressed: () async {
                                  await widget.onDelete(tpl.id);
                                  if (mounted) setState(() {});
                                },
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
          const SizedBox(height: 10),
          BouncyTap(
            child: FilledButton.icon(
              onPressed: () => _openEditor(),
              icon: const Icon(Icons.add),
              label: const Text('Add Quick Template'),
            ),
          ),
        ],
      ),
    );
  }
}

class _QuickTemplateEditorDialog extends StatefulWidget {
  final QuickTemplate? initial;

  const _QuickTemplateEditorDialog({this.initial});

  @override
  State<_QuickTemplateEditorDialog> createState() =>
      _QuickTemplateEditorDialogState();
}

class _QuickTemplateEditorDialogState
    extends State<_QuickTemplateEditorDialog> {
  late final TextEditingController _merchantCtrl;
  late final TextEditingController _amountCtrl;
  late final TextEditingController _labelCtrl;
  late String _category;
  late String _paymentMode;
  late bool _isFixed;

  @override
  void initState() {
    super.initState();
    final t = widget.initial;
    _merchantCtrl = TextEditingController(text: t?.merchant ?? '');
    _amountCtrl = TextEditingController(
      text: t == null
          ? ''
          : (t.amount % 1 == 0
              ? t.amount.toStringAsFixed(0)
              : t.amount.toStringAsFixed(2)),
    );
    _labelCtrl = TextEditingController(text: t?.label ?? '');
    _category = t?.category ?? 'Food';
    _paymentMode = t?.paymentMode ?? 'Cash';
    _isFixed = t?.isFixed ?? false;
  }

  @override
  void dispose() {
    _merchantCtrl.dispose();
    _amountCtrl.dispose();
    _labelCtrl.dispose();
    super.dispose();
  }

  void _save() {
    final merchant = _merchantCtrl.text.trim();
    final amount =
        parseAmount(_amountCtrl.text);
    if (merchant.isEmpty || amount == null || amount <= 0) {
      HapticFeedback.heavyImpact();
      return;
    }

    final amtText =
        amount % 1 == 0 ? amount.toStringAsFixed(0) : amount.toStringAsFixed(2);
    final customLabel = _labelCtrl.text.trim();
    final finalLabel =
        customLabel.isEmpty ? '$merchant ₹$amtText' : customLabel;

    final tpl = QuickTemplate(
      id: widget.initial?.id ??
          'tpl_${DateTime.now().millisecondsSinceEpoch}',
      label: finalLabel,
      merchant: merchant,
      amount: amount,
      category: _category,
      paymentMode: _paymentMode,
      isFixed: _isFixed,
    );
    Navigator.pop(context, tpl);
  }

  @override
  Widget build(BuildContext context) {
    final isEdit = widget.initial != null;
    return AlertDialog(
      title: Text(isEdit ? 'Edit Quick Template' : 'New Quick Template'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _merchantCtrl,
              autofocus: !isEdit,
              decoration: const InputDecoration(
                labelText: 'Merchant / Expense Name',
                hintText: 'e.g. Cold Coffee, Bus Ticket',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _amountCtrl,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(
                labelText: 'Amount (₹)',
                hintText: '40',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _labelCtrl,
              decoration: const InputDecoration(
                labelText: 'Chip Label (optional)',
                hintText: 'Auto: Name ₹Amount',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            DropdownButtonFormField<String>(
              key: ValueKey('tpl_cat_$_category'),
              initialValue: _category,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: 'Category',
                border: OutlineInputBorder(),
              ),
              items: kCategories
                  .map((c) => DropdownMenuItem(
                        value: c,
                        child: Text(c, overflow: TextOverflow.ellipsis),
                      ))
                  .toList(),
              onChanged: (v) {
                if (v != null) {
                  setState(() {
                    _category = v;
                    if (v == 'Investments & SIP') _isFixed = true;
                  });
                }
              },
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              children: kPaymentModes.map((mode) {
                return ChoiceChip(
                  avatar: Icon(
                    paymentModeIcon(mode),
                    size: 15,
                    color: paymentModeColor(mode),
                  ),
                  label: Text(mode),
                  selected: _paymentMode == mode,
                  onSelected: (_) => setState(() => _paymentMode = mode),
                );
              }).toList(),
            ),
            const SizedBox(height: 6),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text(
                'Mark as Fixed / Auto-Pay',
                style: TextStyle(fontSize: 13),
              ),
              value: _isFixed,
              onChanged: (v) => setState(() => _isFixed = v),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _save,
          child: Text(isEdit ? 'Save' : 'Add'),
        ),
      ],
    );
  }
}

class _StatMiniCard extends StatelessWidget {
  final String label;
  final String value;
  final IconData icon;
  final Color color;

  const _StatMiniCard({
    required this.label,
    required this.value,
    required this.icon,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).colorScheme.onSurface.withAlpha(150);
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, size: 13, color: color),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: muted,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w800,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ExtraFundsSheet extends StatefulWidget {
  final List<ExtraFund> Function() getMonthFunds;
  final double Function() getMonthExtraTotal;
  final double baseBudget;
  final String Function(DateTime) fmtDate;
  final Future<void> Function(ExtraFund) onAdd;
  final Future<void> Function(String) onDelete;

  const _ExtraFundsSheet({
    required this.getMonthFunds,
    required this.getMonthExtraTotal,
    required this.baseBudget,
    required this.fmtDate,
    required this.onAdd,
    required this.onDelete,
  });

  @override
  State<_ExtraFundsSheet> createState() => _ExtraFundsSheetState();
}

class _ExtraFundsSheetState extends State<_ExtraFundsSheet> {
  final _sourceCtrl = TextEditingController();
  final _amountCtrl = TextEditingController();
  String _mode = 'UPI';

  @override
  void dispose() {
    _sourceCtrl.dispose();
    _amountCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final amt = parseAmount(_amountCtrl.text);
    if (amt == null || amt <= 0) {
      HapticFeedback.heavyImpact();
      return;
    }
    final fund = ExtraFund(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      source: _sourceCtrl.text.trim().isEmpty
          ? 'Extra Money'
          : _sourceCtrl.text.trim(),
      amount: amt,
      date: DateTime.now(),
      paymentMode: _mode,
    );
    await widget.onAdd(fund);
    _amountCtrl.clear();
    _sourceCtrl.clear();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final monthFunds = widget.getMonthFunds();
    final monthExtraTotal = widget.getMonthExtraTotal();
    final onSurface = Theme.of(context).colorScheme.onSurface;
    final muted = onSurface.withAlpha(155);

    return Padding(
      padding: EdgeInsets.fromLTRB(
        16,
        12,
        16,
        MediaQuery.of(context).viewInsets.bottom + 20,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                margin: const EdgeInsets.only(bottom: 12),
                decoration: BoxDecoration(
                  color: onSurface.withAlpha(70),
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
            ),
            const Text(
              'Extra Money / Repayments',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            Text(
              "Boosts only this month's budget (+₹${monthExtraTotal.toStringAsFixed(0)}). Your base ₹${widget.baseBudget.toStringAsFixed(0)} budget resets automatically next month.",
              style: TextStyle(fontSize: 12, color: muted),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  flex: 2,
                  child: TextField(
                    controller: _amountCtrl,
                    keyboardType:
                        const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(
                      labelText: 'Amount (₹)',
                      hintText: '500',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 3,
                  child: TextField(
                    controller: _sourceCtrl,
                    decoration: const InputDecoration(
                      labelText: 'From / Note',
                      hintText: 'e.g. Ravi repaid, Home',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              children: kPaymentModes.map((m) {
                return ChoiceChip(
                  avatar: Icon(
                    paymentModeIcon(m),
                    size: 16,
                    color: paymentModeColor(m),
                  ),
                  label: Text(m),
                  selected: _mode == m,
                  onSelected: (_) => setState(() => _mode = m),
                );
              }).toList(),
            ),
            const SizedBox(height: 12),
            BouncyTap(
              child: FilledButton.icon(
                onPressed: _submit,
                icon: const Icon(Icons.add_circle_outline),
                label: const Text("Add to This Month's Budget"),
              ),
            ),
            if (monthFunds.isNotEmpty) ...[
              const Divider(height: 26),
              Text(
                'Added This Month (${monthFunds.length})',
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              ...monthFunds.map((f) => Card(
                    margin: const EdgeInsets.only(bottom: 6),
                    child: ListTile(
                      dense: true,
                      leading: CircleAvatar(
                        backgroundColor:
                            (Theme.of(context).brightness == Brightness.dark
                                    ? Colors.greenAccent
                                    : const Color(0xFF15803D))
                                .withAlpha(38),
                        child: Icon(
                          Icons.south_west,
                          color: Theme.of(context).brightness == Brightness.dark
                              ? Colors.greenAccent
                              : const Color(0xFF15803D),
                          size: 18,
                        ),
                      ),
                      title: Text(
                        f.source,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      subtitle: Text(
                        '${f.paymentMode} • ${widget.fmtDate(f.date)}',
                        style: const TextStyle(fontSize: 11),
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '+₹${inr(f.amount)}',
                            style: TextStyle(
                              color: Theme.of(context).brightness ==
                                      Brightness.dark
                                  ? Colors.greenAccent
                                  : const Color(0xFF15803D),
                              fontWeight: FontWeight.bold,
                              fontSize: 14,
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.close, size: 16),
                            onPressed: () async {
                              await widget.onDelete(f.id);
                              if (mounted) setState(() {});
                            },
                          ),
                        ],
                      ),
                    ),
                  )),
            ],
          ],
        ),
      ),
    );
  }
}

class _TextPromptDialog extends StatefulWidget {
  final String title;
  final String? subtitle;
  final String labelText;
  final String hintText;
  final String confirmLabel;
  final int maxLines;

  const _TextPromptDialog({
    required this.title,
    required this.labelText,
    required this.hintText,
    required this.confirmLabel,
    this.subtitle,
    this.maxLines = 1,
  });

  @override
  State<_TextPromptDialog> createState() => _TextPromptDialogState();
}

class _TextPromptDialogState extends State<_TextPromptDialog> {
  final _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.subtitle != null) ...[
            Text(widget.subtitle!, style: const TextStyle(fontSize: 12)),
            const SizedBox(height: 10),
          ],
          TextField(
            controller: _ctrl,
            autofocus: true,
            maxLines: widget.maxLines,
            decoration: InputDecoration(
              labelText: widget.labelText,
              hintText: widget.hintText,
              border: const OutlineInputBorder(),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _ctrl.text.trim()),
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}

class _AddSavingsGoalDialog extends StatefulWidget {
  const _AddSavingsGoalDialog();

  @override
  State<_AddSavingsGoalDialog> createState() => _AddSavingsGoalDialogState();
}

class _AddSavingsGoalDialogState extends State<_AddSavingsGoalDialog> {
  final _titleCtrl = TextEditingController();
  final _targetCtrl = TextEditingController();

  @override
  void dispose() {
    _titleCtrl.dispose();
    _targetCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final title = _titleCtrl.text.trim();
    final target = parseAmount(_targetCtrl.text) ?? 0;
    if (title.isEmpty || target <= 0) {
      HapticFeedback.heavyImpact();
      return;
    }
    Navigator.pop(
      context,
      SavingsGoal(
        id: DateTime.now().millisecondsSinceEpoch.toString(),
        title: title,
        target: target,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('New Savings Goal'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _titleCtrl,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: 'Goal Name',
              hintText: 'e.g. Headphones, Trip, Exam Fee',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _targetCtrl,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(
              labelText: 'Target Amount (₹)',
              hintText: '2500',
              border: OutlineInputBorder(),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _submit,
          child: const Text('Create'),
        ),
      ],
    );
  }
}

class _FriendLoanSheet extends StatefulWidget {
  final FriendLoan? initial;
  final bool initialIsLent;
  final List<String> knownFriends;
  final Future<void> Function(FriendLoan) onSave;
  final VoidCallback? onDelete;

  const _FriendLoanSheet({
    required this.initialIsLent,
    required this.knownFriends,
    required this.onSave,
    this.initial,
    this.onDelete,
  });

  @override
  State<_FriendLoanSheet> createState() => _FriendLoanSheetState();
}

class _FriendLoanSheetState extends State<_FriendLoanSheet> {
  late final TextEditingController _friendCtrl;
  late final TextEditingController _amountCtrl;
  late final TextEditingController _noteCtrl;
  late bool _isLent;
  late String _paymentMode;
  late DateTime _selectedDate;
  late bool _settled;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    final l = widget.initial;
    _friendCtrl = TextEditingController(text: l?.friend ?? '');
    _amountCtrl = TextEditingController(
      text: l == null
          ? ''
          : (l.amount % 1 == 0
              ? l.amount.toStringAsFixed(0)
              : l.amount.toStringAsFixed(2)),
    );
    _noteCtrl = TextEditingController(text: l?.note ?? '');
    _isLent = l?.isLent ?? widget.initialIsLent;
    _paymentMode = l?.paymentMode ?? 'UPI';
    _selectedDate = l?.date ?? DateTime.now();
    _settled = l?.settled ?? false;
  }

  @override
  void dispose() {
    _friendCtrl.dispose();
    _amountCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  bool _isSameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;

  Future<void> _pickCustomDate() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _selectedDate,
      firstDate: DateTime(now.year - 2),
      lastDate: now,
    );
    if (picked != null) {
      setState(() {
        _selectedDate = DateTime(
          picked.year,
          picked.month,
          picked.day,
          _selectedDate.hour,
          _selectedDate.minute,
        );
      });
    }
  }

  Future<void> _submit() async {
    final friend = _friendCtrl.text.trim();
    final amount =
        parseAmount(_amountCtrl.text);
    if (friend.isEmpty) {
      HapticFeedback.heavyImpact();
      setState(() => _errorText = "Enter your friend's name.");
      return;
    }
    if (amount == null || amount <= 0) {
      HapticFeedback.heavyImpact();
      setState(() => _errorText = 'Enter a valid amount greater than ₹0.');
      return;
    }

    final loan = FriendLoan(
      id: widget.initial?.id ?? DateTime.now().millisecondsSinceEpoch.toString(),
      friend: friend,
      amount: amount,
      note: _noteCtrl.text.trim(),
      date: _selectedDate,
      paymentMode: _paymentMode,
      isLent: _isLent,
      settled: _settled,
    );

    await widget.onSave(loan);
    if (!mounted) return;
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final yesterday = now.subtract(const Duration(days: 1));
    final isEdit = widget.initial != null;
    final onSurface = Theme.of(context).colorScheme.onSurface;
    final muted = onSurface.withAlpha(155);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final lentAccent = isDark ? Colors.greenAccent : const Color(0xFF15803D);
    final borrowedAccent =
        isDark ? Colors.amberAccent : const Color(0xFFB45309);
    final accent = _isLent ? lentAccent : borrowedAccent;
    final onAccent =
        accent.computeLuminance() > 0.5 ? Colors.black87 : Colors.white;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        16,
        12,
        16,
        MediaQuery.of(context).viewInsets.bottom + 20,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                margin: const EdgeInsets.only(bottom: 12),
                decoration: BoxDecoration(
                  color: onSurface.withAlpha(70),
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  isEdit
                      ? (_isLent ? 'Edit Lent Money' : 'Edit Borrowed Money')
                      : (_isLent ? 'Money I Lent' : 'Money I Borrowed'),
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                if (isEdit && widget.onDelete != null)
                  IconButton(
                    tooltip: 'Delete entry',
                    icon: const Icon(
                      Icons.delete_outline,
                      color: Colors.redAccent,
                    ),
                    onPressed: () {
                      Navigator.pop(context);
                      widget.onDelete!();
                    },
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              'Tracked separately so it stays out of your monthly spending budget & charts.',
              style: TextStyle(fontSize: 12, color: muted),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: BouncyTap(
                    scaleFactor: 0.94,
                    child: ChoiceChip(
                      showCheckmark: false,
                      avatar: Icon(
                        Icons.call_made,
                        size: 16,
                        color: lentAccent,
                      ),
                      label: const Center(child: Text('I Lent')),
                      selected: _isLent,
                      onSelected: (_) {
                        HapticFeedback.selectionClick();
                        setState(() => _isLent = true);
                      },
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: BouncyTap(
                    scaleFactor: 0.94,
                    child: ChoiceChip(
                      showCheckmark: false,
                      avatar: Icon(
                        Icons.call_received,
                        size: 16,
                        color: borrowedAccent,
                      ),
                      label: const Center(child: Text('I Borrowed')),
                      selected: !_isLent,
                      onSelected: (_) {
                        HapticFeedback.selectionClick();
                        setState(() => _isLent = false);
                      },
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _friendCtrl,
              autofocus: !isEdit,
              textCapitalization: TextCapitalization.words,
              decoration: InputDecoration(
                labelText: _isLent ? 'Lent to (Friend)' : 'Borrowed from (Friend)',
                hintText: 'e.g. Ravi, Kiran',
                border: const OutlineInputBorder(),
              ),
              onChanged: (_) => setState(() {}),
            ),
            if (widget.knownFriends.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: widget.knownFriends.take(10).map((name) {
                  final selected = _friendCtrl.text.trim().toLowerCase() ==
                      name.toLowerCase();
                  return BouncyTap(
                    scaleFactor: 0.92,
                    child: ChoiceChip(
                      visualDensity: VisualDensity.compact,
                      label: Text(name, style: const TextStyle(fontSize: 12)),
                      selected: selected,
                      onSelected: (_) {
                        HapticFeedback.selectionClick();
                        setState(() => _friendCtrl.text = name);
                      },
                    ),
                  );
                }).toList(),
              ),
            ],
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  flex: 2,
                  child: TextField(
                    controller: _amountCtrl,
                    keyboardType:
                        const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(
                      labelText: 'Amount (₹)',
                      hintText: '500',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 3,
                  child: TextField(
                    controller: _noteCtrl,
                    decoration: InputDecoration(
                      labelText: 'Note (optional)',
                      hintText: _isLent
                          ? 'e.g. Exam fee, Hostel cash'
                          : 'e.g. Dinner, Auto fare',
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              children: kPaymentModes.map((mode) {
                return BouncyTap(
                  scaleFactor: 0.92,
                  child: ChoiceChip(
                    avatar: Icon(
                      paymentModeIcon(mode),
                      size: 16,
                      color: paymentModeColor(mode),
                    ),
                    label: Text(mode),
                    selected: _paymentMode == mode,
                    onSelected: (_) {
                      HapticFeedback.selectionClick();
                      setState(() => _paymentMode = mode);
                    },
                  ),
                );
              }).toList(),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              children: [
                BouncyTap(
                  scaleFactor: 0.92,
                  child: ChoiceChip(
                    label: const Text('Today'),
                    selected: _isSameDay(_selectedDate, now),
                    onSelected: (_) => setState(() => _selectedDate = now),
                  ),
                ),
                BouncyTap(
                  scaleFactor: 0.92,
                  child: ChoiceChip(
                    label: const Text('Yesterday'),
                    selected: _isSameDay(_selectedDate, yesterday),
                    onSelected: (_) =>
                        setState(() => _selectedDate = yesterday),
                  ),
                ),
                BouncyTap(
                  scaleFactor: 0.92,
                  child: ActionChip(
                    avatar: const Icon(Icons.calendar_today, size: 15),
                    label: Text(
                      '${_selectedDate.day}/${_selectedDate.month}/${_selectedDate.year}',
                    ),
                    onPressed: _pickCustomDate,
                  ),
                ),
              ],
            ),
            if (isEdit) ...[
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: Text(
                  _isLent ? 'Marked as Received' : 'Marked as Repaid',
                  style: const TextStyle(fontSize: 13),
                ),
                value: _settled,
                onChanged: (v) => setState(() => _settled = v),
              ),
            ],
            if (_errorText != null) ...[
              const SizedBox(height: 10),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                decoration: BoxDecoration(
                  color: Colors.redAccent.withAlpha(32),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: Colors.redAccent.withAlpha(130)),
                ),
                child: Text(
                  _errorText!,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: Colors.redAccent,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 14),
            BouncyTap(
              child: FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: accent,
                  foregroundColor: onAccent,
                ),
                onPressed: _submit,
                icon: Icon(
                  _isLent ? Icons.call_made : Icons.call_received,
                  size: 18,
                ),
                label: Text(
                  isEdit
                      ? 'Save Changes'
                      : (_isLent ? 'Save Lent Entry' : 'Save Borrowed Entry'),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
