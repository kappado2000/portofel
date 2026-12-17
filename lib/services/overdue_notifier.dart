import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

/// Notificarea zilnică pentru facturile restante. iOS nu permite verificarea
/// furnizorilor la o oră fixă, așa că textul se calculează la fiecare
/// actualizare din aplicație, iar notificarea se reprogramează (sau se
/// anulează, dacă nu mai sunt restanțe).
class OverdueNotifier {
  OverdueNotifier._();

  static const _id = 7001;
  static final _plugin = FlutterLocalNotificationsPlugin();
  static bool _ready = false;
  static String? _lastScheduled;

  static Future<bool> _init() async {
    if (_ready) return true;
    if (kIsWeb) return false;
    try {
      tzdata.initializeTimeZones();
      final local = await FlutterTimezone.getLocalTimezone();
      tz.setLocalLocation(tz.getLocation(local.identifier));
    } catch (_) {
      tz.setLocalLocation(tz.getLocation('Europe/Bucharest'));
    }
    await _plugin.initialize(
      settings: const InitializationSettings(
        iOS: DarwinInitializationSettings(
          requestAlertPermission: false,
          requestBadgePermission: false,
          requestSoundPermission: false,
        ),
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      ),
    );
    _ready = true;
    return true;
  }

  /// Cere permisiunea de notificare (o singură dată; iOS ține minte).
  static Future<bool> requestPermission() async {
    if (!await _init()) return false;
    final ios = _plugin
        .resolvePlatformSpecificImplementation<
          IOSFlutterLocalNotificationsPlugin
        >();
    if (ios != null) {
      return await ios.requestPermissions(
            alert: true,
            badge: true,
            sound: true,
          ) ??
          false;
    }
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    return await android?.requestNotificationsPermission() ?? true;
  }

  /// Programează notificarea zilnică la [hour]:[minute] cu [body], sau o
  /// anulează dacă [body] e `null`.
  static Future<void> schedule({
    required int hour,
    required int minute,
    required String? body,
  }) async {
    final key = '$hour:$minute|$body';
    if (key == _lastScheduled) return;
    _lastScheduled = key;
    try {
      await _schedule(hour, minute, body);
    } catch (_) {
      // Fără notificări (ex. permisiune refuzată, teste): aplicația merge.
      _lastScheduled = null;
    }
  }

  static Future<void> _schedule(int hour, int minute, String? body) async {
    if (!await _init()) return;
    await _plugin.cancel(id: _id);
    if (body == null) return;
    final now = tz.TZDateTime.now(tz.local);
    var at = tz.TZDateTime(
      tz.local,
      now.year,
      now.month,
      now.day,
      hour,
      minute,
    );
    if (!at.isAfter(now)) at = at.add(const Duration(days: 1));
    await _plugin.zonedSchedule(
      id: _id,
      scheduledDate: at,
      title: 'Facturi restante',
      body: body,
      notificationDetails: const NotificationDetails(
        iOS: DarwinNotificationDetails(presentAlert: true, presentSound: true),
        android: AndroidNotificationDetails(
          'restante',
          'Facturi restante',
          importance: Importance.high,
          priority: Priority.high,
        ),
      ),
      androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
      matchDateTimeComponents: DateTimeComponents.time,
    );
  }
}
