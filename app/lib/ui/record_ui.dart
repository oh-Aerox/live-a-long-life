import 'dart:convert';

import 'package:flutter/material.dart';

import '../data/db/app_database.dart';

export '../data/record_summary.dart';

/// 记录类型的图标（product-spec §7）；展示名见 [recordTypeLabels]。
const recordTypeIcons = {
  RecordType.meal: Icons.restaurant_outlined,
  RecordType.sleep: Icons.bedtime_outlined,
  RecordType.mood: Icons.mood_outlined,
  RecordType.symptom: Icons.healing_outlined,
  RecordType.exercise: Icons.directions_run_outlined,
  RecordType.note: Icons.notes_outlined,
  RecordType.labPanel: Icons.biotech_outlined,
  RecordType.condition: Icons.medical_services_outlined,
};

Map<String, Object?> decodeData(RecordRevision rev) =>
    (jsonDecode(rev.data) as Map).cast<String, Object?>();
