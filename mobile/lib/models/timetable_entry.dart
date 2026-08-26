/// Mirrors TimetableEntryDoc in src/types/timetable.ts.
class TimetableEntry {
  const TimetableEntry({
    required this.id,
    required this.timetableVersionId,
    required this.dayOfWeek,
    required this.startTime,
    required this.endTime,
    required this.subjectId,
    this.subjectName = '',
    this.subjectCode = '',
    required this.facultyName,
    required this.room,
    required this.block,
    required this.periodNo,
    required this.strength,
    required this.opted,
    required this.type,
    required this.active,
  });

  final String id;
  final String timetableVersionId;

  /// 0 = Sunday .. 6 = Saturday, matching DateTime.weekday % 7.
  final int dayOfWeek;
  final String startTime; // "HH:mm"
  final String endTime;
  final String subjectId;

  /// Display name carried from the portal timetable, used as a fallback when
  /// [subjectId] does not resolve to a Subject doc (name mismatches between
  /// the attendance profile and the timetable API).
  final String subjectName;

  /// The portal subject code (e.g. "2501UC13"), carried from the timetable API
  /// so the UI can display it alongside [subjectName].
  final String subjectCode;

  final String facultyName;
  final String? room;

  /// Building the room sits in — "AGBI-2.1" and "RB-221" are different places.
  final String? block;
  final int? periodNo;

  /// Cohort the slot is scheduled for. ~145 where two sections are combined.
  final int? strength;

  /// How many students actually opted for it.
  final int? opted;

  final String type; // lecture | lab | technical | break | activity
  final bool active;

  factory TimetableEntry.fromMap(String id, Map<String, dynamic> data) {
    return TimetableEntry(
      id: id,
      timetableVersionId: data['timetableVersionId'] as String? ?? '',
      dayOfWeek: (data['dayOfWeek'] as num?)?.toInt() ?? 0,
      startTime: data['startTime'] as String? ?? '',
      endTime: data['endTime'] as String? ?? '',
      subjectId: data['subjectId'] as String? ?? '',
      subjectName: data['subjectName'] as String? ?? '',
      subjectCode: data['subjectCode'] as String? ?? '',
      facultyName: data['facultyName'] as String? ?? '',
      room: data['room'] as String?,
      block: data['block'] as String?,
      periodNo: (data['periodNo'] as num?)?.toInt(),
      strength: (data['strength'] as num?)?.toInt(),
      opted: (data['opted'] as num?)?.toInt(),
      type: data['type'] as String? ?? 'lecture',
      active: data['active'] as bool? ?? true,
    );
  }
}
