import 'dart:async';
import 'dart:convert';

import 'package:fl_clash/common/boot_record.dart';
import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/common/future.dart';
import 'package:fl_clash/common/print.dart';
import 'package:fl_clash/common/string.dart';
import 'package:fl_clash/common/system_dns.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class Preferences {
  static Preferences? _instance;
  var _store = ResolveOnce(_open);

  Future<bool> get isInit async => await _store.value != null;

  Preferences._internal();

  static Future<SharedPreferences?> _open() async {
    try {
      return await SharedPreferences.getInstance();
    } catch (_) {
      return null;
    }
  }

  @visibleForTesting
  Future<void> rebind() async {
    _store = ResolveOnce(_open);
    await _store.value;
  }

  factory Preferences() {
    _instance ??= Preferences._internal();
    return _instance!;
  }

  Future<int> getVersion() async {
    final preferences = await _store.value;
    return preferences?.getInt('version') ?? 0;
  }

  Future<void> setVersion(int version) async {
    final preferences = await _store.value;
    await preferences?.setInt('version', version);
  }

  Future<int> getUpgradeVersion() async {
    final preferences = await _store.value;
    return preferences?.getInt('upgradeVersion') ?? 0;
  }

  Future<void> setUpgradeVersion(int version) async {
    final preferences = await _store.value;
    await preferences?.setInt('upgradeVersion', version);
  }

  /// Keeps the `setupParams` an older app saved: until the Core has saved an
  /// apply of its own, an Android start without Flutter runs those.
  Future<void> saveShareState(SharedState shareState) async {
    final preferences = await _store.value;
    if (preferences == null) return;
    final state = shareState.toJson();
    try {
      if (json.decode(preferences.getString(sharedStateKey) ?? '{}') case {
        'setupParams': final Object params,
      }) {
        state['setupParams'] = params;
      }
    } on FormatException catch (e) {
      commonPrint.log(
        'shared state: invalid JSON: $e',
        logLevel: LogLevel.warning,
      );
    }
    await preferences.setString(sharedStateKey, json.encode(state));
  }

  /// Stored apart from the config, so a backup never carries it and a
  /// restored install makes its own.
  Future<String> getHostCredential() async {
    final preferences = await _store.value;
    final stored = preferences?.getString(hostCredentialKey);
    if (stored != null && stored.isNotEmpty) {
      return stored;
    }
    final created = '${generateRandomSecret(16)}:${generateRandomSecret(32)}';
    await preferences?.setString(hostCredentialKey, created);
    return created;
  }

  Future<Map<String, Object?>?> getConfigMap() async {
    try {
      final preferences = await _store.value;
      final configString = preferences?.getString(configKey);
      if (configString == null) return null;
      final Map<String, Object?>? configMap = json.decode(configString);
      return configMap;
    } catch (e) {
      commonPrint.log(
        'getConfigMap error ${e.toString()}',
        logLevel: LogLevel.warning,
      );
      return null;
    }
  }

  Future<Map<String, Object?>?> getClashConfigMap() async {
    try {
      final preferences = await _store.value;
      final clashConfigString = preferences?.getString(clashConfigKey);
      if (clashConfigString == null) return null;
      return json.decode(clashConfigString);
    } catch (e) {
      commonPrint.log(
        'getClashConfigMap error ${e.toString()}',
        logLevel: LogLevel.warning,
      );
      return null;
    }
  }

  Future<void> clearClashConfig() async {
    try {
      final preferences = await _store.value;
      await preferences?.remove(clashConfigKey);
      return;
    } catch (e) {
      commonPrint.log(
        'clearClashConfig error ${e.toString()}',
        logLevel: LogLevel.warning,
      );
      return;
    }
  }

  Future<bool> saveConfig(Config config) async {
    final preferences = await _store.value;
    return preferences?.setString(configKey, json.encode(config)) ?? false;
  }

  Future<SystemDnsRecord?> getSystemDnsRecord() async {
    try {
      final sharedPreferencesIns = await _store.value;
      final raw = sharedPreferencesIns?.getString(systemDnsRecordKey);
      if (raw == null) {
        return null;
      }
      return SystemDnsRecord.fromJson(json.decode(raw));
    } catch (e) {
      commonPrint.log(
        'getSystemDnsRecord error ${e.toString()}',
        logLevel: LogLevel.warning,
      );
      return null;
    }
  }

  Future<void> clearSystemDnsRecord() async {
    final sharedPreferencesIns = await _store.value;
    await sharedPreferencesIns?.remove(systemDnsRecordKey);
  }

  Future<BootRecord?> getBootRecord() async {
    try {
      final sharedPreferencesIns = await _store.value;
      final raw = sharedPreferencesIns?.getString(bootRecordKey);
      if (raw == null) {
        return null;
      }
      return BootRecord.fromJson(json.decode(raw));
    } catch (e) {
      commonPrint.log(
        'getBootRecord error ${e.toString()}',
        logLevel: LogLevel.warning,
      );
      return null;
    }
  }

  Future<void> saveBootRecord(BootRecord record) async {
    final sharedPreferencesIns = await _store.value;
    await sharedPreferencesIns?.setString(bootRecordKey, json.encode(record));
  }

  /// When the VPNGate volunteer list behind the home exits was fetched.
  Future<DateTime?> getHomeExitFetchedAt() async {
    final preferences = await _store.value;
    final millis = preferences?.getInt(homeExitFetchedAtKey);
    return millis == null ? null : DateTime.fromMillisecondsSinceEpoch(millis);
  }

  Future<void> saveHomeExitFetchedAt(DateTime fetchedAt) async {
    final preferences = await _store.value;
    await preferences?.setInt(
      homeExitFetchedAtKey,
      fetchedAt.millisecondsSinceEpoch,
    );
  }

  /// The registered WARP carrier device, cached across merges.
  Future<Map<String, dynamic>?> getWarpDevice() async {
    final preferences = await _store.value;
    final raw = preferences?.getString(warpDeviceKey);
    if (raw == null) {
      return null;
    }
    try {
      final decoded = json.decode(raw);
      return decoded is Map<String, dynamic> ? decoded : null;
    } on FormatException {
      return null;
    }
  }

  Future<void> saveWarpDevice(Map<String, dynamic> device) async {
    final preferences = await _store.value;
    await preferences?.setString(warpDeviceKey, json.encode(device));
  }

  Future<Map<String, dynamic>?> getWarpMasqueDevice() async {
    final preferences = await _store.value;
    final raw = preferences?.getString(warpMasqueDeviceKey);
    if (raw == null) {
      return null;
    }
    try {
      final decoded = json.decode(raw);
      return decoded is Map<String, dynamic> ? decoded : null;
    } on FormatException {
      return null;
    }
  }

  Future<void> saveWarpMasqueDevice(Map<String, dynamic> device) async {
    final preferences = await _store.value;
    await preferences?.setString(warpMasqueDeviceKey, json.encode(device));
  }

  Future<Map<String, dynamic>?> _getDevice(String key) async {
    final preferences = await _store.value;
    final raw = preferences?.getString(key);
    if (raw == null) {
      return null;
    }
    try {
      final decoded = json.decode(raw);
      return decoded is Map<String, dynamic> ? decoded : null;
    } on FormatException {
      return null;
    }
  }

  Future<Map<String, dynamic>?> getWarpTeamDevice() =>
      _getDevice(warpTeamDeviceKey);

  Future<void> saveWarpTeamDevice(Map<String, dynamic> device) async {
    final preferences = await _store.value;
    await preferences?.setString(warpTeamDeviceKey, json.encode(device));
  }

  Future<Map<String, dynamic>?> getWarpTeamMasqueDevice() =>
      _getDevice(warpTeamMasqueDeviceKey);

  Future<void> saveWarpTeamMasqueDevice(Map<String, dynamic> device) async {
    final preferences = await _store.value;
    await preferences?.setString(warpTeamMasqueDeviceKey, json.encode(device));
  }

  Future<String?> getWarpTeamName() async {
    final preferences = await _store.value;
    return preferences?.getString(warpTeamNameKey);
  }

  Future<void> saveWarpTeamName(String? team) async {
    final preferences = await _store.value;
    if (team == null) {
      await preferences?.remove(warpTeamNameKey);
    } else {
      await preferences?.setString(warpTeamNameKey, team);
    }
  }

  Future<String?> getWarpExitRegion() async {
    final preferences = await _store.value;
    return preferences?.getString(warpExitRegionKey);
  }

  Future<void> saveWarpExitRegion(String? region) async {
    final preferences = await _store.value;
    if (region == null) {
      await preferences?.remove(warpExitRegionKey);
    } else {
      await preferences?.setString(warpExitRegionKey, region);
    }
  }

  /// Null until the user saves their own list; the built-in defaults
  /// apply only then, so deleting a default stays deleted.
  Future<String?> getDomainRegionRoutes() async {
    final preferences = await _store.value;
    return preferences?.getString(domainRegionRoutesKey);
  }

  Future<void> saveDomainRegionRoutes(String routes) async {
    final preferences = await _store.value;
    await preferences?.setString(domainRegionRoutesKey, routes);
  }

  Future<List<String>> getRegionExitSummary() async {
    final preferences = await _store.value;
    return preferences?.getStringList(regionExitSummaryKey) ?? const [];
  }

  Future<void> saveRegionExitSummary(List<String> summary) async {
    final preferences = await _store.value;
    await preferences?.setStringList(regionExitSummaryKey, summary);
  }

  Future<void> clearWarpTeam() async {
    final preferences = await _store.value;
    await preferences?.remove(warpTeamDeviceKey);
    await preferences?.remove(warpTeamMasqueDeviceKey);
    await preferences?.remove(warpTeamNameKey);
  }

  Future<void> clearPreferences() async {
    final sharedPreferencesIns = await _store.value;
    await sharedPreferencesIns?.clear();
  }
}

final preferences = Preferences();
