import 'dart:io';
import 'dart:ui';

import 'package:flutter/widgets.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:workmanager/workmanager.dart';

import '../providers/bills_provider.dart';

/// Identificatorul sarcinii din fundal; același în Info.plist
/// (BGTaskSchedulerPermittedIdentifiers) și în AppDelegate.swift.
const backgroundTaskId = 'com.kappa.portofel.verificare';

/// Rulat de sistem în fundal (iOS decide când, de obicei o dată pe zi):
/// actualizează facturile profilului activ și reprogramează notificarea de
/// restanțe cu datele noi.
@pragma('vm:entry-point')
void backgroundDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    try {
      WidgetsFlutterBinding.ensureInitialized();
      DartPluginRegistrant.ensureInitialized();
      await Hive.initFlutter();
      final meta = await Hive.openBox('app_meta');
      final profileId = meta.get('activeProfileId') as String?;
      if (profileId == null) return true;
      final bills = BillsProvider();
      await bills.loadProfile(profileId);
      if (bills.notifyOn) await bills.backgroundRefresh();
      await Hive.close();
    } catch (_) {
      // O verificare ratată nu trebuie să oprească următoarele.
    }
    return true;
  });
}

/// Pornește verificarea periodică (la fiecare pornire; sistemul păstrează o
/// singură programare).
Future<void> scheduleBackgroundCheck() async {
  if (!(Platform.isIOS || Platform.isAndroid)) return;
  try {
    await Workmanager().initialize(backgroundDispatcher);
    await Workmanager().registerPeriodicTask(
      backgroundTaskId,
      backgroundTaskId,
      frequency: const Duration(hours: 6),
      constraints: Constraints(networkType: NetworkType.connected),
    );
  } catch (_) {
    // Fără verificare în fundal: notificarea folosește datele din aplicație.
  }
}
