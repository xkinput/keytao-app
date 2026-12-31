/// Formatting helpers shared by 输入记忆词条, 账号与同步, and 云端主题/键盘列表.
library;

/// Formats an integer with thousands commas (e.g. `3420` → `3,420`).
String formatCommaInt(int value) {
  final sign = value < 0 ? '-' : '';
  final digits = value.abs().toString();
  final buffer = StringBuffer(sign);
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) buffer.write(',');
    buffer.write(digits[i]);
  }
  return buffer.toString();
}

/// Formats an ISO-8601 timestamp into a compact Chinese relative time
/// (`今天 15:20`, `昨天 21:04`, `12月28日 15:20`, or `2025/12/28 15:20`).
String? formatCloudSyncTime(String? iso, {DateTime? now}) {
  if (iso == null || iso.trim().isEmpty) return null;
  final parsed = DateTime.tryParse(iso.trim());
  if (parsed == null) return iso.trim();
  final local = parsed.toLocal();
  final ref = (now ?? DateTime.now()).toLocal();
  final hh = local.hour.toString().padLeft(2, '0');
  final mm = local.minute.toString().padLeft(2, '0');
  final today = DateTime(ref.year, ref.month, ref.day);
  final date = DateTime(local.year, local.month, local.day);
  final diff = today.difference(date).inDays;
  if (diff == 0) return '今天 $hh:$mm';
  if (diff == 1) return '昨天 $hh:$mm';
  if (local.year == ref.year) return '${local.month}月${local.day}日 $hh:$mm';
  return '${local.year}/${local.month}/${local.day} $hh:$mm';
}
